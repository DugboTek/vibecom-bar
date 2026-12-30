# Troubleshooting vibecom bar

## Repeating Keychain prompts

Routine refreshes read Claude's live Keychain credential only through Apple's
`/usr/bin/security` helper, which Claude's item already trusts, so they should
never cause a prompt.

1. Quit vibecom bar from its power button.
2. Confirm the prompts stop.
3. Open Terminal and run:

   ```bash
   claude auth status --json
   ```

4. If Claude itself still prompts or reports logged out, run:

   ```bash
   claude auth logout
   claude auth login
   ```

5. Reopen the newest signed release of vibecom bar.

Do not delete arbitrary Keychain items. If the prompts continue, file a private
security report with the app version, macOS version, and the name displayed in
the prompt. Never attach tokens or a Keychain export.

## Use or auto swap does not switch accounts

A failed switch is shown in an orange banner at the top of the accounts list,
and auto swap also posts a notification. The banner names the cause:

- **Claude Code isn't signed in on this Mac** — run `claude` once and sign in,
  so Claude Code creates its own Keychain item. vibecom bar never creates it.
- **macOS Keychain didn't respond in time** — unlock the login keychain in
  Keychain Access, then try again.
- **Keychain didn't confirm the new login** — run `claude auth status` to check
  Claude Code is still signed in before trying again.
- **Its saved login has expired** — the account was signed in elsewhere or
  its tokens were rotated before vibecom bar could save them. Sign in to it again
  from **Add Account**. The account in use is left alone.

Auto swap checks usage every minute once the active account passes 90%, and
retries a failed switch every ten minutes while it stays at or above 99%.

**Settings** shows, for Claude Code and Codex, why auto swap is or is not
switching right now: for example "sola@example.com is at 75%; switches at 99%"
or "no other account is ready". **Show activity log** opens
`~/Library/Logs/VibecomBar/activity.log`, which records each account's usage at
every refresh, which account each CLI is signed in to, and every switch
attempted with its result. It never contains tokens; attach it to a bug report
if auto swap misbehaves.

## A running session stayed on the old account

The activity log records, after each switch, how many running sessions were
asked to move (`Live Handoff: asked N running … sessions to move`). If a
session did not move:

- **Live Handoff is off** — turn it on in Settings. Only sessions started after
  it is on go through the relay; resume older ones with **Adopt an existing
  session**.
- **`CLAUDE_CODE_OAUTH_TOKEN` is set** — Claude Code then uses that token's
  account and ignores the Keychain login, so switching never reaches the
  session, and it keeps going on the token's account even after that account
  is used up. Settings shows where the token is set. With auto swap and Live
  Handoff on, vibecom bar moves these sessions to the active account after
  their current turn and restarts them without the token. To stop new sessions
  picking it up:
  - remove the `export` line from your shell profile;
  - run `launchctl unsetenv CLAUDE_CODE_OAUTH_TOKEN`;
  - if you use tmux, or an app that runs sessions in tmux such as Xirp, run
    `tmux set-environment -g -u CLAUDE_CODE_OAUTH_TOKEN`. A tmux server keeps
    the environment it was started with, so new windows inherit the token
    long after it left your profile.

  Sessions started by an older vibecom bar can't drop the token. Settings
  counts them; exit each one, run `unset CLAUDE_CODE_OAUTH_TOKEN` in that
  window, then `claude --continue`.
- A session moves only between turns, after it next goes idle.
- **Codex is using a shared daemon** — newly launched local Codex sessions use
  the relay's own Codex process on versions that support `--no-daemon`. If an
  older session stays queued, exit Codex and resume the conversation once to
  pick up this change.
- **It is a scripted run** (`codex exec`, `claude -p`). These are never moved:
  they exit after their turn, and the next run uses the new login.

## "Codex is paying with credits"

A Codex session is still running on an account whose weekly allowance is used
up, so Codex is charging that account's purchased credits. The banner names
the account. With auto swap and Live Handoff on, interactive sessions started
through the relay move after their current turn. Anything else keeps going
until it ends: quit it and run `codex resume` to continue on the active
account, or let a `codex exec` job finish.

## Codex Fast mode turned on by itself

That is **Pace Codex to each reset** (Settings → Codex Pacing). The line under
the toggle shows the projection behind the choice. Fast mode applies to new
Codex sessions only and uses included allowance 2.5× faster, so vibecom bar
turns it on only while your pace would otherwise leave allowance unused at
the reset. Turn the setting off and the original `service_tier` comes back.
If you set `service_tier` yourself, vibecom bar leaves it alone.

