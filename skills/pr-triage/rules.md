# PR Triage Rules

These are the baseline rules for the triage judgment. A repo can add a `TRIAGE.md` file at the repo root. `TRIAGE.md` adds rules, or replaces a baseline rule. A replaced rule can be less strict, for example an area that has no wide blast radius in the repo. If `TRIAGE.md` and this file do not agree, obey `TRIAGE.md`.

Apply each section of `TRIAGE.md`:

- "Wide blast radius": more areas, and the code that each area runs. Use the code list to match files and types.
- "One-way changes": more `one_way` changes.
- "Two-way in this repo": changes that are `two_way` in this repo, also if a baseline rule makes them `one_way`.
- "Files": which files are `source`, `tests`, or neither. These rules replace the baseline [Files](#files) rules for the files that they name.

## Judgment

Return this JSON object:

```json
{"source": ["<file name>"], "tests": ["<file name>"], "mechanical_spread": false,
 "door": "two_way", "door_reason": "<one line>",
 "blast_radius": "narrow", "blast_area": null, "blast_reason": "<one line>", "confidence": "high"}
```

| Field | Meaning |
|---|---|
| `source` | The files of `measure.json` that are code: they change what the product does. Use the file extension and the path. |
| `tests` | The files of `measure.json` that are tests. |
| `mechanical_spread` | `true` only if all changed source lines repeat one simple pattern across files. Examples: a rename, a signature change at each call site, a move, the same small edit in each file. If only a part of the change is mechanical, use `false`. |
| `door` | `one_way` if going back is not possible or costs heavy effort. Else `two_way`. See [Door](#door). |
| `door_reason` | One line that gives the cause of the door. |
| `blast_radius` | `wide` or `narrow`. See [Blast radius](#blast-radius). |
| `blast_area` | The name of the area for `wide`. `null` for `narrow`. |
| `blast_reason` | One line that gives the cause of the blast radius. |
| `confidence` | `high`, `medium`, or `low`. |

## Files

- Source: code, dev tooling scripts, and files that generate code, for example experiment YAML.
- Tests: test code.
- Neither: docs, translations, assets, CI config, lock files, generated files, test-case YAML, and test step docs.

## Size

`triage.rb result` sets the size from your `source` and `tests` lists. Only added lines of source files count. L is 800 added lines or more, or 10 or more source files that each have 10 or more added lines. Put each file in the correct list, because the size depends on it. A mechanical spread makes the size S.

## Door

The door is the cost to go back if the change is wrong. It follows the Type 1 and Type 2 decision model.

- `one_way` (Type 1): going back is not possible, or costs heavy effort: a data migration, a repair of user data, a change of identity, or work with other teams. These changes need more care: get data, discuss, and assess the risk.
- `two_way` (Type 2): a normal release, a remote flag, or a server change can undo it. The effects stay in control. Decide fast, and verify in a small scope.

Ask: "If this is wrong, what does it cost to go back?" A normal release or a flag is `two_way`. A migration, a data repair, an identity change, or a decision with other teams is `one_way`. Do not mark `one_way` only because old app builds stay in use.

Judge the door on all files, not only on source. Examples: `project.pbxproj`, `Info.plist`, entitlements, `Localizable.strings`.

Find new dependencies in `Package.swift`, `Package.resolved`, `Podfile`, `Cartfile`, and `project.pbxproj`.

Find new keys and secrets in source, `Info.plist`, `.xcconfig` files, and plist or JSON config files.

These changes are `one_way`:

- A database migration or saved-file schema change.
- A `user_id` or account model change.
- A change to users' own data, especially a deletion that cannot be undone.
- App Store identity: bundle ID, entitlements, and purchase product IDs.
- Moving accounts, purchases, or user data to a third-party service.
- A new third-party dependency that shapes how code is written: an architecture framework (TCA), a reactive framework (RxSwift), a UI or list framework (IGListKit), dependency injection, or navigation. Removing it later grows more costly with each screen that uses it.
- A permission prompt that users see one time.
- Shipping an API key, token, or other secret in the app. Anyone can extract it from a released build, and rotating it breaks the builds that use it.

These changes are `two_way`:

- UI, logic, and bug fixes.
- Code behind a remote flag, or an experiment.
- Request and response keys of an API: add, remove, rename, or change a value. A later release or a server change can repair it. Example: a PR adds `multi_slot_frames` to the `X-Device-Features-Enabled` header.
- Analytics event names and properties.
- Code that still reads the old format as a fallback.
- A deleted `UserDefaults` key or cache that the app can build again.
- A library used behind one wrapper or in one place, an analytics, crash, or ads SDK, a version bump of an existing dependency, and more use of a framework that the app already has.
- A key that the vendor makes public for client use. Examples: the API key in a Firebase `GoogleService-Info.plist`, or a publishable Stripe key.
- A higher minimum OS version. A later release can lower it.
- Replacing a technology, such as the layout engine, when saved data and identity do not change.

Deletions:

- The size does not count deleted lines, so judge each deletion here.
- A build that passes does not prove that a deletion is safe.
- A deletion of users' own data that cannot be undone is `one_way`. Examples: a deleted migration, or a deleted `Codable` key of saved user data.

## Blast radius

The baseline areas are app launch, save and load, open a document, purchase or subscription, and login. `TRIAGE.md` can add areas, and give the code that each area runs. Use that code list to match files and types, not only the area names.

- `wide`: the changed code runs by default for users while one of these areas runs. A bug in it can break that area or lose user data.
- `narrow`: all other changes.

These changes are `narrow`, also inside an area:

- Code behind a remote flag that is off, or an experiment whose default variant keeps the current behavior. The flag must show in the code.
- Logs, analytics, and comments.
- A refactor that keeps the same behavior.
- A new caller of shared code that does not change the shared code.

Shared code, for example render, network, or storage code, is `wide` only if the PR changes its behavior and an area uses it.

`blast_area` gives one area name from the baseline or from `TRIAGE.md`. If more than one area applies, give the most important area.
