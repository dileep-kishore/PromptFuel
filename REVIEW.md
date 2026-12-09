# Review rules

## Focus
- A quota, credit or billing value shown under the wrong account: a path that admits a reading without matching the selected profile's owner (email, workspace, subject) and its bound identity digest.
- A stale, pre-install or future-dated reading shown as current, or a retained value that loses its stale mark.
- Private data reaching public state or a distributed build: emails, organization IDs, private model names, home paths or keys in snapshots, logs, Noctalia display JSON, fixtures or archives.
- Swift and the Python projector disagreeing on Work history: the same model ID must hash and price the same way in both.
- A decode change that drops an invalid field and keeps the rest of a snapshot or ledger, where the project rejects the whole document.
- A Linux package change that breaks install, update rollback or the Headroom restore path.

## Skip
- Files under `docs/drafts/`, which git ignores.
- Wording and style of user-facing status strings, unless the text states something false.

## Human review
- `Sources/PromptFuelCore/Quota/`
- `Scripts/package.sh`, `Scripts/build-noctalia-tsuki.sh`, `Packaging/`

## Output
- Start with the finding count; write "Nothing to fix" when it is zero.
- Cite file:line for every finding.
- Report at most three P3 findings.

## Precedents
