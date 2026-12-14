# {{PROJECT}} Verify Rules

These rules add to the default rules of `/drknock:verify-change`. The AI fix runs these checks after it changes code, local and CI.

## Build

Commands that show that nothing is broken: build, typecheck, lint, and the tests of one file.

{{BUILD}}

## Behavior

Commands that run the app or the service, so that the agent can use the changed flow and prove each goal.

{{BEHAVIOR}}

## Always

Run these checks for each change except a docs change.

{{ALWAYS}}

## Limits

{{LIMITS}}
