################################################################
# OpenDeclawed server zshrc — headless Mac Mini, SSH-first
# Based on user dotfiles, adapted for server (no oh-my-posh,
# no bun, no NVM; uses starship + mise instead).
################################################################

############################
# Homebrew & base paths
############################
if command -v brew &>/dev/null; then
  export BREW_PREFIX="$(brew --prefix)"
  export PATH="$BREW_PREFIX/bin:$BREW_PREFIX/sbin:$PATH"
  fpath=(
    "$BREW_PREFIX/share/zsh/site-functions"
    "$BREW_PREFIX/share/zsh-completions"
    $fpath
  )
fi

fpath=("$HOME/.zsh/completions" $fpath)


############################
# zsh options
############################
setopt AUTO_CD
setopt AUTO_PUSHD
setopt PUSHD_IGNORE_DUPS
setopt EXTENDED_GLOB
setopt HIST_IGNORE_DUPS
setopt HIST_IGNORE_ALL_DUPS
setopt HIST_REDUCE_BLANKS
setopt SHARE_HISTORY

HISTSIZE=100000
SAVEHIST=100000
HISTFILE="$HOME/.zsh_history"


############################
# Completion system
############################
autoload -Uz compinit
if [[ -n ~/.zcompdump(#qN.mh+24) ]]; then
  compinit
else
  compinit -C
fi

unsetopt MENU_COMPLETE
unsetopt CORRECT
unsetopt CORRECT_ALL
setopt AUTO_MENU
setopt GLOB_DOTS
zstyle ':completion:*' menu select
zstyle ':completion:*' special-dirs false
zstyle ':completion:*' matcher-list '' \
  'm:{a-zA-Z}={A-Za-z}' \
  'm:{a-zA-Z-.}={A-Za-z-.}'


############################
# Atuin (smart history)
############################
if command -v atuin &>/dev/null; then
  eval "$(atuin init zsh)"
fi


############################
# Zoxide (smarter cd)
############################
if command -v zoxide &>/dev/null; then
  eval "$(zoxide init zsh)"
fi


############################
# fzf (fuzzy finder)
############################
export FZF_DEFAULT_OPTS=" \
  --color=bg+:#313244,bg:#1e1e2e,spinner:#f5e0dc,hl:#f38ba8 \
  --color=fg:#cdd6f4,header:#f38ba8,info:#cba6f7,pointer:#f5e0dc \
  --color=marker:#b4befe,fg+:#cdd6f4,prompt:#cba6f7,hl+:#f38ba8 \
  --color=selected-bg:#45475a \
  --multi"

if [ -n "$BREW_PREFIX" ] && [ -f "$BREW_PREFIX/share/fzf/shell/key-bindings.zsh" ]; then
  source "$BREW_PREFIX/share/fzf/shell/key-bindings.zsh"
fi


############################
# fzf-tab (fuzzy completion)
############################
if [ -f "$HOME/.zsh/plugins/fzf-tab/fzf-tab.plugin.zsh" ]; then
  source "$HOME/.zsh/plugins/fzf-tab/fzf-tab.plugin.zsh"
fi


############################
# mise (Node/Python runtime management)
# Replaces nvm — lazy activation for fast startup
############################
if command -v mise &>/dev/null; then
  eval "$(mise activate zsh)"
fi


############################
# Environment / colour settings
############################
export CLICOLOR=1
export LSCOLORS=exfxcxdxbxegedabagacad
export LESS='-RFX'
export PAGER='less'


############################
# Default editor: Neovim
############################
export EDITOR="nvim"
export VISUAL="nvim"
export MANPAGER="nvim +Man!"

if command -v nvim &>/dev/null; then
  alias vi='nvim'
  alias vim='nvim'
  alias view='nvim -R'
  alias v='nvim'
fi


############################
# Modern CLI tools & aliases
############################
if command -v bat &>/dev/null; then
  alias bat='bat --paging=auto --style=plain'
  alias cat='bat'
fi

if command -v rg &>/dev/null; then
  grep() {
    local args=()
    for arg in "$@"; do
      case "$arg" in
        -E) ;;
        -P) args+=(--pcre2) ;;
        *)  args+=("$arg") ;;
      esac
    done
    command rg "${args[@]}"
  }
fi

if command -v fd &>/dev/null; then
  alias f='fd'
fi

if command -v eza &>/dev/null; then
  alias ls='eza --group-directories-first --icons=auto'
  alias ll='eza -lah --group-directories-first --icons=auto'
  alias lt='eza -T --group-directories-first --icons=auto'
else
  alias ll='ls -lah'
fi

alias rm='rm -i'
alias mv='mv -i'
alias cp='cp -i'

alias ..='cd ..'
alias ...='cd ../..'
alias ....='cd ../../..'
alias c='clear'
alias h='history 25'
alias j='jobs -l'
alias path='echo $PATH | tr ":" "\n"'


############################
# Git helpers
############################
alias gs='git status -sb'
alias ga='git add'
alias gc='git commit'
alias gca='git commit --amend'
alias gp='git push'
alias gl='git log --oneline --graph --decorate'
alias gco='git checkout'
alias gb='git branch'
alias gd='git diff'


############################
# Docker Compose aliases
############################
alias dcu='docker compose up -d'
alias dcd='docker compose down'
alias dcs='docker compose ps'
alias dcl='docker compose logs'
alias dcf='docker compose logs -f'
alias dcr='docker compose restart'
alias dcb='docker compose build'
alias dcub='docker compose up -d --build'
alias dce='docker compose exec'


############################
# OpenDeclawed aliases
############################
# Override OPENDECLAWED_DIR in ~/.zshrc.local if installed elsewhere.
export OPENDECLAWED_DIR="${OPENDECLAWED_DIR:-$HOME/opendeclawed}"

alias od-start='bash "$OPENDECLAWED_DIR/scripts/start.sh"'
alias od-stop='bash "$OPENDECLAWED_DIR/scripts/stop.sh"'
alias od-health='bash "$OPENDECLAWED_DIR/scripts/health-check.sh"'
alias od-logs='docker compose --project-directory "$OPENDECLAWED_DIR" logs -f'
alias od-backup='bash "$OPENDECLAWED_DIR/scripts/backup.sh"'


############################
# Tailscale
############################
alias ts-status='tailscale status'
alias ts-ip='tailscale ip -4'


############################
# Prompt: starship (lightweight, SSH-friendly)
############################
if command -v starship &>/dev/null; then
  eval "$(starship init zsh)"
fi


############################
# Fast syntax highlighting (LAST)
############################
if [ -n "$BREW_PREFIX" ]; then
  FSH="$BREW_PREFIX/opt/zsh-fast-syntax-highlighting/share/zsh-fast-syntax-highlighting/fast-syntax-highlighting.plugin.zsh"
  if [ -f "$FSH" ]; then
    source "$FSH"
  fi
fi


############################
# Secrets & OpenDeclawed env
############################
# ~/.secrets: API keys and credentials (not tracked in git)
if [ -f "$HOME/.secrets" ]; then
  source "$HOME/.secrets"
fi

# ~/.opendeclawed/.env: OpenDeclawed runtime env (convenience — also
# injected into Docker via env_file in docker-compose.yml)
if [ -f "$HOME/.opendeclawed/.env" ]; then
  set -a
  source "$HOME/.opendeclawed/.env"
  set +a
fi


############################
# Machine-specific overrides
############################
if [ -f "$HOME/.zshrc.local" ]; then
  source "$HOME/.zshrc.local"
fi
