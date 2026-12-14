---
name: refine-rules
description: Refines the repo's AI review rules from the review discussions on closed PRs. It adds rules for review findings that humans rejected or confirmed. It also updates or removes rules that are wrong, duplicate, or in conflict. It opens one PR with the changes. Use when asked to refine, update, or learn review rules from past PR reviews.
argument-hint: "[--ref <ref>] [--days <N>] [--dry-run] [--exit-file <path>]"
allowed-tools: Bash, Read, Write, Edit, Grep, Glob, Agent
---

# Refine Rules

Turn the review discussions on closed PRs into rule changes in one PR. A change is `add`, `update`, or `remove`. Never commit to the default branch.

| Argument | Meaning |
|---|---|
| `--ref <ref>` | The ref that holds the current rules, and the base of the PR. Default: `origin/<default branch>`. |
| `--days <N>` | The period of closed PRs to read. Default: 30. |
| `--dry-run` | Report the decisions only. Create no branch, label, or PR. Change no file. |
| `--exit-file <path>` | At the end, run `ruby <this skill's directory>/../review-fix/scripts/post_review.rb exit --file <path> --status <status> --message "<reason>"`. Use `error` if a step fails. Use `nothing` if there is no change, or if a refine-rules PR is open. Else use `done`. |

Put temp files under `$RUNNER_TEMP`. If it is not set, use the system temp folder.

Write each rule and each reason in ASD-STE100 Simplified Technical English: plain words, short sentences, the active voice, and one instruction in each sentence. Do not use jargon or names that need an explanation. Keep code and file names as they are. If `REVIEW.md` gives a writing style, obey it.

## 1. Read the rules

1. If an open PR has the label `refine-rules`, give its URL. If this is not a dry run, exit `nothing`.
2. Run `git fetch origin`. Read files with `git show <ref>:<path>`. Do not check out `<ref>`.
3. If `REVIEW.md` does not exist, tell the user to run `/drknock:review-setup`. Then exit `nothing`.
4. From `REVIEW.md`, find where a new rule goes, its format, and the severity definitions. If `REVIEW.md` and this skill do not agree, obey `REVIEW.md`.

## 2. Collect

Run `ruby <this skill's directory>/scripts/collect_threads.rb threads --repo <owner/name> --days <N> --groups <temp folder>`. Then run it with `history --repo <owner/name>`. Save each output to a temp file. If `status` is `error`, exit `error`.

- `threads`: the PRs that have discussed threads, and the bot findings with no reply. A PR with no discussion is not in the list. The PRs with the most `human_comments` come first.
- `groups`: the paths of the group files. Each group has at most 20 PRs and about 60 KB, so a busy PR can be in a small group.
- `history`: the earlier refine-rules PRs.

## 3. Find candidates

Write `REVIEW.md` and its rules files from `<ref>` to a temp folder, at their repo paths. Give each group file and the rules folder to an `drknock:rule-finder` subagent. Start one subagent for each group, in parallel. Each subagent returns a JSON list of candidates with the evidence. If a subagent returns text that is not JSON, use only the JSON list in it.

## 4. Decide (you)

Examine the candidates yourself. Do not give this step to a subagent. The subagents find the evidence. You decide each change, select its file, and write its text.

1. Join the candidates that have the same issue. Join their `prs` and `sources`. Use the highest severity.
2. Skip a candidate that fewer than two PRs support. A P1 or P2 candidate from one PR can stay. Skip a candidate that fits only one feature.
3. Skip a candidate that does not agree with `REVIEW.md`, or that an existing rule already covers.
4. If an existing rule is about the issue but does not cover it, `update` that rule: keep its sentences, and add a sentence or an example. Else `add` a new rule.
5. Select the file: a rules file that `REVIEW.md` lists for the topic. If no file fits, add a new file only for a rule that two or more PRs support. Else skip the candidate.
6. Write the rule text in the format of the template, with the writing rule above. Write a general pattern. Do not name the code of one feature.
7. Examine all current rules too:
   - `remove` a rule if humans rejected its findings in two or more PRs for one general reason, or if it names code that is not at `<ref>`. If the rejections fit only one case, narrow the rule the way `REVIEW.md` says.
   - If two rules say almost the same, `update` one to cover both, and `remove` the other.
   - If two rules do not agree, `update` or `remove` one, so that they agree. Use the threads to select the correct rule. If the threads do not show it, keep the rule in `REVIEW.md`, else the more specific rule.
8. Make at most 10 changes. First keep the changes that two or more PRs support, then the others. In each set, keep the changes that the most PRs support, then the highest severity. Skip the rest. A later run can make them.
9. Skip a change that a human undid before. Its `<!-- refine-rules: <action> | <file> | <rule name> -->` line is in a `history` PR, but the change is not at `<ref>`.
10. Give a short reason for each change and each skip.

## 5. Write the changes (not in a dry run)

1. Write each changed rules file in full into a new temp folder, at its repo path. Do not change the working tree.
2. Add each new rule to the file from step 4. If it is a new file, add it to the list in `REVIEW.md`.
3. Update or remove a rule only for a change from step 4. Do not change the severity definitions.

## 6. Open the PR

1. Write the decisions to a temp file as JSON: `{"changes": [{"action", "name", "file", "text", "reason", "prs", "sources"}], "skipped": [{"name", "reason"}], "most_discussed": [{"number", "url", "human_comments"}], "stats": {"PRs read", "threads read", "candidates"}}`. `file` is the repo path. `text` is the new rule text, or the removed text. In `most_discussed`, give the 5 PRs with the most human comments.
2. If there is no change, exit `nothing`.
3. In a dry run, run `ruby <this skill's directory>/scripts/open_pr.rb --decisions <file> --dry-run`. It also shows the text of each rule.
4. Else, run `ruby <this skill's directory>/scripts/open_pr.rb --decisions <file> --ref <ref> --dir <temp folder> --title "<subject>"`. Use the repo's commit style for the subject.
5. If `status` is `error`, exit `error`.

The script writes the PR description. It also adds the skipped candidates to the job summary in GitHub Actions.

## Report

Give the changes, the skipped candidates with their reasons, and the PR URL. In a dry run, say that nothing changed.
