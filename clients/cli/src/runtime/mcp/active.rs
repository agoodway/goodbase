use super::contracts::*;
use serde_json::{Value, json};

pub(super) fn tools(policy: &Policy) -> Vec<Tool> {
    let mut v = vec![
        Tool::new(
            "observe_status",
            "Recorder availability and limits.",
            &[],
            run,
        ),
        Tool::new(
            "observe_recent",
            "Recent observation events in a bounded time window.",
            &[
                ("since_ms", "integer!"),
                ("kind", "string"),
                ("root", "string"),
                ("snapshot", "string"),
                ("cursor", "string"),
                ("limit", "integer"),
            ],
            run,
        ),
        Tool::new(
            "observe_get",
            "Read observation state, match and sealed revision.",
            &[("id", "string!")],
            run,
        ),
        Tool::new(
            "observe_events",
            "Read a page of observation events.",
            &[
                ("id", "string!"),
                ("kind", "string"),
                ("root", "string"),
                ("snapshot", "string"),
                ("cursor", "string"),
                ("limit", "integer"),
            ],
            run,
        ),
        Tool::new(
            "observe_diagnose",
            "List sealed invocations or focus on an event or root from the same revision.",
            &[
                ("observation", "string!"),
                ("snapshot", "string!"),
                ("focus", "string"),
                ("limit", "integer"),
            ],
            run,
        ),
    ];
    if policy.observe {
        v.push(Tool::new("observe_start","Arm a bounded recording with a fresh retry key. Use window=true or specify tab, view and event.",&[("key","string!"),("window","boolean"),("tab","string"),("view","string"),("event","string"),("ttl_ms","integer"),("grace_ms","integer")],run));
        v.push(Tool::new(
            "observe_stop",
            "Stop a recording owned by this session.",
            &[("id", "string!")],
            run,
        ));
    }
    if policy.trace && policy.observe {
        let mut fields = vec![
            ("observation", "string!"),
            ("process", "string"),
            ("view", "string"),
            ("module", "array"),
            ("mfa", "array"),
            ("duration_ms", "integer"),
            ("max_events", "integer"),
        ];
        v.push(Tool::new("trace_plan","Plan a bounded trace on an owned observation. Specify process or view and module or mfa selectors.",&fields,run));
        fields.push(("request_id", "string!"));
        v.push(Tool::new(
            "trace_start",
            "Use identical planned scope and a fresh retry ID.",
            &fields,
            run,
        ));
        v.push(Tool::new(
            "trace_status",
            "Inspect trace status.",
            &[("id", "string!")],
            run,
        ));
        v.push(Tool::new(
            "trace_stop",
            "Stop a session-owned trace.",
            &[("id", "string!")],
            run,
        ));
        v.push(Tool::new(
            "trace_read",
            "Read a bounded trace page.",
            &[
                ("id", "string!"),
                ("cursor", "string"),
                ("limit", "integer"),
            ],
            run,
        ));
    }
    v
}

fn owned(ctx: &CallContext, id: &str) -> bool {
    ctx.session
        .handles
        .lock()
        .unwrap()
        .get(id)
        .is_some_and(|v| v["instance"] == ctx.instance)
}
fn retry_id(session: &Session, instance: &str, op: &str, key: &str) -> Result<String, ToolError> {
    use sha2::{Digest, Sha256};
    use std::io::Read;
    if key.is_empty() || key.len() > 64 {
        return Err(INVALID);
    }
    if session.salt.get().is_none() {
        let mut buf = [0; 32];
        std::fs::File::open("/dev/urandom")
            .and_then(|mut f| f.read_exact(&mut buf))
            .map_err(|_| ToolError("unavailable"))?;
        let _ = session.salt.set(buf);
    }
    let hash = Sha256::new()
        .chain_update(session.salt.get().unwrap())
        .chain_update(instance)
        .chain_update(op)
        .chain_update(key)
        .finalize();
    Ok(format!("{hash:x}"))
}

