# Changelog

## [0.3.3] - 2026-12-31

- No more weekly quota where the plan has none. Kimi dropped the weekly limit in December 2026, for older plans too, but its server still sends the old field for it, always unused, and the line showed that as `7d 0%`. A window now counts only if it is in the part of the usage report that Kimi Code's own `/usage` reads. A plan that does have a weekly limit still shows it.
- The monthly limit shows when it resets, as the week did: `mo 12% · Jan 19 22:35`, in local time. The quota is refetched right after that reset, too.
- Tested with Kimi Code 2.12.0 on Windows.

## [0.3.2] - 2026-12-22

- Before a session's first message, the thinking effort has a question mark (`high?`) when another one may be in use. Since Kimi Code 2.10, picking an effort above the model's default (`max` for K3.2 Flash) saves only that default (`high`), and the line showed it as a plain `high` until the first message started the session's log. Kimi Code doesn't pass the effort to the command yet (MoonshotAI/kimi-code#2741); once it does, under the name proposed there, the line shows it right away. The README has the `config.toml` lines that make Kimi Code save `max`.
- `cold` right after a switch of the thinking effort too, not only of the model: by Kimi Code's own note in `/effort`, the switch invalidates the prompt cache. A switch during a turn counts from the next turn on, as in Kimi Code, so `cold` appears when the turn ends.
- A sub-agent started with another thinking effort (for example through `[secondary_model]`) no longer changes the effort shown for the session.
- Tested with Kimi Code 2.10.2 on Windows and macOS.

## [0.3.1] - 2026-12-11

- `swarm` and `tower` after the permission mode in swarm and tower mode (`/swarm`, `/tower`), as Kimi Code's own footer shows them. Kimi Code doesn't pass these modes to the command, so they come from the session's log. Session caches written by 0.3.0 or earlier are rebuilt from the whole log at the first redraw after the update, also in a session sitting idle, so a mode turned on before the update shows too.
- Tested with Kimi Code 2.9.1, which runs the status line as 2.3 did. Kimi Code 2.10 on Windows hands the command to `cmd.exe` in quotes even without a space in it; the command the installer writes works either way.
- The quota now comes from the part of the usage report that Kimi Code's own `/usage` reads (`usages`), so the two always show the same numbers. The older fields the server still sends next to it are used only for a window missing there.
- Fixed: a plan's monthly limit was never shown (the report names it `limit_month_total`). It appears as `mo 12%` after the week.
- Fixed: Kimi Code writes the login token's expiry with a fraction of a second, which the expiry check didn't read, so an expired token was still sent (and refused) once a minute while Kimi Code sat idle. The fetch now waits for Kimi Code to renew it, as intended.
- Kimi Code no longer logs each model request, only the completed calls. The prompt-cache countdown already worked from those; the model selected at the start of a session now also comes from the log, and the tests use Kimi Code 2.9's log format, with Kimi Code 2.3's kept as a separate case.

## [0.3.0] - 2026-10-26

- macOS support. The same `statusline.sh` now also runs on macOS's own bash 3.2 (no associative arrays, `mapfile`, `EPOCHSECONDS` or `printf %T` there) with BSD `stat`, `touch`, `date` and `wc`, so on macOS it needs nothing beyond what the system has (jq is built into macOS 15 and later). Kimi Code on macOS runs the command through `sh -c`; renders take about 10 ms. Tested with Kimi Code 2.3.2 on macOS 27.
- `install.sh` and `uninstall.sh` do on macOS what `install.ps1` and `uninstall.ps1` do on Windows: `curl ... | bash` or from the release zip, backups, `--force` for another tool's status line command and putting it back on uninstall. The command they write is `/bin/bash <Kimi home>/statusline-bash/statusline.sh`, quoted for `sh`; `--bash` picks another bash.
- `tests/run-tests.sh`: the end-to-end tests on macOS, with `tests/render.py` running the status line as Kimi Code does there (`sh -c` in a process group of its own, killed at the timeout). CI runs them with the status line on macOS's bash 3.2 and on Homebrew's bash 5, next to the Windows tests.
- Fixed: a `default_model` under `[secondary_model]` in `config.toml` replaced the top-level one, so the thinking effort from `config.toml` (shown until the session log has one) could go missing.
- Fixed in both installers: a `tui.toml` with mixed line endings, or without a final newline, now comes back byte for byte on uninstall. Lines the installer adds end like the line before them, and it adds no final newline.
- Fixed in `install.ps1` and `uninstall.ps1`: a backup made in the same second as another one (an uninstall right after an install) no longer overwrites it and with it the original `tui.toml`. `install.json` is written before `tui.toml`, and put back if `tui.toml` can't be written, so a failed install can't lose the command it replaced; whether `tui.toml` can be written is checked before anything is written. Table names and keys spelled with escapes (`"status\u005fline"`) are refused instead of missed.
- Reset times in the usage report are converted without `date`. An empty `PATH` no longer puts the current folder on the search path.

## [0.2.0] - 2026-10-24

- Prompt-cache countdown at the end of the line, between turns: the minutes until Kimi Code's server drops the session's prompt cache (blue, yellow in the last 5 minutes, then `cold`), as the Claude Code status line has it. The duration per model is Kimi Code's own estimate, fetched once a day from its server without a token (Kimi Code's cached copy if that fails). The time of the last model call, whether a turn is running and model switches (which make it `cold`) come from the session log, so no hooks are needed.
- The quota reads like ccline 2 in Claude Code: the time left in the 5-hour window and the day and time the week resets (`5h 5% · 3h41m · 7d 52% · Sat 23:34`). It is refetched right after a window resets.
- Session caches written by 0.1.0 are rebuilt from the session log on the next scan. The quota cache changed format and is refetched at once.
- Fixed: after a session log record with a long run of emoji or other characters jq miscounts (it measured some lines a few bytes too long), the next record was skipped, and with it its changed lines. The script now counts the bytes it has read itself.
- Fixed: a usage report without the 5-hour window (or without a reset time) shifted the remaining numbers into the wrong places. Numbers read back from cache files must have no leading zeros (bash arithmetic would read them as octal).
- Kimi Code 2.3.1 runs the status line as 2.2.0 did.

## [0.1.0] - 2026-10-19

First public release.

- A one-line status line for Kimi Code on Windows: permission mode under Kimi Code's own names, model and thinking effort, folder, git branch, Kimi Code plan quota (5 hours and 7 days, with reset times), session time and lines changed.
- Renders in about 50 ms using bash builtins only. Fetching the quota and reading session logs happen in background processes.
- `install.ps1` and `uninstall.ps1` find Git Bash and jq, back up what they change, leave another tool's status line command alone unless given `-Force`, and restore it on uninstall. They run from a release zip or through `irm ... | iex`, in PowerShell 7 and Windows PowerShell 5.1.
- README in English and Chinese.
