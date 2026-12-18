# Data Sources, Limitations & Privacy

PromptFuel has no telemetry, analytics, crash reporting, or auto-updater. PromptFuel saves readings on the machine running the Mac app or Linux helper. It contacts the provider services listed below for eligible local accounts and any SSH peers you configure.

## Local files PromptFuel reads

PromptFuel opens local provider files read-only (with file-size limits, `O_NONBLOCK`, and SQLite read-only mode) and never modifies provider profiles:

- **T3 Code:** `~/.t3/userdata/settings.json`, `~/.t3/caches/<instance>.json`, `~/.t3/userdata/statev2.sqlite`, `~/.t3/userdata/logs/server.trace.ndjson` (and `.1`), `~/.t3/userdata/usage-model-rates.json`, `~/.t3/userdata/usage-cursor-account-cache-v2.json`, `~/.t3/userdata/usage-antigravity-cache-v1.json`, and T3's Antigravity conversation storage under `~/.t3/userdata/providers/antigravity/`.
- **Claude Code:** `~/.claude.json` (account cache) and `~/.claude/projects/**/*.jsonl` (local token history). Optionally invokes `claude --version` when checking Claude Limit Reset Credits.
- **Codex:** `~/.codex/auth.json`, `~/.codex_work/auth.json`, local session JSONL logs under `~/.codex` and `~/.codex_work`, and optionally CodexBar's `~/Library/Application Support/CodexBar/codex-account-snapshots.json` or `codexbar` CLI (if installed) for Codex history projection.
- **Cursor:** `~/.cursor/cli-config.json`.
- **T3 Code bundle metadata:** `/Applications/T3 Code (Nightly).app/Contents/Info.plist` (to confirm the app is installed and date the cache writer install).

For Antigravity Work pricing, the history projector keeps recognized public model names. For an unlisted model with a valid ID, it sends a SHA-256 lookup key. PromptFuel matches the key against its local T3 Vertex rate catalog. Anyone who knows a candidate model name can check for a match. The repository needs no private model list.

## Noctalia storage and access

The Linux helper reads the selected T3 and provider files on the local machine. It checks the installed T3 package, the running server and each Codex health sample before using it. The panel receives display values through a same-user Unix socket at `$XDG_RUNTIME_DIR/promptfuel/ipc`. The Luau plugin receives no provider tokens, billing keys or raw identity evidence. [Linux Codex cache checks](linux-codex-writer.md)

Linux stores readings, history ledgers, account bindings, provider grants, and billing revision metadata in `$XDG_STATE_HOME/promptfuel/` (default `~/.local/state/promptfuel/`). Pins, windows, optional peer aliases and the weekly budget live under `$XDG_CONFIG_HOME/promptfuel/` (default `~/.config/promptfuel/`). Billing key values live in the default Secret Service collection. A locked keyring hides affected readings and preserves the retry deadline.

**Connect Claude** permits the helper to read the user-private `~/.claude/.credentials.json` and verify the currently bound account with Anthropic. A changed identity invalidates that grant. Claude credit inventory stays in memory. The Linux adapter keeps the Cursor dashboard unavailable until its credential source can be verified. [Noctalia setup and controls](noctalia.md)

## Where the Mac app stores its own data

- **Application Support (`0700` directory, `0600` files):**
  `~/Library/Application Support/io.github.dileep-kishore.PromptFuel/`
  - `snapshot-v1.json` — cached readings displayed on launch.
  - `refresh-state-v1.json` — per-source retry deadlines, staleness timestamps, and billing credential revisions.
  - `QuotaIdentities/` — first-use SHA-256 identity digests per bound account slot (raw emails and tokens are not stored here).
  - `History/` — binary property-list ledgers per host (`local.plist` by default; optional peer ledgers are named with a SHA-256 hash of the peer alias).
- **Preferences (`UserDefaults` domain `io.github.dileep-kishore.PromptFuel`):**
  - Pinned menu bar accounts and selected windows (`menuPinSelection.v1`).
  - Opaque UUID revision markers for configured API billing keys (`billingRevision.*`). The key values stay in Keychain.
  - Optional user-set keys (`historyPeer1`, `historyPeer2`, `workWeeklyBudgetUSD`).

## Keychain access

PromptFuel uses the macOS Keychain in two ways:

1. **PromptFuel's own billing keys (`io.github.dileep-kishore.PromptFuel.billing.v1`):** Stores any OpenRouter, Anthropic, or OpenAI billing keys you enter in the API tab. Background refreshes read these non-interactively (no surprise Keychain dialogs).
2. **Existing provider CLI tokens:** A matching profile reads its existing CLI sign-in during a silent refresh. For Cursor, PromptFuel uses Keychain access already granted to it. When macOS requires permission, only the Connect Cursor… button can show a permission prompt.
   - To read Claude Limit Reset Credits, PromptFuel runs `/usr/bin/security find-generic-password -s "Claude Code-credentials" -a <macOS user> -w` for your current macOS account. Claude Code writes that item with `/usr/bin/security`, so the item already trusts that tool. The read shows no Keychain access dialog (macOS still asks for your password if the login keychain is locked) and does not depend on PromptFuel's code signature, so the Mac app has no Connect Claude button. Fetched credit inventory is kept in memory only and is not persisted to `snapshot-v1.json` (server `Retry-After` holds are persisted so PromptFuel respects rate limits across restarts).
   - Clicking **Connect Cursor…** requests Keychain access to `cursor-access-token` (`cursor-user`) to read the Grok Bot dashboard meter.

