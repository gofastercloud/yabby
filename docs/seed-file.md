# Seed file — non-interactive wizard runs

The yabby setup wizard (`scripts/wizard.py`) normally runs as an
interactive Rich TUI. For CI, recovery, dress-rehearsal rebuilds, and any
other scenario where a human can't answer prompts, the wizard also
supports a fully non-interactive mode driven by a JSON **seed file**.

```bash
uv run scripts/wizard.py --seed ~/.yabby/seed.json
```

Every value the wizard would normally ask for comes from the seed; any
missing required field aborts the run with a clear error naming the
field. Nothing silently defaults, nothing blocks on stdin.

## When to use it

- **Dress rehearsal rebuilds.** Nuke the stack, re-run the wizard from a
  captured seed, validate end-to-end before touching the real hardware.
- **Recovery.** Rebuild after hardware failure without re-collecting API
  keys by hand.
- **CI.** Spin up a test stack with placeholder values to smoke-test
  the installer itself.
- **Secret rotation.** Regenerate every `internal_generated` secret while
  keeping all external keys the same — see [Rotation](#rotation).

Don't use it for first-time setup — the interactive wizard teaches you
the stack by walking you through every decision. Use the seed once you
know what you want.

## CLI flags

| Flag                     | Default | Meaning                                                                 |
|--------------------------|---------|-------------------------------------------------------------------------|
| `--seed FILE`            | none    | Path to the seed JSON. Implies `--non-interactive`.                     |
| `--non-interactive`      | off     | Alias for "no TTY prompts". Must be combined with `--seed`.             |
| `--dry-run`              | off     | Parse+validate the seed and print a summary. Nothing is written.        |
| `--force`                | off     | Ignore any existing `~/.yabby/wizard-state.json` and start fresh.|
| `--generate-missing`     | on      | Generate values for null `internal_generated` fields (default when `--seed` is set). |
| `--no-generate-missing`  | off     | Refuse to generate missing internal secrets — fail hard instead.        |

## File format

The seed file is a JSON object with four mandatory top-level sections
plus a schema version.

```json
{
  "version": 1,
  "config": {
    "DOMAIN": "example.com",
    "OWNER_EMAIL": "you@example.com",
    "ASSISTANT_EMAIL": "assistant@example.com",
    "AGENT_NAME": "assistant",
    "MLX_TOOL_MODEL_ID": "mlx-community/Qwen3-8B-4bit",
    "MLX_REASON_MODEL_ID": "mlx-community/Qwen3.5-9B-4bit",
    "BACKUP_DEST": "/Volumes/YOUR_EXTERNAL_SSD/backups/yabby"
  },
  "external_required": {
    "RESEND_API_KEY": "re_...",
    "CLOUDFLARE_TOKEN": "cfat_...",
    "CLOUDFLARE_TUNNEL_TOKEN": "eyJ...",
    "TAILSCALE_API_KEY": "tskey-api-...",
    "TELEGRAM_BOT_TOKEN": "123456:AAA...",
    "TELEGRAM_USER_ID": "12345678"
  },
  "external_optional": {
    "ICAL_ICLOUD": null,
    "ICAL_GOOGLE": null,
    "ICAL_M365": null,
    "GHOST_URL": "https://blog.example.com",
    "GHOST_BLOG_TITLE": null,
    "GHOST_BLOG_DESCRIPTION": null,
    "GHOST_BLOG_MODE": null
  },
  "internal_generated": {
    "OPENCLAW_GATEWAY_TOKEN": null,
    "SEARXNG_SECRET": null,
    "RADICALE_PASSWORD": null,
    "RADICALE_HEALTH_PASSWORD": null,
    "RESTIC_PASSWORD": null,
    "GHOST_ADMIN_API_KEY": null
  }
}
```

### `version`

Currently `1`. The wizard rejects versions it doesn't recognise.

### `config` — non-secret configuration

| Field             | Required | Notes                                                                                    |
|-------------------|----------|------------------------------------------------------------------------------------------|
| `DOMAIN`          | yes      | Your public domain, e.g. `example.com`. No leading `@` or scheme.                        |
| `OWNER_EMAIL`     | yes      | Where the assistant sends you summaries.                                                 |
| `ASSISTANT_EMAIL` | yes      | The bot's own `From:` address. Must be on `DOMAIN` if you want Resend to deliver it.     |
| `AGENT_NAME`      | yes      | Persona name used in Telegram / email / blog. Unicode allowed.                           |
| `MLX_TOOL_MODEL_ID`   | no       | HF repo id for the tool model (port 11435). Defaults to `mlx-community/Qwen3-8B-4bit`.   |
| `MLX_REASON_MODEL_ID` | no       | HF repo id for the reasoning model (port 11436). Defaults to `mlx-community/Qwen3.5-9B-4bit`.   |
| `BACKUP_DEST`     | no       | Absolute path on the Mini for the restic repo. `null` → step_backup no-ops gracefully.  |

### `external_required` — secrets the wizard cannot mint

Every field must be a non-null, non-empty string. Shape validation on a
few fields catches the obvious mistakes:

- `TELEGRAM_BOT_TOKEN` must match `^\d+:[A-Za-z0-9_-]+$`
- `TELEGRAM_USER_ID` must be numeric
- `OWNER_EMAIL` / `ASSISTANT_EMAIL` must contain `@`

The real validation happens against each provider's API (`verify_*`
helpers in `wizard.py`) during the relevant step — bogus tokens fail
the first API call and the wizard exits.

