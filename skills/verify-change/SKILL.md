---
name: verify-change
description: Proves that a code change does what it is for. It runs a build check, then a behavior check for each goal, for example by running the app and using the changed flow. It reads the repo's VERIFY.md. Use when asked to verify, check, or test a change.
argument-hint: "[<range>] [--goals <text>] [--verify <instructions>]"
allowed-tools: Bash, Read, Write, Skill
---

# Verify

A build that passes does not prove that a change works. Prove each goal of the change, and give the evidence. Do not change the code of the change. Report a failure. Do not fix it.

## Arguments

| Argument | Meaning |
|---|---|
| `<range>` | The git range to verify, for example `HEAD~1..HEAD`. Default: `origin/<default branch>...HEAD` and the uncommitted changes. |
| `--goals <text>` | What the change must do, one goal for each line. Default: the goals in the PR title, the PR description, and the linked ticket. Without a PR, use the commit messages of the range. |
| `--verify <instructions>` | Use these checks instead of `VERIFY.md`. |

## Flow

```
read the changed files, the goals, and the repo rules
   ↓
select the level ── none ──> result passed
   ↓
build check ── failed ──> result failed
   ↓
level is build? ── yes ──> result passed
   ↓
behavior check for each goal: proved | not proved | failed
   ↓
result: failed if a check or a goal failed, else passed
```

Repo rules: `--verify`, else `VERIFY.md` at the repo root, else `## Verify` in `REVIEW.md`.

## Levels

Select one level for the change. If the repo rules set a level for a path, use it.

| Level | When |
|---|---|
| `none` | Only docs, comments, or text that no code reads. |
| `build` | No change that a user or a caller can see, for example a rename or a refactor. |
| `behavior` | Each other change. Use it when you are not sure. |

## Build check

Compile, typecheck, or lint the changed code, and run the `Always` checks of the repo. This check shows that nothing is broken. It does not prove a goal.

## Behavior check

For each goal, use the strongest method that this machine can run:

1. Run the app, the service, or the command, and use the changed flow. Compare the result with the goal. Keep the evidence, for example a screenshot or the output.
2. Run a test that does the steps of the goal. Use an existing test, or write a temporary test outside the commit. Delete the temporary test after the run.
3. If no method can run, the goal is `not proved`. Give the reason.

A goal is `proved` only when you saw the result. Reading the code does not prove a goal. A passed build does not prove a goal.

## Repo rules

`VERIFY.md` adds to these rules. Use its commands, not your own. Obey its limits. If the repo has a skill that runs or checks the app, such as `/verify` or `/run`, use it. If there is no `VERIFY.md`, find the commands in the repo files, for example `Package.swift`, `Makefile`, `Fastfile`, or `package.json`.

## Rules

- Do the checks without asking the user.
- If this machine cannot do a check, skip it and give the reason. If the `CI` environment variable is `true`, do not start a simulator.
- If a command fails because of the machine, not the code, skip the check and give the reason. Example: a missing SDK.

## Result

Give:

- The level and the reason, in one sentence.
- Each build check: the command, and `passed`, `failed`, or `skipped` with the reason.
- Each goal: `proved`, `not proved`, or `failed`, with the method and the evidence or the reason.
- For a failure: the last lines of the output.
- The result: `failed` if a check or a goal failed, else `passed`. List the goals that are `not proved`, so that a person can check them.
