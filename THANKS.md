# Thanks

OpenDeclawed is ~300 lines of wizard code, ~2000 lines of bash, a
handful of Docker Compose files, and a lot of careful configuration.
Everything else — the parts that do the actual work — was written by
other people, for free, and given away under licences that let us
glue it together into something useful.

This file is where we say thank you, link to their projects, and
encourage anyone using OpenDeclawed to do the same.

---

## The runtime stack

These are the services that run on your Mac when OpenDeclawed is up.
Every one of them is doing heavy lifting that we don't have to.

### Inference

| Project | What it does here | License | Thanks to |
|---|---|---|---|
| **[mlx-vlm](https://github.com/Blaizzy/mlx-vlm)** | Native Apple Silicon LLM inference server. Exposes `--kv-bits` / `--kv-quant-scheme` on the server CLI (mlx-lm's server doesn't), which is the entire reason the 26B model fits in 24 GB of wired memory. We vendor two local patches against it and carry PRs upstream. | MIT | [@Blaizzy](https://github.com/Blaizzy) and contributors |
| **[mlx-lm](https://github.com/ml-explore/mlx-lm)** | The underlying Apple MLX language-model library. We carry one local fix for an empty-match edge case in the Gemma 4 tool-call parser, tracked upstream as [#1142](https://github.com/ml-explore/mlx-lm/pull/1142). | MIT | [Apple ML Research](https://github.com/ml-explore) — distinct from the model vendor, thank you for the framework |
| **[MLX](https://github.com/ml-explore/mlx)** | The core array framework on which mlx-lm and mlx-vlm stand. Metal-backed tensor ops, unified-memory aware, MoE-friendly. | MIT | [Apple ML Research](https://github.com/ml-explore) |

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

The Python bits of OpenDeclawed (`scripts/wizard.py`,
`scripts/news-digest.sh` embedded Python, various shell-embedded
python3 blocks) lean on:

| Project | What | License | Thanks to |
|---|---|---|---|
| **[Rich](https://github.com/Textualize/rich)** | Every piece of pretty terminal output in the wizard — tables, panels, progress bars, the lot. | MIT | [Textualize](https://github.com/Textualize) / [@willmcgugan](https://github.com/willmcgugan) |
| **[HTTPX](https://github.com/encode/httpx)** | HTTP client for the wizard's Cloudflare, Resend, Telegram, and mlx-vlm calls. | BSD-3-Clause | [Encode](https://github.com/encode) / [@tomchristie](https://github.com/tomchristie) |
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
  whose existence keeps OpenDeclawed viable on 24 GB Apple Silicon.
  His PR [#995](https://github.com/Blaizzy/mlx-vlm/pull/995) is the
  reason our warm agent turns are ~24× faster than our cold ones.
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
  the Gemma weights here per the project's stance on big-tech AI
  attribution; MLX itself is a genuine gift.

---

## License notes on copyleft services

OpenDeclawed's own code is MIT-licensed. We deploy several services
under stronger licences (AGPL-3.0 for SearXNG and TruffleHog, GPL-3.0
for Radicale, GPL-2.0/GPL-3.0 for some CLI tools like `bash`, `git`,
`gnupg`). This is legal and compatible for one reason:

**OpenDeclawed does not modify, link to, or redistribute the source of
these projects.** We ship configuration files, install scripts, and a
wizard that pulls pre-built upstream container images and binaries.
Each service runs as an independent network process in its own
container, talking to OpenDeclawed over HTTP / DNS / the filesystem.

Under both the GPL's "mere aggregation" exception and AGPL's scope
(which applies to *modified* network services), this is aggregation,
not derivation. If you modify SearXNG, Radicale, or TruffleHog
yourself, *their* licences apply to your modifications — not to the
MIT-licensed OpenDeclawed glue code that happens to deploy them.

This is the same model [Yunohost](https://yunohost.org/),
[Sandstorm](https://sandstorm.io/), and
[Start9 (StartOS)](https://start9.com/) operate under, and it's well
established. We are not lawyers; if you're about to distribute
pre-built images or customized forks of the services, check with one.

---

## Not thanked here, deliberately

This project depends on specific AI models and agent frameworks
maintained by large commercial research labs. Those vendors don't
need our thanks — they are doing fine, their marketing departments
have budgets, and the reason OpenDeclawed exists at all is to route
around them. If you're reading this to figure out whose inference
weights we load, the wizard prints them. That's enough.

That said: **legal and operational transparency is not optional**.
The default model (Gemma 4 from Google) ships with its own Terms of
Use and a Prohibited Use Policy that you, the operator running
OpenDeclawed on your own hardware, must accept. The agent runtime
(OpenClaw) has its own license. OpenDeclawed does not redistribute
either of these — we configure them, and you load them at runtime
from upstream registries.

For the licensing terms, swap-in instructions, hardware caveats,
and the deliberate-non-thanks reasoning, see
[`docs/MODELS.md`](docs/MODELS.md). That page exists so the
"acknowledge the license to anyone you distribute the model to"
clause in upstream terms is satisfied without putting Google or
OpenAI on a friendly thank-you page next to the open-source
maintainers we actually want to celebrate.

---

## Did we miss you?

If you maintain an OpenDeclawed dependency that isn't credited here,
open an issue or PR. Attribution is a living file.
