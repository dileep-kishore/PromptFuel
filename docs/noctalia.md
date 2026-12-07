# PromptFuel on Tsuki

PromptFuel collects allowances and usage history on Tsuki and shows them in the Noctalia bar. The default pins are **Claude Work** and **Codex Personal**. Both Macs can be asleep. Noctalia 5.6 runs the Luau plugin, and its service starts one local Swift helper shared by all bar instances. The helper uses the same accounting code and Python history reader as the Mac app.

## Install and enable

Run these commands in a terminal **inside Tsuki’s graphical session**. The target is x86-64 CachyOS with Noctalia 5.6.x, plugin API 48, Python 3.11 or later, SQLite, GLib, libsecret and libcurl. The package carries its Swift runtime. Optional billing key entry uses Zenity and an unlocked default Secret Service collection.

From the PromptFuel checkout, build the package into a new directory. This downloads a pinned compiler into a temporary build environment. On a compatible Linux machine that already has the Swift development toolchain, the alternative build entry is `Scripts/build-noctalia.sh`.

```bash
Scripts/build-noctalia-tsuki.sh "$PWD/dist/noctalia"
```

If you have a built package, start here. Set `package` to its directory. Installation checks the manifest, plugin and bundled history reader before selecting the release for your user account.

```bash
package="$PWD/dist/noctalia"
"$package/install-noctalia.sh" install "$package"
pf="$HOME/.local/bin/promptfuel-noctalia"
release="${XDG_DATA_HOME:-$HOME/.local/share}/promptfuel-noctalia/current"
"$pf" doctor
noctalia msg plugins enable dileep-kishore/promptfuel
noctalia msg plugins list
```

Look for the projector check reporting **140 synthetic tokens** and an **enabled** PromptFuel entry. The doctor also reports whether it recognizes the installed Codex cache writer. That is a separate check from whether your account currently has a usable reading.

## Place it beside Headroom

Tsuki’s Headroom widget is named `usage` in the right-hand group of the default bar. The installed layout tool reads that group and saves a private receipt before adding PromptFuel. You can use it without the checkout.

```bash
"$release/noctalia-bar.py" status
"$release/noctalia-bar.py" beside
```

Click the new widget. Under **Overview**, open Claude Work and Codex Personal. Compare the remaining percentage for the **same account and window** with Headroom and the provider’s dated reading. Check at least one real allowance. Open **History**, select **7 days** or **30 days**, and try **Refresh**. If Headroom has a verified reading that PromptFuel cannot show, keep both widgets while you check the source status.

Once both default pins have been checked and the panel opens from the bar, put PromptFuel in Headroom’s slot. Click PromptFuel again after the reload. Headroom stays enabled and keeps its widget settings.

```bash
"$release/noctalia-bar.py" replace --verified
noctalia msg config-reload
"$release/noctalia-bar.py" status
```

To return to the original Headroom widget, run `"$release/noctalia-bar.py" restore`. The tool edits only the two widget occurrences in the current layout. If it detects an ambiguous order, inspect **status** before retrying. For a different named Headroom instance, supply `--headroom NAME` on every layout command.

## Use the bar

Click the strip for Overview, History and API. The sliders button opens **Bar accounts and preferences**. Choose pins there, then select an available window or **Automatic**. Pins are shared across monitors. If Overview shows a newly pinned account before the strip does, restart the plugin with the commands below. As on the Mac, the filled part of each usage circle shows the percentage remaining. A clock marks a cached reading. A cached percentage also has a dashed rim. A routine update keeps the panel open and its readings visible while their ownership is verified. Right-click the strip to request a refresh. Provider retry deadlines and refresh intervals still apply.

