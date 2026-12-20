use super::{Failure, Result};
use serde_json::{Value, json};

pub(super) fn apply(report: &mut Value) -> Result<()> {
    let checks = report["checks"].as_array_mut().ok_or(Failure::Internal)?;
    let mut changed = false;
    for row in checks.iter_mut().filter(|row| row["unit"] == "us") {
        let (rationale, additional_trials) = assess(row).ok_or(Failure::Internal)?;
        row["confidence"] = json!({
            "rationale": rationale,
            "additional_trials": additional_trials,
        });
        if additional_trials > 0 {
            row["status"] = json!("inconclusive");
            row["reasons"]
                .as_array_mut()
                .ok_or(Failure::Internal)?
                .push(json!(rationale));
            changed = true;
        }
    }
    // A failed baseline only blocks comparison. Candidate and policy failures win.
    if changed
        && !checks.iter().any(|row| row["status"] == "fail")
        && report["gate"]["candidate"] != "fail"
    {
        report["status"] = json!("inconclusive");
        report["exit_code"] = json!(3);
    }
    Ok(())
}

fn assess(row: &Value) -> Option<(&'static str, usize)> {
    if row["status"] == "inconclusive" {
        return Some(("evidence_inconclusive", 0));
    }
    let test = row["test"].as_str()?;
    let relative = matches!(test, "delta_lte" | "change_bp_lte");
    // An observed maximum is itself the subject of an absolute budget.
    if !relative && row["reduce"] == "max" {
        return Some(("observed_maximum", 0));
    }
    let limit = i128::from(row["limit"].as_i64()?);
    let candidates = row["candidate_values"].as_array()?;
    let baselines = row["baseline_values"].as_array()?;
    if !(1..=10).contains(&candidates.len()) || !(1..=10).contains(&baselines.len()) {
        return None;
    }
    if test == "change_bp_lte" && baselines.iter().any(|value| value == 0) {
        return Some(("zero_trial_baseline", 2));
    }

    let expected = row["status"] == "pass";
    for candidate in candidates {
        let c = i128::from(candidate.as_i64()?);
        let passes = match test {
            "eq" => c == limit,
            "gte" => c >= limit,
            "lte" => c <= limit,
            "delta_lte" | "change_bp_lte" => {
                // Independent runs have no trial pairing. Test all pairs exactly.
                for baseline in baselines {
                    let b = i128::from(baseline.as_i64()?);
                    let passes = if test == "delta_lte" {
                        c - b <= limit
                    } else {
                        10_000 * (c - b) <= limit * b
                    };
                    if passes != expected {
                        return Some(("timing_noise", 2));
                    }
                }
                continue;
            }
            _ => return None,
        };
        if passes != expected {
            return Some(("timing_noise", 2));
        }
    }
    let trials = candidates.len().min(baselines.len());
    if relative && trials < 3 && expected {
        return Some(("insufficient_trials", 3 - trials));
    }
    Some(("consistent_trials", 0))
}
