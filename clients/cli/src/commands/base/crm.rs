use crate::{
    commands::{Args, CliError, CommandContext, CommandOutput, FlagKind, FlagSpec},
    format,
};
use serde_json::{Value, json};

const NOTE: FlagSpec = FlagSpec {
    name: "--note",
    kind: FlagKind::Value,
    required: false,
    repeatable: false,
    help: "Note text",
};

pub const NOTE_FLAGS: &[FlagSpec] = &[FlagSpec {
    required: true,
    ..NOTE
}];
pub const CONTACT_FLAGS: &[FlagSpec] = &[
    FlagSpec {
        name: "--email",
        kind: FlagKind::Value,
        required: false,
        repeatable: true,
        help: "Email address (repeatable, preferred first)",
    },
    NOTE,
];

pub fn vcard(ctx: &CommandContext, args: &Args) -> Result<CommandOutput, CliError> {
    ctx.client
        .with_headers(&[("accept", "text/vcard, application/json")])?
        .execute(&ctx.request, args)
}

pub fn add_note(ctx: &CommandContext, args: &Args) -> Result<CommandOutput, CliError> {
    send(ctx, args, json!({"content": args.flag("--note")}))
}

pub fn write(ctx: &CommandContext, args: &Args) -> Result<CommandOutput, CliError> {
    if args.flag("--email").is_none() && args.flag("--note").is_none() {
        if ctx.request.body.is_none() {
            return Err("Supply --body, --email or --note.".into());
        }
        let response = ctx.client.execute(&ctx.request, args)?;
        return Ok(format::render(None, &response, args.json())?.into_bytes());
    }

    let mut body = match &ctx.request.body {
        Some(bytes) => serde_json::from_slice::<Value>(bytes).map_err(|err| err.to_string())?,
        None => json!({}),
    };
    let fields = body
        .as_object_mut()
        .ok_or("--body must be a JSON object when using contact flags.")?;
    if args.flag("--email").is_some() {
        if fields.contains_key("email") || fields.contains_key("emails") {
            return Err("Use --email or email fields in --body, not both.".into());
        }
        let emails = args.values("--email").enumerate().map(|(index, address)| {
            if index == 0 {
                json!({"address": address, "pref": 1})
            } else {
                json!({"address": address})
            }
        });
        fields.insert("emails".into(), Value::Array(emails.collect()));
    }
    if let Some(note) = args.flag("--note") {
        if fields.contains_key("notes") || fields.contains_key("note") {
            return Err("Use --note or notes in --body, not both.".into());
        }
        fields.insert("notes".into(), json!([{"content": note}]));
    }
    send(ctx, args, body)
}

fn send(ctx: &CommandContext, args: &Args, body: Value) -> Result<CommandOutput, CliError> {
    let mut request = ctx.request.clone();
    request.body = Some(body.to_string().into_bytes());
    let response = ctx.client.execute(&request, args)?;
    Ok(format::render(None, &response, args.json())?.into_bytes())
}
