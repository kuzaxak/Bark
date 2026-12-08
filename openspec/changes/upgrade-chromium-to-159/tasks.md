# Chromium 159 upgrade

The branch is `upgrade/chromium-159`. The comparison build is the signed Bark release on Chromium 158.0.8127.37. The isolated source root is `~/Library/Caches/chromium-upgrade.JuurIbqi`.

## 1. Select and pin upstream

- [x] 1.1 Select 159.0.8154.58 and source commit `dddaafb376caed960222ec039fe068737c3bb2db`, the 159 Early Stable build served to Intel and Apple Silicon Macs. No 159 Stable Channel Update existed on 2026-12-05.
- [x] 1.2 Verify the two browser PGO objects and the V8 builtins profile against their storage checksums and pin the decompressed bytes. Parse the target DEPS with the pinned depot_tools and confirm the SDK 26.5 (25F70) configuration is unchanged. Recorded in `d64f3c91`.
- [x] 1.3 Rehearse a move within the branch. On 2026-12-06 the pins moved to 159.0.8154.59, which differs from .58 only in `chrome/VERSION`, and `advance` took the built checkout there in 11 minutes. `check` matched all 290 patches and 90 mounted files, and the official x64 build reran 891 of 964 steps in 13.5 minutes.
- [ ] 1.4 Move the pins to the 159 Stable promotion tag once Chrome Releases announces it. Chromium Dash schedules the general 159 Stable release for 2026-12-08. Repeat the patch check and the input refresh at that commit.

## 2. Port the recipe

- [x] 2.1 Resolve the 36 conflicting patches and drop the duplicate `GetDocumentToken` declaration from the clean `render_frame_host.h` patch. Check the other clean patches whose upstream context changed for duplicate or misplaced hunks. Recorded in `b960707c`.
- [x] 2.2 Audit the mounted sources against the changed upstream headers and GN targets, and fix the unambiguous breaks. Recorded in `f1f01e94`. The remaining compile risks are listed in the design.
- [x] 2.3 Replay the recipe on the exact 159 commit. All 289 patches and 90 mounted files applied, and the budget is 960 hunks and 12,540 added lines. Of 62 recipe tests, 59 passed and 3 were skipped. The 23 release script tests that cover the recipe passed.
- [x] 2.4 Name 159.0.8154.58 in the README pin table, launch acceptance page, outer main comment and promotion test fixture. Recorded in `cdaa308e`.

## 3. Build each candidate

- [x] 3.1 Complete the dependency sync, hooks and exact prepared-tree comparison in the isolated root with `prepare --resume` and `check`. The prepared tree matched all 289 patches and 90 mounted files.
- [x] 3.2 Compile and link the Intel engine, packaging target and Bark browser tests. Resolve compile or link failures and repeat the budget and replay checks after recipe edits. On 2026-12-06 the official x64 build with macOS SDK 26.5 (25F70) linked all three targets on the Intel iMac, the launcher check refused all five direct launches and the receipt was written. Fixes: `69bf992a`, `bd49307e`, `e6e038f2` and `f37482e5`. The developer configuration was not built. The binary lists 387 tests in 59 suites. Bark browser tests have not run on 159.
- [x] 3.3 Compile and link the Apple Silicon targets and record where compilation ran. On 2026-12-07 the official arm64 build of 159.0.8154.59 was cross-compiled on the Intel iMac in 6 hours 53 minutes and linked the engine, packaging target and browser tests. The launcher was verified statically; its direct-launch refusals need a native Apple Silicon run.
- [x] 3.4 Refresh the bundled policy manifest, its English strings and the scripting dictionary from the official builds. The x64 and arm64 outer resources are identical, and the publish script's outer-resource comparison passes for both against `ChromiumApp/Resources`. Chromium 159 made the dictionary's `active tab` property writable.
- [ ] 3.5 Produce the candidate SDK and signed app for each architecture. Verify the embedded engine revision, bridge headers, SDK identity, architecture and host-only launcher.

## 4. Qualify the signed candidates

- [ ] 4.1 Run the full Bark browser test suite on each architecture and record skipped cases by architecture. The x64 suite on the 159 official build passed 389 of 389 at `b583a026`. Later runs at `c3d4d498` and `9968cc0c` each had one test-side race, fixed in `9968cc0c` and `438ca223`. The arm64 suite has not run, because the build machine is Intel.
- [ ] 4.2 Exercise startup, profile switching with a pending permission prompt, Peek, three- and four-pane splits, extension installation and popups, and translation in each signed app.
- [ ] 4.3 Review `extension-versions.json`, promote both SDK pins and receipts, and archive this change.
