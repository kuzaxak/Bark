# Chromium 159 upgrade design

## Context

The 158.0.8127.37 recipe has 289 patches and 90 mounted files. Against 159.0.8154.58, 253 patches applied and 36 conflicted, mostly in the browser window, tab strip, navigation and frame host code. One more patch applied cleanly but would redeclare a method upstream added. Upstream changed 53,981 files between the two tags.

## Goals / Non-Goals

Keep the Swift shell, C bridge and per-architecture distribution model, as for 158. This phase stops before dependency sync, hooks, GN and compilation.

## Decisions

- **Target the newest 159 build served to Macs, then follow Stable.** On December 5 no Stable Channel Update names 159. Chrome Releases lists 159.0.8154.58/.59 as an Early Stable rollout from December 2, and 158.0.8127.107/.108 is the current Stable. The Mac and Mac ARM serving records give .58 a 0.5% rollout for new clients, while .59 only updates earlier Early Stable cohorts and differs from .58 in `chrome/VERSION` alone. The port targets .58, `dddaafb376caed960222ec039fe068737c3bb2db` (`refs/branch-heads/8154@{#2442}`), and moves to the 159 Stable promotion tag on the same branch when Google publishes it. [Early Stable release](https://chromereleases.googleblog.com/2026/12/early-stable-update-for-desktop.html) · [158 Stable release](https://chromereleases.googleblog.com/2026/12/stable-channel-update-for-desktop.html)
- **Rehearse in an isolated root.** The target source lives in `~/Library/Caches/chromium-upgrade.JuurIbqi` with the pinned depot_tools beside it, ready for `prepare --resume`. Conflicts were compared against pristine 158 objects from the 158 runner checkout, read without writing. [Engine upgrade guide](../../../Runtime/Chromium/README.md#upgrade-the-chromium-revision)
- **Move Bark changes onto upstream’s new owners.** Multi-pane split hunks follow the handle-based `TabStripModel` split API. The subresource factory derives its document navigation ID from upstream’s new committing navigation request, so Bark no longer adds its own parameter to both factory helpers and their seven calls. Upstream now declares `RenderFrameHost::GetDocumentToken()`, so Bark’s declaration is dropped. The Peek context menu item takes UMA value 175 after upstream used 174, and Bark’s isolated worlds follow upstream’s two new world IDs. Bark still removes the DevTools dock assertion that upstream demoted to a DCHECK. Upstream now gates `ConfirmInfoBar::Create` behind `ConfirmInfoBarCreationAllowlist`, and its centralized infobar manager is disabled by default and keeps a bar across an entry replacement, so Bark's native block infobar joins the allowlist beside the permanent exceptions. This adds one patch file to the budget. Hunks that upstream made redundant are dropped: three includes, the null-safe extension install lambda and a liveness check that no longer guards later code.
- **Verify inputs from the selected commit.** Both PGO objects matched their storage size and MD5 before the decompressed profiles were hashed. V8 15.9.128.52 at `f2f87d7723b08e31fde6cca9148937ce907309cf` uses the x64 builtins profile on both Mac architectures, and that profile matched its storage MD5. The pinned depot_tools parsed the 159 DEPS. `build/config/mac/mac_sdk.gni` and `build/mac_toolchain.py` are unchanged from 158, so the universal SDK 26.5 (25F70) still applies to both architectures.
- **Audit mounted sources against changed headers.** Includes, GN labels, removed or re-signed functions, changed virtuals and new pure virtuals were compared between the two tags. Three breaks were fixed: const tab unload handler queries, two new `SidePanelUI` width methods and `TranslateController::From`.

## Risks / Trade-offs

The official Intel build compiles and links, which cannot prove that the engine behaves the same. Behaviour risks remain in the frame host factory change, the multi-pane hunks in the restructured tab strip model, Bark’s web request proxy members beside upstream’s new task runner code, `BrowserView::Activate` around upstream’s Linux branch, and the 101 patches whose surrounding upstream code changed. `gn check` has not run, so the translate GN dependency is still unverified. `WindowOpenDisposition` is now an alias of `ui::mojom::WindowOpenDisposition` that upstream intends to remove.

## Migration Plan

Keep 159 on its upgrade branch. Re-pin to the Stable promotion before producing release candidates. Produce and verify each SDK and its signed Bark candidate before changing distribution pins, keeping the 158 build and both 158 SDK pins for comparison and rollback. Refresh the bundled policy manifest and its strings from the 159 official build, as for 158.
