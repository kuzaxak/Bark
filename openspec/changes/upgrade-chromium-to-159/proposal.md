# Upgrade Bark to Chromium 159

## Why

Bark ships Chromium 158.0.8127.37. The owner decided to move straight to Chromium 159, the next desktop milestone, which Chromium Dash schedules for Stable on December 8. Porting the recipe and auditing the mounted sources before any compile shows how much of the build phase is left.

## What Changes

- Port Bark’s engine recipe and mounted browser sources to Chromium 159.0.8154.58 on Intel and Apple Silicon.
- Refresh the PGO and V8 builtins pins from the selected commit; keep the depot_tools and macOS SDK pins after checking them against the target DEPS and SDK configuration.
- Build, package and qualify each architecture before the 159 SDK pins replace the 158 ones.

## Capabilities

### New Capabilities

### Modified Capabilities

## Impact

The change affects the Chromium patches, pins and patch budget, two mounted UI sources, and the pages that name the pinned version. The signed 158 build and its SDK pins stay the comparison baseline. The work is tracked on `upgrade/chromium-159`.
