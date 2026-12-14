---
name: review-setup
description: Sets up DrKnock AI code review in a repo. Adds a starter REVIEW.md and a starter VERIFY.md at the repo root, and optionally the GitHub Actions callers for the review, the fix, and the weekly rule refinement. Use when the user asks to set up, enable, or add AI code review, or to add review or verify rules.
allowed-tools: Bash, Read, Write, Edit, AskUserQuestion
---

# Set Up AI Review

The review skills read two files at the repo root:

- `REVIEW.md`: the review rules. `/drknock:review-fix` and `/drknock:refine-rules` read it.
- `VERIFY.md`: the verify rules. `/drknock:verify-change` reads it.

The skills run locally in Claude Code. They can also run in GitHub Actions through the reusable workflows of `yyjim/drknock`.

## 1. Examine the repo

Find `REVIEW.md`, `VERIFY.md`, `CLAUDE.md`, and `AGENTS.md` at the repo root.

## 2. Add REVIEW.md

If `REVIEW.md` exists, do not change it. Say that the review uses it.

Else, copy [templates/REVIEW.md](templates/REVIEW.md) to the repo root and fill it:

- `{{PROJECT}}`: the project name.
- `{{HIGH_RISK_ROWS}}`, `{{PROJECT_RULES}}`, `{{DO_NOT_REVIEW}}`: review rules in `CLAUDE.md` and `AGENTS.md`. Keep only rules that a reviewer can check in a diff. Do not copy build, style, or workflow instructions. If there is no source, write one example row and a `TODO` line for each section.

Write the rules in short sentences. Keep the Severity section as it is.

## 3. Add VERIFY.md

If `VERIFY.md` exists, do not change it. If `REVIEW.md` has a `## Verify` section, move its text to `VERIFY.md`. Ask the user with `AskUserQuestion` before you remove the section.

Else, copy [templates/VERIFY.md](templates/VERIFY.md) to the repo root and fill it:

- `{{BUILD}}`: the build, typecheck, and lint commands, and how to run the tests of one file.
- `{{BEHAVIOR}}`: how to run the app or the service: the commands to build, install, launch, or serve it, and a repo skill that runs it, if one exists.
- `{{ALWAYS}}`: checks that the repo runs on each change, for example a linter in CI.
- `{{LIMITS}}`: what this machine or CI cannot do. Example: "CI has no simulator. Do not start the app."

Find the commands in `CLAUDE.md`, `AGENTS.md`, `Makefile`, `Package.swift`, `Fastfile`, `package.json`, and the CI workflows. Give only commands that you found. If there is no source for a section, write a `TODO` line.

## 4. Add the CI workflows

Ask the user with `AskUserQuestion` if the review also runs in GitHub Actions:

- **Local only**: skip this step.
- **CI, dry run first (Recommended)**: the workflows write their results to the job summary of the Actions run and post nothing on the PR.
- **CI, post on PRs now**: the workflows post on PRs from the first run.

For CI, ask the user with `AskUserQuestion` if each PR gets a review when it opens:

- **Only on request (Recommended)**: a label, a comment, or a review request starts the review.
- **Each new PR**: also review each PR when it opens or becomes ready for review.

Then copy two templates. If a file exists, show the difference and ask before you replace it.

1. Copy [templates/drknock-review.yml](templates/drknock-review.yml) to `.github/workflows/drknock-review.yml`. Replace `{{DRY_RUN}}` with `true` for a dry run, else `false`. Replace `{{REVIEW_ON_OPEN}}` with `true` for each new PR, else `false`.
2. Copy [templates/drknock-refine-rules.yml](templates/drknock-refine-rules.yml) to `.github/workflows/drknock-refine-rules.yml`. Replace `{{DRY_RUN}}` with the same value.

If a bot opens PRs in the repo, add its name to `allowed_bots` in the `with:` block of the `review` job, for example `allowed_bots: dependabot`. Find these bots in the authors of recent PRs. Without this input, the action stops when a bot starts the run.

Check the secrets. Run `gh secret list` and, for an organization repo, `gh api repos/<repo>/actions/organization-secrets --jq '.secrets[].name'`. The workflows need `CLAUDE_CODE_OAUTH_TOKEN` or `ANTHROPIC_API_KEY`. `DRKNOCK_APP_CLIENT_ID` and `DRKNOCK_APP_PRIVATE_KEY` are optional. If a call fails, say that you could not check the secrets.

Create the trigger labels. Run each command. `--force` makes a second run safe.

```
gh label create drknock-review --color 1D76DB --description "DrKnock reviews the PR" --force
gh label create drknock-fix --color 1D76DB --description "DrKnock fixes the open review comments" --force
```

## 5. Report

Do not commit. Show:

- The files that you added or changed.
- The next steps:
  1. Read and correct `REVIEW.md` and `VERIFY.md`. Then commit them in a PR.
  2. Review a branch: `/drknock:review-fix`. Post the findings on a PR: `/drknock:review-fix --comment <PR>`.
  3. Fix the review comments on a PR: `/drknock:address-comments <PR>`. Add `--push` to push the fix and post the replies.
  4. Improve the rules from closed PRs: `/drknock:refine-rules --dry-run`, then without `--dry-run`.
  5. Set up PR triage: `/drknock:triage-setup`.
- The skills post on GitHub as the user's own `gh` account when they run locally.
- For CI, also show:
  - The secrets check result. To make a Claude subscription token, run `claude setup-token`, then `gh secret set CLAUDE_CODE_OAUTH_TOKEN`.
  - Without a GitHub App, DrKnock posts as `github-actions[bot]`, and its fix commits do not start other workflows. For refine-rules, turn on "Allow GitHub Actions to create and approve pull requests" in the repo or organization settings.
  - Open a PR with the workflow files. A comment trigger works only after the workflow is on the default branch.
  - In a dry run, read the job summary of each Actions run. When the results look right, set `dry_run: false`.
  - How to start a review: add the `drknock-review` label, or write a PR comment that starts with `/drknock review`. In an organization repo, a review request to the `drknock` team also starts a review. Create the team with no members and give it read access to the repo.
  - How to fix the review comments: add the `drknock-fix` label, or write a comment that starts with `/drknock fix`. A PR comment addresses all open threads, and the text after `/drknock fix` adds instructions. A reply in a review thread addresses only that thread. Fork PRs are not supported.
  - How the rules improve: each Monday, refine-rules reads the review threads of the closed PRs of the last 30 days. It opens one PR that changes `REVIEW.md`. Remove a rule that you do not want before you merge, or close the PR.
