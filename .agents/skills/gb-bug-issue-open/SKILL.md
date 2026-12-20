---
name: gb-bug-issue-open
disable-model-invocation: true
description: Draft and open a GitHub bug report for broken or regressed Goodbase behavior. Use for reporting an observed defect without proposing a design or implementation. Use gb-rfc-issue-open for proposed changes and contributions.
---

# Report a Goodbase bug

Keep the report focused on what went wrong. A reporter can file a bug without proposing a fix. A contributor who later wants to implement a fix still needs a discussed RFC linking to the report. Stop after reporting.

## Check scope and duplicates

1. Inspect Git remotes and the affected code, docs and tests. Default to `agoodway/goodbase` even in a downstream checkout. If evidence points to product code or configuration, explain that before filing upstream. Use another repository only when requested.
2. Keep suspected security vulnerabilities out of public issues. Follow the target's private security reporting instructions. Remove credentials, cookies, customer data and private product details from all examples, logs and searches.
3. Search open and closed issues by symptom, component and distinctive error text. Use the selected repository throughout.

```sh
repo=agoodway/goodbase
gh issue list -R "$repo" --state all --search '<sanitized keywords>' --limit 20
gh label list -R "$repo" --search bug
```

For a matching report, share its URL and explain the overlap. Avoid duplicate issues and unsolicited comments. For a distinct regression, link the earlier issue and describe what changed.

## Draft the report

Use `Bug: <observable failure and triggering condition>` as the title. Follow [the bug report form](../../../.github/ISSUE_TEMPLATE/bug.yml) in order.

- **Summary** — Identify the affected component, user impact and frequency.
- **Steps to reproduce** — Give minimal numbered steps with prerequisites and sanitized inputs. Distinguish the reporter's observations from any local reproduction. If intermittent, include known triggers and what remains unknown.
- **Expected behavior** — Describe the expected outcome and cite relevant documentation or previous behavior when available.
- **Actual behavior** — Include the observed result and relevant redacted error excerpts. Separate hypotheses from confirmed facts.
- **Environment** — Include the affected Goodbase revision, relevant runtime or browser versions, enabled optional apps and configuration. Distinguish downstream HEAD from the upstream baseline.

Ask only for missing details that materially affect triage. Never invent a reproduction, cause or version. Omit RFC design sections.

## Review and publish

Show the target repository, title, complete Markdown body and proposed labels. For draft-only requests stop here. Obtain explicit approval of the final report before publishing. Use the existing `bug` label only if available and approved. Otherwise omit the label flag.

```sh
gh issue create -R "$repo" --title 'Bug: <approved title>' --label bug --body-file - <<'BODY'
<approved Markdown body>
BODY
```

Pass the approved title as a single safely quoted argument. Return the created issue URL. If publication is uncertain, check for the issue before retrying. If GitHub access is unavailable, provide the copyable draft and [Goodbase bug form](https://github.com/agoodway/goodbase/issues/new?template=bug.yml) or the selected repository's issue link. Disclose any duplicate check you could not perform.
