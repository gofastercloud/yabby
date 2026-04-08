# Homebrew — must be first so subsequent PATH additions layer on top
eval "$(/opt/homebrew/bin/brew shellenv)"
export HOMEBREW_NO_ANALYTICS=1

# uv (Python package manager)
export PATH="$HOME/.local/bin:$PATH"

# mise shim path — ensures shims work in non-interactive contexts (cron, launchd, SSH exec)
export PATH="$HOME/.local/share/mise/shims:$PATH"

# OrbStack: NOT included here — server Mac has no display; OrbStack
# injects its own shell integration via /etc/zshenv on install.

if command -v mise &>/dev/null; then
  eval "$(mise activate zsh --shims)"
fi
