<!-- For typos and small bug fixes, keep only What changed and Evidence. No issue or RFC required. Report suspected vulnerabilities privately via SECURITY.md instead of opening a PR. -->

## Related issue

<!-- For other external contributions, link the RFC agreed before implementation. Use Closes #123 or Refs #123. -->

## What changed

<!-- Two or three sentences. Say what a user, operator, or the system does differently after merge. -->

## How it works

<!-- One short paragraph plus the smallest picture that makes the change clear (pseudocode, call tree, component tree, shallow file tree, Mermaid diagram, or diff sketch). -->

## Evidence

<!-- Show before and after when one exists. Include screenshots for visible UI changes, or the exact command, test, and output. Write `Not run` and name the check that would prove it if nothing was run. -->

## What could break

Door: <!-- One-way (cannot be walked back, such as a destructive migration, sent mail, published API, or deleted data) or two-way (a revert is enough), and why. -->

Reach: <!-- Callers, data, downstream user apps, or people hit if this is wrong. -->

Safe because: <!-- The one fact that makes this safe, citing a real `file:line`, and how far it was proven (stated, pointed at the line, walked, or ran the code; write `unproven` if not run). -->

Left open: <!-- Each remaining risk with how it breaks, `file:line`, and who is affected, or `None found.` -->

## How to check

<!-- The smallest steps a reviewer can run to see the change work. -->
