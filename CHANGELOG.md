# Changelog

All notable changes follow [Semantic Versioning](https://semver.org/).

## [1.1.0] - 2026-12-30

### Added

- **Serve Another User** (off by default) supplies the Claude login for a
  second macOS user on the same Mac, such as a `compass` account that never
  signs in to the desktop, from the same account pool and following every
  manual or automatic switch. Each Claude account can hold an optional
  Compass token (pasted from `claude setup-token`, stored in the Keychain);
  the active account's token is written atomically, mode 640, to
  `/Users/Shared/compass-auth/claude.token`, and the file is removed when the
  active account has none. It only ever replaces or removes the file it wrote
  itself (checked by path, inode, size and mtime, never through a symlink);
  anything else at the path is left alone and reported. Refresh tokens are
  never shared, and the token never appears in logs. A symlinked or
  group-writable folder is refused, and the write works relative to the one
  folder it opened and checked.
- **Serve Codex too** (off by default, under Serve Another User) gives that
  user an access-only copy of the active Codex login at
  `/Users/Shared/compass-auth/codex-auth.json` (mode 640, same folder rules
  and own-file-only replace and remove). The refresh token is replaced by a
  placeholder and the API key is left out, so the other user can never rotate
  this Mac's login. vibecom bar renews the active Codex account once it has
  under 72 hours left, and removes the file when under 24 hours are left and
  renewing failed. See the README for the one-time `sudo` setup.

## [1.0.4] - 2026-12-29

### Added

- **Gemini allowance in Vibecom.** Pi’s installed pi-usage extension writes
  its read-only Google AI Ultra quota snapshot to a private local file.
  Vibecom reads the remaining monthly allowance, reset time, and model usage
  shares from that file. Google credentials stay in Pi and are never read by
  Vibecom. Open or refresh /usage in Pi to publish a fresh snapshot.

## [1.0.3] - 2026-12-29

### Added

- **Gemini in Pi account card.** Detects the existing Google AI Ultra login
  stored by Pi and shows local Gemini token use. It does not copy or replace
  Pi credentials. Google does not provide Vibecom with quota percentage or
  reset time for this login, so the card says when those figures are
  unavailable.
- **Linked total first.** When Vibecom is signed in, the main token counter
  shows the linked seven-day total across machines, with this Mac's local
  today count below it. The linked usage page explains that its current
  summary API does not provide a machine-by-machine split.

## [1.0.2] - 2026-12-29

### Added

- **One-click limit resets.** Claude and Codex accounts that hold one-time
  limit resets show the count beside their name. Click it, pick a reset, and
  confirm to refill that account's limits now; the result is shown and logged.
  Claude lists each grant with its use-by date (for example a full weekly
  reset and a Fable reset); Codex spends the credit that expires first.
  Claude's limit resets are only offered to Claude Code, so Claude usage is
  now read the way Claude Code reads it.
- **Auto reset, per account.** In an account's reset menu, turn on "Use a
  full reset automatically when every account is spent". Once every usable
  account of that provider is at 99.9%, vibecom bar uses a full limit reset
  (never a Fable reset) on the opted-in account whose weekly reset is
  furthest away, the reset that expires first, and auto swap moves to it in
  the same refresh. It waits if that account's week resets within the hour,
  tries at most once per account every 30 minutes, and logs, notifies and
  shows what happened.
- **Pace Codex to each reset** (Settings → Codex Pacing). Codex weekly
  allowance left at a reset is lost, while an untouched account keeps its
  week. With pacing on, new Codex sessions use the account whose running week
  resets soonest, and Fast mode (`service_tier = "fast"`, which draws included
  usage at 2.5×) turns on for new sessions whenever your recent pace would
  leave allowance unused at the reset, and off again when Fast would run out
  early. The pace comes from the last day of readings, with Fast-mode usage
  scaled back to Standard so it does not feed itself. Vibecom edits only those
  two keys in `~/.codex/config.toml`, restores them exactly when pacing turns
  Fast off, is switched off, or the app quits, and stops managing them if you
  change `service_tier` yourself.
- **Credit guard.** Codex keeps working past a spent weekly allowance by
  spending purchased credits, and a session keeps the account it started on.
  vibecom bar now reads the rate-limit readings Codex writes into running
  session transcripts and warns (banner and notification) when sessions are
  paying with credits, naming the account.
- **Credit protection.** Opt in to stop a relayed interactive Codex session
  after its current turn when Vibecom reports the account allowance is spent.
  Codex app sessions and scripted runs are not controlled.
- **Local token insights.** See token usage by project, folder, model, and
  effort, including Gemini Neon sessions from Pi and cache-adjusted totals.
- **Linked-machine totals.** See the last-seven-days and all-time token totals
  across projects linked to your Vibecom account.

- One-line install that needs no Xcode:
  `curl -fsSL https://vibecom.build/bar/install.sh | bash`. It verifies the
  release checksum and the Developer ID team, quits a running copy, swaps the
  app in place, and opens it. Running it again updates.
- Releases are universal binaries for Apple silicon and Intel Macs, and
  `scripts/release.sh --publish` cuts one locally.

- Public documentation, sample-data screenshots, and security policy.
- CI and notarized-release scaffolding.
- Versioned build metadata and a repository-owned app icon.

### Fixed

- Claude sessions started with `CLAUDE_CODE_OAUTH_TOKEN` never auto swapped:
  the token overrides the Keychain login, so they stayed on the token's
  account after it was used up, and the relay wrongly recorded them as being
  on the Keychain login. The relay now records them as running on a token,
  and with auto swap and Live Handoff on, moves them to the active account
  after their current turn, restarting Claude without the token. Settings
  also reports a tmux server that still hands the token to new windows, and
  counts sessions from older relays that only a restart can move.
- Sessions still running on a used-up account that was no longer the active
  one were never asked to move, because only an auto swap of the active
  account queued a handoff. They kept going and spent credits. With auto swap
  and Live Handoff on, those sessions now move to the active account after
  their current turn.
- Live Handoff no longer hands off scripted runs (`codex exec`, `claude -p`).
  Resuming one turned a job into an interactive session with no terminal; a
  scripted run exits after its turn and its next run uses the new login. The
  check reads the live process, so relays started by older builds are covered.
- Asking running sessions to move is now idempotent: a session already asked,
  or already on the target account, is not signalled again on each refresh.

- Source builds on a Mac with only the Command Line Tools failed with
  "plugin for module 'SwiftUIMacros' not found". `build-app.sh` now uses an
  installed Xcode automatically, or explains what is missing and points to
  the installer.

- Only one menu bar instance can run per user, even when launching app copies
  from different folders or starting them simultaneously.
- **Use** and auto swap failed for every Claude credential over 1 KB, which
  is any login with MCP servers signed in. The switch wrote through the
  `security` password prompt, which keeps only 128 bytes and stalls on longer
  lines. It now writes the way Claude Code does (`-X` hex over `security -i`,
  arguments beyond 4 KB) and verifies the stored bytes afterwards.
- A failed switch is now shown on the accounts page instead of silently
  doing nothing, and a failed auto swap posts a notification.
- Auto swap retries a failed switch every ten minutes instead of giving up
  until the spent account reset.
- Switching back to an account that had been in use signed Claude Code out
  ("Login expired"). Claude Code and Codex rotate refresh tokens as they
  renew, and the saved copy was never updated. vibecom bar now saves the
  rotated tokens into the right account on every refresh and before every
  switch, and renews the incoming login first, refusing the switch if it is
  dead instead of handing the CLI a broken login.
- Auto swap never fired. The active account's usage was read with its stale
  saved token, which failed once that token expired, so the 99% mark was
  never seen. For Codex, the active account was matched by exact token and was
  lost as soon as Codex renewed. Both now use the CLI's live login.
- Usage is checked every minute while an active account is above 90%.
- The active account no longer says "Sign in again" when only the CLI's own
  idle token has lapsed.
- vibecom bar used most of a CPU core around the clock ("significant energy"
  in macOS). The token ticker kept animating, with a blur on every digit,
  while the popover was closed, and the token ledger re-read and re-summed a
  week of transcripts every five seconds. The ticker now runs only while the
  popover is open, transcripts are read every minute in the background, and
  each update no longer copies every event.
- Auto swap skipped switch targets whose last usage reading was rate limited
  or unreachable, which is common when the usage endpoint is polled near a
  limit. Only an account that needs signing in is skipped now; the switch
  itself checks the login. Accounts not in use are read at most every 4.5
  minutes, and App Nap no longer stretches the refresh timer while auto swap
  is on.

- Running Claude sessions did not move after auto swap switched accounts:
  - A Codex update rewrote `~/.local/bin/codex`, and the app treated the relay
    as uninstalled and turned Live Handoff off for Claude too. Each provider is
    now checked on its own, and while Live Handoff is on, a link a CLI updater
    replaced is put back, with the updater's newer command kept as the original.
  - Started as `claude` from PATH (how Xirp and terminals start it), the relay
    looked for its lifecycle plugin relative to the working directory, so
    sessions ran without the hooks that report idle turns and could never be
    handed off. It now finds the plugin from its own executable path, and takes
    the conversation ID from `--session-id`/`--resume` up front.
  - The relay kept starting the Claude Code version current when it was
    installed (2.1.280 while 2.1.311 was installed); it now starts the newest.
  - Files left by exited relays are cleared during handoff.
- Sessions started with `CLAUDE_CODE_OAUTH_TOKEN` ignore the Keychain, so no
  switch can move them. The relay prints a warning at launch, Settings names
  where the variable is set, and the activity log records it on every handoff.

### Added

- **Settings → Switch accounts at 99%** says why auto swap is or is not
  switching each provider, and **Show activity log** opens
  `~/Library/Logs/VibecomBar/activity.log`: what every refresh saw and every
  switch it tried. It holds labels and percentages, never tokens.

## [1.0.1] - 2026-12-22

### Fixed

- Codex conversations resumed through Live Handoff can switch accounts again
  while idle, even if Codex waits for the next prompt to report session start.

## [1.0.0] - Unreleased

- Monitor multiple Claude Code and Codex accounts from the macOS menu bar.
- Switch CLI accounts while preserving provider configuration and MCP logins.
- Count local transcript tokens and estimate API-equivalent cost.
- Store saved credentials in macOS Keychain.
- Notify at usage thresholds and when limits reset.
