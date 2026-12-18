#!/bin/bash
set -euo pipefail

project="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)"
case "${1:-lint}" in
  lint) options=(lint --strict) ;;
  format) options=(format --in-place) ;;
  *) printf 'Usage: bash agentvm/swift-style.sh [lint|format]\n' >&2; exit 2 ;;
esac

if command -v xcrun >/dev/null 2>&1; then
  formatter=(xcrun swift-format)
elif command -v swift-format >/dev/null 2>&1; then
  formatter=(swift-format)
else
  printf 'Install a Swift toolchain that includes swift-format.\n' >&2
  exit 1
fi

exec "${formatter[@]}" "${options[@]}" --configuration "$project/.swift-format" --recursive \
  "$project/Manager" "$project/MacProofTests" "$project/Guest" "$project/GuestHost" \
  "$project/GuestSupport" "$project/GuestProofTests"
