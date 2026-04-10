# OpenDeclawed Brewfile — server/headless Mac
# Install: brew bundle --no-lock --file=Brewfile

# ── Container runtime ────────────────────────────────────────
cask "orbstack"                     # Docker runtime for macOS

# ── AI / LLM ─────────────────────────────────────────────────
# Inference backend: mlx-vlm.server (sibling of mlx-lm, adds --kv-bits /
# --kv-quant-scheme turboquant flags the text-only server is missing).
# Installed via `uv tool install mlx-vlm` (unpinned) in install.sh — NOT via
# brew. Gemma 4 26B-A4B is the chosen model; pulled by the wizard during
# setup. See tests/skill-bench/RECOMMENDATION-2026-04-10.md for the full
# story of the ollama -> mlx-vlm migration.

# ── Network & remote access ──────────────────────────────────
brew "tailscale"                    # Mesh VPN + exit node (formula = CLI daemon, headless-friendly)
brew "mtr"                          # Network diagnostics
brew "wget"                         # File retrieval
brew "httpie"                       # HTTP client

# ── Shell & terminal ─────────────────────────────────────────
# Bash 5+ is REQUIRED. Several OpenDeclawed scripts use heredocs inside
# $(...) command substitution and associative arrays, both of which are
# broken in macOS-shipped bash 3.2. All scripts use `#!/usr/bin/env bash`
# so they'll pick up the brew bash as long as /opt/homebrew/bin is
# ahead of /bin on PATH — which install-launchd.sh enforces for launchd.
brew "bash"                         # Modern bash (macOS ships bash 3.2 which breaks heredocs)
brew "atuin"                        # Smart shell history
brew "fzf"                          # Fuzzy finder
brew "starship"                     # Minimal prompt (replaces oh-my-posh for server)
brew "tmux"                         # Terminal multiplexer
brew "zoxide"                       # Smarter cd
brew "zsh-completions"              # Additional zsh completions
brew "zsh-fast-syntax-highlighting" # Zsh syntax highlighting

# ── Modern CLI replacements ──────────────────────────────────
brew "bat"                          # cat with syntax highlighting
brew "btop"                         # Resource monitor
brew "dust"                         # Intuitive du
brew "eza"                          # Modern ls
brew "fd"                           # Modern find
brew "ripgrep"                      # Modern grep
brew "jq"                           # JSON processor
brew "yq"                           # YAML processor
brew "glow"                         # Markdown renderer
brew "watch"                        # Periodic command execution
brew "tree"                         # Directory tree

# ── Git ──────────────────────────────────────────────────────
brew "git"                          # Version control
brew "gh"                           # GitHub CLI
brew "git-delta"                    # Better diffs
brew "lazygit"                      # Terminal UI for git

# ── Languages & runtimes ─────────────────────────────────────
brew "mise"                         # Runtime manager (Node, Python — replaces nvm)
brew "neovim"                       # Editor
brew "uv"                           # Fast Python package manager

# ── Backup ───────────────────────────────────────────────────
brew "restic"                       # Snapshot-based backup

# ── Security ─────────────────────────────────────────────────
brew "grype"                        # Container image vulnerability scanner
brew "trufflehog"                   # Secret scanning
brew "gnupg"                        # GPG

# ── DNS / networking utilities ───────────────────────────────
brew "bind"                         # dig, for DNS verification in wizard
brew "nmap"                         # Network scanning (health checks)
brew "cloudflared"                  # Cloudflare Tunnel CLI (blog tunnel setup)
