# Thanks

yabby is ~300 lines of wizard code, ~2000 lines of bash, a
handful of Docker Compose files, and a lot of careful configuration.
Everything else — the parts that do the actual work — was written by
other people, for free, and given away under licences that let us
glue it together into something useful.

This file is where we say thank you, link to their projects, and
encourage anyone using yabby to do the same.

---

## The runtime stack

These are the services that run on your Mac when yabby is up.
Every one of them is doing heavy lifting that we don't have to.

### Agent runtime

| Project | What it does here | License | Thanks to |
|---|---|---|---|
| **[OpenClaw](https://github.com/openclaw/openclaw)** | The AI agent gateway — Telegram delivery, tool dispatch, session management, prompt prefix caching, scheduled cron turns, and the egress API that the rest of the stack talks to. yabby is essentially the installer that puts OpenClaw in the right environment. | See project | [Peter Steinberger](https://github.com/petersteinerberger) and [the OpenClaw community](https://github.com/openclaw) |

### Inference

| Project | What it does here | License | Thanks to |
|---|---|---|---|
| **[mlx-lm](https://github.com/ml-explore/mlx-lm)** | Native Apple Silicon LLM inference server. Runs both the tool model (Qwen3-8B, port 11435) and reasoning model (Qwen3.5-9B, port 11436). Built-in prompt prefix caching, 12 tool-call parsers, concurrent decode. We carry one local patch adding the `--kv-bits` CLI flag to the server (~30 lines). | MIT | [Apple ML Research](https://github.com/ml-explore) |
| **[MLX](https://github.com/ml-explore/mlx)** | The core array framework on which mlx-lm stands. Metal-backed tensor ops, unified-memory aware, MoE-friendly. | MIT | [Apple ML Research](https://github.com/ml-explore) |
| **[Qwen3-8B](https://huggingface.co/Qwen/Qwen3-8B)** | Tool-calling model (port 11435). 86% tool-call accuracy, 4.3 GB at 4-bit. The model that handles agent cron turns and structured tool dispatch. | Apache-2.0 | [Qwen Team, Alibaba Group](https://github.com/QwenLM) |
| **[Qwen3.5-9B](https://huggingface.co/Qwen/Qwen3.5-9B)** | Reasoning model (port 11436). Better long-form generation for blog, digest, and wiki tasks, 5.6 GB at 4-bit. | Apache-2.0 | [Qwen Team, Alibaba Group](https://github.com/QwenLM) |

Upstream PR drafts we've filed or are carrying live at
[`docs/upstream-prs/`](docs/upstream-prs/). When they merge we'll retire
the local patches.

### Mail, calendar, search, DNS

| Project | What it does here | License | Thanks to |
|---|---|---|---|
| **[Radicale](https://github.com/Kozea/Radicale)** | Local CalDAV server. Plain `.ics` files on disk, bcrypt auth, `owner_only` rights. Trivially backed up by restic. | GPL-3.0 | [Kozea](https://github.com/Kozea) |
| **[SearXNG](https://github.com/searxng/searxng)** | Private metasearch. DuckDuckGo + Brave + Startpage + Mojeek, Google/Bing off by default. One worker, JSON API. | AGPL-3.0 | The [SearXNG team](https://github.com/searxng/searxng/graphs/contributors) |
| **[Blocky](https://github.com/0xERR0R/blocky)** | DNS firewall with denylist/allowlist enforcement, caching, and upstream resolver pinning. The reason `iptables` alone isn't our whole egress story. | Apache-2.0 | [@0xERR0R](https://github.com/0xERR0R) |
| **[Dozzle](https://github.com/amir20/dozzle)** | Docker log viewer. Bound to loopback and exposed via `tailscale serve` — your containers' logs follow you on your phone. | MIT | [@amir20](https://github.com/amir20) |
| **[Ghost](https://github.com/TryGhost/Ghost)** | Blog CMS behind the optional Cloudflare Tunnel. Headless-setup provisioning via its Admin API. | MIT | [Ghost Foundation](https://ghost.org/about/) |
| **[vdirsyncer](https://github.com/pimutils/vdirsyncer)** | Pulls upstream iCloud / Google / M365 iCal URLs into Radicale. Read-only, no OAuth, no scraped passwords. | BSD-3-Clause | [pimutils](https://github.com/pimutils) |

### Network + system

| Project | What it does here | License | Thanks to |
|---|---|---|---|
| **[Tailscale](https://github.com/tailscale/tailscale)** | Mesh VPN + optional exit node. Replaced Caddy + TLS + auth-at-the-edge with one WireGuard-shaped answer. | BSD-3-Clause | [Tailscale Inc.](https://tailscale.com/) — the free plan covers everything a personal install needs |
| **[cloudflared](https://github.com/cloudflare/cloudflared)** | Runs the blog tunnel so the Ghost container can serve a public HTTPS endpoint without a single inbound port. | Apache-2.0 | [Cloudflare](https://github.com/cloudflare) |
| **[restic](https://github.com/restic/restic)** | Encrypted, deduplicated hourly backups. Snapshot-based, content-addressed, a pleasure to restore from. | BSD-2-Clause | [@fd0](https://github.com/fd0) and [the restic team](https://github.com/restic/restic/graphs/contributors) |
| **[OrbStack](https://orbstack.dev/)** | Docker runtime on macOS. Not open source, but it's the only Docker-on-Mac path that doesn't actively fight you, and the company deserves a shout-out. | Proprietary | [The OrbStack team](https://orbstack.dev/about) |

---

## Libraries under the wizard

The Python bits of yabby (`scripts/wizard.py`,
`scripts/news-digest.sh` embedded Python, various shell-embedded
python3 blocks) lean on:

| Project | What | License | Thanks to |
|---|---|---|---|
| **[Rich](https://github.com/Textualize/rich)** | Every piece of pretty terminal output in the wizard — tables, panels, progress bars, the lot. | MIT | [Textualize](https://github.com/Textualize) / [@willmcgugan](https://github.com/willmcgugan) |
| **[HTTPX](https://github.com/encode/httpx)** | HTTP client for the wizard's Cloudflare, Resend, Telegram, and mlx-lm calls. | BSD-3-Clause | [Encode](https://github.com/encode) / [@tomchristie](https://github.com/tomchristie) |
| **[Jinja2](https://github.com/pallets/jinja)** | Template rendering for generated configs. | BSD-3-Clause | [Pallets](https://palletsprojects.com/) / [@mitsuhiko](https://github.com/mitsuhiko) |
| **[Transformers](https://github.com/huggingface/transformers)** *(guard extras)* | Loads the ProtectAI DeBERTa-v3 prompt-injection classifier. | Apache-2.0 | [Hugging Face](https://huggingface.co/) |
| **[PyTorch](https://github.com/pytorch/pytorch)** *(guard extras)* | The tensor backend DeBERTa runs on. | BSD-3-Clause (modified) | [The PyTorch Foundation](https://pytorch.org/foundation) |
| **[SentencePiece](https://github.com/google/sentencepiece)** *(guard extras)* | Tokenizer for DeBERTa. | Apache-2.0 | SentencePiece contributors |
| **[pytest](https://github.com/pytest-dev/pytest)** *(dev)* | Runs the unit test suite under `tests/`. | MIT | [pytest-dev](https://github.com/pytest-dev) |

---

## Tools of the trade

These are the CLI tools that the installer expects on your PATH,
mostly installed via the `Brewfile`. Most of us use them daily; this
project would be unrecognisable without them.

| Project | What | License |
|---|---|---|
| **[uv](https://github.com/astral-sh/uv)** | Fast Python package + environment manager. The reason installs are seconds, not minutes. | Apache-2.0 / MIT |
| **[ripgrep](https://github.com/BurntSushi/ripgrep)** | Fast recursive grep. Used by scripts, pre-commit hooks, and probably your brain. | MIT / Unlicense |
| **[jq](https://github.com/jqlang/jq)** | JSON wrangling from bash. Used in roughly every script. | BSD-3-Clause |
| **[yq](https://github.com/mikefarah/yq)** | Same idea, YAML. Used for compose manipulation. | MIT |
| **[gh](https://github.com/cli/cli)** | GitHub CLI. Used by `scripts/update.sh` to watch upstream PR drift. | MIT |
| **[fzf](https://github.com/junegunn/fzf)** | Fuzzy finder that the restore script uses to pick snapshots. | MIT |
| **[Homebrew](https://brew.sh/)** | Package manager everything else is installed through. | BSD-2-Clause |
| **[TruffleHog](https://github.com/trufflesecurity/trufflehog)** *(dev)* | Verified-secret scanner on every pre-commit and every push. Catches the mistakes the regexes miss. | AGPL-3.0 |
| **[pre-commit](https://github.com/pre-commit/pre-commit)** *(dev)* | Runs the hook chain locally before anything reaches CI. | MIT |
| **[shellcheck](https://github.com/koalaman/shellcheck)** *(dev)* | Catches bash foot-guns statically. | GPL-3.0 |

---

## Individuals worth naming

Some projects are big enough to be "teams" in the abstract; others
have a single person who stayed up late for years so the rest of us
could have the thing. Both deserve thanks, but the solo-maintainer
case is worth calling out:

- **[@Blaizzy](https://github.com/Blaizzy)** — mlx-vlm. The project
  that originally made yabby viable on 24 GB Apple Silicon by
  exposing KV cache quantization flags before mlx-lm did. We
  migrated to mlx-lm in v0.8.0, but mlx-vlm was the bridge that
  got us off Ollama.
- **[@0xERR0R](https://github.com/0xERR0R)** — Blocky. Calm,
  responsive, opinionated in the right places.
- **[@willmcgugan](https://github.com/willmcgugan)** and Textualize —
  Rich has made every terminal tool I've written since 2020 look ten
  times better with zero effort on my part.
- **[@BurntSushi](https://github.com/BurntSushi)** — ripgrep and a
  long tail of other Rust tools that make Unix feel modern.
- **[The Astral team](https://astral.sh/)** — uv and ruff. Python
  tooling that finally feels fast.
- **[Apple ML Research](https://github.com/ml-explore)** — MLX and
  mlx-lm. The framework, not the model. Explicitly not crediting
  model weights here per the project's stance on big-tech AI
  attribution; MLX itself is a genuine gift.
- **[Peter Steinberger](https://github.com/petersteinerberger)** — OpenClaw. Turned "personal AI agent" from
  marketing-speak into an actual open-source project that doesn't require
  a PhD and a cloud provider account.

---

## License notes on copyleft services

yabby's own code is MIT-licensed. We deploy several services
under stronger licences (AGPL-3.0 for SearXNG and TruffleHog, GPL-3.0
for Radicale, GPL-2.0/GPL-3.0 for some CLI tools like `bash`, `git`,
`gnupg`). This is legal and compatible for one reason:

**yabby does not modify, link to, or redistribute the source of
these projects.** We ship configuration files, install scripts, and a
wizard that pulls pre-built upstream container images and binaries.
Each service runs as an independent network process in its own
container, talking to yabby over HTTP / DNS / the filesystem.

Under both the GPL's "mere aggregation" exception and AGPL's scope
(which applies to *modified* network services), this is aggregation,
not derivation. If you modify SearXNG, Radicale, or TruffleHog
yourself, *their* licences apply to your modifications — not to the
MIT-licensed yabby glue code that happens to deploy them.

This is the same model [Yunohost](https://yunohost.org/),
[Sandstorm](https://sandstorm.io/), and
[Start9 (StartOS)](https://start9.com/) operate under, and it's well
established. We are not lawyers; if you're about to distribute
pre-built images or customized forks of the services, check with one.

---

## Model licensing

The default models (Qwen3-8B and Qwen3.5-9B) are Apache-2.0 licensed —
no click-through, no use restrictions. yabby does not redistribute model
weights; they are downloaded at runtime from Hugging Face by mlx-lm.
For swap-in instructions and hardware caveats, see
[`docs/MODELS.md`](docs/MODELS.md).

---

## Did we miss you?

If you maintain an yabby dependency that isn't credited here,
open an issue or PR. Attribution is a living file.