Required token capabilities:

- `RESEND_API_KEY` — full API access for the target domain.
- `CLOUDFLARE_TOKEN` — `Zone:Read`, `Zone:DNS:Edit` on the target zone,
  plus `Account:Cloudflare Tunnel:Edit` if you plan to run the blog
  stack (GHOST_URL set in `external_optional`).
- `CLOUDFLARE_TUNNEL_TOKEN` — runtime token for the blog tunnel. The
  wizard re-fetches this from the CF API when it creates the tunnel
  during `step_blog_setup`, but providing a valid one in the seed means
  recovery runs don't have to create a new tunnel from scratch.
- `TAILSCALE_API_KEY` — `tskey-api-*` reusable key. Used if the admin
  MacBook is not yet on the tailnet (the non-interactive path cannot
  drive the Tailscale browser flow and prefers to warn-and-continue, so
  this key is effectively only consumed if you extend the wizard later).
- `TELEGRAM_BOT_TOKEN` — from `@BotFather`.
- `TELEGRAM_USER_ID` — your numeric user id, from `@userinfobot`.

### `external_optional` — may be null

Setting any of these to `null` tells the wizard to skip the related
setup step entirely.

- `ICAL_ICLOUD` / `ICAL_GOOGLE` / `ICAL_M365` — public iCal URLs
  polled by vdirsyncer into Radicale. Any that are set get a
  calendar collection created via `MKCALENDAR`.
- `GHOST_URL` — if set, the blog stack (`docker-compose.blog.yml`)
  is deployed via Cloudflare Tunnel. If null, `step_blog_setup` is
  a no-op.
- `GHOST_BLOG_TITLE` / `GHOST_BLOG_DESCRIPTION` — if `GHOST_BLOG_MODE`
  is `manual` (or unset and `GHOST_BLOG_TITLE` is non-null, which
  implies manual), the wizard uses these literal values for the blog
  title and tagline. Otherwise these are populated by the wizard
  itself based on the mode.
- `GHOST_BLOG_MODE` — controls the `step_blog_setup` 3-way picker in
  non-interactive mode. Values:
  - `"auto"` — generate the title + tagline + welcome post body via
    the local LLM (reasoning model on port 11436). Requires the model
    to be running by the time `step_blog_setup` runs, which it will be
    on a fresh install (mlx-lm starts in step 14, blog setup is step 20).
  - `"manual"` — use the literal `GHOST_BLOG_TITLE` and
    `GHOST_BLOG_DESCRIPTION` you supplied above.
  - `"default"` — title is the agent name, tagline is empty.
  - `null` / unset — implicitly `"manual"` if `GHOST_BLOG_TITLE` is
    set, otherwise `"default"`.

### `internal_generated` — locally-scoped secrets

Each field may be `null` (the wizard mints a value) or a non-null
string (the wizard uses it verbatim — this is how you recover an
existing install without rotating every local secret).

| Field                      | Generator                          | Format                                  |
|----------------------------|------------------------------------|-----------------------------------------|
| `OPENCLAW_GATEWAY_TOKEN`   | `secrets.token_hex(32)`            | 64 hex chars (matches `openssl rand -hex 32`) |
| `SEARXNG_SECRET`           | `secrets.token_hex(32)`            | 64 hex chars                            |
| `RADICALE_PASSWORD`        | `secrets.token_urlsafe(24)`        | ~32-char URL-safe base64, no padding    |
| `RADICALE_HEALTH_PASSWORD` | `secrets.token_urlsafe(24)`        | ~32-char URL-safe base64                |
| `RESTIC_PASSWORD`          | `secrets.token_urlsafe(32)`        | ~43-char URL-safe base64                |
| `GHOST_ADMIN_API_KEY`      | **not generated**                  | Minted by Ghost on first boot. Leave null; `scripts/ghost-setup.sh` writes it to `secrets.env` after the blog stack comes up. |

