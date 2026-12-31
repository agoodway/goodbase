---
name: gb-changelog
description: Drafts Goodbase changelog entries from public Git history. Use when updating CHANGELOG.md or preparing notes for a Goodbase release.
---

# Update the Goodbase changelog

Read [CHANGELOG.md](../../../CHANGELOG.md). Use its newest released tag as the base. For Unreleased, compare against the public `agoodway/goodbase` main branch. For a released version, use its public `v*` tag and tag date. SDK publishing runs separately and does not establish a Goodbase release.

1. Check which remote points to `agoodway/goodbase` and fetch its main branch and tags. Verify the base and target against `git ls-remote` on that remote. If the history is shallow, fetch the missing history before comparing. Never substitute local HEAD or a fork for the public target.
2. Review `git log --first-parent --format='%h %s' BASE..TARGET` and `git diff --stat BASE..TARGET`, replacing the placeholders with the verified refs. Inspect the relevant diffs and guides for breaking changes, configuration, migrations, defaults and fixes. If a change concerns a vulnerability, include only details the owner has cleared for disclosure. Flag uncertain entries privately.
3. Edit only `CHANGELOG.md`. Put breaking changes first with the action an upgrader needs to take. Group related commits by user-visible outcome, link the relevant guide and skip internal churn. Keep existing entries, remove duplicates and leave later changes under Unreleased when cutting a tagged section.
4. Check links and `git diff --check`. Report the range and any gaps for review. Leave tags, releases and package publication to the owner.
