## Updating Goodbase

Start on a clean, private update branch based on the product's current main branch. Confirm `upstream` points to Goodbase and `origin` to the product.

1. Run `git fetch upstream` and inspect `git log --oneline HEAD..upstream/main`. Save your starting commit with `git branch backup-before-goodbase-$(git rev-parse --short HEAD)`.
2. Run `git rebase upstream/main` on the private branch. For shared history, use the team's merge workflow instead and avoid force-pushing shared branches.
3. Resolve conflicts using `REVIEW.md`. Keep product changes in user-owned files. Stage resolved paths and run `git rebase --continue`, or use `git rebase --abort` to return to the starting point.
4. Review `git diff --stat upstream/main...HEAD`. Check optional app selection and regenerate affected API clients with `just cli spec-app` and `just export-client-contract <dir>`, then `just spec-app <dir>` in the web or iOS checkout. Run `just check` and the relevant client checks before integrating. Preserve upstream ancestry so future updates share a Git baseline.
