# Linux Codex cache provenance

PromptFuel admits Codex quota and reset credits from the x86-64 Arch package `t3code-nightly-bin 0.1.14_nightly.20261202.5597-1`. The allowlist and file digests live in `Sources/PromptFuelCore/Quota/LinuxQuotaWriter.swift`. The Cursor quota writer needs a separate audit.

## What the package writes

The audited resource is `apps/server/dist/runtimeLayer-6NTmYNKG.mjs` in `/opt/t3code-nightly-bin/resources/app.asar`. Its SHA-256 digest is `39b11f1acfece6fd919c5d0323a6c53052a803fabc21ae3e84d406498745432f`.

- `probeCodexAppServerProvider` opens an app-server for the configured Codex home. It asks the same client for the account and rate limits. `accountProbeStatus` obtains the email from the account response and the workspace ID from the rate-limit response.
- `checkCodexProviderStatus` uses one timestamp for the health snapshot and its usage limits. The managed provider discards prior limits across detected account switches. Session notifications update limits on a separate clock. PromptFuel requires both timestamps to match and both owner fields to match the selected native identity.
- `ProviderRegistry.persistProvider` writes the machine snapshot for the instance to the corresponding cache file. Startup hydration checks the instance and driver. PromptFuel independently checks both, refuses ambiguous sibling accounts and checks the selected owner again before enrolling an identity.

## When PromptFuel accepts a reading

PromptFuel checks the root-owned pacman record, executable and resource archive. It verifies both file digests and detects changes to inode, size or change time. The server must run the installed executable and the audited entry point. Its process start must follow installation, including the most recent change to the package record or either file. PromptFuel rejects overlapping or mismatched server processes. A sample must follow both the installation and the running server's start, accounting for Linux boot time precision. Future samples cannot populate either row.

After the server exits, an existing account binding can preserve an earlier verified reading from this installation. The allowance becomes stale and retained credits are marked cached. Replacing the package invalidates prior evidence. An unsupported build appears in the source explanation and in `promptfuel-noctalia doctor`. A later build requires inspecting its shipped source, repeating the package and running-server checks, and testing an owner-bound sample plus the rejection cases in `LinuxQuotaWriterTests` before changing the allowlist.
