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
  manager
  base save --vm NAME --name BASE
  base list
  base test --name BASE [--status|--check-again|--console|--stop|--discard]
  start --name NAME [--headless] [--no-network] [--password-stdin]
                    [--no-guest-update]
                    [--allow-exec|--no-exec] [--wait-for-guest [--guest-timeout SECONDS]]
  exec --name NAME [--tty] -- COMMAND [ARGUMENT ...]
  exec --name NAME --tty
  codex --name NAME --online [--tty] [--model SLUG] [-- CODEX ARGUMENTS]
  codex --name NAME --online --serve
  codex --name NAME --disable-relay
  status --name NAME [--details]
  share add --name NAME --folder PATH [--share-name NAME] [--read-write] [--this-boot]
  share list --name NAME
  share verify --name NAME --share-name NAME --file RELATIVE_PATH
  share disconnect --name NAME --share-name NAME --confirm
  share reconnect --name NAME --share-name NAME --confirm
  share remove --name NAME --share-name NAME [--confirm]
  xcode-mcp --name NAME --approval ordinary
  xcode-mcp --name NAME --approval all-agents --confirm-all-agents
  stop --name NAME [--wait]
  console --name NAME
  chatgpt sign-in [--add|ID]
  chatgpt sign-in ID --consent
  chatgpt status | accounts | models
  chatgpt use ID | sign-out [ID]

Set AGENTVM_STATE_DIR to select a library, or AGENTVM_RUNNER to select a built AgentVM executable.
--install-guest enables automatic sign-in and opens AgentVM-Guest at login. SSH is temporary.
--no-guest-update skips automatic Guest replacement for this startup.
Shares are saved and read-only by default. --this-boot requires a running VM.
Live disconnect and removal drop the mapping immediately. Save and close files first.
Open writes may fail. Mac files stay in place. Use --confirm for live changes.
Sharing does not enable Guest Commands.
share verify requires enabled Guest Commands and compares one saved file up to 16 MiB.
With --approval all-agents, every agent in the guest can open projects without
client or workspace approval, including projects in writable shared folders.
This guest-wide Xcode policy can persist after restart. Check each clone separately.
EOF
}

case "${1:-}" in
  -h|--help|help|"") usage; exit ;;
  create|list|manager|base|start|status|stop|console|exec|chatgpt|codex|xcode-mcp|share)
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
