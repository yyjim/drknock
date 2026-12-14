---
name: pr-triage
description: Triages a PR before review. It finds the size (XS, S, M, L), the door (two_way or one_way, the cost to go back), the blast radius (wide or narrow), and a label (risky, check, or safe). It does not review the code. Use when asked to triage, size, or route a PR.
argument-hint: "<PR> [--repo <owner/name>] [--out <dir>]"
allowed-tools: Bash, Read, Write, Agent, AskUserQuestion
---

# PR Triage

Triage routes a PR. A safe PR can get a lighter review. Do not review the code.

## Arguments

| Argument | Meaning |
|---|---|
| `<PR>` | The PR number. Required. |
| `--repo <owner/name>` | The repo of the PR. Default: the repo of the current folder. |
| `--out <dir>` | The work folder. Default: a new temp folder. The result goes to `<dir>/result.json`. |

## Flow

```
triage.rb fetch → measure.json, diff.patch
   ↓
pr-triage-judge agent → judgment.json
   ↓
triage.rb result
   ↓
print the result
```

Run `ruby <this skill's directory>/scripts/triage.rb <command>`. Use `--out` as `<dir>`, and create it if necessary. Without `--out`, use a new temp folder: under `$RUNNER_TEMP`, else under the system temp folder. See `triage.rb --help`.

1. Run `triage.rb fetch --pr <PR> [--repo <repo>] --out <dir>`. It writes `<dir>/measure.json`, and `<dir>/diff.patch` when there is a diff.
2. If `measure.json` has `error` or `skipped`, write `{}` to `<dir>/judgment.json` and go to step 5.
3. Find the checkout. If the current folder is a clone of the repo and `git rev-parse HEAD` is the `head` of `measure.json`, the checkout is the repo root. Else there is no checkout. Do not check out the PR.
4. Start one `drknock:pr-triage-judge` agent. Give it these paths: `<this skill's directory>/rules.md`, `<dir>/measure.json`, `<dir>/diff.patch`, and the checkout or "no checkout". Do not make the judgment yourself. Write the JSON object of its reply to `<dir>/judgment.json` with the Write tool. If the reply has no JSON object, write `{}`.
5. Run `triage.rb result --measure <dir>/measure.json --judgment <dir>/judgment.json --out <dir>/result.json`.
6. Print its output as is.

## Repo rules

The judge uses [rules.md](rules.md), the baseline rules. A repo can add `TRIAGE.md` at the repo root to add rules or replace baseline rules. `fetch` reads `TRIAGE.md` from the base branch, so a PR cannot change the rules that apply to itself. It puts the text in the `triage_md` field of `measure.json`.

## Result

`triage.rb result` sets the size and the label. Do not change them.

- Size: only the added lines of the `source` files count. Deleted lines do not count, and a source file that the PR deletes does not count. XS: no source file and no tests file changed. L: 800 added lines or more, or 10 or more source files that each have 10 or more added lines. A file with fewer than 10 added lines does not count toward the file limit. S: 99 added lines or fewer. M: 100 to 799 added lines. A mechanical spread is S.
- Label: the highest label wins. `reasons` gives each cause.
  - `risky`: the door is `one_way`, or the blast radius is `wide`.
  - `check`: the size is L, the confidence is `low`, triage failed, or the PR changes `TRIAGE.md`.
  - `safe`: all other PRs.
- If a step fails, the door is `unknown` and the label is `check`.
- These PRs are skipped: a draft, an umbrella PR (the title has `umbrella`), and a merge PR (the title starts with `Merge` and a branch, for example `Merge release/2.3 into main`). The result has `skipped` and no label. The PRs that they collect get their own triage.

## Publish

Publishing changes the PR on GitHub, so it is not part of the flow. After you print the result, ask the user if they want the label and the triage comment on the PR. If the PR is skipped, do not ask. If the user agrees, run:

```
triage.rb publish --result <dir>/result.json --pr <PR> [--repo <repo>]
```

It sets the `triage/<label>` label and removes the other `triage/safe`, `triage/check`, and `triage/risky` labels. Then it creates or updates one PR comment with the result. The comment starts with `<!-- pr-triage -->`. Only a comment of the same author is updated, so each new triage changes the same comment and notifies nobody again. The labels must exist. `/drknock:triage-setup` creates them. With `--dry-run`, it makes no GitHub writes. If `result.json` is missing or bad, the label is `check`.

With `--head-sha <sha>`, it also creates a `pr-triage` check run. Only a GitHub App token can create a check run, so use it only in CI. In CI with a GitHub App, `--author <app-slug>[bot]` names the comment author.
