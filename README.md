<p align="center">
  <img src="Sources/PromptFuelApp/Resources/PromptFuel.svg" width="84" height="84" alt="PromptFuel logo">
</p>

<h1 align="center">PromptFuel</h1>

<p align="center">
  AI subscription allowances, API billing totals, and local token history in the macOS menu bar and the Noctalia 5.6 bar on Linux.
</p>

<p align="center">
  <img src="docs/images/menu-bar.png" alt="PromptFuel in the macOS menu bar, showing Claude Work at 62% and Codex Personal at 28% remaining."><br>
  <sub>Default menu bar pins with sample readings.</sub>
</p>

> [!IMPORTANT]
> **Built around one specific setup.** PromptFuel was written around the maintainer's particular mix of subscriptions, local T3 Code profiles, and API billing accounts. Several adapters expect specific local profile directories, an installed T3 Code Nightly app, or optional provider keys. Check the [adapter summary](#what-each-adapter-does-and-its-limitations) and [Setup guide](docs/setup.md) before expecting every row to populate on your Mac.

| Light appearance (synthetic fixture) | Dark appearance (synthetic fixture) |
| --- | --- |
| ![PromptFuel overview in light appearance](docs/images/overview-light.png) | ![PromptFuel overview in dark appearance](docs/images/overview-dark.png) |

## Get PromptFuel

**Linux / Noctalia.** Build the user-local package, enable the plugin, and verify it beside Headroom on Tsuki. [Noctalia setup and restore guide](docs/noctalia.md)

### macOS

