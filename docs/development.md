# Development & Testing

## macOS toolchain and SDK

- **Swift package:** `swift-tools-version: 6.0` (Swift 5 language mode), deploying to `.macOS(.v14)` ([`Package.swift`](../Package.swift)).
- **Build SDK:** Requires the **macOS 26 SDK** because [`PromptFuelMain.swift`](../Sources/PromptFuelApp/PromptFuelMain.swift) and [`NativeUICheck.swift`](../Sources/PromptFuelApp/NativeUICheck.swift) compile an `#available(macOS 26.0, *)` branch using `NSGlassEffectView` (falling back to `NSVisualEffectView` on macOS 14–15 and `NSBox` under Reduce Transparency).
- **Python:** The bundled history projector ([`history_projector.py`](../Sources/PromptFuelCore/History/Resources/history_projector.py)) runs on macOS's `/usr/bin/python3 -IB` with standard library modules only.

## Repository layout

Keep machine-specific scripts and configuration backups in the ignored `.local/` directory. The Mac app reads preferences from macOS defaults and billing credentials from Keychain. [Mac setup](setup.md) · [Noctalia setup](noctalia.md)

- `Package.swift` builds the shared `PromptFuelCore` library with the `PromptFuel` executable on macOS or `promptfuel-noctalia` on Linux.
- `Packaging/Info.plist` — App bundle metadata (`io.github.dileep-kishore.PromptFuel`, `LSUIElement`, `LSMinimumSystemVersion` 14.0).
- `Scripts/package.sh` — Builds release binary, assembles `dist/PromptFuel.app`, verifies `Info.plist`, code-signs, and optionally creates a zip + `.sha256` (`--archive`).
- `Scripts/test.sh` — Runs the Python projector checks and Swift Testing suite.
- `Sources/PromptFuelCore/`
  - `Quota/` — Local profile readers, identity binding, T3 cache/trace verification, CodexBar snapshot fallback, and Claude/Codex/Cursor reset-credit and dashboard meters.
  - `Billing/` contains the provider collectors, the Mac Keychain and URLSession implementations, and the Linux Secret Service and libcurl implementations.
  - `Collection/` and `Display/` implement shared refresh orchestration and presentation.
  - `History/` — Local and optional SSH history collection, ledger validation/migration, work-week retention, rate estimation, and bundled `history_projector.py`.
  - `Refresh/` — Per-source scheduler (`RefreshEngine`) and CodexBar-derived `AdaptiveRefreshPolicyCore`.
  - `Runner/` — Bounded subprocess runner (`ProcessRunner`).
  - `Common/` — Snapshot models, atomic `SnapshotStore`, pace math, and path constants (`PromptFuelPaths`).
- `Sources/PromptFuelApp/` — `NSStatusItem` capsule strip, floating `MenuPanel`, SwiftUI popup views, preferences, synthetic UI self-checks, and bundled SVG/license resources.
- `Sources/PromptFuelNoctalia/` implements the Linux service and its local CLI. `Plugins/Noctalia/promptfuel/` contains the Luau widget, service and panel. One service streams helper revisions for all views. The CLI retrieves display data through a private Unix socket.
- `Tests/`
  - `ProjectorChecks/` — Python `unittest` suite for `history_projector.py`.
  - `PromptFuelCoreTests/` — Swift Testing suite for quota, billing, history, retention, refresh policy, snapshots, and process runner.
  - `PromptFuelUITests/` — Xcode UI test project (`PromptFuelUI.xcodeproj`) verifying pinned strip persistence against an isolated fixture launch.

## Running tests

### Core and projector tests

```bash
Scripts/test.sh
```

With no arguments, `Scripts/test.sh` runs `/usr/bin/python3 -IB -m unittest discover -s Tests/ProjectorChecks` followed by `swift test --disable-xctest --enable-swift-testing`. Passing arguments forwards them directly to `swift test` (for example, `Scripts/test.sh --filter RefreshPolicyTests`).