| Reading | What Tsuki needs |
| --- | --- |
| Claude Work | The default T3 `claudeAgent` instance with usage access allowed and an account-matched usage record in `~/.claude.json`. **Connect Claude** separately grants access to the Claude CLI credential for this bound account’s reset credits. If the token expires, reset credits resume when Claude Code refreshes the same sign-in. Signing out, changing accounts or choosing **Disconnect Claude** revokes the grant. Credit inventory stays in memory. |
| Codex Personal and Work | The default `~/.codex` sign-in for Personal. Work needs a separate T3 instance selecting `~/.codex_work` and a distinct sign-in. A reading also needs an account-matched health sample from an audited T3 package and server. An unrecognized upgrade can make this pin unavailable. [Linux writer checks](linux-codex-writer.md) |
| Cursor and Grok | Missing local profiles remain visible as unavailable. Cursor Overall needs a verified Linux writer and Grok Bot needs a verified Linux dashboard credential backend. |
| Antigravity Work and Personal | Select the Antigravity profile in T3 and complete a turn to see its latest activity. The profile needs usage access. Work uses the default `antigravity` instance with `oauth-business`. Personal uses the profile named `Antigravity - Personal`. The standalone CLI reports per-model quotas. PromptFuel reads T3’s account-specific history. |
| History | Solid bars show recorded tokens for each completed UTC day. A muted bar marks partial coverage and a dot marks a missing reading. History also reports estimated API equivalent and unpriced requests. Optional peers contribute history only. |
| API | The **API** tab accepts an OpenRouter management key or an Anthropic/OpenAI organization admin key. Use **Add API key…**, **Replace API key…** or **Remove saved key** in the relevant provider section. Enter the key in the masked desktop dialog. Opening the API tab requires no key. |

The Antigravity Work circle estimates the share of your weekly USD budget remaining. PromptFuel prices recorded Work requests from `~/.t3/userdata/usage-antigravity-cache-v1.json`. Linux T3 nightly 5838 writes this file, as does Mac nightly 5772. On Linux nightly 5597, the account detail can show a completed T3 turn. That build keeps request usage in memory, so the Work circle has no estimate when history comes solely from that machine.

To get your first local estimate on 5838, complete a turn with the Work profile in T3. Open T3’s **Usage → Tokens** and select **Refresh usage** to scan the recorded requests. A first scan with no conversation data leaves the cache file absent. Once T3 has recorded the Work requests, right-click the PromptFuel strip to refresh. The percentage needs a configured weekly budget and requests that PromptFuel can price. Before another Linux T3 upgrade, check the supported Codex builds. [Linux writer checks](linux-codex-writer.md)

## Match history across machines

Each copy of PromptFuel counts its own machine automatically. To include the same three machines, add the MacBook and Mac mini as peers on Tsuki. On the MacBook, add Tsuki and the Mac mini as peers. Set the same weekly USD budget on both to compare the Antigravity Work circles. Set the MacBook’s peers and budget in PromptFuel’s preferences, then relaunch the app. [Mac peer setup](setup.md#optional-ssh-history-peers) and [Mac weekly budget](setup.md#optional-weekly-work-budget-estimate)

On Tsuki, run `"$pf" budget 50` with your chosen weekly amount. Clear it with `"$pf" budget off`. Set the first peer with `"$pf" peer peer1 my-mac`, replacing `my-mac` with an existing noninteractive SSH alias. Use `peer2` for the second alias. Clear a slot with `"$pf" peer peer1 off`. Each peer needs an accepted SSH host key, key-based login and `/usr/bin/python3`. After changing the budget or peers, restart the helper through Noctalia.

```bash
noctalia msg plugins disable dileep-kishore/promptfuel
noctalia msg plugins enable dileep-kishore/promptfuel
```

To compare **History**, choose the same **7 days** or **30 days** on both, then select **All machines** on Tsuki and **All hosts** on the Mac. Each app scans its peers roughly hourly. If the totals differ, check each host’s last successful scan and coverage. An unreachable peer can leave older readings in the total, and a partial scan can omit requests.

## Diagnose, update or remove

Run `"$pf" doctor` for package, library, projector, runtime directory and T3 writer diagnostics. Run `"$pf" display` for the live panel data. If Noctalia cannot reach the helper, check that the plugin is enabled and that the terminal belongs to the running Wayland session. Check a locked keyring if configured billing figures disappear. Unlocking it allows the helper to verify the saved credential again. [Storage and provider access](privacy-and-sources.md)

To update, build or obtain a new package directory, then run its `install-noctalia.sh install` command as above. An enabled plugin restarts with the new helper. To return to the previous installed release, run `"$release/install-noctalia.sh" rollback`. If an update is interrupted, rerun the installer in the same graphical session.

To uninstall, restore Headroom first. If you also want to revoke Claude access or remove billing keys, use those controls in the panel while PromptFuel is still enabled. Ordinary uninstall retains your settings, history and keyring entries.

```bash
release="${XDG_DATA_HOME:-$HOME/.local/share}/promptfuel-noctalia/current"
"$release/noctalia-bar.py" restore
noctalia msg plugins disable dileep-kishore/promptfuel
"$release/install-noctalia.sh" uninstall
```
