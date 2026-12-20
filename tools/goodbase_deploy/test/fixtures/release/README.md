Use intent.json as the five expected fields and plan.json as packaged metadata.
Each response file is the last line of remote stdout. Success and empty exit 0,
busy exits 75, blocked and stale exit 1. All remaining responses must fail
even with exit 0. Transport loss has no remote exit or output. Failures are
redacted codes. Completed and pending are nonnegative counts of required work.
