#!/usr/bin/env bash
# bootstrap.sh — DEPRECATED. Use install.sh instead.
#
# bootstrap.sh and install.sh have been merged into a single install.sh
# that runs entirely on the Mac Mini (no separate MacBook step).
#
# Old command (bootstrap.sh):
#   curl -fsSL https://getyabby.com/bootstrap.sh | bash
#
# New command (install.sh):
#   curl -fsSL https://getyabby.com/install.sh | bash
#
set -euo pipefail

RED='\033[0;31m'; YELLOW='\033[1;33m'; CYAN='\033[0;36m'; BOLD='\033[1m'; RESET='\033[0m'

printf "\n${YELLOW}${BOLD}bootstrap.sh is deprecated.${RESET}\n\n"
printf "bootstrap.sh and install.sh have been merged into a single script.\n"
printf "Run this instead:\n\n"
printf "  ${CYAN}${BOLD}curl -fsSL https://getyabby.com/install.sh | bash${RESET}\n\n"
printf "install.sh does everything in one pass on the Mac Mini — no separate\n"
printf "MacBook step required. When the wizard finishes it emails you\n"
printf "instructions for connecting from any of your devices.\n\n"

# If we're running from a local clone (not curl|bash), forward to install.sh
# in the same directory so the user doesn't have to change their workflow.
SCRIPT_DIR=""
if [[ -n "${BASH_SOURCE[0]:-}" && "${BASH_SOURCE[0]}" != "-" ]]; then
  SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd 2>/dev/null)" || SCRIPT_DIR=""
fi

if [[ -n "$SCRIPT_DIR" && -f "${SCRIPT_DIR}/install.sh" ]]; then
  printf "Found local install.sh — launching it now...\n\n"
  exec bash "${SCRIPT_DIR}/install.sh" "$@"
fi

printf "${RED}Please download and run install.sh directly.${RESET}\n"
exit 1