pub(super) fn run(name: &str, p: Value, ctx: &CallContext) -> ToolResult {
    let op = if name == "observe_diagnose" {
        "diagnose".into()
    } else {
        name.replace('_', ".")
    };
    let denied = ToolError("access_denied");
    let trace = name.starts_with("trace_");
    let start = name.ends_with("_start");
    let stop = name.ends_with("_stop");
    if (trace && !ctx.policy.trace) || ((trace || start || stop) && !ctx.policy.observe) {
        return Err(denied);
    }
    let id = p["id"].as_str().unwrap_or("");
    if stop && !owned(ctx, id) {
        return Err(denied);
    }
    let obs = p["observation"].as_str().unwrap_or("");
    let plan_key = format!("plan:{}:{}", ctx.instance, obs);
    if matches!(name, "trace_start" | "trace_plan") {
        if !owned(ctx, obs) {
            return Err(denied);
        }
        let mut scope = p.clone();
        scope.as_object_mut().ok_or(INVALID)?.remove("request_id");
        if start && ctx.session.handles.lock().unwrap().get(&plan_key) != Some(&scope) {
            return Err(ToolError("plan_required"));
        }
    }
    if start && ctx.session.handles.lock().unwrap().len() >= 128 {
        return Err(ToolError("busy"));
    }
    let mut request = p.clone();
    if start {
        let field = if trace { "request_id" } else { "key" };
        request[field] = json!(retry_id(
            ctx.session,
            ctx.instance,
            &op,
            p[field].as_str().ok_or(INVALID)?
        )?);
    }
    let response = ctx.call(&op, request)?;
    let mut handles = ctx.session.handles.lock().unwrap();
    if start {
        let handle = response["data"][if trace { "trace_id" } else { "observation_id" }]
            .as_str()
            .ok_or(ToolError("protocol_error"))?;
        handles.insert(
            handle.into(),
            json!({"instance":ctx.instance,"trace":trace}),
        );
    } else if stop {
        handles.remove(id);
        handles.remove(&format!("plan:{}:{}", ctx.instance, id));
    } else if name == "trace_plan" {
        handles.insert(plan_key, p);
    }
    Ok(response)
}

pub(super) fn cleanup(ctx: &CallContext) {
    let mut ids: Vec<_> = ctx
        .session
        .handles
        .lock()
        .unwrap()
        .iter()
        .filter(|(_, v)| v["instance"] == ctx.instance)
        .map(|(id, v)| (v["trace"] != true, id.clone()))
        .collect();
    ids.sort();
    for (observation, id) in ids {
        let _ = run(
            if observation {
                "observe_stop"
            } else {
                "trace_stop"
            },
            json!({"id":id}),
            ctx,
        );
    }
}

#[test]
fn cleanup_is_owned_and_ordered() {
    use super::test_support::*;
    let f = Fake::default();
    let s = Session::default();
    let policy = Policy {
        observe: true,
        trace: true,
        ..Default::default()
    };
    let c = context(&f, &s, &policy);
    assert!(run("observe_stop", json!({"id":"foreign"}), &c).is_err());
    f.replies.lock().unwrap().extend([
        Ok(json!({"data":{"observation_id":"obs"}})),
        Ok(json!({})),
        Ok(json!({"data":{"trace_id":"tr"}})),
        Ok(json!({})),
        Ok(json!({})),
    ]);
    run("observe_start", json!({"key":"k","window":true}), &c).unwrap();
    let p = json!({"observation":"obs","mfa":["App.run/0"]});
    assert!(run("trace_start", p.clone(), &c).is_err());
    run("trace_plan", p.clone(), &c).unwrap();
    let mut start = p;
    start["request_id"] = json!("retry");
    run("trace_start", start, &c).unwrap();
    cleanup(&c);
    assert_eq!(
        f.calls
            .lock()
            .unwrap()
            .iter()
            .map(|c| c.1.clone())
            .collect::<Vec<_>>(),
        [
            "observe.start",
            "trace.plan",
            "trace.start",
            "trace.stop",
            "observe.stop"
        ]
    );
}

#[test]
fn retry_identity_is_session_local() {
    let a = Session::default();
    let b = Session::default();
    let key = |s: &Session| retry_id(s, "vm", "observe.start", "same").unwrap();
    assert_eq!(key(&a), key(&a));
    assert_ne!(key(&a), key(&b));
}
