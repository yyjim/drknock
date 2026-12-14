# {{PROJECT}} Review Rules

These rules apply to every AI code review of this repo, local and CI.

## Severity

- **P1**: a crash, data loss, a security problem, or a bug or behavior change that a user or a caller can see.
- **P2**: a bug on a rare path, or a performance problem.
- **P3**: naming, structure, comments, and style. Report at most five P3 findings.
- When you are not sure how a framework or a server behaves, write the finding as a question.

## High-risk areas

Examine these areas more deeply when the diff touches them:

| Area | Failure to flag |
|---|---|
{{HIGH_RISK_ROWS}}

## Project rules

To add a rule, add one bullet to this section. Give the severity, the problem, and the false positive to avoid.

{{PROJECT_RULES}}

## Do not review

{{DO_NOT_REVIEW}}
