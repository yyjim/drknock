# {{PROJECT}} Triage Rules

These rules add to the baseline rules of `/drknock:pr-triage`, or replace them. Triage reads this file from the base branch.

## Wide blast radius

Areas where a bug in default code has a wide blast radius, in addition to the baseline areas. Each line gives an area and the code that it runs. The judge uses the code list to match files and types. Example:

- Purchase: InAppPurchaseStore, SubscriptionSignupPresenter, Paywall/

{{WIDE_BLAST_RADIUS}}

## One-way changes

Changes in this repo where going back is not possible or costs heavy effort. Example: "Changes under `DocumentSchema/` are one_way."

{{ONE_WAY}}

## Two-way in this repo

Optional. Baseline one-way rules that are less strict in this repo. Example:

- Changes to the Analytics/ event names are two_way: the data team maps old names.

## Files

Optional. How to count files for the size. Example:

- Experiments/*.yml generates code: count it as source.
- Scripts/ci/ is not source.