## A limit reset didn't do anything

The banner and the activity log say what the provider answered. "Nothing to
reset yet" and "can't use a reset until …" mean the reset was **kept**. A
Claude reset leaves the weekly reset day where it was. A reset on the account
Claude Code is signed in to uses that login's token; if it has expired,
run Claude Code once so it renews, then try again.

## Claude says "Not logged in"

Run `claude auth login`, then use **Add the signed-in account** again. Avoid
`claude setup-token`; those credentials lack the profile scope needed by the
usage endpoint.

## The menu bar icon is missing

Open the app again:

```bash
open -a "Vibecom Bar"
```

The app owns its status item directly and restores an item hidden by a previous
build. If the process is running but the icon remains hidden, check macOS menu
bar settings and temporarily hide another menu bar item to make room.

## Usage is stale or unavailable

- Click the refresh button once.
- Confirm the provider CLI is online and signed in.
- A rate-limited or unreachable provider keeps the last good reading visible.
- If only one saved account says **Sign in again**, use its sign-in action to
  recapture that account.

Provider usage endpoints are undocumented and may change before vibecom bar is
updated.

## Token totals are empty

Token totals come from local CLI transcripts. Use Claude Code or Codex once on
this Mac, then wait a few seconds. The app ignores transcripts older than its
seven-day lookback and incomplete lines that a CLI is still writing.

## A source build fails with "plugin for module 'SwiftUIMacros' not found"

The Mac has the Command Line Tools but not Xcode. The Command Line Tools
include the Swift compiler but not SwiftUI's macro plugins, so `@State` and
`@Entry` cannot expand. The errors that follow (`cannot assign to property:
'self' is immutable`, `extensions must not contain stored properties`) are
side effects of the same thing.

Either install the signed release, which needs no developer tools:

```bash
curl -fsSL https://vibecom.build/bar/install.sh | bash
```

or install Xcode 16 or newer from the App Store, open it once, and run
`./scripts/build-app.sh` again. The script uses an installed Xcode even when
`xcode-select` still points at the Command Line Tools.

## The installer says the signature or checksum does not match

Nothing was installed. The download was incomplete or was not the official
build. Run the command again; if it repeats, open an issue with the output.

## A source build prompts after every rebuild

Ad-hoc code signatures change when the binary changes. Build with a stable
Developer ID or Apple Development certificate:

```bash
VIBECOM_SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)" \
  ./scripts/build-app.sh
```

Official releases use a stable Developer ID signature.

## Understanding local token usage

Open **Analyze token usage** below the hourly chart. Select Today or Last 7 days (rolling 168 hours). Select a row to see the folders, models and effort settings behind it. **Exclude cache reads** reranks rows by other input, cache writes and output. Counts represent local transcript activity. They cannot predict the provider's subscription limits or bill.

Projects combine working directories under the nearest Git root in your home directory, including linked worktrees with standard absolute Git paths. Deleted worktrees and sessions launched outside a repository may appear under their original working folder. Unknown means the transcript lacked the relevant metadata. The app makes suggestions locally and never changes your model or effort.

## Model-specific limits

Auto swap checks shared Claude limits and the requested model's limits. A full Fable window leaves Opus available. The bar uses the latest model reported by a live Claude relay on the active account, falling back to the configured model and then to shared limits. Each relay's reported model is also checked before automatic handoff. Resume existing CLI sessions once to pick up a new relay.

## The other user (Serve Another User) is paused or not signed in

Open **Settings → Serve Another User** and read the status line:

- **Paused: … has no Compass token.** The active Claude account has no token
  to share. Run `claude setup-token` signed in as that account, then choose
  **Set Compass Token…** from the account's right-click menu.
- **Paused: no saved Claude account is active.** Claude Code is signed in as an
  account vibecom bar doesn't have saved, or is signed out. Choose **Use** on a
  saved account.
- **A file vibecom bar did not write is at …; not touching it.** Something
  other than vibecom bar's own token file is at that path: a file you made, a
  symlink, or a file left behind if vibecom bar was killed mid-write. Move or
  delete it yourself, or choose another path ending in `.token`.
- **The folder … doesn't exist / belongs to another user / Anyone can write
  to …** The one-time setup in the README hasn't been done, or the folder's
  owner or mode changed. vibecom bar never fixes this itself because it needs
  `sudo`.

The file is removed whenever there is nothing safe to serve, so the other
user stops instead of running on the wrong account. **Show activity log**
lists each change by account name.
