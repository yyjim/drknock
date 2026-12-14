<p align="center">
  <img src="docs/logo.png" alt="Two DrKnock woodpeckers on a tree trunk look at a bug in a hole in the bark" width="240">
</p>

<h1 align="center">DrKnock</h1>

<p align="center">The woodpecker doctor for your pull requests.</p>

DrKnock is AI code review for branches and pull requests. It is a Claude Code plugin, and a set of reusable GitHub Actions workflows that run the same skills on each PR.

A woodpecker is the doctor of the forest. It knocks on the wood to find the weak spots, as a doctor taps a patient. Then it digs out the bugs. DrKnock does the same with your code:

- **Triage** each PR by size and risk, so that you know where to look first.
- **Review** the code against the rules of your repo.
- **Fix** the findings and the open review comments, and reply to each thread.
- **Verify** that a change does what it is for.
- **Learn** from your review discussions, and propose changes to the review rules.

## Skills

| Skill | Use |
|---|---|
| `review-setup` | Add a starter `REVIEW.md` (review rules) and `VERIFY.md` (verify rules). Optionally add the CI workflows. |
| `triage-setup` | Create the `triage/*` labels, and add a starter `TRIAGE.md`. Optionally add the CI workflow. |
| `pr-triage` | Triage a PR: size, door, blast radius, and a label. See [PR triage](#pr-triage). |
| `review-fix` | Review the branch against `REVIEW.md` and fix the findings, one commit for each round. With `--comment <PR>`, post the findings on the PR. |
| `address-comments` | Fix the open review comments on a PR, commit, and reply to each thread. With `--push`, push the fix and post the replies. |
| `verify-change` | Prove that a change does what it is for: a build check, then a behavior check for each goal. Reads `VERIFY.md`. |
| `refine-rules` | Read the review threads of closed PRs, and open one PR that changes the rules in `REVIEW.md`. Use `--dry-run` first. |

Two subagents do work for the skills. `pr-triage-judge` makes the triage judgment, and `rule-finder` finds evidence for rule changes. Both use Sonnet and read-only tools.

## Use it locally

Add the marketplace and install the plugin in Claude Code:

```
/plugin marketplace add yyjim/drknock
/plugin install drknock@drknock
```

Then set up a repo with `/drknock:review-setup` and `/drknock:triage-setup`, and try the skills:

```
/drknock:pr-triage 42
/drknock:review-fix
/drknock:review-fix --comment 42
/drknock:address-comments 42 --push
/drknock:verify-change
/drknock:refine-rules --dry-run
```

Locally, the skills post on GitHub as your own `gh` account. Hidden markers identify the comments of DrKnock, so the skills do not change your other comments.

The skills need Claude Code for the subagents and the `/drknock:` skill calls. `npx skills add yyjim/drknock` also installs them, but other agents can run only parts of the flow. Install all seven skills together, because some scripts load scripts of other skills.

## Use it in GitHub Actions

The repo has four reusable workflows in `.github/workflows/`:

| Workflow | Starts when | Does |
|---|---|---|
| `drknock-review.yml` | The `drknock-review` label, a `/drknock review` comment, a review request to the `drknock` team, or optionally each new PR | Reviews the PR and posts the findings. |
| `drknock-fix.yml` | The `drknock-fix` label, or a `/drknock fix` comment | Fixes the open review comments, pushes a commit, and replies to each thread. |
| `drknock-triage.yml` | Each PR open or push, or a `/drknock triage` comment | Triages the PR, sets the `triage/*` label, creates a `pr-triage` check run, and posts the result as one PR comment. |
| `drknock-refine-rules.yml` | Each week, or a manual run | Opens a PR that changes the review rules. |

Only the owners, members, and collaborators of a repo can start a run with a comment.

### Set up a repo

1. Run `/drknock:review-setup` and `/drknock:triage-setup` in the repo. Choose CI. They add small caller workflows that call the reusable workflows of this repo, and they create the labels.
2. Add a Claude credential as a repo or organization secret. Use one of these:
   - `CLAUDE_CODE_OAUTH_TOKEN`: a Claude subscription token. Run `claude setup-token` to make it. CI then uses the limits of your subscription.
   - `ANTHROPIC_API_KEY`: an Anthropic API key. CI then pays for each token.
3. Open a PR with the new files. Start in dry-run mode: the workflows write their results to the job summary and post nothing. When the results look right, set `dry_run: false`.

A caller workflow looks like this:

```yaml
jobs:
  review:
    uses: yyjim/drknock/.github/workflows/drknock-review.yml@main
    with:
      dry_run: false
    secrets:
      CLAUDE_CODE_OAUTH_TOKEN: ${{ secrets.CLAUDE_CODE_OAUTH_TOKEN }}
```

Each workflow has inputs for the model, the runner (`runs_on`), labels and authors to skip, and the DrKnock version (`drknock_ref`). See the `inputs` block at the top of each workflow.

### Who posts the comments

Without more setup, DrKnock posts as `github-actions[bot]`. This has two limits:

- A commit that `GITHUB_TOKEN` pushes does not start other workflows. Your CI does not run on the fix commits of DrKnock.
- To let refine-rules open its PR, turn on "Allow GitHub Actions to create and approve pull requests" in the repo or organization settings.

To post as your own bot with its own name and avatar, create a GitHub App:

1. Go to **Settings → Developer settings → GitHub Apps → New GitHub App** of your account or organization. Give it a name and turn off the webhook.
2. Give it these repository permissions: Contents, Pull requests, Issues, and Checks (read and write).
3. Upload `docs/logo.png` as its logo, or your own picture.
4. Install the App on your repos.
5. Add its client ID as the secret `DRKNOCK_APP_CLIENT_ID`, and a private key as the secret `DRKNOCK_APP_PRIVATE_KEY`. Pass both in the caller workflows.

The workflows use the App token when these secrets exist, and `GITHUB_TOKEN` when they do not.

### Request a review like a person

In an organization repo, you can request a review from DrKnock in the Reviewers list of a PR:

1. Create a team named `drknock` with no members.
2. Give the team read access to the repo.
3. Request a review from the team. To use a different team name, set the `review_team` input.

You can also add the team to `CODEOWNERS`, so that GitHub requests the review on each PR. A repo of a personal account has no teams. There, use the `drknock-review` label.

## PR triage

Triage does not review the code. It tells you how much review a PR needs.

| Value | Meaning |
|---|---|
| Size | XS, S, M, or L. It counts only added source lines. Tests, generated files, and lock files do not count. |
| Door | `two_way`: easy to change back. `one_way`: costly to change back, for example stored data, a public API, or a new dependency that shapes the code. |
| Blast radius | `wide`: a failure can affect many users or a critical flow. `narrow`: it cannot. |
| Label | `triage/risky`: a one-way door or a wide blast radius. `triage/check`: a human must review. `triage/safe`: a two-way door with a narrow blast radius. |

The judge agent sorts the files into source and tests, and judges the door and the blast radius. A script counts the lines, finds the size, and sets the label.

The result goes into one PR comment. Each new triage of the PR updates the same comment, so only the first triage notifies people. The comment heading is a row of shields.io badges. The badge text, which includes the name of a wide blast radius area, goes to `img.shields.io` in the image URL. A `TRIAGE.md` at the repo root tells the judge about your repo, and its rules have priority over the default rules.

## Develop

Run the script tests:

```
for t in skills/*/scripts/*_test.rb; do ruby "$t"; done
```

Lint the workflows with `actionlint`.

## License

MIT. See [LICENSE](LICENSE).
