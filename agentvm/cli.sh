#!/bin/bash
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: agentctl vm <command> [options]

  create --ipsw FILE [--name NAME] [--disk-gib GiB] [--cpu CORES] [--memory-gib GiB]
                     [--network connected|disconnected]
                     [--guest-user NAME --password-stdin [--guest-full-name NAME] [--enable-ssh|--install-guest]]
  create --base BASE [--name NAME] [--cpu CORES] [--memory-gib GiB]
                     [--network connected|disconnected] [--exec enabled|disabled]
  list
  base save --vm NAME --name BASE
  base list
  base test --name BASE [--status|--check-again|--console|--stop|--discard]
  start --name NAME [--headless] [--no-network] [--password-stdin]
                    [--allow-exec|--no-exec] [--wait-for-guest [--guest-timeout SECONDS]]
  exec --name NAME [--tty] -- COMMAND [ARGUMENT ...]
  exec --name NAME --tty
  status --name NAME
  stop --name NAME
  console --name NAME

Set AGENTVM_STATE_DIR to select a library, or AGENTVM_RUNNER to select a built AgentVM executable.
--install-guest enables automatic sign-in and opens AgentVM-Guest at login. SSH is temporary.
EOF
}

case "${1:-}" in
  -h|--help|help|"") usage; exit ;;
  create|list|base|start|status|stop|console|exec)
    case "${2:-}" in -h|--help) usage; exit ;; esac ;;
  *) printf 'AgentVM: Unknown command %s. See agentctl vm --help.\n' "$1" >&2; exit 1 ;;
esac

if [ "$(uname -s)" != Darwin ] || [ "$(uname -m)" != arm64 ]; then
  printf 'AgentVM: VM commands require an Apple silicon Mac.\n' >&2
  exit 1
fi

directory="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)"
runner="${AGENTVM_RUNNER:-$directory/.build/Build/Products/Debug/AgentVM.app/Contents/MacOS/AgentVM}"
if [ ! -x "$runner" ]; then
  printf 'AgentVM: Build the AgentVM scheme in Xcode or set AGENTVM_RUNNER.\n' >&2
  exit 1
fi

exec "$runner" --command "$@"
