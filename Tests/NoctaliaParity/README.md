# Frozen Mac presentation reference

The reference comes from PromptFuel commit `5e2034a9a734ca14d41de1f287d374895ec6a900`. A temporary observer was compiled into the original macOS executable from a clean `git archive`. It exercised the native `menuReadings`, `PinPreferences`, `AccountPresentation`, `ResetCreditDisplay`, `GrokBotPresentation`, `WorkWeekDisplay` and billing and history methods. It used the existing synthetic `NativeUICheck.sample(at:)` with distinct account windows, expiring credits, partial organization billing, a zero wallet and two peer hosts.

The observer ran at Unix time 1796558400, December 6, 2026 at 12:00 UTC, with the en_US locale and America/Los_Angeles time zone. History uses completed UTC days. The work budget resets at Friday midnight Pacific. The four outputs cover the initial clock, the selected session and credit expiry a minute later, the Friday rollover, and a signed-out profile with unpriced work usage. The observer reloaded saved pin preferences before reading each case.

The two history intervals use the same synthetic projector pages and rate entries on both platforms. The local host and peers share a request. The peers also disagree on another request. The original and current history engines independently ingest the pages and compute the all-host and per-host totals. The saved input contains the Mac’s original report buckets and coverage for comparison.

`NoctaliaParityTests` runs the current projection against the frozen values. Supplying `PROMPTFUEL_PARITY_OUTPUT` writes the current projection for the Luau render check. Source identifiers in the synthetic inputs exercise account binding and deduplication. The public display contains only the resulting measurements and fixed display labels.