The entropy source for every generator is `secrets.token_bytes`, which
wraps `os.urandom` — the same source `openssl rand` ultimately uses.

## Validation rules

`validate_seed()` runs every check in one pass and reports every
failure in the same error message, so you fix the whole seed in one
edit instead of one field per run. The checks:

1. `version == 1`.
2. All four sections present and are JSON objects.
3. Every `config` required field is a non-empty string.
4. Every `external_required` field is non-null and non-empty.
5. `TELEGRAM_BOT_TOKEN` matches the BotFather shape.
6. `TELEGRAM_USER_ID` is numeric.
7. `OWNER_EMAIL` and `ASSISTANT_EMAIL` contain `@`.
8. Every `internal_generated` field is present as a key (value may be null).

Providers' APIs get the final say — a syntactically-valid key that the
provider rejects still fails the relevant step and aborts the run.

## Worked example

First-time seed-driven install, producing fresh internal secrets:

```bash
# 1. Copy the example template
cp configs/seed.example.json ~/.yabby/seed.json
chmod 600 ~/.yabby/seed.json

# 2. Edit in your real DOMAIN / EMAIL / tokens. Leave every
#    internal_generated field as null.
$EDITOR ~/.yabby/seed.json

# 3. Dry run — check the seed parses and validate the summary.
uv run scripts/wizard.py --seed ~/.yabby/seed.json --dry-run

# 4. For real. --force nukes any leftover wizard-state.json from a
#    previous interactive run so we start clean.
export YABBY_MINI_FQDN=claw.your-tailnet.ts.net
export YABBY_MINI_USER=dave
uv run scripts/wizard.py --seed ~/.yabby/seed.json --force
```

At the end you should see:

```
Non-interactive setup complete: 22/22 steps, 5 generated secrets,
  3 skipped optional fields.
```

The 5 generated secrets are the non-Ghost `internal_generated` fields.
The 3 skipped optional fields are the three `ICAL_*` URLs you left
null. `GHOST_URL` is set so the blog stack came up.

## Rotation

To rotate every local secret while keeping all external keys the same,
null out the `internal_generated` section and re-run with `--force`:

```bash
# 1. Make a rotation-specific seed from your canonical one
cp ~/.yabby/seed.json /tmp/rotate-seed.json

# 2. Null out every internal_generated field
jq '.internal_generated |= map_values(null)' \
  ~/.yabby/seed.json > /tmp/rotate-seed.json
chmod 600 /tmp/rotate-seed.json

# 3. Stop the stack, re-run, start it back up. --force means the
#    wizard will revisit every step, re-mint every null secret, and
#    rewrite secrets.env.
scripts/stop.sh
uv run scripts/wizard.py --seed /tmp/rotate-seed.json --force
scripts/start.sh

# 4. Clean up the rotation seed
shred -u /tmp/rotate-seed.json
```

Every external API key survives the rotation untouched. The new
`OPENCLAW_GATEWAY_TOKEN`, `SEARXNG_SECRET`, `RADICALE_PASSWORD`,
`RADICALE_HEALTH_PASSWORD`, and `RESTIC_PASSWORD` all take effect on
the next stack start.

> **Note on Restic:** rotating `RESTIC_PASSWORD` breaks access to the
> existing backup repo. Either `restic key add` the new password first
> and `restic key remove` the old one after, or accept that the repo
> starts fresh. This is a restic property, not an yabby one.

## Security notes

- **Mode 0600.** The seed file contains every API key for the install.
  `chmod 600` it immediately after writing, same as `secrets.env`.
- **Never commit it.** `.gitignore` excludes `seed.json` (the example
  `configs/seed.example.json` is explicitly allowed). If you keep it
  under `~/.yabby/`, the directory is already outside the repo.
- **No shared filesystems.** Don't put the seed on iCloud Drive,
  Dropbox, or any sync target — FileVault protects it at rest on the
  local disk, cloud sync typically does not.
- **No `bash -x` anywhere near it.** If you need to debug the wizard,
  `print`-debug the Python code, not the shell. Tracing a script that
  sources `secrets.env` dumps every key into the terminal.
- **Rotate after exposure.** If the seed file leaks — or you even
  suspect it has — rotate every external key at its provider first,
  then regenerate the `internal_generated` fields per the rotation
  recipe above. The file's blast radius is the entire stack.

## Cross-references

- `configs/seed.example.json` — the canonical placeholder template.
- `scripts/wizard.py` — the `load_seed` / `validate_seed` /
  `apply_seed_secrets` / `_run_non_interactive` functions are the
  reference implementation.
- `SECURITY.md` — wider secrets handling policy.
