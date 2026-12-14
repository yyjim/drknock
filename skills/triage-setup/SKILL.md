---
name: triage-setup
description: Sets up PR triage in a repo. Creates or updates the triage/safe, triage/check, and triage/risky labels, adds a starter TRIAGE.md, and optionally the GitHub Actions caller that triages each PR. Use when the user asks to set up, enable, or add PR triage or the triage labels.
argument-hint: "[--repo <owner/name>]"
allowed-tools: Bash, Read, Write, AskUserQuestion
---

# Set Up PR Triage

## Arguments

| Argument | Meaning |
|---|---|
| `--repo <owner/name>` | The repo. Default: the repo of the current folder. |

## Flow

```
find the repo
   ↓
triage_labels.rb --dry-run → show the plan → the user confirms
   ↓
triage_labels.rb
   ↓
add TRIAGE.md
   ↓
add the CI workflow (optional)
   ↓
report
```

Run `ruby <this skill's directory>/scripts/triage_labels.rb`. It prints one JSON object. If it has `error`, stop and give the `error`. See `triage_labels.rb --help`.

1. Find the repo: `--repo`, else run `gh repo view --json nameWithOwner --jq .nameWithOwner`.
2. Run `triage_labels.rb --repo <repo> --dry-run`. It changes nothing.
3. Show the plan: each label with `create` or `update`, and if `TRIAGE.md` will be added. Ask the user with `AskUserQuestion` to confirm. If the user does not confirm, stop. Make no change on GitHub before the user confirms.
4. Run `triage_labels.rb --repo <repo>`. It uses `gh label create --force`, so a second run is safe.
5. Add `TRIAGE.md`. See the next section.
6. Add the CI workflow. See "CI workflow".

## Labels

| Label | Color | Description |
|---|---|---|
| `triage/safe` | `0E8A16` | AI triage: two-way change with a narrow blast radius. A human review is optional. |
| `triage/check` | `FBCA04` | AI triage: a human must review. Large change, low confidence, or a failed triage. |
| `triage/risky` | `D93F0B` | AI triage: one-way change or a wide blast radius. Review with care, for example on a device. |

## TRIAGE.md

Add `TRIAGE.md` only in a local clone of the repo. If the current folder is not a clone of the repo, skip this step and say so in the report.

If `TRIAGE.md` exists at the repo root, do not change it.

Else, copy [templates/TRIAGE.md](templates/TRIAGE.md) to the repo root and fill it:

- `{{PROJECT}}`: the project name.
- `{{WIDE_BLAST_RADIUS}}`: areas that `CLAUDE.md`, `AGENTS.md`, or `REVIEW.md` call critical or high risk. Give each area and the types or folders that it runs, in the format of the example.
- `{{ONE_WAY}}`: stored data, schemas, and contracts that `CLAUDE.md`, `AGENTS.md`, or `REVIEW.md` say must not change.

If there is no source for a section, write a `TODO` line. Keep the optional sections "Two-way in this repo" and "Files" with their examples. Do not commit.

## CI workflow

Ask the user with `AskUserQuestion` if the triage also runs in GitHub Actions:

- **Local only**: skip this step.
- **CI, dry run first (Recommended)**: the workflow writes the triage to the job summary. It sets no label, and creates no check run or PR comment.
- **CI, label PRs now**: the workflow sets the label, creates the `pr-triage` check run, and posts the triage comment.

For CI, copy [templates/drknock-triage.yml](templates/drknock-triage.yml) to `.github/workflows/drknock-triage.yml`. Replace `{{DRY_RUN}}` with `true` for a dry run, else `false`. If the file exists, show the difference and ask before you replace it. The workflow triages each PR when it opens or gets a push, and when a comment starts with `/drknock triage`.

If the repo marks umbrella PRs with a label, add the label to `exclude_labels` in the `with:` block as a JSON array, for example `exclude_labels: '["umbrella"]'`. A PR with an excluded label is skipped before the model runs.

## Report

- Each label, and if it was created or updated.
- The `TRIAGE.md` result: added, already there, or skipped with the reason.
- The next steps: commit `TRIAGE.md` in a PR. Triage reads `TRIAGE.md` from the base branch of each PR, so it applies after the merge.
- How to triage a PR: `/drknock:pr-triage <PR>`. It asks before it adds the label to the PR.
- For CI: the workflow needs the `CLAUDE_CODE_OAUTH_TOKEN` or `ANTHROPIC_API_KEY` secret. In a dry run, read the job summary of each Actions run. When the results look right, set `dry_run: false`.