Download the Apple Silicon app and SHA-256 checksum from [Releases](https://github.com/dileep-kishore/PromptFuel/releases/latest), or build it on your Mac with the commands below. Unzip it, move PromptFuel to Applications, and open it. Click its icons in the menu bar to see Overview. The download has an ad-hoc signature and has not been notarized by Apple. [Verify and open the download](docs/setup.md#opening-a-downloaded-release).

### Requirements

- **Runtime:** macOS 14.0+ (`LSMinimumSystemVersion` 14.0). Uses `NSGlassEffectView` on macOS 26+, `NSVisualEffectView` on macOS 14–15, and a solid panel background when Reduce Transparency is enabled.
- **Build toolchain:** Xcode / Swift 6 toolchain (`swift-tools-version: 6.0`) with the **macOS 26 SDK** (required to compile the macOS 26 glass-effect path), plus macOS system `/usr/bin/python3`.

### Build and launch

```bash
Scripts/package.sh
open dist/PromptFuel.app
```

To also package a versioned, architecture-specific `.zip` and `.sha256` checksum under `dist/`:

```bash
Scripts/package.sh --archive
```

### Signing and notarization

- By default, `Scripts/package.sh` applies an **ad-hoc code signature (`-`)** with bundle identifier `io.github.dileep-kishore.PromptFuel` and verifies it with `codesign --verify --strict`.
- Self-built and ad-hoc bundles are **not notarized**. If you share a build across Macs, macOS Gatekeeper will treat it as an unnotarized app.
- Rebuilding an ad-hoc-signed app changes its code signature, which can cause macOS Keychain to ask for re-approval (or block background access) for previously saved items. To keep a stable designated requirement across local rebuilds, sign with your own certificate via `CODE_SIGN_IDENTITY` or `git config --local promptfuel.signingIdentity` (see [Setup](docs/setup.md#signing-local-builds)).

## What each adapter does (and its limitations)

The table describes the Mac adapters. The Linux guide lists the profiles, writer checks and credential storage supported on Tsuki. [Noctalia account requirements](docs/noctalia.md#use-the-bar)

| Area | What it reads | Key limitations |
| --- | --- | --- |
| **Claude Work** | Local `~/.claude.json` account cache cross-checked against T3 Code's `claudeAgent` instance (`~/.t3/userdata/settings.json` and cache). **Limit Reset Credits** from Claude Code's `Claude Code-credentials` Keychain item, read through `/usr/bin/security` without a prompt, + Anthropic OAuth endpoints. | First-use SHA-256 profile binding refuses readings if the signed-in account or organization changes. Reset credit inventory stays in memory and is not written to disk. |
| **Codex Personal & Codex Work** | Local `~/.codex` (`codex` T3 instance) and `~/.codex_work` (T3 `codex` instance with `shadowHomePath` pointing to `~/.codex_work`). Reads T3's scoped cache with fallback to CodexBar's `codex-account-snapshots.json` (also used for Codex reset credits). | Requires distinct signed-in accounts in `~/.codex` and `~/.codex_work`. Live T3 cache reads require `/Applications/T3 Code (Nightly).app` with a nonempty `CFBundleVersion` (see [`QuotaCollector.swift`](Sources/PromptFuelCore/Quota/QuotaCollector.swift)); otherwise PromptFuel falls back to CodexBar snapshots if present. |
| **Cursor · Overall & Grok Bot** | Single enabled T3 `cursor` instance + `~/.cursor/cli-config.json` + T3 cache/trace verification for monthly Cursor billing-cycle windows, plus latest completed turn from `statev2.sqlite`. Optional **Grok Bot** allowance via `Connect Cursor…` (Keychain `cursor-access-token` + Cursor dashboard API). | Cursor allowance reads require an installed T3 Code Nightly app and matching trace spans. **Dashboard allowance vs. local counts:** the Grok Bot percentage comes from Cursor's dashboard API, whereas History shows account-wide Cursor model/Bot request counts from local cache without independent client overlap. |
| **Antigravity Work & Personal** | Latest completed T3 turn from `~/.t3/userdata/statev2.sqlite` (`antigravity` instance for Work, display name `Antigravity - Personal` for Personal). For Work, also aggregates weekly request tokens from local T3 caches over the weekly quota period, which resets Thursday at 16:06:48 UTC. | Neither profile reports a provider remaining-quota percentage. Optional Work weekly budget progress is a **partial, log-based estimate** priced from local Vertex list rates in `~/.t3/userdata/usage-model-rates.json`, not official billing. |
| **API billing (OpenRouter, Anthropic, OpenAI)** | Optional keys saved to your login Keychain (`io.github.dileep-kishore.PromptFuel.billing.v1`). OpenRouter reads wallet balance, key spending cap, and 7/30-day activity spend; Anthropic and OpenAI read 7/30-day organization cost reports. | **Partial vs. actual billing:** OpenRouter activity excludes BYOK estimates. Anthropic and OpenAI endpoints report organization costs only (not prepaid balances, with a link to each provider’s billing page) and Anthropic totals are marked **Partial** when provider data lags UTC midnight. |
| **Usage history (7 / 30 completed UTC days)** | **Local-only by default.** Bundled stdlib-only Python projector reads `~/.claude/projects`, `~/.codex` / `~/.codex_work` (or optional `codexbar` CLI), and local T3 Cursor/Antigravity caches. Optional SSH collection from up to two user-configured peers (`historyPeer1`, `historyPeer2`). | Local Codex logs omit which account paid per request (`Codex Unattributed`). Dollar totals in History are **estimated API equivalents** at local T3 catalog rates, separate from billed organization charges in the API tab. Partial or conflicting days are flagged rather than guessed. |

## Documentation

- **[Setup & Configuration](docs/setup.md)** covers local profile expectations, API billing keys, optional SSH history peers, optional weekly work budget, and local signing.
- **[Data Sources, Limitations & Privacy](docs/privacy-and-sources.md)** covers exact files read, network endpoints, Keychain items, profile identity bindings, and accounting caveats.
- **[Development & Testing](docs/development.md)** covers architecture, running Swift/Python/UI checks, refresh scheduling, and adapting collectors to other setups.

## Attribution and licensing

- PromptFuel uses five provider marks and parts of the refresh policy from CodexBar. Its process runner, Codex history projection and saved-snapshot reader also adapt CodexBar code. [CodexBar source](https://github.com/steipete/CodexBar/tree/5dd48cab770a326691b25a124d37ffee12c5f7ac) · [CodexBar MIT notice](Sources/PromptFuelApp/Resources/CodexBar-LICENSE.txt)
- OpenUsage informed the pace calculation and panel layout. [OpenUsage source](https://github.com/robinebers/openusage/blob/98d82435/Sources/OpenUsage/Support/Pace.swift) · [OpenUsage MIT notice](Sources/PromptFuelApp/Resources/OpenUsage-LICENSE.txt)

The provider marks identify their respective services. The flame-and-prompt mark is original to PromptFuel. The upstream notices apply to the corresponding third-party material. This release specifies no project-wide license for the original PromptFuel code or artwork.
