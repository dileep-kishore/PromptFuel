# Linux Codex cache checks

PromptFuel reads Codex quota and reset credits on Linux from the cache file that T3 Code writes for each provider instance. Any build of the x86-64 Arch package `t3code-nightly-bin` can supply a reading. PromptFuel checks the installed package and the running server, then checks each reading on its own. The Linux Cursor quota writer needs a separate audit. [Package and server checks](../Sources/PromptFuelCore/Quota/LinuxQuotaWriter.swift)

## Package and server checks

The pacman database must list exactly one installed `t3code-nightly-bin` package. Otherwise the source shows "No single installed T3 nightly package was found." Root must own the package record, `/opt/t3code-nightly-bin/t3code` and `/opt/t3code-nightly-bin/resources/app.asar`. Group and others must not have write access to any of these files. PromptFuel takes the install time as the latest of the pacman `INSTALLDATE` and the change times of the record, executable and archive.

At most one T3 Codex server may run as the current user. Its argument list must start the packaged executable with the server entry point `apps/server/dist/bin.mjs` inside `app.asar`. Its running executable must be the installed file. PromptFuel blocks readings when two servers run, when a server process does not match, or when the server started before the install time. With no server running, the source shows "Waiting for the T3 Codex server to run." If the package is replaced under a running server, the source shows "The installed T3 package changed. Waiting for its Codex server to restart." until the server restarts.

## Per-reading checks

Each cached health sample must pass these checks before it counts as a reading.

- The cache names the selected T3 instance and the `codex` driver.
- The owner email and workspace in the cache match the selected native Codex identity.
- The provider is enabled and authenticated, and its status is `ready`.
- The health check and its usage limits carry the same timestamp. Session notifications update limits on a separate clock and carry no account identity, so they cannot pass this check.
- The sample is newer than the install time and the running server's start. Linux reports boot time to whole seconds, so a sample from the server's first second does not count.
- The sample is not dated in the future.

A cache file that fails to decode gives no new reading. Until a sample passes, the source shows a status that names what it is waiting for. When the cache holds no account-bound sample from the current install, that status is "Waiting for an account-bound reading from the current T3 install."

After the server exits, an existing account binding can preserve an earlier reading from this installation. The allowance becomes stale and retained credits are marked cached. Replacing the package invalidates earlier readings, so the pin waits for T3's next account-bound health check.

PromptFuel does not inspect the T3 build that wrote the cache. If a future T3 build attached one account's limits to another account without changing the cache format, PromptFuel would not detect it.
