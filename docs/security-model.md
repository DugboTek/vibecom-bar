# How credentials and privacy work

vibecom bar needs provider credentials to read subscription usage and switch
accounts. The design keeps those credentials in platform or CLI-owned storage
and keeps message content out of the app's data model.

## Storage boundaries

```text
Provider CLI                    vibecom bar
────────────                    ───────────
Claude live Keychain item  ← explicit switch only
Codex ~/.codex/auth.json   ← explicit switch or safe token renewal
                                │
                                ├─ app-owned Keychain item per saved account
                                └─ accounts.json: labels and provider identity only
```

| Data | Location | Contents |
|---|---|---|
| Saved account secret | Login Keychain, `build.vibecom.bar.v2.account.<uuid>` | OAuth credentials |
| Claude's active login | Login Keychain, `Claude Code-credentials` | Claude-owned credential payload |
| Codex's active login | `~/.codex/auth.json` | Codex credential payload |
| Account metadata | `~/Library/Application Support/VibecomBar/accounts.json` | Labels, provider, non-secret identity |
| Preferences | `~/Library/Application Support/VibecomBar/preferences.json` | Refresh interval, display, alerts |
| Guided profiles | `~/Library/Application Support/VibecomBar/profiles/<uuid>` | Provider configuration, not app-exported tokens |
| Codex pacing | `~/Library/Application Support/VibecomBar/codex-pacing.json` | Recent usage percentages per account, and the original Codex speed settings |

### Codex config edits

With **Pace Codex to each reset** on, vibecom bar writes two keys in
`~/.codex/config.toml`: top-level `service_tier` and `fast_mode` under
`[features]`. It edits those lines in place and leaves every other byte of the
file alone. It records the values they had before, restores them when Fast
mode turns off, when pacing is switched off, and when the app quits, and it
stops managing them as soon as it finds `service_tier` set to anything it did
not write. Running Codex sessions are unaffected; only new sessions read the
setting.

### Credit guard

To spot sessions spending credits, vibecom bar reads the last 512 KB of Codex
session transcripts (`~/.codex/sessions`) changed in the last 15 minutes and
parses only the `rate_limits` readings: used percentage, reset time, and
credit balance. Conversation content is not parsed, stored, or sent anywhere.

### `CLAUDE_CODE_OAUTH_TOKEN` sessions

Claude Code prefers `CLAUDE_CODE_OAUTH_TOKEN` over its Keychain login, so a
session started with it ignores every switch. To find such sessions, vibecom
bar reads the *names* of the environment variables of Claude processes running
under the relay (from the kernel, like `ps`), and runs
`tmux show-environment -g CLAUDE_CODE_OAUTH_TOKEN` to see whether a tmux
server still hands the token to new windows. Token values are never stored,
logged, or compared. When the relay moves such a session, it restarts Claude
without the variable, so the session continues on the Keychain login vibecom
bar switched to; the token itself is left untouched.

## Why Claude keeps ownership

macOS Keychain associates an item with trusted applications. If vibecom bar
creates Claude's live item, Claude Code can be forced to ask for permission on
every access. Therefore vibecom bar refuses to create or relabel that item. It
only replaces the secret bytes of an existing Claude-owned item during an
explicit account switch.

That replacement goes through Apple's `/usr/bin/security` helper exactly the
way Claude Code writes the item itself: `add-generic-password -U … -X <hex>`,
sent over `security -i` stdin when the command fits the helper's 4 KB line and
passed as arguments otherwise (Claude Code makes the same choice). A direct
`SecItemUpdate` would move the item from Claude's `apple-tool:` partition to
vibecom bar's team and make every Claude process prompt. The helper's
interactive password prompt is never used: it keeps only 128 bytes and cannot
accept a line longer than 1,023 bytes, while a real Claude credential with MCP
logins is several kilobytes. After writing, vibecom bar reads the item back
and reports a failure unless it holds exactly the bytes that were sent.

Periodic refreshes never read `Claude Code-credentials` through the Keychain
API, which is what once produced repeated password prompts. They read it once
per refresh through `/usr/bin/security`, the helper Claude's item already
trusts, to keep saved logins current (see below). Regression tests lock both
behaviors down.

## Keeping saved logins current

Claude Code and Codex rotate refresh tokens whenever they renew a login, so a
saved copy goes stale as soon as its account is used. On every refresh and
before every switch, vibecom bar reads the login each CLI is using, works out
which saved account it belongs to, and saves the rotated tokens into that
account's Keychain item. Ownership comes from the tokens, or the provider's
profile endpoint for a token it has not seen, never from `~/.claude.json`. A
login it cannot identify is never saved under any account.

Before switching, the incoming account's saved login is renewed. That proves
its refresh token still works. If the provider says the login is dead, the
switch stops before anything the CLI uses is touched, and the account asks to
be signed in again.

## Token renewal

Inactive saved accounts can be renewed in the background. The active Claude
account is never renewed by vibecom bar because Claude refresh tokens rotate:
if rotation succeeded remotely but a Keychain write failed locally, Claude
Code would be left with a dead token. Claude Code renews its active login.

Codex stores its live credential in a normal private file, so vibecom bar can
safely write a renewed active Codex token back to that file.

## Transcript privacy

The token ledger scans the JSONL transcripts already written by Claude Code
and Codex. It extracts timestamps, model identifiers, and numeric usage fields.
It does not retain prompts, responses, tool output, or file contents. The
resulting totals stay in memory and are not uploaded.

For screen sharing, **Settings → Privacy → Blur account names** obscures account
labels throughout the popover. The preference changes presentation only; it
does not alter the account metadata stored on disk.

## Network access

The app contacts only Anthropic and OpenAI/ChatGPT endpoints needed for usage,
identity, and OAuth renewal. There is no vibecom telemetry endpoint.

The provider endpoints are internal and undocumented. Compatibility can break
when providers change them; this is an availability risk, not permission to
send credentials elsewhere.

### Limit resets

Anthropic only lists an account's limit resets to Claude Code itself. vibecom
bar therefore reads Claude usage the way Claude Code does: the same endpoint
with `cedar_ember=1&skip_spend=1`, the account's own Claude Code login token,
and a `claude-cli/<installed version>` client name. Using a reset sends one
`POST /api/organizations/<org>/reset_rate_limits` with the grant id, only
after you confirm it. Codex resets use Codex's own endpoints
(`/wham/rate-limit-reset-credits` and `/consume`). Nothing is spent
automatically.

## Trade-offs

- Keychain prompts once when one signed application first reads another
  application's item. Removing Keychain would mean weaker token storage.
- Direct provider APIs offer accurate limits but can change without notice.
- Direct distribution allows rapid releases, but every public binary must be
  Developer ID signed and notarized to preserve user trust.
