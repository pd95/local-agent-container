#!/bin/bash
set -euo pipefail

die() { printf 'Guest Xcode MCP: %s\n' "$*" >&2; exit 1; }
[[ $# -eq 1 || $# -eq 2 ]] || die 'Supply the Mac path and optionally the absolute Guest path of the proof share.'
[[ $(uname -s) == Darwin ]] || die 'Run this check on the Mac.'
repo="$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd -P)"
ctl="$repo/agentctl"
vm='AgentVM Proof — Guest Xcode MCP'
guest_share="${2:-/Volumes/My Shared Files/Guest Xcode MCP Proof}"
[[ $guest_share = /Volumes/My\ Shared\ Files/* ]] || die 'Use the My Shared Files path shown by vm share list.'
developer_dir='/Applications/Xcode.app/Contents/Developer'
share="$(CDPATH= cd -- "$1" && pwd -P)"

check_offline() {
  local vm_state
  vm_state="$("$ctl" vm status --name "$vm")"
  grep -Fxq 'Network: disconnected' <<<"$vm_state" || die 'The selected VM must be running offline.'
  grep -Fxq 'Guest commands: Ready' <<<"$vm_state" || die 'Wait for Guest commands to be ready.'
}

check_offline
proof="$(mktemp -d "$share/guest-xcode-container.XXXXXXXX")"
client=''
cleanup() {
  local result=$?
  if [[ -n "$client" ]]; then
    kill -TERM "$client" 2>/dev/null || true
    wait "$client" 2>/dev/null || true
  fi
  if [[ $result -ne 0 && -f "$proof/build.json" ]]; then
    jq -c '{buildResult,errors,message:(.message // "" | .[0:2000])}' "$proof/build.json" >&2 || true
  fi
  rm -rf -- "$proof"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
marker="$(/usr/bin/uuidgen)"
printf '%s' "$marker" >"$proof/host-marker"
guest_folder="$guest_share/${proof##*/}"
observed="$("$ctl" vm exec --name "$vm" -- /bin/cat "$guest_folder/host-marker" </dev/null)"
[[ "$observed" == "$marker" ]] || die 'The Mac and guest folders do not match.'
cp -R "$repo/agentvm/tests/fixtures/GuestXcodeMCP/." "$proof/"
definition="$(jq -cn --arg command "$ctl" --arg vm "$vm" --arg developer "$developer_dir" '
  {name:"guest-xcode",command:$command,shared:false,
   args:["vm","exec","--name",$vm,"--","/usr/bin/env","DEVELOPER_DIR="+$developer,"/usr/bin/xcrun","mcpbridge"],
   env_vars:(["AGENTVM_STATE_DIR","AGENTVM_RUNNER"] | map(select(env[.] != null)))}')"
printf 'Opening the proof console. Approve the guest workspace if prompted, then close the console.\n'
"$ctl" vm console --name "$vm" </dev/null
source_file=GuestXcodeMCPTests.swift
original="$repo/agentvm/tests/fixtures/GuestXcodeMCP/$source_file"
"$ctl" run --image agent-plain --temp --workdir "$proof" --mcp "$definition" --stdio \
  --cmd node --input-type=module - --container /workdir /workdir "$guest_folder/GuestXcodeMCP.xcodeproj" "$marker" \
  <"$repo/agentvm/tests/guest-xcode-mcp-proof.mjs" &
client=$!
deadline=$((SECONDS + 360))
while [[ ! -f "$proof/source-corrected.json" && $SECONDS -lt $deadline ]] && kill -0 "$client" 2>/dev/null; do
  sleep 0.2
done
if [[ -f "$proof/source-corrected.json" ]]; then
  # A container edit crosses two mounts. Wait for the actual guest bytes, not a fixed delay.
  if cmp -s "$original" "$proof/$source_file" &&
    "$ctl" vm exec --name "$vm" -- /bin/sh -ec '
      expected=$(/usr/bin/mktemp -t guest-xcode-source)
      trap '\''/bin/rm -f "$expected"'\'' EXIT
      /bin/cat >"$expected"
      for attempt in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
        /usr/bin/cmp -s "$expected" "$1" && exit 0
        /bin/sleep 1
      done
      exit 1
    ' proof "$guest_folder/$source_file" <"$original"
  then
    printf 'The corrected source matches on the Mac and in the guest.\n'
    : >"$proof/guest-verified"
  else
    printf 'The corrected source differs on the Mac or in the guest.\n' >&2
    /usr/bin/stat -f 'Mac modified %m, bytes %z' "$proof/$source_file" || true
    "$ctl" vm exec --name "$vm" -- /usr/bin/stat -f 'Guest modified %m, bytes %z' \
      "$guest_folder/$source_file" </dev/null || true
  fi
elif kill -0 "$client" 2>/dev/null; then
  die 'Timed out waiting for the container to correct the fixture.'
fi
result=0
wait "$client" || result=$?
client=''
[[ $result -eq 0 ]] || exit "$result"
check_offline
jq -e '.counts.passed == 1 and .results[0].state == "Passed"' "$proof/test-result.json" >/dev/null
printf 'Mac read the passing guest test result. Guest networking stayed disconnected.\n'
