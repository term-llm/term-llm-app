# iOS releases: TestFlight and the App Store

Xcode Cloud is the only uploader for the iOS app (`com.termllm.app`). Its
**Default** workflow archives every push to `main` and delivers the build to
TestFlight's **Internal Testers** group. App Store releases reuse one of those
TestFlight builds; nothing is rebuilt or uploaded by hand.

## Build numbers

Xcode Cloud numbers builds itself, sequentially across all workflows of the
product (**Xcode Cloud → TermLLM → Settings → Build Number**). It replaces
`CURRENT_PROJECT_VERSION`, so leave that setting alone.

Builds 1 and 2 of 1.0 were uploaded manually from a laptop while the Xcode
Cloud counter was already at 74. They do not collide, but manual uploads and
Xcode Cloud do not coordinate. If you ever must upload by hand, first raise
**Next Build Number** in Xcode Cloud above the number you use, so the next
cloud build cannot reuse it.

## Version numbers

`MARKETING_VERSION` (project level, shared with the Mac app) is the
App Store version. App Store Connect accepts new builds for a version only
until that version is released:

1. While a version is in review, pushes still produce TestFlight builds of it.
2. **As soon as a version is released, bump `MARKETING_VERSION`** in both
   project configurations in `TermLLM.xcodeproj/project.pbxproj`, for example
   `1.0` → `1.1`. Until you do, Xcode Cloud's TestFlight uploads fail because
   that version's train is closed.
3. The Mac release series follows the same major/minor: Mac CI publishes
   `1.1.1`, `1.1.2`… after that bump ([Notarized Mac builds](SELF-HOSTED-CI.md#notarized-mac-builds)).

## Shipping a release

1. Test the TestFlight build you want to ship.
2. In App Store Connect, add a new iOS version with the same version string,
   choose that build, update **What's New** and screenshots if needed, then
   **Add for Review** → **Submit for Review**.
3. After approval and release, bump `MARKETING_VERSION` (above).

External testers need a TestFlight external group. Its first build goes
through Beta App Review; later builds of the same version usually do not.

## Symbols and notices

Archives embed `WebRTC.framework.dSYM` from the pinned WebRTC release, so App
Store Connect can symbolicate crashes inside WebRTC. The archive build phase
**Embed WebRTC dSYM** (`scripts/webrtc/webrtc_dsym.py`) downloads the release
asset once per machine (about 400 MB, cached in
`~/Library/Caches/term-llm/webrtc-dsym`), verifies its SHA-256 and UUID, and
fails the archive otherwise. Set `TERMLLM_WEBRTC_DSYM_OPTIONAL=1` to archive
without it. Bumping the WebRTC package means updating `PIN` in that script and
regenerating the WebRTC notices ([Licenses](../Licenses/README.md#refreshing)).
