# macOS Setup & Configuration

On Linux, follow the [Noctalia setup and restore guide](noctalia.md).

PromptFuel is designed around a specific set of local profiles and optional API keys. Every integration is independent: missing profiles or unconfigured keys simply appear as unavailable or unconfigured without blocking other rows.

## Opening a downloaded release

Download the Apple Silicon zip and its matching checksum from [Releases](https://github.com/dileep-kishore/PromptFuel/releases/latest). In their download directory, run `shasum -a 256 -c PromptFuel-*-macOS-arm64.zip.sha256`. The expected result is the zip filename followed by `OK`.

Unzip the app and move it to Applications. Apple has not notarized this build. If Gatekeeper blocks a download you chose to trust and verified, Apple documents the per-app **Open Anyway** control in System Settings → Privacy & Security. [Apple’s guide to opening downloaded apps](https://support.apple.com/en-us/102445)

## Building and launching

```bash
Scripts/package.sh
open dist/PromptFuel.app
```

PromptFuel runs as a menu bar accessory app (`LSUIElement = true`, single instance enforced via `LSMultipleInstancesProhibited = true`). Click the menu bar strip to open the popup, and click the sliders icon (`Menu bar settings`) to choose which accounts are pinned to the strip and which quota window each pinned account displays.

### Signing local builds

`Scripts/package.sh` signs `dist/PromptFuel.app` using the bundle identifier `io.github.dileep-kishore.PromptFuel`:

1. If `CODE_SIGN_IDENTITY` is set in your environment, `Scripts/package.sh` signs with that identity.
2. For a local build without `--archive`, it next checks `git config --local --get promptfuel.signingIdentity`. Archives use ad-hoc signing unless you supply `CODE_SIGN_IDENTITY` for the build.
3. If neither is set, it signs ad-hoc (`-`).

Self-built bundles are **not notarized**. For personal local use on the Mac where you build:

- Ad-hoc signing works immediately, but each rebuild produces a new binary signature, so macOS Keychain may prompt or block silent reads for previously saved API keys until access is updated in Keychain Access.
- Configuring a stable local certificate or your own Apple signing identity avoids Keychain ACL churn across rebuilds:

```bash
git config --local promptfuel.signingIdentity "Your Local Signing Identity"
Scripts/package.sh
```

To also produce a versioned, architecture-specific zip archive and SHA-256 checksum in `dist/`:

```bash
Scripts/package.sh --archive
```

## Expected local profiles

PromptFuel reads local files maintained by T3 Code and provider CLIs. It never writes to provider profiles.

- **T3 Code configuration:** `~/.t3/userdata/settings.json` with `usageAccess` set to `"allowed"` on each enabled provider instance you want PromptFuel to inspect.
- **T3 Code Nightly app:** Live T3 cache reads for Codex and Cursor need `/Applications/T3 Code (Nightly).app` with a nonempty `CFBundleVersion`. Any build qualifies. PromptFuel uses the bundle's change time as the install time and counts only cache samples newer than it. See [`Sources/PromptFuelCore/Quota/QuotaCollector.swift`](../Sources/PromptFuelCore/Quota/QuotaCollector.swift). After a T3 upgrade, the previous reading shows as stale until T3's next health check. Without the app, Codex can still fall back to CodexBar's saved snapshots (`~/Library/Application Support/CodexBar/codex-account-snapshots.json`), while Cursor allowance checks wait for T3.
- **Claude Work:** T3 instance `claudeAgent` (using default config directory) plus a signed-in `~/.claude.json`.
- **Codex Personal:** T3 instance `codex` (without `shadowHomePath`/`homePath`) plus `~/.codex/auth.json`.
- **Codex Work:** A separate T3 `codex` instance whose `shadowHomePath` resolves to `~/.codex_work`, signed in to a distinct account from `~/.codex`.
- **Cursor · Overall & Grok Bot:** A single enabled T3 `cursor` instance plus `~/.cursor/cli-config.json`.
- **Antigravity Work & Personal:** The Work slot requires the `antigravity` T3 instance with `config.authMethod` set to `oauth-business`, or to `oauth-personal` with a nonempty `config.gcpProject`. Antigravity CLI 1.5.29 removed `oauth-business`, and a Google sign-in with a GCP project still bills that project. Weekly history also requires a nonempty `config.gcpProject`. The Personal slot selects an Antigravity instance named `Antigravity - Personal`.

## Optional Keychain sign-in reads

For a matching local profile, PromptFuel reads its existing CLI sign-in from the login Keychain without showing a dialog. If Keychain requires permission for the Cursor sign-in, the Grok Bot meter offers a Connect button. Only pressing that button can open the permission prompt.

- **Claude Limit Reset Credits:** Runs `/usr/bin/security find-generic-password -s "Claude Code-credentials" -a <macOS user> -w` for the current macOS user. Claude Code writes that item with `/usr/bin/security`, so the item already trusts that tool. The read shows no Keychain access dialog (macOS still asks for your password if the login keychain is locked) and keeps working after you rebuild PromptFuel, so the Mac app has no Connect Claude button. PromptFuel then verifies the OAuth profile against your bound Claude Work account and reads reset-credit grants in memory. Requires a local `claude` CLI binary (for version detection) and an already-bound Claude Work profile.
- **Grok Bot allowance (`Connect Cursor…`):** Prompts for Keychain access to `cursor-access-token` (`cursor-user`), verifies the account against your bound Cursor profile, and reads the Grok Bot dashboard meter.

## Optional API billing keys

Open the **API** tab in the popup and click **API key…** under any provider to save a credential in your login Keychain (service `io.github.dileep-kishore.PromptFuel.billing.v1`):

| Provider | Key type | Metrics shown | Provider billing page |
| --- | --- | --- | --- |
| **OpenRouter** | Account-scoped Management key | Prepaid wallet balance, key spending cap (if set), 7/30-day metered activity spend | [openrouter.ai/settings/credits](https://openrouter.ai/settings/credits) |
| **Anthropic** | Organization Admin key | 7/30-day reported organization costs (prepaid balance not exposed via API) | [platform.claude.com/settings/billing](https://platform.claude.com/settings/billing) |
| **OpenAI** | Organization Admin key | 7/30-day reported organization costs (prepaid balance not exposed via API) | [platform.openai.com/settings/organization/billing/overview](https://platform.openai.com/settings/organization/billing/overview) |

Official subscription usage pages linked directly from account detail screens:

- Claude usage: [claude.ai/settings/usage](https://claude.ai/settings/usage)
- Codex usage: [chatgpt.com/codex/settings/usage](https://chatgpt.com/codex/settings/usage)
- Cursor usage: [cursor.com/dashboard?tab=usage](https://cursor.com/dashboard?tab=usage)
- Grok dashboard: [grok.com/dashboard](https://grok.com/dashboard)
- Antigravity plans & quota guide: [antigravity.google/docs/plans/](https://antigravity.google/docs/plans/)

## Optional SSH history peers

By default, Usage History is **local-only** (it scans only the Mac running PromptFuel). You can optionally include up to two additional machines reachable via your `~/.ssh/config` by setting `historyPeer1` and/or `historyPeer2` in PromptFuel's preferences domain, then relaunching PromptFuel:

```bash
defaults write io.github.dileep-kishore.PromptFuel historyPeer1 -string example-laptop
defaults write io.github.dileep-kishore.PromptFuel historyPeer2 -string example-desktop
```

To remove a peer, delete the key and relaunch PromptFuel:

```bash
defaults delete io.github.dileep-kishore.PromptFuel historyPeer1
```

Peer requirements:

- Aliases must be 1–63 ASCII characters starting with a letter or digit, containing only letters, digits, `.`, `-`, or `_`, and distinct case-insensitively.
- PromptFuel runs `/usr/bin/ssh` non-interactively with strict options (`BatchMode=yes`, `StrictHostKeyChecking=yes`, no agent/X11/port forwarding, no TTY, no ControlMaster, 5-second connect timeout). Key-based authentication and a pre-populated `known_hosts` entry must already work without prompts.
- Each peer must have `/usr/bin/python3` available (standard library only; PromptFuel pipes its bundled projector script over stdin).

## Optional weekly work budget estimate

The Antigravity Work detail view tracks local recorded request tokens over a weekly window that starts when the Antigravity Work quota pool resets: **Thursday at 16:06:48 UTC** (8:06 a.m. Pacific standard time, 9:06 a.m. daylight time). PromptFuel took that time from T3's "Quota pool exhausted" errors in December 2026; if the reset moves, `WorkAntigravityWeek.resetAnchor` and `WORK_WEEK_ANCHOR` in the projector need the new time. By default, no dollar budget is configured.

If you want PromptFuel to show an estimated remaining percentage against a personal weekly USD target, set a positive float value and relaunch PromptFuel. In December 2026 the pool ran out at about $260 of estimated spend, so $250 tracks it closely:

```bash
defaults write io.github.dileep-kishore.PromptFuel workWeeklyBudgetUSD -float 100
```

To disable the budget estimate, delete the key and relaunch:

```bash
defaults delete io.github.dileep-kishore.PromptFuel workWeeklyBudgetUSD
```

PromptFuel estimates weekly spend using the Vertex list prices in T3’s local catalog at `~/.t3/userdata/usage-model-rates.json`. Requests with missing or conflicting prices still count toward the weekly token total. Only priced requests contribute to the estimated spend and remaining budget. The **partial estimate** excludes negotiated rates, credits, and activity on unlogged hosts.

PromptFuel preserves version pins such as `@20250101` when matching prices. It treats trailing T3 effort labels such as `-thinking-high` as request settings. If the catalog lists distinct prices for the base model and an effort label, PromptFuel leaves that model’s requests unpriced.

![Antigravity Work account detail with a synthetic weekly budget, priced requests, and log coverage](images/account-detail.png)