Both meters send the existing CLI sign-in token as a bearer credential to the same provider that issued it. The Claude reader sends the installed CLI version in the `claude-cli/<version> (external, cli)` user agent. These Claude OAuth and Cursor DashboardService readers depend on client endpoints whose contracts may change independently of public billing APIs.

## Outbound network requests

The Mac uses an ephemeral `URLSession` with cookies, URL caching and credential storage disabled. Linux uses libcurl with an HTTPS endpoint allowlist. Both clients disable redirects, set timeouts and limit responses to 4 MiB.

| Feature | Endpoints contacted | When it runs |
| --- | --- | --- |
| **OpenRouter billing** | `https://openrouter.ai/api/v1/credits`, `/key`, `/activity` | Only if an OpenRouter key is saved in the API tab (hourly cadence). |
| **Anthropic billing** | `https://api.anthropic.com/v1/organizations/analytics/cost` | Only if an Anthropic Admin key is saved in the API tab (hourly cadence). |
| **OpenAI billing** | `https://api.openai.com/v1/organization/costs` | Only if an OpenAI Admin key is saved in the API tab (hourly cadence). |
| **Claude Limit Reset Credits** | `https://api.anthropic.com/api/oauth/profile`, `/api/oauth/usage?cedar_ember=1` | When the bound Claude Work profile matches. The Mac reads Claude Code's Keychain item without a prompt. Linux also requires the Connect Claude grant. |
| **Grok Bot allowance** | `https://api2.cursor.sh/aiserver.v1.DashboardService/GetMe`, `/GetSandUsageStatus` | When the selected Cursor profile matches and Keychain grants access. |
| **Optional SSH history peers** | `/usr/bin/ssh` to `historyPeer1` / `historyPeer2` | Runs for explicitly configured peers. The Mac uses preferences and Linux uses the helper’s `peer` command. |

## Account binding and fail-closed checks

To prevent mixing quotas between work and personal logins:

- **First-use SHA-256 bindings:** Once Claude Work, Codex Personal, Codex Work, or Cursor produces a verified reading, PromptFuel hashes `(email, organization/workspace, subject/userId)` into `QuotaIdentities/<slot>`. If you later sign into a different account or organization in that profile, PromptFuel clears or refuses the reading instead of displaying another account's quota under the old label.
- **Duplicate Codex guard:** If `~/.codex` and `~/.codex_work` resolve to the same account digest, PromptFuel refuses both Codex slots until they represent distinct accounts.
- **Clock and conflict handling:** Readings with future timestamps, mismatched trace spans, or conflicting request IDs across hosts are rejected or excluded, and affected days are visibly marked partial.

## Dashboard vs. local counts, and partial vs. actual billing

PromptFuel intentionally keeps different accounting sources separate rather than blending them into one number:

| Metric | Source | How to read it |
| --- | --- | --- |
| **Subscription allowance %** | Local T3 / Claude Code / CodexBar caches, or Cursor dashboard API (Grok Bot) | Provider-reported remaining allowance for the active window. Pace indicators compare remaining percentage against elapsed window time (even use) and are hidden when a reading is stale. |
| **Recorded Grok activity (History)** | Local T3 Cursor account cache | Account-wide Cursor request counts labeled as Grok model or Grok Bot. Independent client overlap is unavailable, and partial-day coverage is called out explicitly. Distinct from the Grok Bot dashboard percentage. |
| **History token totals & USD equivalent** | Local (plus optional SSH peer) session logs + `~/.t3/userdata/usage-model-rates.json` | Completed UTC-day token counts and an **estimated API equivalent** priced at local T3 catalog rates. Codex logs omit which account paid per request (`Codex Unattributed`). Striped bars mark partial days; dots mark missing days. |
| **Antigravity Work weekly estimate** | Local (plus optional SSH peer) T3 Work caches + local Vertex list prices | Recorded requests since the Thursday 16:06:48 UTC quota reset compared against an optional user-set weekly USD budget. Always a **partial log-based estimate**, not official billing. |
| **API tab / Account-wide API charges** | Provider billing APIs (OpenRouter, Anthropic, OpenAI) | Actual provider-reported charges for the last 7 or 30 completed UTC days. OpenRouter excludes BYOK estimates; Anthropic and OpenAI omit prepaid balances and show **Partial** when Anthropic's refresh watermark lags UTC midnight. |