### Packaging and UI checks

Build the app bundle first:

```bash
Scripts/package.sh
```

You can run the built-in isolated UI self-check against synthetic fixture data (without touching your live preferences or Application Support folder):

```bash
dist/PromptFuel.app/Contents/MacOS/PromptFuel --ui-check
```

To inspect saved readings without starting live background collection:

```bash
dist/PromptFuel.app/Contents/MacOS/PromptFuel --offline
```

For the XCUITest suite in `Tests/PromptFuelUITests/PromptFuelUI.xcodeproj`, quit any running interactive PromptFuel instance first (the test refuses to run if an interactive instance is already open) and run the `PromptFuelUI` scheme in Xcode or via `xcodebuild test`.

To regenerate the synthetic screenshots on an unlocked Mac, build the bundle and run `swift Scripts/capture-screenshots.swift`. The script captures only fixture windows.

### Noctalia implementation and checks

Noctalia 5.6 loads a Luau service, bar widget and panel from `plugin.toml`. PromptFuel follows the community AI Usagebar and Headroom structure. The service owns one Swift helper for every monitor. An earlier AI Usage plugin demonstrates the Quickshell/QML interface used by Noctalia 4. [AI Usagebar](https://github.com/noctalia-dev/community-plugins/tree/16d91b4c868ba687752946364198f4bceb164277/ai-usagebar) · [Headroom](https://github.com/noctalia-dev/community-plugins/tree/16d91b4c868ba687752946364198f4bceb164277/headroom) · [QML AI Usage](https://github.com/apilot/ai-usage/tree/2cf7e71970a838e594751766838e470c28452a1b)

Run `Scripts/test-noctalia.sh core` and `Scripts/test-noctalia.sh parity` in a Swift-equipped Linux build environment. The second command compares the shared projection and rendered widget with the frozen macOS fixture. The `isolation` and `shell` modes take a staged package directory as their second argument. They exercise the credential store, IPC and the plugin in a private Wayland session. The `layout` mode exercises the Headroom edit and its inverse across shell restarts. `Packaging/Linux/check-install.sh PACKAGE_DIRECTORY` runs the standalone install, update recovery and uninstall fixture. [Building the Linux package](noctalia.md#install-and-enable)

## Refresh scheduling

`RefreshEngine` schedules each source independently and pauses all work when the host sleeps:

- **Quota and allowance sources:** Adaptive cadence driven by `AdaptiveRefreshPolicyCore` (2 minutes after recent menu interaction, 5 minutes while warm, 15 minutes when idle, 30 minutes on long idle or under Low Power Mode / serious–critical thermal pressure), with small per-source jitter and a 2-minute manual refresh floor.
- **Billing and history hosts:** Hourly cadence (with jitter and an hourly manual floor), capping concurrent history host scans at 2.
- **Retries and rate limits:** Transient failures back off exponentially (capped at 1 hour); HTTP `Retry-After` headers are honored and persisted in `refresh-state-v1.json`.

## Adapting PromptFuel to a different setup

Because several adapters are intentionally tied to the maintainer's local layout, the main files to adjust if you fork PromptFuel for your own setup are:

- [`Sources/PromptFuelCore/Quota/QuotaCollector.swift`](../Sources/PromptFuelCore/Quota/QuotaCollector.swift) — T3 Nightly bundle path and pinned `CFBundleVersion` check.
- [`Sources/PromptFuelCore/Quota/QuotaFiles.swift`](../Sources/PromptFuelCore/Quota/QuotaFiles.swift) — T3 provider instance selection (`claudeAgent`, `codex`, `~/.codex_work` `shadowHomePath`, `cursor`, `antigravity`, and `Antigravity - Personal`).
- [`Sources/PromptFuelCore/History/HistoryHosts.swift`](../Sources/PromptFuelCore/History/HistoryHosts.swift) — Optional SSH peer slots (`historyPeer1`, `historyPeer2`).
