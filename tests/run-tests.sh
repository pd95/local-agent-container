#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
# shellcheck source=tests/testlib.sh
. "$SCRIPT_DIR/testlib.sh"

trap cleanup_and_report EXIT

usage() {
  cat <<'EOF'
Usage: ./tests/run-tests.sh [--tier smoke|full] [--filter TEXT] [--from TEXT]
       ./tests/run-tests.sh [TEXT]

Options:
  --tier TEXT    Run the smoke suite (default) or the full suite
  --filter TEXT  Run only tests whose function name or description contains TEXT
  --from TEXT    Run all tests starting at the first test whose function name or description contains TEXT

If a single positional TEXT argument is provided, it is treated like --filter TEXT.
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --tier)
      TEST_TIER="${2:-}"
      [ -n "$TEST_TIER" ] || fail "Missing value for --tier"
      shift 2
      ;;
    --filter)
      TEST_FILTER="${2:-}"
      [ -n "$TEST_FILTER" ] || fail "Missing value for --filter"
      shift 2
      ;;
    --from)
      TEST_START_FROM="${2:-}"
      [ -n "$TEST_START_FROM" ] || fail "Missing value for --from"
      shift 2
      ;;
    --help|-h)
      usage
      exit 0
      ;;
    --*)
      fail "Unknown option: $1"
      ;;
    *)
      if [ -n "$TEST_FILTER" ]; then
        fail "Unexpected positional argument: $1"
      fi
      TEST_FILTER="$1"
      shift
      ;;
  esac
done

RUNTIME_FIXTURE_NAME=""
RUNTIME_FIXTURE_WORKDIR=""
FEATURE_FIXTURE_NAME=""
FEATURE_FIXTURE_WORKDIR=""

ensure_runtime_fixture() {
  if [ -n "$RUNTIME_FIXTURE_NAME" ] && container_exists "$RUNTIME_FIXTURE_NAME"; then
    return 0
  fi

  RUNTIME_FIXTURE_NAME="$(unique_name runtime-fixture)"
  RUNTIME_FIXTURE_WORKDIR="$(new_workdir)"
  register_container_cleanup "$RUNTIME_FIXTURE_NAME"

  run_capture "$AGENTCTL" run --name "$RUNTIME_FIXTURE_NAME" --image agent-plain --workdir "$RUNTIME_FIXTURE_WORKDIR" --cmd true
  assert_status 0
}

ensure_runtime_fixture_running() {
  ensure_runtime_fixture

  if container_running "$RUNTIME_FIXTURE_NAME"; then
    return 0
  fi

  run_capture "$AGENTCTL" start --name "$RUNTIME_FIXTURE_NAME"
  assert_status 0
}

ensure_agent_plain_image() {
  if image_exists agent-plain; then
    return 0
  fi

  run_capture "$AGENTCTL" build --image agent-plain
  assert_status 0
}

ensure_agent_python_image() {
  if image_exists agent-python; then
    return 0
  fi

  run_capture "$AGENTCTL" build --image agent-python
  assert_status 0
}

ensure_feature_fixture() {
  if [ -n "$FEATURE_FIXTURE_NAME" ] && container_exists "$FEATURE_FIXTURE_NAME"; then
    return 0
  fi

  FEATURE_FIXTURE_NAME="$(unique_name feature-fixture)"
  FEATURE_FIXTURE_WORKDIR="$(new_workdir)"
  register_container_cleanup "$FEATURE_FIXTURE_NAME"

  run_capture "$AGENTCTL" run --name "$FEATURE_FIXTURE_NAME" --image agent-python --workdir "$FEATURE_FIXTURE_WORKDIR" --cmd true
  assert_status 0
}

test_tool_home_smoke_codex_external_home() {
  begin_test "tool-home smoke keeps Codex tools outside mounted home"

  local name
  local temp_root
  local home_mount
  local work_mount
  name="$(unique_name tool-home-smoke)"
  temp_root="$(mktemp -d "${TMPDIR:-/tmp}/agentctl tool home.XXXXXX")"
  register_dir_cleanup "$temp_root"
  home_mount="$temp_root/home"
  work_mount="$temp_root/workdir"
  mkdir -p "$home_mount" "$work_mount"
  printf 'host-marker\n' >"$home_mount/.agentctl-host-home-marker"
  register_container_cleanup "$name"

  ensure_agent_plain_image

  run_capture "$AGENTCTL" run \
    --name "$name" \
    --image agent-plain \
    --workdir "$work_mount" \
    --home "$home_mount" \
    --cmd true
  assert_status 0

  run_capture "$AGENTCTL" start --name "$name"
  assert_status 0

  run_capture "$AGENTCTL" exec --name "$name" --no-tty -- bash -lc '
set -euo pipefail

dump_diagnostics() {
  status=$?
  printf "\n--- tool-home diagnostics (exit %s) ---\n" "$status" >&2
  printf "PATH=%s\n" "$PATH" >&2 || true
  command -v codex >&2 || true
  command -v claude >&2 || true
  agent.sh runtime info codex >&2 || true
  agent.sh runtime info claude >&2 || true
  agent.sh system manifest >&2 || true
  find /home/coder -maxdepth 3 -print >&2 || true
  find /opt/agentctl -maxdepth 4 -print >&2 || true
  exit "$status"
}
trap dump_diagnostics ERR

test -f /home/coder/.agentctl-host-home-marker
grep -Fxq "host-marker" /home/coder/.agentctl-host-home-marker
printf "container-marker\n" >/home/coder/.agentctl-container-home-marker

assert_not_under_home() {
  case "$1" in
    /home/coder/*)
      printf "launcher resolved under mounted home: %s\n" "$1" >&2
      exit 1
      ;;
  esac
}

path_index() {
  needle="$1"
  printf "%s" "$PATH" | awk -v RS=: -v needle="$needle" '\''$0 == needle { print NR; found = 1; exit } END { if (!found) exit 1 }'\''
}

tools_idx="$(path_index /opt/agentctl/bin)"
local_idx="$(path_index /home/coder/.local/bin || true)"
if [ -n "$local_idx" ] && [ "$tools_idx" -ge "$local_idx" ]; then
  printf "/opt/agentctl/bin must precede /home/coder/.local/bin in PATH\n" >&2
  exit 1
fi

codex_info="$(agent.sh runtime info codex)"
printf "%s" "$codex_info" | jq -e \
  ".installed == true
  and (.command_path | startswith(\"/opt/agentctl/bin/\"))
  and ((.command_path | startswith(\"/home/coder/\")) | not)
  and .tools_home == \"/opt/agentctl\"
  and .tools_bin_dir == \"/opt/agentctl/bin\"
  and .runtime_tool_home == \"/opt/agentctl/codex\"" >/dev/null

codex_path="$(command -v codex)"
[ "$codex_path" = "/opt/agentctl/bin/codex" ] || {
  printf "expected codex at /opt/agentctl/bin/codex, got %s\n" "$codex_path" >&2
  exit 1
}
assert_not_under_home "$codex_path"
[ "$(readlink "$codex_path")" = "/opt/agentctl/codex/launcher/codex" ] || {
  printf "expected managed Codex launcher target, got %s\n" "$(readlink "$codex_path")" >&2
  exit 1
}
codex --version
case "$(cat /opt/agentctl/codex/launcher/bwrap-mode)" in
  system|bundled) ;;
  *) printf "invalid managed Codex bwrap mode\n" >&2; exit 1 ;;
esac

codex sandbox /bin/true
CODEX_HOME=/home/coder/.codex codex app-server --help >/tmp/codex-app-server-help.txt
agent.sh runtime update codex
codex_after_update="$(command -v codex)"
assert_not_under_home "$codex_after_update"
[ "$codex_after_update" = "/opt/agentctl/bin/codex" ]
[ "$(readlink "$codex_after_update")" = "/opt/agentctl/codex/launcher/codex" ]
codex sandbox /bin/true

test ! -e /home/coder/.codex/packages

manifest="$(agent.sh system manifest)"
printf "%s" "$manifest" | jq -e \
  ".tools_home == \"/opt/agentctl\"
  and .tools_bin_dir == \"/opt/agentctl/bin\"
  and (.installed_runtimes | index(\"codex\") != null)" >/dev/null

state_tar=/tmp/agentctl-state.tar
mkdir -p /home/coder/.codex/packages/standalone/current/bin
printf "stale-package\n" >/home/coder/.codex/packages/standalone/current/bin/codex
printf "{\"refresh_token\":\"dummy\"}\n" >/home/coder/.codex/auth.json
bash /usr/local/bin/agent.sh state export >"$state_tar"
if tar -tf "$state_tar" | grep -Eq "^\\.codex/packages(/|$)|^opt/agentctl(/|$)"; then
  tar -tf "$state_tar" >&2
  exit 1
fi
  '
  assert_status 0
  if ! grep -Fxq "container-marker" "$home_mount/.agentctl-container-home-marker"; then
    printf '%s\n' "$RUN_OUTPUT" >&2
    fail "Expected /home/coder marker written in container to appear in host home mount"
  fi

  run_capture "$AGENTCTL" rm --name "$name" --force
  assert_status 0
}

test_tool_home_smoke_claude_external_home_when_installed() {
  begin_test "tool-home smoke keeps Claude tools outside mounted home when installed"

  local name
  local temp_root
  local home_mount
  local work_mount
  name="$(unique_name tool-home-claude)"
  temp_root="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-tool-home-claude.XXXXXX")"
  register_dir_cleanup "$temp_root"
  home_mount="$temp_root/home"
  work_mount="$temp_root/workdir"
  mkdir -p "$home_mount" "$work_mount"
  register_container_cleanup "$name"

  ensure_agent_plain_image

  run_capture "$AGENTCTL" run \
    --name "$name" \
    --image agent-plain \
    --workdir "$work_mount" \
    --home "$home_mount" \
    --cmd true
  assert_status 0

  run_capture "$AGENTCTL" start --name "$name"
  assert_status 0

  run_capture "$AGENTCTL" exec --name "$name" --no-tty -- bash -lc '
set -euo pipefail

dump_diagnostics() {
  status=$?
  printf "\n--- tool-home Claude diagnostics (exit %s) ---\n" "$status" >&2
  printf "PATH=%s\n" "$PATH" >&2 || true
  command -v claude >&2 || true
  agent.sh runtime info claude >&2 || true
  agent.sh system manifest >&2 || true
  find /home/coder -maxdepth 3 -print >&2 || true
  find /opt/agentctl -maxdepth 4 -print >&2 || true
  exit "$status"
}
trap dump_diagnostics ERR

assert_not_under_home() {
  case "$1" in
    /home/coder/*)
      printf "launcher resolved under mounted home: %s\n" "$1" >&2
      exit 1
      ;;
  esac
}

claude_info="$(agent.sh runtime info claude)"
if ! printf "%s" "$claude_info" | jq -e ".installed == true" >/dev/null; then
  printf "Skipping Claude tool-home smoke because claude is not installed in this image.\n"
  exit 0
fi

printf "%s" "$claude_info" | jq -e \
  ".installed == true
  and (.command_path | startswith(\"/opt/agentctl/bin/\"))
  and ((.command_path | startswith(\"/home/coder/\")) | not)
  and .runtime_tool_home == \"/opt/agentctl/claude\"" >/dev/null

claude_path="$(command -v claude)"
assert_not_under_home "$claude_path"
case "$claude_path" in
  /opt/agentctl/bin/claude) ;;
  *) printf "expected claude at /opt/agentctl/bin/claude, got %s\n" "$claude_path" >&2; exit 1 ;;
esac

claude --version
agent.sh runtime update claude
claude_after_update="$(command -v claude)"
assert_not_under_home "$claude_after_update"
[ "$claude_after_update" = "/opt/agentctl/bin/claude" ]

agent.sh system manifest | jq -e ".installed_runtimes | index(\"claude\") != null" >/dev/null
'
  assert_status 0

  run_capture "$AGENTCTL" rm --name "$name" --force
  assert_status 0
}

test_temp_run_removes_container() {
  begin_test "run --temp removes the named container"
  local name
  local workdir

  name="$(unique_name temp)"
  workdir="$(new_workdir)"

  run_capture "$AGENTCTL" run --name "$name" --image agent-plain --temp --workdir "$workdir" --cmd true
  assert_status 0

  if container_exists "$name"; then
    fail "Temporary container still exists: $name"
  fi
}

test_named_run_persists_until_rm() {
  begin_test "named run persists until explicit removal"
  local name
  local workdir

  name="$(unique_name persistent)"
  workdir="$(new_workdir)"
  register_container_cleanup "$name"

  run_capture "$AGENTCTL" run --name "$name" --image agent-plain --workdir "$workdir" --cmd true
  assert_status 0

  if ! container_exists "$name"; then
    fail "Named container was not preserved: $name"
  fi

  run_capture "$AGENTCTL" rm --name "$name"
  assert_status 0

  if container_exists "$name"; then
    fail "Named container still exists after rm: $name"
  fi
}

probe_pid1_reaping() {
  local name="$1"
  local expected="$2"
  local probe
  probe="$(cat <<'GUEST'
set -euo pipefail
expected="$1"
pid="$(sh -c 'sleep 30 </dev/null >/dev/null 2>&1 & echo "$!"')"
status="/proc/$pid/status"
for ((attempt = 0; attempt < 50; attempt++)); do
  if grep -Eq '^PPid:[[:space:]]+1$' "$status" 2>/dev/null; then
    kill -TERM "$pid"
    break
  fi
  sleep 0.1
done
if [ "$attempt" -eq 50 ]; then
  printf 'Child %s was not adopted by PID 1\n' "$pid" >&2
  exit 1
fi

for ((attempt = 0; attempt < 50; attempt++)); do
  if [ "$expected" = reaped ] && [ ! -e "$status" ]; then
    exit 0
  fi
  if [ "$expected" = zombie ] && grep -Eq '^State:[[:space:]]+Z' "$status" 2>/dev/null; then
    exit 0
  fi
  sleep 0.1
done
printf 'Expected child %s to be %s\n' "$pid" "$expected" >&2
cat "$status" >&2 || true
exit 1
GUEST
)"
  run_capture "$AGENTCTL" exec --name "$name" --no-tty -- bash -c "$probe" bash "$expected"
  assert_status 0
}

test_pid1_reaps_zombies() {
  begin_test "new containers reap zombies after start and restart"

  local name workdir
  name="$(unique_name pid1)"
  workdir="$(new_workdir)"
  register_dir_cleanup "$workdir"
  register_container_cleanup "$name"
  ensure_agent_plain_image

  run_capture "$AGENTCTL" run --name "$name" --image agent-plain --workdir "$workdir" --cmd true
  assert_status 0
  run_capture "$AGENTCTL" start --name "$name"
  assert_status 0
  probe_pid1_reaping "$name" reaped

  run_capture "$AGENTCTL" stop --name "$name"
  assert_status 0
  if container_running "$name"; then
    fail "Expected $name to stop"
  fi
  run_capture "$AGENTCTL" start --name "$name"
  assert_status 0
  probe_pid1_reaping "$name" reaped
}

test_upgrade_enables_zombie_reaping() {
  begin_test "upgrading a sleep-only container enables zombie reaping and preserves state"

  local name workdir
  name="$(unique_name pid1-upgrade)"
  workdir="$(new_workdir)"
  register_dir_cleanup "$workdir"
  register_container_cleanup "$name"
  ensure_agent_plain_image

  # Reproduce the previous creation flags using the same image as the target.
  run_capture "$CONTAINER_CMD" create -t --name "$name" \
    --mount "type=bind,src=$workdir,dst=/workdir" agent-plain sh -c 'sleep infinity'
  assert_status 0
  run_capture "$CONTAINER_CMD" start "$name"
  assert_status 0
  run_capture "$AGENTCTL" exec --name "$name" --no-tty -- sh -ec '
    mkdir -p "$HOME/.codex"
    echo upgrade-ok >"$HOME/.codex/upgrade-smoke.txt"
  '
  assert_status 0
  probe_pid1_reaping "$name" zombie

  run_capture "$AGENTCTL" upgrade --name "$name" --image agent-plain --no-backup --no-restore
  assert_status 0
  run_capture "$AGENTCTL" exec --name "$name" --no-tty -- cat /home/coder/.codex/upgrade-smoke.txt
  assert_status 0
  assert_contains "upgrade-ok"
  probe_pid1_reaping "$name" reaped
}

test_build_rebuild_stops_buildkit() {
  begin_test "build --rebuild stops buildkit after a successful build"
  local versioned_image

  run_capture "$AGENTCTL" build --image agent-plain --rebuild
  assert_status 0
  assert_contains "Building image tags: agent-plain,"
  versioned_image="$(printf '%s\n' "$RUN_OUTPUT" | sed -n 's/^Building image tags: agent-plain, \(agent-plain:[^[:space:]]*\)$/\1/p' | tail -n 1)"
  [ -n "$versioned_image" ] || fail "Could not parse versioned build image from output: $RUN_OUTPUT"
  register_image_cleanup "$versioned_image"

  if ! "$CONTAINER_CMD" ls -a 2>/dev/null | grep -q -E '^buildkit[[:space:]]+.*[[:space:]]stopped([[:space:]]|$)'; then
    printf '%s\n' "$RUN_OUTPUT" >&2
    fail "Expected buildkit to be stopped after agentctl build"
  fi
}

test_images_prune_preserves_container_referenced_digest() {
  begin_test "images prune preserves every ref for a stopped container digest"

  local name
  local family
  local old_ref_one
  local old_ref_two
  local newest_ref
  local latest_ref
  local container_digest
  local latest_digest

  name="$(unique_name image-prune-container)"
  family="agent-$(unique_name image-prune-family)"
  old_ref_one="$family:20260101-000000"
  old_ref_two="$family:20260102-000000"
  newest_ref="$family:20260103-000000"
  latest_ref="$family:latest"

  ensure_agent_plain_image
  ensure_agent_python_image
  register_raw_container_cleanup "$name"

  run_capture "$CONTAINER_CMD" image tag agent-plain:latest "$old_ref_one"
  assert_status 0
  register_image_cleanup "$old_ref_one"
  run_capture "$CONTAINER_CMD" image tag agent-plain:latest "$old_ref_two"
  assert_status 0
  register_image_cleanup "$old_ref_two"
  run_capture "$CONTAINER_CMD" image tag agent-plain:latest "$latest_ref"
  assert_status 0
  register_image_cleanup "$latest_ref"

  run_capture "$CONTAINER_CMD" create --name "$name" "$latest_ref" sh -c 'sleep 3600'
  assert_status 0
  container_digest="$("$CONTAINER_CMD" inspect "$name" \
    | jq -er '.[0].configuration.image.descriptor.digest')"

  run_capture "$CONTAINER_CMD" image rm "$latest_ref"
  assert_status 0
  run_capture "$CONTAINER_CMD" image tag agent-python:latest "$latest_ref"
  assert_status 0
  run_capture "$CONTAINER_CMD" image tag agent-python:latest "$newest_ref"
  assert_status 0
  register_image_cleanup "$newest_ref"

  latest_digest="$("$CONTAINER_CMD" image ls --format json | jq -er --arg ref "$latest_ref" '
    .[]
    | select(((.reference // .configuration.name // .configuration.reference // "")
      | sub("^docker\\.io/library/"; "")) == $ref)
    | (.descriptor.digest // .configuration.descriptor.digest)
  ')"
  [ "$container_digest" != "$latest_digest" ] \
    || fail "Expected the stopped container digest to differ from current latest"

  run_capture "$AGENTCTL" images prune --image "$family" --keep 1 --dry-run
  assert_status 0
  assert_contains "Keeping image used by existing container: $old_ref_two"
  assert_contains "Keeping image used by existing container: $old_ref_one"
  assert_not_contains "Would remove image: $old_ref_two"
  assert_not_contains "Would remove image: $old_ref_one"

  run_capture "$AGENTCTL" images prune --image "$family" --keep 1
  assert_status 0
  assert_contains "Keeping image used by existing container: $old_ref_two"
  assert_contains "Keeping image used by existing container: $old_ref_one"
  assert_contains "No images to prune"

  run_capture "$CONTAINER_CMD" image inspect "$old_ref_one" "$old_ref_two"
  assert_status 0
  run_capture "$CONTAINER_CMD" start "$name"
  assert_status 0
  run_capture "$CONTAINER_CMD" exec "$name" true
  assert_status 0
  run_capture "$CONTAINER_CMD" stop "$name"
  assert_status 0
}

test_upgrade_no_backup_preserves_state() {
  begin_test "upgrade --no-backup preserves state without creating backup images"
  local name
  local workdir
  local backup_base
  local source_image_version expected_dispatcher expected_codex

  name="$(unique_name upgrade-no-backup)"
  workdir="$(new_workdir)"
  register_container_cleanup "$name"
  backup_base="$(printf '%s\n' "${name}-backup" | tr '[:upper:]' '[:lower:]')"

  run_capture "$AGENTCTL" run --name "$name" --image agent-plain --workdir "$workdir" --cmd bash -lc '
    mkdir -p /home/coder/.codex /home/coder/.claude /home/coder/.config/agentctl
    echo upgrade-ok >/home/coder/.codex/upgrade-smoke.txt
    printf "{\"refresh_token\":\"codex-token\"}\n" >/home/coder/.codex/auth.json
    printf "codex\n" >/home/coder/.config/agentctl/preferred-runtime
    printf "{\"claudeAiOauth\":{\"accessToken\":\"a\",\"refreshToken\":\"should-not-survive\",\"expiresAt\":1}}\n" >/home/coder/.claude/.credentials.json
    printf "{\"hasCompletedOnboarding\":true}\n" >/home/coder/.claude.json
    cat /etc/agentctl/image-version >/workdir/source-image-version
  '
  assert_status 0

  source_image_version="$(cat "$workdir/source-image-version")"
  expected_dispatcher="$(cksum "$TEST_ROOT/agent.sh" | awk '{print $1, $2}')"
  expected_codex="$(cksum "$TEST_ROOT/runtimes/codex.sh" | awk '{print $1, $2}')"

  run_capture "$AGENTCTL" upgrade --name "$name" --no-backup
  assert_status 0
  assert_contains "Skipping backup image export for $name"
  assert_contains "Refreshing managed tooling in $name"
  assert_upgrade_complete "$name (backup skipped)"

  if [ -n "$(list_backup_images "$backup_base")" ]; then
    printf '%s\n' "$(list_backup_images "$backup_base")" >&2
    fail "Backup images were created unexpectedly for $name"
  fi

  # run owns startup/stop for this stopped replacement; exec requires it running.
  run_capture "$AGENTCTL" run --name "$name" --image agent-plain --workdir "$workdir" --cmd bash -lc '
    set -e
    printf "tooling-version=%s\n" "$(cat /etc/agentctl/tooling-version)"
    printf "image-version=%s\n" "$(cat /etc/agentctl/image-version)"
    printf "dispatcher="
    cksum /usr/local/bin/agent.sh
    printf "codex-adapter="
    cksum /usr/local/lib/agentctl/runtimes/codex.sh
    cat /home/coder/.codex/upgrade-smoke.txt
    jq -er '"'"'.refresh_token == "codex-token"'"'"' /home/coder/.codex/auth.json >/dev/null
    test "$(cat /home/coder/.config/agentctl/preferred-runtime)" = "codex"
    test ! -e /home/coder/.claude/.credentials.json
    test ! -e /home/coder/.claude.json
    echo runtime-state-ok
  '
  assert_status 0
  assert_contains "upgrade-ok"
  assert_contains "runtime-state-ok"
  [ "$(printf '%s\n' "$RUN_OUTPUT" | sed -n 's/^tooling-version=//p' | tr -d '\r')" = "$(cat "$TEST_ROOT/VERSION")" ] || fail "Expected host tooling after upgrade"
  [ "$(printf '%s\n' "$RUN_OUTPUT" | sed -n 's/^image-version=//p' | tr -d '\r')" = "$source_image_version" ] || fail "Upgrade must preserve image provenance"
  [ "$(printf '%s\n' "$RUN_OUTPUT" | awk '/^dispatcher=/ {sub(/^dispatcher=/, ""); print $1, $2}')" = "$expected_dispatcher" ] || fail "Expected current dispatcher after upgrade"
  [ "$(printf '%s\n' "$RUN_OUTPUT" | awk '/^codex-adapter=/ {sub(/^codex-adapter=/, ""); print $1, $2}')" = "$expected_codex" ] || fail "Expected current Codex adapter after upgrade"
}

test_upgrade_restores_tagged_apk_packages_through_recovery() {
  begin_test "upgrade defers tagged APK packages and restores them interactively or with --restore=all"
  local name
  local workdir
  local main_repository
  local community_repository

  name="$(unique_name upgrade-tagged-apk)"
  workdir="$(new_workdir)"
  register_container_cleanup "$name"

  run_capture "$AGENTCTL" run --name "$name" --image agent-plain --workdir "$workdir" --cmd true
  assert_status 0

  run_capture "$AGENTCTL" start --name "$name"
  assert_status 0

  # Give packages from main and community one distinct repository tag each.
  run_capture "$CONTAINER_CMD" exec -u 0 "$name" sh -lc '
set -e
main_repository="$(sed -n "/\/main$/ { p; q; }" /etc/apk/repositories)"
community_repository="$(sed -n "/\/community$/ { p; q; }" /etc/apk/repositories)"
[ -n "$main_repository" ] || {
  printf "agent-plain has no APK main repository\n" >&2
  exit 1
}
[ -n "$community_repository" ] || {
  printf "agent-plain has no APK community repository\n" >&2
  exit 1
}
! apk info -e nano || {
  printf "nano is already part of agent-plain; choose another main package fixture\n" >&2
  exit 1
}
! apk info -e tree || {
  printf "tree is already part of agent-plain; choose another community package fixture\n" >&2
  exit 1
}
printf "@agentctlmain %s\n" "$main_repository" >>/etc/apk/repositories
printf "@agentctlcommunity %s\n" "$community_repository" >>/etc/apk/repositories
apk update
apk add --no-cache nano@agentctlmain tree@agentctlcommunity
apk info -e nano
apk info -e tree
printf "AGENTCTL_MAIN_REPOSITORY=%s\n" "$main_repository"
printf "AGENTCTL_COMMUNITY_REPOSITORY=%s\n" "$community_repository"
'
  assert_status 0
  main_repository="$(printf '%s\n' "$RUN_OUTPUT" | sed -n 's/^AGENTCTL_MAIN_REPOSITORY=//p' | tail -n 1)"
  community_repository="$(printf '%s\n' "$RUN_OUTPUT" | sed -n 's/^AGENTCTL_COMMUNITY_REPOSITORY=//p' | tail -n 1)"
  [ -n "$main_repository" ] || fail "Could not capture the tagged APK main repository"
  [ -n "$community_repository" ] || fail "Could not capture the tagged APK community repository"

  run_capture "$AGENTCTL" upgrade --name "$name" --image agent-plain --no-backup
  assert_status 0
  assert_contains "Upgrade complete; recovery incomplete (0 failed, 4 deferred): $name (backup skipped)"
  assert_contains "Upgrade recovery will offer 2 top-level apk package(s)"
  assert_contains "Recovery summary: 0 restored, 0 failed, 4 deferred."
  assert_not_contains "Manual package recovery remains unresolved"
  assert_not_contains "apk add --no-cache"

  run_capture "$AGENTCTL" upgrade restore --name "$name" --status
  assert_status 0
  assert_contains "os-package: nano@agentctlmain"
  assert_contains "os-package: tree@agentctlcommunity"
  assert_contains "apk-repository: @agentctlmain $main_repository"
  assert_contains "apk-repository: @agentctlcommunity $community_repository"

  run_capture sh -c \
    '(sleep 1; printf "all\n") | script -q /dev/null "$@"' \
    sh "$AGENTCTL" upgrade restore --name "$name" --interactive
  assert_status 0
  assert_contains "Recovery summary: 4 restored, 0 failed, 0 deferred."

  run_capture "$CONTAINER_CMD" exec "$name" sh -lc 'apk info -e nano && apk info -e tree'
  assert_status 0

  run_capture "$AGENTCTL" upgrade --name "$name" --image agent-plain --no-backup --restore=all
  assert_status 0
  assert_contains "Recovery summary: 4 restored, 0 failed, 0 deferred."
  run_capture "$CONTAINER_CMD" exec "$name" sh -lc 'apk info -e nano && apk info -e tree'
  assert_status 0
}

test_upgrade_batches_dpkg_recovery() {
  begin_test "upgrade restores DPKG packages in one recovery transaction"
  local name
  local workdir

  name="$(unique_name upgrade-dpkg-recovery)"
  workdir="$(new_workdir)"
  register_container_cleanup "$name"

  run_capture "$AGENTCTL" run --name "$name" --image agent-swift --workdir "$workdir" --cmd true
  assert_status 0

  run_capture "$AGENTCTL" start --name "$name"
  assert_status 0

  run_capture "$CONTAINER_CMD" exec -u 0 "$name" sh -lc '
set -e
! dpkg -s tree >/dev/null 2>&1
! dpkg -s sqlite3 >/dev/null 2>&1
apt-get update
DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends tree sqlite3
'
  assert_status 0

  run_capture "$AGENTCTL" upgrade --name "$name" --image agent-swift --no-backup --restore
  assert_status 0
  assert_contains "Upgrade recovery will offer 2 top-level dpkg package(s)"
  assert_contains "Restoring 2 DPKG package(s) in one transaction."
  assert_contains "Recovery summary: 2 restored, 0 failed, 0 deferred."
  assert_not_contains "Manual package recovery remains unresolved"

  run_capture "$CONTAINER_CMD" exec "$name" sh -lc '
dpkg -s tree >/dev/null
dpkg -s sqlite3 >/dev/null
'
  assert_status 0
}

test_upgrade_recovery_unavailable_dpkg_and_stopped_status() {
  begin_test "upgrade recovery skips unavailable DPKG requests and preserves stopped state"
  local name workdir ledger
  name="$(unique_name upgrade-dpkg-unavailable)"
  workdir="$(new_workdir)"
  register_container_cleanup "$name"
  run_capture "$AGENTCTL" run --name "$name" --image agent-swift --workdir "$workdir" --cmd true
  assert_status 0
  run_capture "$AGENTCTL" start --name "$name"
  assert_status 0
  ledger='{"ledger_schema_version":1,"records":[],"plans":[{"plan_schema_version":1,"actions":[{"id":"os:dpkg:tree","kind":"os-package","provider":"dpkg","name":"tree","status":"pending","default_selected":true},{"id":"os:dpkg:agentctl-test-nonexistent-recovery-package","kind":"os-package","provider":"dpkg","name":"agentctl-test-nonexistent-recovery-package","status":"pending","default_selected":true}]}]}'
  run_capture "$CONTAINER_CMD" exec -u 0 "$name" sh -c '
set -e
if dpkg -s tree >/dev/null 2>&1; then echo "Fixture requires tree to be absent" >&2; exit 1; fi
mkdir -p /home/coder/.config/agentctl/upgrade-recovery
printf "%s\n" "$1" >/home/coder/.config/agentctl/upgrade-recovery/ledger.json
chown -R coder:coder /home/coder/.config/agentctl/upgrade-recovery
chmod 600 /home/coder/.config/agentctl/upgrade-recovery/ledger.json
' sh "$ledger"
  assert_status 0
  run_capture "$AGENTCTL" stop --name "$name"
  assert_status 0
  run_capture "$AGENTCTL" upgrade restore --name "$name" --status
  assert_status 0
  assert_contains 'Upgrade recovery plan'
  assert_contains "Starting container for upgrade recovery: $name"
  container_running "$name" && fail "Recovery status left the container running"
  run_capture "$AGENTCTL" upgrade restore --name "$name" --dry-run
  assert_status 1
  assert_contains 'dry-run will not start it'
  container_running "$name" && fail "Recovery dry-run started the container"

  run_capture "$AGENTCTL" upgrade restore --name "$name" --all-compatible
  assert_status 1
  assert_contains 'Restoring 1 DPKG package(s) in one transaction.'
  assert_contains 'Unavailable DPKG request: agentctl-test-nonexistent-recovery-package'
  assert_contains 'Recovery summary: 1 restored, 1 failed, 0 deferred.'
  assert_not_contains 'deferred action(s)'
  container_running "$name" && fail "Failed recovery left the container running"
  run_capture "$AGENTCTL" upgrade restore --name "$name" --status
  assert_status 0
  assert_contains 'os-package: tree [restored]'
  assert_contains 'os-package: agentctl-test-nonexistent-recovery-package [failed]'
  run_capture "$AGENTCTL" upgrade restore --name "$name" --dismiss os:dpkg:agentctl-test-nonexistent-recovery-package
  assert_status 0
  container_running "$name" && fail "Dismiss left the container running"
  run_capture "$AGENTCTL" upgrade restore --name "$name" --all-compatible
  assert_status 0
  assert_contains 'Recovery already complete'
  assert_not_contains 'incomplete'
  run_capture "$AGENTCTL" start --name "$name"
  assert_status 0
  run_capture "$CONTAINER_CMD" exec "$name" sh -c 'dpkg -s tree >/dev/null && apt-mark showmanual | grep -Fx tree'
  assert_status 0
}

test_upgrade_with_backup_creates_recovery_image() {
  begin_test "upgrade creates a backup image by default"
  local name
  local workdir
  local backup_image

  name="$(unique_name upgrade-backup)"
  workdir="$(new_workdir)"
  register_container_cleanup "$name"

  run_capture "$AGENTCTL" run --name "$name" --image agent-plain --workdir "$workdir" --cmd bash -lc 'mkdir -p /home/coder/.codex && echo backup-ok >/home/coder/.codex/backup-smoke.txt'
  assert_status 0

  run_capture "$AGENTCTL" upgrade --name "$name"
  assert_status 0
  backup_image="$(extract_backup_image)"
  [ -n "$backup_image" ] || fail "Could not parse backup image name from upgrade output"
  register_backup_cleanup "$backup_image"
  assert_upgrade_complete "$name (backup image: $backup_image)"

  if ! image_exists "$backup_image"; then
    printf '%s\n' "$RUN_OUTPUT" >&2
    fail "Expected backup image to exist: $backup_image"
  fi

  run_capture "$AGENTCTL" run --name "$name" --image agent-plain --workdir "$workdir" --cmd bash -lc 'cat /home/coder/.codex/backup-smoke.txt'
  assert_status 0
  assert_contains "backup-ok"
}

test_upgrade_backup_restores_home_and_boots_rescue_image() {
  begin_test "upgrade backup restores home state and creates a bootable full-rootfs rescue image"
  local name
  local workdir
  local backup_image
  local rescue

  name="$(unique_name upgrade-state-backup)"
  workdir="$(new_workdir)"
  backup_image="$(printf '%s\n' "${name}-backup-smoke" | tr '[:upper:]' '[:lower:]')"
  rescue="$(printf '%s\n' "${name}-rescue" | tr '[:upper:]' '[:lower:]')"
  register_container_cleanup "$name"
  register_raw_container_cleanup "$rescue"
  register_backup_cleanup "$backup_image"

  run_capture "$AGENTCTL" run --name "$name" --image agent-python --mem 4G --workdir "$workdir" --cmd true
  assert_status 0

  run_capture "$AGENTCTL" start --name "$name"
  assert_status 0

  run_capture "$CONTAINER_CMD" exec "$name" setpriv --inh-caps=-all --ambient-caps=-all --no-new-privs -- sh -lc '
set -e
mkdir -p /home/coder/.codex /home/coder/.config/agentctl /home/coder/.claude
printf "{\"refresh_token\":\"dummy-codex-token\"}\n" >/home/coder/.codex/auth.json
printf "codex\n" >/home/coder/.config/agentctl/preferred-runtime
printf "{\"claudeAiOauth\":{\"accessToken\":\"a\",\"refreshToken\":\"dummy-claude-token\",\"expiresAt\":1}}\n" >/home/coder/.claude/.credentials.json
printf "{\"hasCompletedOnboarding\":true}\n" >/home/coder/.claude.json
'
  assert_status 0

  run_capture "$CONTAINER_CMD" exec -u 0 "$name" sh -lc '
set -e
mkdir -p /etc/agentctl
printf "etc-marker-before-upgrade\n" >/etc/agentctl/smoke-marker
chown -R coder:coder /home/coder
'
  assert_status 0

  run_capture "$AGENTCTL" upgrade --name "$name" --image agent-python --mem 4G --backup-image "$backup_image"
  assert_status 0
  assert_upgrade_complete "$name (backup image: $backup_image)"

  if ! container_running "$name"; then
    run_capture "$AGENTCTL" start --name "$name"
    assert_status 0
  fi

  run_capture "$CONTAINER_CMD" exec "$name" setpriv --inh-caps=-all --ambient-caps=-all --no-new-privs -- sh -lc '
set -e
grep -q dummy-codex-token /home/coder/.codex/auth.json
test "$(cat /home/coder/.config/agentctl/preferred-runtime)" = codex
test "$(stat -c "%U:%G" /home/coder/.config)" = coder:coder
echo home-state-restored
'
  assert_status 0
  assert_contains "home-state-restored"

  run_capture "$AGENTCTL" rescue --image "$backup_image" --name "$rescue" --cmd sh -lc '
set -e
grep -q dummy-codex-token /home/coder/.codex/auth.json
test "$(cat /home/coder/.config/agentctl/preferred-runtime)" = codex
test "$(cat /etc/agentctl/smoke-marker)" = etc-marker-before-upgrade
test -x /bin/sh -o -x /usr/bin/sh
test "$(stat -c "%U:%G" /home/coder/.config)" = coder:coder
echo backup-image-rootfs-valid
'
  assert_status 0
  assert_contains "backup-image-rootfs-valid"
}

test_codex_state_migration_round_trip() {
  begin_test "Codex state migration captures managed backups, preserves directory access, and restores into a fresh container"
  local source target workdir sources destination backup_image report version
  local image="${AGENTCTL_TEST_CODEX_STATE_IMAGE:-agent-plain}"
  local mount_check definition socket="" registry=""
  local -a target_options=()
  if [ "${1:-}" = managed ]; then
    command -v node >/dev/null 2>&1 || fail "Managed MCP restore requires host Node.js"
    definition="$(jq -cn --arg command "$(command -v node)" --arg server "$TEST_ROOT/tests/fixtures/fake-mcp-server.mjs" \
      '{name:"fixture",command:$command,args:[$server],shared:true}')"
    target_options=(--mcp "$definition")
  fi
  python3 -c 'import sys; sys.exit(sys.version_info < (3, 11))' \
    || fail "Codex state migration host test requires Python 3.11 or newer"
  source="$(unique_name codex-state-source)"
  target="$(unique_name codex-state-target)"
  workdir="$(new_workdir)"
  register_dir_cleanup "$workdir"
  sources="$workdir/sources"
  destination="$workdir/migration-output"
  backup_image="${source}-backup-fixture"
  register_container_cleanup "$source"
  register_container_cleanup "$target"
  register_backup_cleanup "$backup_image"
  mkdir -p "$sources" "$destination"
  printf '%s\n' 'read-only fixture' >"$sources/marker"
  mount_check='
    test "$(cat /mnt/migration-sources/marker)" = "read-only fixture"
    if (printf unexpected >/mnt/migration-sources/write-attempt) 2>/dev/null; then
      exit 1
    fi
    printf writable >/mnt/migration-output/writable
  '

  run_capture "$AGENTCTL" run --name "$source" --image "$image" --workdir "$workdir" \
    --mount "$sources:/mnt/migration-sources:ro" --mount "$destination:/mnt/migration-output:rw" --cmd bash -ec '
    version="$(codex --version)"
    case "$version" in
      "codex-cli 0.175.0"|"codex-cli 0.179.0"|"codex-cli 0.180.0") ;;
      *) printf "Unsupported Codex fixture version %s\n" "$version" >&2; exit 1 ;;
    esac
    archive="$HOME/.codex/sessions/2025/01/03"
    mkdir -p "$archive"
    cat >"$archive/rollout-2025-01-03T12-00-00-018ccb8b-4560-7000-8000-000000000001.jsonl" <<\EOF
{"timestamp":"2025-01-03T12:00:00.000Z","type":"session_meta","payload":{"id":"018ccb8b-4560-7000-8000-000000000001","session_id":"018ccb8b-4560-7000-8000-000000000001","timestamp":"2025-01-03T12:00:00.000Z","cwd":"/workdir","originator":"codex_cli_rs","cli_version":"0.175.0","source":"cli","model_provider":"openai","history_mode":"legacy"}}
{"timestamp":"2025-01-03T12:00:00.000Z","type":"event_msg","payload":{"type":"turn_started","turn_id":"fixture","started_at":1735905600}}
{"timestamp":"2025-01-03T12:00:00.000Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"Portable fixture conversation"}]}}
{"timestamp":"2025-01-03T12:00:00.000Z","type":"event_msg","payload":{"type":"user_message","message":"Portable fixture conversation","kind":"plain"}}
{"timestamp":"2025-01-03T12:00:00.000Z","type":"event_msg","payload":{"type":"turn_complete","turn_id":"fixture","completed_at":1735905601}}
EOF
    set -o pipefail
    codex migrate-rollouts --apply --json | jq -e ".outcomes | length == 1 and all(.[]; .status == \"migrated\")"
    printf "%s\n" "${version#codex-cli }" > /mnt/migration-output/codex-version
  '
  assert_status 0

  run_capture "$AGENTCTL" state backup --name "$source" --out "$sources/stopped.tar"
  assert_status 0
  run_capture "$AGENTCTL" upgrade --name "$source" --backup-image "$backup_image" --no-restore
  assert_status 0
  if container_running buildkit; then
    fail "Backup image build left BuildKit running"
  fi
  run_capture "$AGENTCTL" run --name "$source" --cmd bash -ec "$mount_check"
  assert_status 0
  [ "$(cat "$destination/writable")" = writable ] || fail "Writable directory mount did not pass through"
  [ ! -e "$sources/write-attempt" ] || fail "Read-only directory mount accepted a write"

  report="$("$AGENTCTL" state inspect --image "$backup_image" --json)" || fail "Failed to inspect backup image"
  printf '%s\n' "$report" | jq -e '.threads.count == 1 and .diagnostics == []' >/dev/null \
    || fail "Backup image inspection did not find a consistent thread"
  run_capture "$AGENTCTL" state backup --image "$backup_image" --out "$sources/image.tar"
  assert_status 0

  version="$(cat "$destination/codex-version")"
  jq -n --arg version "$version" '{
    schema_version: 1, runtime: "codex",
    target: {base:"empty",output:"migration-output",codex_version:$version,guest_codex_home:"/home/coder/.codex"},
    sources: [{id:"fixture",path:"sources/image.tar",path_mappings:[{from:"/workdir",to:"/mnt/migration-output"}]}]
  }' >"$workdir/migration.json"
  run_capture "$AGENTCTL" state migrate plan --manifest "$workdir/migration.json" --out "$workdir/plan.json"
  assert_status 0
  run_capture "$AGENTCTL" state migrate apply --plan "$workdir/plan.json"
  assert_status 0
  run_capture "$AGENTCTL" state restore --name "$target" --plan "$workdir/plan.json" --dry-run
  assert_status 1
  assert_contains "Container not found: $target"
  run_capture "$AGENTCTL" create --name "$target" --image "$image" --workdir "$workdir" \
    --mount "$destination:/mnt/migration-output:rw" ${target_options[@]+"${target_options[@]}"}
  assert_status 0
  if [ "${1:-}" = managed ]; then
    socket="$("$CONTAINER_CMD" inspect "$target" | jq -er '
      (if type == "array" then .[0] else . end).configuration.mounts[]
      | select(.destination == "/run/agentctl/mcp-host.sock") | .source
    ')" || fail "Managed restore fixture has no MCP mount"
    registry="$HOME/Library/Application Support/agentctl/mcp/$target.json"
    [ -f "$registry" ] || fail "Managed restore fixture has no registry"
    cp "$registry" "$workdir/initial-registry.json"
  fi
  run_capture "$AGENTCTL" start --name "$target"
  assert_status 0
  run_capture "$AGENTCTL" state restore --name "$target" --plan "$workdir/plan.json" --dry-run
  assert_status 1
  assert_contains "Restore requires a stopped target container"
  container_running "$target" || fail "Dry-run stopped its running target"
  run_capture "$AGENTCTL" stop --name "$target"
  assert_status 0
  run_capture "$AGENTCTL" state restore --name "$target" --plan "$workdir/plan.json" --dry-run --json
  assert_status 0
  printf '%s\n' "$RUN_OUTPUT" | jq -e '
    .dry_run and .verification == "structural" and .destination_preflight == "host" and (.guest_checks_pending | length == 4)
  ' >/dev/null || fail "Expected a host preflight with guest checks still pending"
  if container_running "$target"; then
    fail "Dry-run started its stopped target"
  fi
  if [ -n "$socket" ]; then
    [ ! -e "$socket" ] && [ ! -e "${socket%.sock}.process.json" ] || fail "Dry-run left an MCP relay"
  fi
  run_capture "$AGENTCTL" state restore --name "$target" --plan "$workdir/plan.json"
  assert_status 0
  assert_not_contains "preserve ownership"
  if container_running "$target"; then
    fail "Scoped restore left its previously stopped target running"
  fi
  if [ -n "$socket" ]; then
    [ ! -e "$socket" ] && [ ! -e "${socket%.sock}.process.json" ] || fail "Successful restore left an MCP relay"
  fi
  report="$("$AGENTCTL" state inspect --name "$target" --show-paths --json)" || fail "Failed to inspect restored target"
  printf '%s\n' "$report" | jq -e '
    .threads.count == 1 and .threads.working_directories == ["/mnt/migration-output"] and .diagnostics == []
  ' >/dev/null || fail "Restored Codex thread or its project path is missing"
  if [ -n "$socket" ]; then
    run_capture "$AGENTCTL" state backup --name "$target" --out "$sources/managed.tar"
    assert_status 0
    [ ! -e "$socket" ] && [ ! -e "${socket%.sock}.process.json" ] || fail "Stopped backup left an MCP relay"
    run_capture "$AGENTCTL" state restore --name "$target" --plan "$workdir/plan.json"
    assert_status 1
    assert_contains "Existing history was preserved"
    if container_running "$target"; then fail "Rejected restore left its target running"; fi
    [ ! -e "$socket" ] && [ ! -e "${socket%.sock}.process.json" ] || fail "Restore left an MCP relay"
    cmp -s "$registry" "$workdir/initial-registry.json" || fail "Restore changed the MCP registry"
    run_capture "$AGENTCTL" state inspect --source "$sources/managed.tar" --json
    assert_status 0
    printf '%s\n' "$RUN_OUTPUT" | jq -e '.threads.count == 1 and .diagnostics == []' >/dev/null \
      || fail "Stopped managed backup is missing the restored conversation"
    run_capture "$AGENTCTL" start --name "$target"
    assert_status 0
    run_capture "$AGENTCTL" exec --name "$target" --no-tty -- curl -fsS --max-time 3 \
      http://127.0.0.1:47123/.well-known/agentctl-mcp-health
    assert_status 0
    run_capture "$AGENTCTL" stop --name "$target"
    assert_status 0
  fi
}

test_codex_state_migration_managed_mcp() {
  test_codex_state_migration_round_trip managed
}

test_upgrade_preflight_failure_keeps_container() {
  begin_test "upgrade preflight failure leaves the original container intact"
  local name
  local workdir

  name="$(unique_name upgrade-preflight)"
  workdir="$(new_workdir)"
  register_container_cleanup "$name"

  run_capture "$AGENTCTL" run --name "$name" --image agent-plain --workdir "$workdir" --cmd bash -lc 'mkdir -p /home/coder/.codex && echo intact >/home/coder/.codex/preflight.txt'
  assert_status 0

  run_capture "$AGENTCTL" upgrade --name "$name" --image does-not-exist
  assert_status 1
  assert_contains "Error: Image not found: does-not-exist"

  if ! container_exists "$name"; then
    fail "Container was removed after failed upgrade: $name"
  fi

  run_capture "$AGENTCTL" run --name "$name" --image agent-plain --workdir "$workdir" --cmd bash -lc 'cat /home/coder/.codex/preflight.txt'
  assert_status 0
  assert_contains "intact"
}

test_codex_defaults_cleanup() {
  begin_test "Codex defaults cleanup preserves active configuration until reset"
  local name workdir
  name="$(unique_name codex-defaults)"
  workdir="$(new_workdir)"
  register_container_cleanup "$name"
  mkdir -p "$workdir/codex-defaults"
  cp "$TEST_ROOT/defaults/codex/"*.toml "$TEST_ROOT/defaults/codex/local_models.json" "$workdir/codex-defaults/"
  run_capture "$AGENTCTL" run --name "$name" --image agent-plain --workdir "$workdir" --cmd bash -lc 'mkdir -p ~/.codex; printf "# custom config\n" > ~/.codex/config.toml; printf '"'"'{"models":[],"custom":true}\n'"'"' > ~/.codex/local_models.json'
  assert_status 0
  run_capture "$AGENTCTL" refresh --name "$name"
  assert_status 0
  # Refresh restores the stopped state left by the one-shot setup command.
  run_capture "$AGENTCTL" start --name "$name"
  assert_status 0
  run_capture "$AGENTCTL" exec --name "$name" --no-tty -- bash -lc 'grep -Fxq "# custom config" ~/.codex/config.toml && jq -e .custom ~/.codex/local_models.json'
  assert_status 0
  run_capture "$AGENTCTL" runtime reset-config codex --name "$name"
  assert_status 0
  # Local overlays replace the shipped baseline. Reset must copy that effective
  # baseline; validate the tracked defaults separately in an isolated Codex home.
  run_capture "$AGENTCTL" exec --name "$name" --no-tty -- bash -lc '
    set -euxo pipefail
    cmp /etc/agentctl/codex/config.toml ~/.codex/config.toml
    cmp /etc/agentctl/codex/local_models.json ~/.codex/local_models.json
    cp -R /workdir/codex-defaults /tmp/agentctl-codex-defaults
    jq -e ".models == [] and length == 1" /tmp/agentctl-codex-defaults/local_models.json
    CODEX_HOME=/tmp/agentctl-codex-defaults codex app-server --print-startup-config --strict-config
  '
  assert_status 0
}

test_run_reset_config_restores_image_defaults() {
  begin_test "run --reset-config restores config, models, and AGENTS symlink"
  local name
  local workdir

  name="$(unique_name reset-config)"
  workdir="$(new_workdir)"
  register_container_cleanup "$name"

  run_capture "$AGENTCTL" run --name "$name" --image agent-plain --workdir "$workdir" --cmd bash -lc 'mkdir -p /home/coder/.codex && printf "# legacy-config\n" >/home/coder/.codex/config.toml && rm -f /home/coder/.codex/local_models.json && rm -f /home/coder/.codex/AGENTS.md && printf "legacy-agents\n" >/home/coder/.codex/AGENTS.md'
  assert_status 0

  run_capture "$AGENTCTL" run --name "$name" --image agent-plain --workdir "$workdir" --reset-config --yes --cmd bash -lc 'if diff -q /etc/agentctl/codex/config.toml /home/coder/.codex/config.toml && diff -q /etc/agentctl/codex/gpt-oss.config.toml /home/coder/.codex/gpt-oss.config.toml && diff -q /etc/agentctl/codex/local_models.json /home/coder/.codex/local_models.json && test -L /home/coder/.codex/AGENTS.md && [ "$(readlink /home/coder/.codex/AGENTS.md)" = "/etc/agentctl/image.md" ]; then echo reset-config-ok; else exit 1; fi'
  assert_status 0
  assert_contains "reset-config-ok"
}

test_refresh_reset_config_restores_defaults_and_stopped_state() {
  begin_test "refresh --reset-config restores defaults and preserves stopped state"
  local name
  local workdir

  name="$(unique_name refresh-reset-config)"
  workdir="$(new_workdir)"
  register_container_cleanup "$name"

  run_capture "$AGENTCTL" run --name "$name" --image agent-plain --workdir "$workdir" --cmd bash -lc 'mkdir -p /home/coder/.codex && printf "# legacy-config\\n" >/home/coder/.codex/config.toml && rm -f /home/coder/.codex/AGENTS.md && printf "legacy-agents\\n" >/home/coder/.codex/AGENTS.md'
  assert_status 0
  run_capture "$AGENTCTL" stop --name "$name"
  assert_status 0

  run_capture "$AGENTCTL" refresh --name "$name" --reset-config --yes
  assert_status 0
  assert_contains "Active Codex configuration reset from refreshed defaults."
  run_capture "$CONTAINER_CMD" ls --quiet
  assert_status 0
  if printf '%s\n' "$RUN_OUTPUT" | grep -Fqx -- "$name"; then fail "refresh --reset-config did not restore stopped state"; fi

  run_capture "$CONTAINER_CMD" start "$name"
  assert_status 0
  run_capture "$CONTAINER_CMD" exec "$name" sh -lc 'diff -q /etc/agentctl/codex/config.toml /home/coder/.codex/config.toml && test -L /home/coder/.codex/AGENTS.md && test "$(readlink /home/coder/.codex/AGENTS.md)" = /etc/agentctl/image.md'
  assert_status 0
  run_capture "$AGENTCTL" stop --name "$name"
  assert_status 0
}

test_image_contains_runtime_defaults_and_version_markers() {
  begin_test "image contains normalized defaults and separate version markers"
  local workdir

  workdir="$(new_workdir)"
  run_capture "$AGENTCTL" run --image agent-plain --temp --workdir "$workdir" --cmd sh -lc '
    test -f /etc/agentctl/codex/config.toml
    test -f /etc/agentctl/claude/settings.json
    test -f /etc/agentctl/image-version
    test -f /etc/agentctl/tooling-version
    test "$(cat /etc/agentctl/image-version)" = "$(cat /etc/agentctl/tooling-version)"
    ! find /etc/agentctl /home/coder/.codex -name .gitkeep -print | grep -q .
    echo runtime-defaults-and-versions-ok
  '
  assert_status 0
  assert_contains "runtime-defaults-and-versions-ok"
}

test_upgrade_overwrite_config_restores_image_defaults() {
  begin_test "upgrade --overwrite-config restores config, models, and AGENTS symlink"
  local name
  local workdir

  name="$(unique_name overwrite-config)"
  workdir="$(new_workdir)"
  register_container_cleanup "$name"

  run_capture "$AGENTCTL" run --name "$name" --image agent-plain --workdir "$workdir" --cmd bash -lc 'mkdir -p /home/coder/.codex && printf "# PRE-OVERWRITE\n[ollama]\nhost = \"http://127.0.0.1:11434\"\n" >/home/coder/.codex/config.toml && rm -f /home/coder/.codex/local_models.json && rm -f /home/coder/.codex/AGENTS.md && printf "legacy-agents\n" >/home/coder/.codex/AGENTS.md'
  assert_status 0

  run_capture "$AGENTCTL" upgrade --name "$name" --overwrite-config --no-backup
  assert_status 0
  assert_contains "Overwriting config.toml, default profiles, local_models.json in ~/.codex/ and recreating ~/.codex/AGENTS.md in $name"
  assert_upgrade_complete "$name (backup skipped)"

  run_capture "$AGENTCTL" run --name "$name" --image agent-plain --workdir "$workdir" --cmd bash -lc 'if diff -q /etc/agentctl/codex/config.toml /home/coder/.codex/config.toml && diff -q /etc/agentctl/codex/gpt-oss.config.toml /home/coder/.codex/gpt-oss.config.toml && diff -q /etc/agentctl/codex/local_models.json /home/coder/.codex/local_models.json && test -L /home/coder/.codex/AGENTS.md && [ "$(readlink /home/coder/.codex/AGENTS.md)" = "/etc/agentctl/image.md" ]; then echo overwrite-config-ok; else exit 1; fi'
  assert_status 0
  assert_contains "overwrite-config-ok"
}

test_system_manifest_requested_packages_on_agent_plain_apk() {
  begin_test "system manifest reports requested apk packages on agent-plain"
  local name
  local workdir

  name="$(unique_name manifest-apk)"
  workdir="$(new_workdir)"
  register_container_cleanup "$name"

  run_capture "$AGENTCTL" run --name "$name" --image agent-plain --workdir "$workdir" --cmd true
  assert_status 0

  run_capture "$AGENTCTL" refresh --name "$name"
  assert_status 0

  run_capture "$AGENTCTL" system-manifest --name "$name"
  assert_status 0
  printf '%s' "$RUN_OUTPUT" | jq -er '
    .package_manager == "apk"
    and (.packages | index("bash"))
    and (.requested_packages | index("bash"))
    and (.requested_packages | index("git"))
  ' >/dev/null || fail "Expected requested apk packages in system manifest, got: $RUN_OUTPUT"
}

test_system_manifest_requested_packages_on_agent_swift_dpkg() {
  begin_test "system manifest reports requested dpkg packages on agent-swift"
  local name
  local workdir

  name="$(unique_name manifest-dpkg)"
  workdir="$(new_workdir)"
  register_container_cleanup "$name"

  run_capture "$AGENTCTL" run --name "$name" --image agent-swift --workdir "$workdir" --cmd true
  assert_status 0

  run_capture "$AGENTCTL" refresh --name "$name"
  assert_status 0

  run_capture "$AGENTCTL" system-manifest --name "$name"
  assert_status 0
  printf '%s' "$RUN_OUTPUT" | jq -er '
    .package_manager == "dpkg"
    and (.packages | index("zsh"))
    and (.requested_packages | index("zsh"))
    and (.requested_packages | index("make"))
  ' >/dev/null || fail "Expected requested dpkg packages in system manifest, got: $RUN_OUTPUT"
}

test_runtime_management_commands_work_for_existing_container() {
  begin_test "runtime list, info, capabilities, and use work for an existing container"
  local name

  ensure_runtime_fixture_running
  name="$RUNTIME_FIXTURE_NAME"

  run_capture "$AGENTCTL" runtime --name "$name" list
  assert_status 0
  assert_contains "codex"
  assert_not_contains "claude"

  run_capture "$AGENTCTL" runtime --name "$name" info codex
  assert_status 0
  printf '%s' "$RUN_OUTPUT" | jq -er '.runtime == "codex" and .install_method == "standalone-installer" and .preferred_runtime == "codex"' >/dev/null || fail "Expected runtime info JSON for codex, got: $RUN_OUTPUT"

  run_capture "$AGENTCTL" runtime --name "$name" capabilities codex
  assert_status 0
  printf '%s' "$RUN_OUTPUT" | jq -er '.runtime == "codex" and (.commands | index("runtime capabilities codex") != null) and (.commands | index("runtime install codex") != null)' >/dev/null || fail "Expected runtime capabilities JSON for codex, got: $RUN_OUTPUT"

  run_capture "$AGENTCTL" use --name "$name" codex
  assert_status 0
  assert_contains "Preferred runtime set to codex in $name"

  run_capture "$CONTAINER_CMD" exec "$name" setpriv --inh-caps=-all --ambient-caps=-all --no-new-privs -- cat /home/coder/.config/agentctl/preferred-runtime
  assert_status 0
  assert_contains "codex"
}

test_refresh_pushes_runtime_registry_into_existing_container() {
  begin_test "refresh updates the runtime registry in an existing container"
  local name
  local workdir
  local sentinel_file

  ensure_runtime_fixture_running
  name="$RUNTIME_FIXTURE_NAME"
  workdir="$RUNTIME_FIXTURE_WORKDIR"
  sentinel_file="$workdir/runtime-registry.ok"
  rm -f "$sentinel_file"

  run_capture "$AGENTCTL" refresh --name "$name"
  assert_status 0
  assert_contains "Refresh complete: $name"

  run_capture "$CONTAINER_CMD" exec "$name" setpriv --inh-caps=-all --ambient-caps=-all --no-new-privs -- bash -lc '
    bash /usr/local/bin/agent.sh runtime info codex \
      | jq -e '"'"'.runtime == "codex" and .install_method == "standalone-installer"'"'"' >/dev/null
    bash /usr/local/bin/agent.sh runtime info claude \
      | jq -e '"'"'.runtime == "claude" and .installed == false and .install_method == "native-installer" and .capabilities.install == true and .capabilities.update == true'"'"' >/dev/null
    printf "%s\n" runtime-registry-ok > /workdir/runtime-registry.ok
  '
  assert_status 0

  if ! [ -f "$sentinel_file" ]; then
    fail "Expected runtime registry sentinel file after refreshed container validation"
  fi
  if ! grep -Fxq "runtime-registry-ok" "$sentinel_file"; then
    cat "$sentinel_file" >&2
    fail "Expected runtime registry sentinel to report success"
  fi
}

test_runtime_info_claude_works_after_refresh_on_stopped_container() {
  begin_test "runtime info claude works after refresh when the container is stopped"
  local name

  ensure_runtime_fixture_running
  name="$RUNTIME_FIXTURE_NAME"

  run_capture "$AGENTCTL" refresh --name "$name"
  assert_status 0
  assert_contains "Refresh complete: $name"

  run_capture "$AGENTCTL" stop --name "$name"
  assert_status 0

  run_capture "$AGENTCTL" runtime --name "$name" info claude
  assert_status 0
  printf '%s' "$RUN_OUTPUT" | jq -er '.runtime == "claude" and .installed == false and .install_method == "native-installer" and .capabilities.install == true and .capabilities.update == true' >/dev/null || fail "Expected runtime info JSON for claude on stopped container after refresh, got: $RUN_OUTPUT"
}

test_feature_office_install_works_on_agent_python() {
  begin_test "feature install office works on agent-python"
  local name

  ensure_feature_fixture
  name="$FEATURE_FIXTURE_NAME"

  run_capture "$AGENTCTL" refresh --name "$name"
  assert_status 0
  assert_contains "Refresh complete: $name"

  run_capture "$AGENTCTL" feature --name "$name" list
  assert_status 0
  assert_contains "office"

  run_capture "$AGENTCTL" feature --name "$name" info office
  assert_status 0
  printf '%s' "$RUN_OUTPUT" | jq -er '.feature == "office" and .installed == false and .capabilities.install == true' >/dev/null || fail "Expected feature info JSON for office before install, got: $RUN_OUTPUT"

  run_capture "$AGENTCTL" feature --name "$name" install office
  assert_status 0

  run_capture "$AGENTCTL" feature --name "$name" info office
  assert_status 0
  printf '%s' "$RUN_OUTPUT" | jq -er '.feature == "office" and .installed == true and .capabilities.install == true' >/dev/null || fail "Expected feature info JSON for office after install, got: $RUN_OUTPUT"

  run_capture "$AGENTCTL" start --name "$name"
  assert_status 0
  run_capture "$AGENTCTL" exec --name "$name" -- bash -lc 'test -f /var/lib/agentctl/features/office/install-complete && test -f /etc/profile.d/node_path.sh && command -v pandoc >/dev/null && command -v tesseract >/dev/null'
  assert_status 0
}

test_build_local_dependency_reference() {
  begin_test "local dependency builds use the current registry-qualified image"
  local fixture_context base_image child_image name versioned_image
  fixture_context="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-build-reference.XXXXXX")"
  register_dir_cleanup "$fixture_context"
  base_image="agent-$(unique_name build-base)"
  child_image="agent-$(unique_name build-child)"
  name="$(unique_name build-reference)"
  register_image_cleanup "$base_image"
  register_image_cleanup "$child_image"
  register_raw_container_cleanup "$name"
  cp "$AGENTCTL_IMPL" "$fixture_context/agentctl"
  cp "$TEST_ROOT/VERSION" "$fixture_context/VERSION"
  mkdir -p "$fixture_context/runtimes.d"
  cp "$TEST_ROOT/runtimes.d/codex.json" "$fixture_context/runtimes.d/codex.json"
  printf 'FROM alpine:latest\nRUN printf "parent\\n" >/image-marker\n' >"$fixture_context/DockerFile.${base_image#agent-}"
  printf 'FROM %s\nRUN test -f /image-marker && printf "child\\n" >>/image-marker\n' "$base_image" >"$fixture_context/DockerFile.${child_image#agent-}"

  # This small context exercises agentctl's actual dependency resolver without
  # downloading AI runtimes or rebuilding the project's full Python image.
  run_capture bash "$fixture_context/agentctl" build --image "$child_image" --rebuild
  while IFS= read -r versioned_image; do
    [ -z "$versioned_image" ] || register_image_cleanup "$versioned_image"
  done < <(printf '%s\n' "$RUN_OUTPUT" | sed -n 's/^Building image tags: [^,]*, \([^[:space:]]*\)$/\1/p')
  assert_status 0
  # An explicit target from the image inventory avoids reproducing the short-name
  # lookup ambiguity in this test's direct container command.
  run_capture "$CONTAINER_CMD" image inspect "$child_image"
  assert_status 0
  local child_reference
  child_reference="$(printf '%s' "$RUN_OUTPUT" | jq -er '.[0].configuration.name')"
  run_capture "$CONTAINER_CMD" create --name "$name" "$child_reference" sh -ec 'sleep infinity'
  assert_status 0
  run_capture "$CONTAINER_CMD" start "$name"
  assert_status 0
  run_capture "$CONTAINER_CMD" exec "$name" cat /image-marker
  assert_status 0
  [ "$RUN_OUTPUT" = $'parent\nchild' ] || fail "Expected derived image to use the built local base"
}

test_ssh_feature_build_and_forwarding_lifecycle() {
  begin_test "SSH forwarding feature preinstall survives upgrade and can be disabled"
  local name workdir versioned_image

  [ -n "${SSH_AUTH_SOCK:-}" ] || fail "SSH forwarding test requires SSH_AUTH_SOCK"
  [ -S "$SSH_AUTH_SOCK" ] || fail "SSH forwarding test requires an existing SSH_AUTH_SOCK socket: $SSH_AUTH_SOCK"
  name="$(unique_name ssh-forwarding)"
  workdir="$(new_workdir)"
  register_container_cleanup "$name"

  run_capture "$AGENTCTL" build --image agent-plain --features ssh --rebuild
  assert_status 0
  versioned_image="$(printf '%s\n' "$RUN_OUTPUT" | sed -n 's/^Building image tags: agent-plain, \(agent-plain:[^[:space:]]*\)$/\1/p' | tail -n 1)"
  [ -n "$versioned_image" ] || fail "Could not parse versioned SSH build image from output: $RUN_OUTPUT"
  register_image_cleanup "$versioned_image"

  run_capture "$AGENTCTL" run --name "$name" --image agent-plain --workdir "$workdir" --ssh --cmd true
  assert_status 0
  assert_not_contains "Installing requested feature"

  run_capture "$CONTAINER_CMD" inspect "$name"
  assert_status 0
  printf '%s' "$RUN_OUTPUT" | jq -e '(if type == "array" then .[0] else . end) | .configuration.ssh == true' >/dev/null \
    || fail "Expected SSH forwarding in container inspect"

  run_capture "$AGENTCTL" start --name "$name"
  assert_status 0
  run_capture "$AGENTCTL" exec --name "$name" --no-tty -- sh -lc '
set -u
command -v ssh >/dev/null
command -v ssh-add >/dev/null
test -S "${SSH_AUTH_SOCK:-/var/host-services/ssh-auth.sock}"
output="$(ssh-add -l 2>&1)"
status=$?
[ "$status" -le 1 ]
case "$output" in *"Could not open a connection"*) exit 1 ;; esac
  '
  assert_status 0

  # Rebuild the target without preinstalled SSH to verify that preserved SSH
  # forwarding ensures its required client feature is available.
  run_capture "$AGENTCTL" build --image agent-plain --rebuild
  assert_status 0
  versioned_image="$(printf '%s\n' "$RUN_OUTPUT" | sed -n 's/^Building image tags: agent-plain, \(agent-plain:[^[:space:]]*\)$/\1/p' | tail -n 1)"
  [ -n "$versioned_image" ] || fail "Could not parse versioned plain build image from output: $RUN_OUTPUT"
  register_image_cleanup "$versioned_image"

  run_capture "$AGENTCTL" upgrade --name "$name" --no-backup
  assert_status 0
  run_capture "$CONTAINER_CMD" inspect "$name"
  assert_status 0
  printf '%s' "$RUN_OUTPUT" | jq -e '(if type == "array" then .[0] else . end) | .configuration.ssh == true' >/dev/null \
    || fail "Expected upgrade to preserve SSH forwarding"
  run_capture "$AGENTCTL" feature --name "$name" info ssh
  assert_status 0
  printf '%s' "$RUN_OUTPUT" | jq -e '.installed == true' >/dev/null \
    || fail "Expected preserved SSH forwarding to ensure the SSH client feature"

  # --no-ssh changes forwarding only. Explicit recovery keeps the independent
  # SSH client feature installed while that forwarding mount is removed.
  run_capture "$AGENTCTL" upgrade --name "$name" --no-backup --no-ssh --restore
  assert_status 0
  run_capture "$CONTAINER_CMD" inspect "$name"
  assert_status 0
  printf '%s' "$RUN_OUTPUT" | jq -e '(if type == "array" then .[0] else . end) | (.configuration.ssh // false) == false' >/dev/null \
    || fail "Expected --no-ssh to disable forwarding"
  run_capture "$AGENTCTL" feature --name "$name" info ssh
  assert_status 0
  printf '%s' "$RUN_OUTPUT" | jq -e '.installed == true' >/dev/null || fail "Expected SSH client feature to remain installed"
}

test_host_socket_mount_lifecycle() {
  begin_test "host Unix socket mount survives restart, upgrade, replacement, copy, and removal"
  local name copy_name workdir socket_dir socket_one socket_two guest_socket server_script

  command -v python3 >/dev/null 2>&1 || fail "socket-mount integration test requires host python3"
  name="$(unique_name socket-mount)"
  copy_name="${name}-copy"
  workdir="$(new_workdir)"
  socket_dir="$(mktemp -d /tmp/agentctl-sock.XXXXXX)"
  register_dir_cleanup "$socket_dir"
  socket_one="$socket_dir/one.sock"
  socket_two="$socket_dir/two.sock"
  guest_socket="/tmp/agentctl-test.sock"
  server_script="$socket_dir/server.py"
  register_container_cleanup "$name"
  register_container_cleanup "$copy_name"

  cat >"$server_script" <<'PY'
import os
import socket
import sys

path, response = sys.argv[1:]
server = socket.socket(socket.AF_UNIX)
server.bind(path)
os.chmod(path, 0o666)
server.listen()
while True:
    connection, _ = server.accept()
    with connection:
        request = connection.recv(1024)
        connection.sendall(response.encode() + b":" + request)
PY
  python3 "$server_script" "$socket_one" one &
  register_pid_cleanup "$!"
  python3 "$server_script" "$socket_two" two &
  register_pid_cleanup "$!"
  for _ in 1 2 3 4 5; do
    [ -S "$socket_one" ] && [ -S "$socket_two" ] && break
    sleep 1
  done
  [ -S "$socket_one" ] && [ -S "$socket_two" ] || fail "host socket servers did not start"

  if ! image_exists agent-python; then
    run_capture "$AGENTCTL" build --image agent-python
    assert_status 0
  fi

  assert_guest_socket_response() {
    local target_name="$1"
    local expected="$2"
    run_capture "$AGENTCTL" exec --name "$target_name" --no-tty -- python3 -c \
      'import socket,sys; s=socket.socket(socket.AF_UNIX); s.connect(sys.argv[1]); s.sendall(b"ping"); print(s.recv(1024).decode())' \
      "$guest_socket"
    assert_status 0
    assert_contains "$expected:ping"
  }

  run_capture "$AGENTCTL" run --name "$name" --image agent-python --workdir "$workdir" \
    --mount-socket "$socket_one:$guest_socket" --cmd python3 -c \
    'import socket,sys; s=socket.socket(socket.AF_UNIX); s.connect(sys.argv[1]); s.sendall(b"ping"); print(s.recv(1024).decode())' \
    "$guest_socket"
  assert_status 0
  assert_contains "one:ping"

  run_capture "$AGENTCTL" start --name "$name"
  assert_status 0
  assert_guest_socket_response "$name" one
  run_capture "$AGENTCTL" restart --name "$name"
  assert_status 0
  assert_guest_socket_response "$name" one
  run_capture "$AGENTCTL" stop --name "$name"
  assert_status 0

  run_capture "$AGENTCTL" upgrade --name "$name" --no-backup
  assert_status 0
  run_capture "$AGENTCTL" start --name "$name"
  assert_status 0
  assert_guest_socket_response "$name" one
  run_capture "$AGENTCTL" stop --name "$name"
  assert_status 0

  run_capture "$AGENTCTL" upgrade --name "$name" --no-backup --mount-socket "$socket_two:$guest_socket"
  assert_status 0
  run_capture "$AGENTCTL" start --name "$name"
  assert_status 0
  assert_guest_socket_response "$name" two
  run_capture "$AGENTCTL" stop --name "$name"
  assert_status 0

  run_capture "$AGENTCTL" upgrade --name "$name" --new-name "$copy_name" --copy
  assert_status 0
  run_capture "$AGENTCTL" start --name "$copy_name"
  assert_status 0
  assert_guest_socket_response "$copy_name" two
  run_capture "$AGENTCTL" stop --name "$copy_name"
  assert_status 0

  run_capture "$AGENTCTL" upgrade --name "$name" --no-backup --unmount-socket "$guest_socket"
  assert_status 0
  run_capture "$CONTAINER_CMD" inspect "$name"
  assert_status 0
  printf '%s' "$RUN_OUTPUT" | jq -e --arg destination "$guest_socket" '
    (if type == "array" then .[0] else . end)
    | [(.configuration.mounts // .mounts // [])[]
       | (.destination // .dst // .target // .containerPath // "")]
    | index($destination) == null
  ' >/dev/null || fail "Expected socket mapping removal in inspect: $RUN_OUTPUT"
}

test_managed_mcp_bridge_lifecycle() {
  begin_test "managed MCP bridge exchanges traffic and survives start, restart, upgrade, and disable"
  local name workdir marker node_path definition added_definition replacement_definition registry port debug_dir http_pid http_port_file http_port credential token rotated_token expected_auth_file
  local dry_run_containers_before dry_run_containers_after dry_run_inspect_before dry_run_inspect_after

  command -v node >/dev/null 2>&1 || fail "managed MCP integration test requires host Node.js"
  name="$(unique_name managed-mcp)"
  workdir="$(new_workdir)"
  marker="$workdir/mcp-started"
  node_path="$(command -v node)"
  registry="$HOME/Library/Application Support/agentctl/mcp/$name.json"
  port=47123
  debug_dir="$TEST_ROOT/tmp/mcp/$name"
  mkdir -p "$debug_dir"
  chmod 700 "$TEST_ROOT/tmp" "$debug_dir" 2>/dev/null || true
  export AGENTCTL_MCP_LOG_DIR="$debug_dir"
  register_container_cleanup "$name"
  credential="${name}-http-token"
  token="phase4-test-token-${name}"
  rotated_token="${token}-rotated"
  register_mcp_credential_cleanup "$credential"
  printf '%s' "$token" | "$AGENTCTL" mcp credential set "$credential" --stdin >/dev/null
  http_port_file="$debug_dir/http-port"
  expected_auth_file="$debug_dir/expected-authorization.sha256"; printf 'Bearer %s' "$token" | shasum -a 256 | awk '{print $1}' >"$expected_auth_file"
  AGENTCTL_FAKE_HTTP_ABORTED="$debug_dir/http-aborted" AGENTCTL_FAKE_HTTP_EXPECTED_AUTH_HASH_FILE="$expected_auth_file" node "$TEST_ROOT/tests/fixtures/fake-http-mcp-server.mjs" >"$http_port_file" 2>"$debug_dir/http-upstream.log" &
  http_pid=$!; register_pid_cleanup "$http_pid"
  for _ in 1 2 3 4 5 6 7 8 9 10; do [ -s "$http_port_file" ] && break; sleep 0.1; done
  [ -s "$http_port_file" ] || fail "fake HTTP MCP upstream did not report its port"
  http_port="$(sed -n '1p' "$http_port_file")"

  # Reuse the current image on iterative runs. Set AGENTCTL_MCP_TEST_REBUILD=1
  # when validating image assembly itself or after changing feature assets.
  if ! image_exists agent-python || [ "${AGENTCTL_MCP_TEST_REBUILD:-0}" = 1 ]; then
    run_capture "$AGENTCTL" build --image agent-python --features mcp-bridge --rebuild
    assert_status 0
  fi

  definition="$(jq -cn \
    --arg command "$node_path" \
    --arg server "$TEST_ROOT/tests/fixtures/fake-mcp-server.mjs" \
    --arg marker "$marker" \
    --arg url "http://127.0.0.1:${http_port}/mcp?fixed=1" \
    --arg credential "$credential" \
    '[{name:"fake",command:$command,args:[$server],env:{AGENTCTL_FAKE_MCP_STARTED:$marker},shared:true},{name:"http-fake",type:"http",url:$url,bearer_token_keychain:$credential}]')"
  added_definition="$(jq -cn \
    --arg command "$node_path" \
    --arg server "$TEST_ROOT/tests/fixtures/fake-mcp-server.mjs" \
    '{name:"added",command:$command,args:[$server],shared:true}')"
  replacement_definition="$(jq -cn \
    --arg command "$node_path" \
    --arg server "$TEST_ROOT/tests/fixtures/fake-mcp-server.mjs" \
    --arg marker "$marker" \
    '[{name:"replacement",command:$command,args:[$server],env:{AGENTCTL_FAKE_MCP_STARTED:$marker},shared:true}]')"

  log "managed-mcp: creating bridge and checking lazy child startup"
  run_capture "$AGENTCTL" run --name "$name" --image agent-python --workdir "$workdir" \
    --mcp "$definition" --cmd sh -lc '
set -eu
test ! -e /workdir/mcp-started
codex mcp get fake --json | jq -e ".transport.type == \"streamable_http\" and .transport.url == \"http://127.0.0.1:47123/mcp/fake\"" >/dev/null
codex mcp get http-fake --json | jq -e ".transport.type == \"streamable_http\" and .transport.url == \"http://127.0.0.1:47123/mcp/http-fake\"" >/dev/null
if curl -fsS --max-time 1 "http://host.container.internal:'"$http_port"'/mcp?fixed=1" >/dev/null 2>&1; then
  echo "loopback-only host MCP unexpectedly reachable through the VM gateway" >&2
  exit 1
fi
http_response="$(curl -fsS -X POST -H "content-type: application/json" \
  --data "{\"jsonrpc\":\"2.0\",\"id\":41,\"method\":\"tools/list\"}" \
  http://127.0.0.1:47123/mcp/http-fake)"
printf "%s" "$http_response" | jq -e ".authorization_matches == true and .url == \"/mcp?fixed=1\"" >/dev/null
response=""
curl_error=/tmp/agentctl-mcp-curl-error
for attempt in 1 2 3 4 5 6 7 8 9 10; do
  response="$(curl -fsS -X POST -H "content-type: application/json" \
    --data "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{}}" \
    http://127.0.0.1:47123/mcp/fake 2>"$curl_error")" && break
  sleep 1
done
if [ -s "$curl_error" ]; then cat "$curl_error" >&2; fi
printf "MCP response: %s\n" "$response" >&2
printf "%s" "$response" | jq -e ".result.serverInfo.name == \"fake\"" >/dev/null
second="$(curl -fsS -X POST -H "content-type: application/json" \
  --data "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"initialize\",\"params\":{}}" \
  http://127.0.0.1:47123/mcp/fake)"
printf "%s" "$second" | jq -e ".result.serverInfo.name == \"fake\"" >/dev/null
test -s /workdir/mcp-started
test "$(wc -l </workdir/mcp-started | tr -d " ")" = 1
  '
  if [ "$RUN_STATUS" -ne 0 ]; then
    printf '%s\n' '--- managed MCP run output ---' >&2
    printf '%s\n' "$RUN_OUTPUT" >&2
    printf '%s\n' '--- host MCP relay logs ---' >&2
    find "$debug_dir" -maxdepth 1 -name 'mcp-*.log' -type f -print -exec sed -n '1,200p' {} \; >&2 || true
    printf '%s\n' '--- guest MCP proxy logs ---' >&2
    find "$debug_dir" -maxdepth 1 -name 'guest-*.log' -type f -print -exec sed -n '1,200p' {} \; >&2 || true
  fi
  assert_status 0
  if [ ! -s "$marker" ]; then
    printf '%s\n' "$RUN_OUTPUT" >&2
    ls -la "$workdir" >&2 || true
    fail "Expected fake MCP child to start on the first request"
  fi
  [ "$(wc -l <"$marker" | tr -d ' ')" = 1 ] || fail "Expected repeated sessionless requests to reuse one MCP child"
  [ -f "$registry" ] || fail "Expected private MCP registry: $registry"
  [ "$(stat -f '%Lp' "$registry")" = 600 ] || fail "Expected MCP registry mode 0600"
  if grep -Fq -- "$marker" "$registry"; then
    fail "Literal MCP environment value was persisted in the registry"
  fi
  jq -e --arg credential "$credential" '.schema_version==3 and any(.servers[]; .name=="http-fake" and .bearer_token_keychain==$credential and (has("resolved_headers")|not))' "$registry" >/dev/null \
    || fail "Expected safe HTTP credential reference in registry"
  grep -Fq -- "$token" "$registry" && fail "HTTP MCP Keychain value was persisted in the registry"
  if lsof -nP -iTCP:47123 -sTCP:LISTEN 2>/dev/null | grep -q agentctl; then fail "agentctl unexpectedly opened a host TCP listener on the guest MCP port"; fi

  log "managed-mcp: reusing the persisted bridge through plain run"
  run_capture "$AGENTCTL" run --name "$name" --cmd true
  assert_status 0

  assert_mcp_initialize() {
    run_capture "$AGENTCTL" exec --name "$name" --no-tty -- sh -lc '
curl -fsS -X POST -H "content-type: application/json" \
  --data "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{}}" \
  http://127.0.0.1:'"$port"'/mcp/fake | jq -e ".result.serverInfo.name == \"fake\"" >/dev/null
    '
    assert_status 0
  }

  log "managed-mcp: checking start and restart supervision"
  run_capture "$AGENTCTL" start --name "$name"
  assert_status 0
  assert_mcp_initialize

  log "managed-mcp: adding a live definition"
  run_capture "$AGENTCTL" mcp add --name "$name" "$added_definition"
  assert_status 0; assert_contains "Added managed MCP definition(s)"

  log "managed-mcp: listing live definitions"
  run_capture "$AGENTCTL" mcp list --name "$name"
  assert_status 0
  assert_contains "added"
  assert_contains "Transport            stdio"
  assert_contains "Command              '$node_path' '$TEST_ROOT/tests/fixtures/fake-mcp-server.mjs'"
  assert_contains "Upstream origin      http://127.0.0.1:$http_port"
  assert_contains "Bearer token         Keychain $credential (present)"
  assert_not_contains "/mcp?fixed=1"; assert_not_contains "$token"

  run_capture "$AGENTCTL" mcp list --name "$name" added
  assert_status 0
  assert_contains "Command              '$node_path' '$TEST_ROOT/tests/fixtures/fake-mcp-server.mjs'"
  assert_not_contains "http-fake"

  log "managed-mcp: capturing server stderr and reporting bridge status"
  run_capture "$AGENTCTL" exec --name "$name" --no-tty -- sh -lc '
curl -fsS -X POST -H "content-type: application/json" \
  --data "{\"jsonrpc\":\"2.0\",\"id\":73,\"method\":\"test/stderr\"}" \
  http://127.0.0.1:'"$port"'/mcp/fake >/dev/null
  '
  assert_status 0
  run_capture "$AGENTCTL" mcp status --name "$name"
  assert_status 0
  assert_contains "host relay healthy"
  assert_contains "guest loopback proxy healthy"
  assert_contains "Latest server stderr"
  assert_contains "server emitted stderr; see host relay log"
  assert_not_contains "external script failed safely"
  grep -Fq 'external script failed safely' "$debug_dir"/mcp-*.log \
    || fail "Expected managed MCP relay log to contain server stderr"

  log "managed-mcp: verifying the added Codex endpoint and relay route"
  run_capture "$AGENTCTL" exec --name "$name" --no-tty -- sh -lc '
set -e
codex_json="$(codex mcp get added --json)"
printf "%s\n" "$codex_json" | jq -e ".transport.url == \"http://127.0.0.1:'"$port"'/mcp/added\"" >/dev/null || {
  printf "Unexpected Codex MCP definition: %s\n" "$codex_json" >&2
  exit 1
}
response="$(curl -fsS -X POST -H "content-type: application/json" \
  --data "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{}}" \
  http://127.0.0.1:'"$port"'/mcp/added)"
printf "%s\n" "$response" | jq -e ".result.serverInfo.name == \"fake\"" >/dev/null || {
  printf "Unexpected added MCP route response: %s\n" "$response" >&2
  exit 1
}
  '
  assert_status 0

  log "managed-mcp: accepting an identical live definition"
  run_capture "$AGENTCTL" mcp add --name "$name" "$added_definition"
  assert_status 0; assert_contains "already configured"

  log "managed-mcp: removing a live definition"
  run_capture "$AGENTCTL" mcp remove --name "$name" added
  assert_status 0; assert_contains "Removed managed MCP definition added"

  log "managed-mcp: verifying removal from Codex and the relay"
  run_capture "$AGENTCTL" exec --name "$name" --no-tty -- sh -lc '
if codex mcp get added --json >/dev/null 2>&1; then
  echo "Codex still contains removed managed MCP server: added" >&2
  exit 1
fi
response_file=/tmp/agentctl-mcp-removed-response.json
status="$(curl -sS -o "$response_file" -w "%{http_code}" -X POST --data "{}" http://127.0.0.1:'"$port"'/mcp/added)"
[ "$status" = 503 ] || {
  printf "Removed MCP relay route returned HTTP %s instead of 503\n" "$status" >&2
  cat "$response_file" >&2
  exit 1
}
jq -e ".error == \"MCP server is not configured: added\"" "$response_file" >/dev/null || {
  printf "Unexpected removed MCP route response: " >&2
  cat "$response_file" >&2
  exit 1
}
  '
  assert_status 0

  log "managed-mcp: rotating and removing Keychain-backed HTTP credentials"
  printf '%s' "$rotated_token" | "$AGENTCTL" mcp credential set "$credential" --stdin >/dev/null
  printf 'Bearer %s' "$rotated_token" | shasum -a 256 | awk '{print $1}' >"$expected_auth_file"
  run_capture "$AGENTCTL" exec --name "$name" --no-tty -- sh -lc 'curl -fsS -X POST --data "{}" http://127.0.0.1:'"$port"'/mcp/http-fake | jq -e ".authorization_matches == false" >/dev/null'
  assert_status 0
  run_capture "$AGENTCTL" restart --name "$name"; assert_status 0
  run_capture "$AGENTCTL" exec --name "$name" --no-tty -- sh -lc 'curl -fsS -X POST --data "{}" http://127.0.0.1:'"$port"'/mcp/http-fake | jq -e ".authorization_matches == true" >/dev/null'
  assert_status 0
  "$AGENTCTL" mcp credential delete "$credential" >/dev/null
  run_capture "$AGENTCTL" restart --name "$name"; assert_status 0
  run_capture "$AGENTCTL" exec --name "$name" --no-tty -- sh -lc 'test "$(curl -sS -o /tmp/mcp-missing.json -w "%{http_code}" -X POST --data "{}" http://127.0.0.1:'"$port"'/mcp/http-fake)" = 503'
  assert_status 0
  run_capture "$AGENTCTL" doctor --name "$name"
  assert_status 1; assert_contains "missing MCP Keychain credentials: $credential"
  printf '%s' "$rotated_token" | "$AGENTCTL" mcp credential set "$credential" --stdin >/dev/null
  run_capture "$AGENTCTL" restart --name "$name"; assert_status 0
  run_capture "$AGENTCTL" restart --name "$name"
  assert_status 0
  assert_mcp_initialize

  run_capture "$AGENTCTL" doctor --name "$name"
  assert_status 0
  assert_contains "Doctor managed MCP bridge"
  assert_contains "definitions: fake"
  assert_contains "guest-to-host MCP route healthy"

  run_capture "$AGENTCTL" doctor --host
  assert_contains "Managed MCP relays"
  assert_contains "Container $name"
  assert_contains "container-scoped relays normally have parent PID 1"
  assert_contains "process agentctl-mcp-relay:$name"

  log "managed-mcp: checking stopped-container doctor supervision"
  local starts_before_doctor
  starts_before_doctor="$(wc -l <"$marker" | tr -d ' ')"
  run_capture "$AGENTCTL" stop --name "$name"
  assert_status 0
  log "managed-mcp: deferring a stopped-container definition until managed start"
  run_capture "$AGENTCTL" mcp add --name "$name" "$added_definition"
  assert_status 0
  run_capture "$CONTAINER_CMD" ls --quiet
  if printf '%s\n' "$RUN_OUTPUT" | grep -Fqx -- "$name"; then fail "MCP add unexpectedly started a stopped container"; fi
  run_capture "$AGENTCTL" start --name "$name"
  assert_status 0
  run_capture "$AGENTCTL" exec --name "$name" --no-tty -- sh -lc \
    'codex mcp get added --json | jq -e ".transport.url == \"http://127.0.0.1:'"$port"'/mcp/added\"" >/dev/null'
  assert_status 0
  run_capture "$AGENTCTL" stop --name "$name"
  assert_status 0
  log "managed-mcp: refreshing a stopped container with an expired relay socket"
  run_capture "$AGENTCTL" refresh --name "$name"
  assert_status 0
  assert_contains "Refresh complete: $name"
  run_capture "$CONTAINER_CMD" ls --quiet
  if printf '%s\n' "$RUN_OUTPUT" | grep -Fqx -- "$name"; then fail "Refresh did not restore the stopped container state"; fi
  run_capture "$AGENTCTL" doctor --host
  assert_contains "Container $name"
  assert_contains "host relay inactive because the container is stopped"
  run_capture "$AGENTCTL" doctor --name "$name"
  assert_status 0
  assert_contains "host relay inactive because the container is stopped"
  assert_contains "Doctor confirmed managed MCP health after temporarily starting $name"
  assert_not_contains "host source unavailable or not a Unix socket"
  assert_not_contains "stopped-container published-socket problem"
  [ "$(wc -l <"$marker" | tr -d ' ')" = "$starts_before_doctor" ] || fail "Doctor health checks unexpectedly started the MCP child"
  run_capture "$CONTAINER_CMD" ls --quiet
  if printf '%s\n' "$RUN_OUTPUT" | grep -Fqx -- "$name"; then fail "Doctor did not restore the stopped container state"; fi
  run_capture "$AGENTCTL" doctor --host
  assert_contains "Container $name"
  assert_contains "host relay inactive because the container is stopped"
  log "managed-mcp: previewing an upgrade without starting the stopped source or relay"
  dry_run_containers_before="$("$CONTAINER_CMD" ls -a --quiet | sort)"
  dry_run_inspect_before="$("$CONTAINER_CMD" inspect "$name" | jq -cS .)"
  run_capture "$AGENTCTL" upgrade --name "$name" --dry-run
  assert_status 0
  assert_contains 'Installed packages, runtimes, and features were not inspected because the source is stopped'
  assert_contains 'Dry run complete: no container changes applied'
  assert_not_contains 'Unable to inspect installed OS packages'
  assert_not_contains 'not running'
  assert_not_contains 'not a Unix socket'
  container_running "$name" && fail "Upgrade dry-run started the source container"
  dry_run_containers_after="$("$CONTAINER_CMD" ls -a --quiet | sort)"
  dry_run_inspect_after="$("$CONTAINER_CMD" inspect "$name" | jq -cS .)"
  [ "$dry_run_containers_before" = "$dry_run_containers_after" ] || fail "Dry-run changed the container inventory"
  [ "$dry_run_inspect_before" = "$dry_run_inspect_after" ] || fail "Dry-run changed source container metadata"
  [ "$(wc -l <"$marker" | tr -d ' ')" = "$starts_before_doctor" ] || fail "Dry-run started an MCP child"
  run_capture "$AGENTCTL" doctor --host
  assert_contains "Container $name"
  assert_contains 'host relay inactive because the container is stopped'
  log "managed-mcp: replacing definitions during stopped-container upgrade"
  starts_before_doctor="$(wc -l <"$marker" | tr -d ' ')"
  port=48124
  run_capture "$AGENTCTL" upgrade --name "$name" --no-backup --mcp-port "$port" --mcp "$replacement_definition"
  assert_status 0
  [ "$(wc -l <"$marker" | tr -d ' ')" = "$starts_before_doctor" ] || fail "Stopped MCP upgrade preflight unexpectedly started the MCP child"

  log "managed-mcp: inspecting recovery in a stopped container with an expired relay socket"
  run_capture "$AGENTCTL" upgrade restore --name "$name" --status
  assert_status 0
  assert_contains 'Upgrade recovery plan'
  assert_contains "Starting container for upgrade recovery: $name"
  container_running "$name" && fail "Recovery status did not restore stopped MCP container state"
  run_capture "$AGENTCTL" upgrade restore --name "$name" --history
  assert_status 0
  container_running "$name" && fail "Recovery history did not restore stopped MCP container state"
  run_capture "$AGENTCTL" doctor --host
  assert_contains "Container $name"
  assert_contains 'host relay inactive because the container is stopped'
  [ "$(wc -l <"$marker" | tr -d ' ')" = "$starts_before_doctor" ] || fail "Recovery inspection unexpectedly started the MCP child"
  run_capture "$AGENTCTL" start --name "$name"
  assert_status 0
  run_capture "$AGENTCTL" exec --name "$name" --no-tty -- sh -lc '
set -e
codex mcp get replacement --json | jq -e ".transport.url == \"http://127.0.0.1:'"$port"'/mcp/replacement\"" >/dev/null
! codex mcp get fake --json >/dev/null 2>&1
! codex mcp get http-fake --json >/dev/null 2>&1
  '
  assert_status 0
  [ "$(wc -l <"$marker" | tr -d ' ')" = "$starts_before_doctor" ] || fail "Codex endpoint reconciliation unexpectedly connected to the MCP child"
  run_capture "$AGENTCTL" exec --name "$name" --no-tty -- sh -lc '
set -e
curl -fsS -X POST -H "content-type: application/json" \
  --data "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{}}" \
  http://127.0.0.1:'"$port"'/mcp/replacement | jq -e ".result.serverInfo.name == \"fake\"" >/dev/null
  '
  assert_status 0
  jq -e --argjson port "$port" '[.servers[].name] == ["replacement"] and .port == $port' "$registry" >/dev/null \
    || fail "Stopped-container upgrade did not persist replacement MCP definitions: $(cat "$registry")"

  log "managed-mcp: disabling bridge"
  run_capture "$AGENTCTL" upgrade --name "$name" --no-backup --disable-mcp
  assert_status 0
  run_capture "$AGENTCTL" exec --name "$name" --no-tty -- sh -lc '! codex mcp get replacement --json >/dev/null 2>&1'
  assert_status 0
  [ ! -e "$registry" ] || fail "Expected --disable-mcp to remove the registry"
  run_capture "$CONTAINER_CMD" inspect "$name"
  assert_status 0
  printf '%s' "$RUN_OUTPUT" | jq -e '
    (if type == "array" then .[0] else . end)
    | [(.configuration.mounts // [])[] | (.destination // .dst // "")]
    | index("/run/agentctl/mcp-host.sock") == null
  ' >/dev/null || fail "Expected --disable-mcp to remove managed socket wiring"
}

test_host_artifacts_lifecycle() {
  begin_test "host-artifacts imports authorized files and survives managed lifecycle changes"
  local name workdir sources file arguments registry grant_id copy_name status_json
  name="$(unique_name host-artifacts)"; copy_name="${name}-copy"
  workdir="$(new_workdir)"; sources="$(new_workdir)"; file="$sources/artifact.txt"
  registry="$HOME/Library/Application Support/agentctl/mcp/$name.json"
  register_container_cleanup "$name"; register_container_cleanup "$copy_name"
  cp "$TEST_ROOT/tests/fixtures/artifact-mcp-client.mjs" "$workdir/artifact-mcp-client.mjs"
  printf 'approved host artifact\n' >"$file"
  if ! image_exists agent-python; then
    run_capture "$AGENTCTL" build --image agent-python --features mcp-bridge
    assert_status 0
  fi
  run_capture "$AGENTCTL" run --name "$name" --image agent-python --workdir "$workdir" --mcp host-artifacts --cmd true
  assert_status 0
  # run restores the initial stopped state after its command exits. Subsequent
  # MCP client calls need a detached start, including the denied-source check.
  run_capture "$AGENTCTL" start --name "$name"
  assert_status 0
  arguments="$(jq -cn --arg path "$file" '{sourcePath:$path,destinationName:"imported.txt"}')"
  run_capture "$AGENTCTL" exec --name "$name" --no-tty -- node /workdir/artifact-mcp-client.mjs \
    http://127.0.0.1:47123/mcp/host-artifacts import_artifact "$arguments"
  [ "$RUN_STATUS" -ne 0 ] || fail "Ungranted host source was imported"
  assert_contains "Source path is not authorized by host-artifacts grants"
  run_capture "$AGENTCTL" mcp artifacts allow-file --name "$name" "$file"
  assert_status 0
  run_capture "$AGENTCTL" exec --name "$name" --no-tty -- node /workdir/artifact-mcp-client.mjs \
    http://127.0.0.1:47123/mcp/host-artifacts import_artifact "$arguments"
  assert_status 0
  printf '%s' "$RUN_OUTPUT" | jq -e '.result.structuredContent.workspacePath=="/workdir/.host-artifacts/imported.txt"' >/dev/null || fail "Imported artifact path missing"
  cmp "$file" "$workdir/.host-artifacts/imported.txt" || fail "Imported artifact bytes differ"
  run_capture "$AGENTCTL" mcp artifacts list --name "$name" --json
  assert_status 0
  grant_id="$(printf '%s' "$RUN_OUTPUT" | jq -r '.grants[]|select(.origin=="explicit")|.id')"
  # Remove the managed helper while running, then prove refresh restores it
  # without relying on the configure-on-start path.
  run_capture "$CONTAINER_CMD" exec -u 0 "$name" rm /usr/local/lib/agentctl/host-artifacts-writer.mjs
  assert_status 0
  run_capture "$AGENTCTL" refresh --name "$name"
  assert_status 0
  arguments="$(jq -cn --arg path "$file" '{sourcePath:$path,destinationName:"after-running-refresh.txt"}')"
  run_capture "$AGENTCTL" exec --name "$name" --no-tty -- node /workdir/artifact-mcp-client.mjs \
    http://127.0.0.1:47123/mcp/host-artifacts import_artifact "$arguments"
  assert_status 0
  cmp "$file" "$workdir/.host-artifacts/after-running-refresh.txt" || fail "Running refresh did not restore artifact imports"
  if [ -x /usr/bin/xcrun ]; then
    run_capture "$AGENTCTL" mcp add --name "$name" xcode
    assert_status 0
    run_capture "$AGENTCTL" mcp artifacts list --name "$name" --json
    assert_status 0
    printf '%s' "$RUN_OUTPUT" | jq -e 'any(.presets[]; .name=="xcode" and .origin=="automatic")' >/dev/null || fail "Xcode pair did not derive artifact permissions"
    run_capture "$AGENTCTL" mcp remove --name "$name" xcode
    assert_status 0
  fi
  run_capture "$AGENTCTL" stop --name "$name"
  assert_status 0
  run_capture "$AGENTCTL" refresh --name "$name"
  assert_status 0
  run_capture "$AGENTCTL" start --name "$name"
  assert_status 0
  run_capture "$AGENTCTL" restart --name "$name"
  assert_status 0
  run_capture "$AGENTCTL" exec --name "$name" --no-tty -- node /workdir/artifact-mcp-client.mjs \
    http://127.0.0.1:47123/mcp/host-artifacts host_artifacts_status
  assert_status 0
  printf '%s' "$RUN_OUTPUT" | jq -e --arg id "$grant_id" 'any(.result.structuredContent.grants[]; .id==$id)' >/dev/null || fail "Grant did not survive restart"

  run_capture "$AGENTCTL" exec --name "$name" --no-tty -- sh -c 'mkdir /workdir/other; ln -s /workdir/other /workdir/.host-artifacts/escape'
  assert_status 0
  arguments="$(jq -cn --arg path "$file" '{sourcePath:$path,destinationName:"escape/file.txt"}')"
  run_capture "$AGENTCTL" exec --name "$name" --no-tty -- node /workdir/artifact-mcp-client.mjs \
    http://127.0.0.1:47123/mcp/host-artifacts import_artifact "$arguments"
  [ "$RUN_STATUS" -ne 0 ] || fail "Destination symlink was followed"
  [ ! -e "$workdir/other/file.txt" ] || fail "Import escaped its destination"

  run_capture "$AGENTCTL" upgrade --name "$name" --new-name "$copy_name" --copy --no-backup
  assert_status 0
  run_capture "$AGENTCTL" start --name "$copy_name"
  assert_status 0
  run_capture "$AGENTCTL" exec --name "$copy_name" --no-tty -- node /workdir/artifact-mcp-client.mjs \
    http://127.0.0.1:47123/mcp/host-artifacts host_artifacts_status
  assert_status 0
  printf '%s' "$RUN_OUTPUT" | jq -e --arg name "$copy_name" --arg id "$grant_id" '.result.structuredContent.container==$name and any(.result.structuredContent.grants[]; .id==$id)' >/dev/null || fail "Copy did not preserve grants or rebind the owning container"

  run_capture "$AGENTCTL" mcp artifacts revoke --name "$name" "$grant_id"
  assert_status 0
  arguments="$(jq -cn --arg path "$file" '{sourcePath:$path,destinationName:"after-revoke.txt"}')"
  run_capture "$AGENTCTL" exec --name "$name" --no-tty -- node /workdir/artifact-mcp-client.mjs \
    http://127.0.0.1:47123/mcp/host-artifacts import_artifact "$arguments"
  [ "$RUN_STATUS" -ne 0 ] || fail "Revoked host source was imported"
  assert_contains "Source path is not authorized by host-artifacts grants"
  jq -e '.schema_version==3 and .servers[0].builtin=="host-artifacts"' "$registry" >/dev/null || fail "Builtin registry schema is incorrect"
}

test_published_socket_lifecycle() {
  begin_test "container Unix socket publishing survives lifecycle and upgrade changes"
  local name copy_name running_copy_name collision_name workdir socket_dir host_one host_two guest_socket

  name="$(unique_name published-socket)"
  copy_name="${name}-copy"
  running_copy_name="${name}-running-copy"
  collision_name="${name}-collision"
  workdir="$(new_workdir)"
  socket_dir="$(mktemp -d /tmp/agentctl-published.XXXXXX)"
  socket_dir="$(CDPATH= cd -- "$socket_dir" && pwd -P)"
  chmod 700 "$socket_dir"
  register_dir_cleanup "$socket_dir"
  host_one="$socket_dir/one.sock"
  host_two="$socket_dir/two.sock"
  guest_socket="/tmp/agentctl-published-test.sock"
  register_container_cleanup "$name"
  register_container_cleanup "$copy_name"
  register_container_cleanup "$running_copy_name"
  register_container_cleanup "$collision_name"

  if ! image_exists agent-python; then
    run_capture "$AGENTCTL" build --image agent-python
    assert_status 0
  fi

  chmod 750 "$socket_dir"
  run_capture "$AGENTCTL" run --name "$collision_name" --image agent-python --workdir "$workdir" \
    --publish-socket "$host_one:$guest_socket" --cmd true
  assert_status 1
  assert_contains "inaccessible to group and other users"
  chmod 700 "$socket_dir"

  assert_collision_refused() {
    local collision_path="$1"
    run_capture "$AGENTCTL" run --name "$collision_name" --image agent-python --workdir "$workdir" \
      --publish-socket "$collision_path:$guest_socket" --cmd true
    assert_status 1
    assert_contains "already exists"
    [ -e "$collision_path" ] || [ -L "$collision_path" ] \
      || fail "agentctl removed the colliding host entry: $collision_path"
  }

  : >"$host_one"
  assert_collision_refused "$host_one"
  rm -f "$host_one"
  mkdir "$host_one"
  assert_collision_refused "$host_one"
  rmdir "$host_one"
  ln -s "$host_two" "$host_one"
  assert_collision_refused "$host_one"
  rm -f "$host_one"
  python3 -c 'import socket,sys; s=socket.socket(socket.AF_UNIX); s.bind(sys.argv[1]); s.close()' "$host_one"
  assert_collision_refused "$host_one"
  rm -f "$host_one"

  host_exchange() {
    local host_path="$1"
    log "published-socket: exchanging data through $host_path"
    run_capture python3 -c 'import socket,sys; s=socket.socket(socket.AF_UNIX); s.connect(sys.argv[1]); s.sendall(b"ping"); print(s.recv(1024).decode())' "$host_path"
    assert_status 0
    assert_contains "container:ping"
  }

  start_guest_server() {
    log "published-socket: starting non-root guest server in $1"
    run_capture "$AGENTCTL" exec --name "$1" --no-tty -- python3 -c \
      'import os,socket,sys; p=sys.argv[1]; os.path.exists(p) and os.unlink(p); s=socket.socket(socket.AF_UNIX); s.bind(p); s.listen(); c,_=s.accept(); c.sendall(b"container:"+c.recv(1024)); c.close()' \
      "$guest_socket" &
    register_pid_cleanup "$!"
    sleep 1
  }

  log "published-socket: creating $name"
  run_capture "$AGENTCTL" run --name "$name" --image agent-python --workdir "$workdir" \
    --publish-socket "$host_one:$guest_socket" --cmd true
  assert_status 0
  [ ! -e "$host_one" ] || fail "Published listener remained after run stopped the container"

  log "published-socket: starting $name"
  run_capture "$AGENTCTL" start --name "$name"
  assert_status 0
  [ -S "$host_one" ] || fail "Published listener was not created on start"
  start_guest_server "$name"
  host_exchange "$host_one"
  log "published-socket: restarting $name"
  run_capture "$AGENTCTL" restart --name "$name"
  assert_status 0
  [ -S "$host_one" ] || fail "Published listener was not recreated on restart"
  log "published-socket: stopping $name"
  run_capture "$AGENTCTL" stop --name "$name"
  assert_status 0
  [ ! -e "$host_one" ] || fail "Published listener remained after stop"
  : >"$host_one"
  run_capture "$AGENTCTL" doctor --name "$name"
  assert_status 1
  assert_contains "stopped container left a published host entry behind"
  [ -f "$host_one" ] || fail "Doctor deleted a stopped-container host collision"
  rm -f "$host_one"

  log "published-socket: upgrading $name with an additional listener"
  run_capture "$AGENTCTL" upgrade --name "$name" --no-backup --publish-socket "$host_two:$guest_socket"
  assert_status 0
  [ ! -e "$host_one" ] && [ ! -e "$host_two" ] \
    || fail "Stopped-container upgrade left published listeners behind"
  run_capture "$CONTAINER_CMD" inspect "$name"
  assert_status 0
  printf '%s' "$RUN_OUTPUT" | jq -e --arg one "$host_one" --arg two "$host_two" '
    (if type == "array" then .[0] else . end)
    | [(.configuration.publishedSockets // [])[] | .hostPath]
    | index($one) != null and index($two) != null
  ' >/dev/null || fail "Upgrade did not preserve and add published mappings: $RUN_OUTPUT"
  run_capture "$AGENTCTL" start --name "$name"
  assert_status 0
  [ -S "$host_one" ] && [ -S "$host_two" ] \
    || fail "Starting the upgraded container did not create both published listeners"
  run_capture "$AGENTCTL" upgrade --name "$name" --new-name "$running_copy_name" --copy
  assert_status 1
  assert_contains "Cannot copy running container"
  container_exists "$name" || fail "Running-copy refusal removed the source container"
  [ -S "$host_one" ] && [ -S "$host_two" ] \
    || fail "Running-copy refusal disrupted source listeners"
  run_capture "$AGENTCTL" stop --name "$name"
  assert_status 0

  log "published-socket: copying stopped $name to $copy_name"
  run_capture "$AGENTCTL" upgrade --name "$name" --new-name "$copy_name" --copy
  assert_status 0
  [ ! -e "$host_one" ] && [ ! -e "$host_two" ] \
    || fail "Stopped-source copy left published listeners behind"
  run_capture "$CONTAINER_CMD" inspect "$copy_name"
  assert_status 0
  printf '%s' "$RUN_OUTPUT" | jq -e --arg one "$host_one" --arg two "$host_two" '
    (if type == "array" then .[0] else . end)
    | [(.configuration.publishedSockets // [])[] | .hostPath]
    | index($one) != null and index($two) != null
  ' >/dev/null || fail "Stopped-source copy did not preserve published mappings: $RUN_OUTPUT"
  run_capture "$AGENTCTL" start --name "$copy_name"
  assert_status 0
  [ -S "$host_one" ] && [ -S "$host_two" ] \
    || fail "Starting the stopped-source copy did not create both published listeners"
  run_capture "$AGENTCTL" stop --name "$copy_name"
  assert_status 0

  log "published-socket: removing one listener from $name"
  run_capture "$AGENTCTL" upgrade --name "$name" --no-backup --unpublish-socket "$host_one"
  assert_status 0
  run_capture "$CONTAINER_CMD" inspect "$name"
  assert_status 0
  printf '%s' "$RUN_OUTPUT" | jq -e --arg removed "$host_one" --arg kept "$host_two" '
    (if type == "array" then .[0] else . end)
    | [(.configuration.publishedSockets // [])[] | .hostPath]
    | index($removed) == null and index($kept) != null
  ' >/dev/null || fail "Expected targeted published socket removal in inspect: $RUN_OUTPUT"

  run_capture "$AGENTCTL" upgrade --name "$name" --no-backup \
    --publish-socket "$host_two:/tmp/agentctl-published-replacement.sock"
  assert_status 0
  run_capture "$CONTAINER_CMD" inspect "$name"
  assert_status 0
  printf '%s' "$RUN_OUTPUT" | jq -e --arg host "$host_two" '
    (if type == "array" then .[0] else . end)
    | [(.configuration.publishedSockets // [])[]
       | select(.hostPath == $host and .containerPath == "/tmp/agentctl-published-replacement.sock")]
    | length == 1
  ' >/dev/null || fail "Expected host-path replacement in inspect: $RUN_OUTPUT"
}

test_bootstrap_works_on_existing_alpine_container() {
  begin_test "bootstrap works on an existing Alpine container"
  local name

  name="$(unique_name bootstrap-alpine)"
  register_raw_container_cleanup "$name"

  run_capture "$CONTAINER_CMD" create --name "$name" docker.io/library/alpine:latest sleep infinity
  assert_status 0

  run_capture "$CONTAINER_CMD" start "$name"
  assert_status 0

  run_capture "$AGENTCTL" bootstrap --name "$name"
  assert_status 0
  assert_contains "Bootstrap complete: $name"

  run_capture "$AGENTCTL" runtime --name "$name" info codex
  assert_status 0
  printf '%s' "$RUN_OUTPUT" | jq -er '.runtime == "codex" and .install_method == "standalone-installer"' >/dev/null || fail "Expected runtime info JSON for codex after bootstrap, got: $RUN_OUTPUT"

  run_capture "$AGENTCTL" runtime --name "$name" install codex
  assert_status 0

  run_capture "$AGENTCTL" runtime --name "$name" list
  assert_status 0
  assert_contains "codex"

  run_capture "$AGENTCTL" feature --name "$name" info office
  assert_status 0
  printf '%s' "$RUN_OUTPUT" | jq -er '.feature == "office" and .capabilities.install == true and .installed == false' >/dev/null || fail "Expected feature info JSON for office after bootstrap, got: $RUN_OUTPUT"

  run_capture "$AGENTCTL" refresh --name "$name"
  assert_status 0
  assert_contains "Refresh complete: $name"

  run_capture "$CONTAINER_CMD" exec "$name" sh -lc 'test -f /etc/agentctl/bootstrap.json && test -x /usr/local/bin/agent.sh && test -f /etc/agentctl/runtimes.d/codex.json && test -f /etc/agentctl/features.d/office.json'
  assert_status 0
}

test_bootstrap_can_create_and_bootstrap_new_alpine_container() {
  begin_test "bootstrap can create and bootstrap a new Alpine container"
  local name
  local workdir

  name="$(unique_name bootstrap-create)"
  workdir="$(new_workdir)"
  register_raw_container_cleanup "$name"

  run_capture "$AGENTCTL" bootstrap --name "$name" --image docker.io/library/alpine:latest --workdir "$workdir"
  assert_status 0
  assert_contains "Bootstrap container ready: $name"
  assert_contains "Bootstrap complete: $name"

  if ! container_exists "$name"; then
    fail "Expected bootstrap-created container to exist: $name"
  fi
  if container_running "$name"; then
    fail "Expected bootstrap-created container to be stopped after bootstrap: $name"
  fi

  run_capture "$AGENTCTL" runtime --name "$name" info codex
  assert_status 0
  printf '%s' "$RUN_OUTPUT" | jq -er '.runtime == "codex" and .install_method == "standalone-installer"' >/dev/null || fail "Expected runtime info JSON for codex after create+bootstrap, got: $RUN_OUTPUT"

  run_capture "$AGENTCTL" feature --name "$name" info office
  assert_status 0
  printf '%s' "$RUN_OUTPUT" | jq -er '.feature == "office" and .capabilities.install == true' >/dev/null || fail "Expected feature info JSON for office after create+bootstrap, got: $RUN_OUTPUT"
}

test_bootstrap_works_on_existing_debian_container() {
  begin_test "bootstrap works on an existing Debian container"
  local name

  name="$(unique_name bootstrap-debian)"
  register_raw_container_cleanup "$name"

  run_capture "$CONTAINER_CMD" create --name "$name" docker.io/library/debian:stable-slim sleep infinity
  assert_status 0

  run_capture "$CONTAINER_CMD" start "$name"
  assert_status 0

  run_capture "$AGENTCTL" bootstrap --name "$name"
  assert_status 0
  assert_contains "Bootstrap complete: $name"

  run_capture "$AGENTCTL" runtime --name "$name" info codex
  assert_status 0
  printf '%s' "$RUN_OUTPUT" | jq -er '.runtime == "codex" and .install_method == "standalone-installer" and .installed == false' >/dev/null || fail "Expected runtime info JSON for codex after Debian bootstrap, got: $RUN_OUTPUT"

  run_capture "$AGENTCTL" feature --name "$name" info office
  assert_status 0
  printf '%s' "$RUN_OUTPUT" | jq -er '.feature == "office" and .capabilities.install == true and .installed == false' >/dev/null || fail "Expected feature info JSON for office after Debian bootstrap, got: $RUN_OUTPUT"

  run_capture "$AGENTCTL" refresh --name "$name"
  assert_status 0
  assert_contains "Refresh complete: $name"

  run_capture "$CONTAINER_CMD" exec "$name" sh -lc 'test -f /etc/agentctl/bootstrap.json && test -x /usr/local/bin/agent.sh && test -f /etc/agentctl/runtimes.d/codex.json && test -f /etc/agentctl/features.d/office.json'
  assert_status 0
  # Native Codex daemon identity checks require ps, absent from Debian slim.
  run_capture "$CONTAINER_CMD" exec -u 0 "$name" sh -c 'set -e; apt-get update; DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends procps; rm -rf /var/lib/apt/lists/*'
  assert_status 0
  # Bootstrap supplies adapters, not runtime executables. Install Codex before
  # exercising the update path; a raw Debian exec also lacks the login PATH.
  run_capture "$AGENTCTL" runtime --name "$name" install codex
  assert_status 0
  run_capture "$AGENTCTL" runtime --name "$name" info codex
  assert_status 0
  printf '%s' "$RUN_OUTPUT" | jq -e '.installed == true' >/dev/null || fail "Expected installed Codex before daemon repair test"
  # A restored home can retain launch logs while its package cache is excluded.
  run_capture "$AGENTCTL" exec --no-tty --name "$name" -- sh -c 'mkdir -p "$HOME/.codex/app-server-daemon"; touch "$HOME/.codex/app-server-daemon/daemon.stderr.log"'
  assert_status 0
  # Exercise the same startup preparation used by agent_runtime_run, without
  # needing an authenticated interactive TUI in this bootstrap fixture.
  run_capture "$AGENTCTL" exec --no-tty --name "$name" -- bash -c '. /usr/local/lib/agentctl/runtimes/codex.sh; codex_prepare_restored_daemon /opt/agentctl/bin/codex'
  assert_status 0
  assert_contains "Repaired Codex daemon package"
  run_capture "$AGENTCTL" runtime --name "$name" update codex
  assert_status 0
  run_capture "$AGENTCTL" exec --no-tty --name "$name" -- /opt/agentctl/bin/codex app-server daemon start
  assert_status 0
  run_capture "$AGENTCTL" exec --no-tty --name "$name" -- /opt/agentctl/bin/codex app-server daemon version
  assert_status 0
  printf '%s' "$RUN_OUTPUT" | jq -e '.status == "running"' >/dev/null || fail "Expected repaired native daemon to run"
  run_capture "$AGENTCTL" exec --no-tty --name "$name" -- /opt/agentctl/bin/codex app-server daemon stop
  assert_status 0

}

test_host_only_network_lifecycle_isolation_and_upgrade() {
  begin_test "host-only networks isolate external and cross-network traffic and survive upgrade"

  local network
  local other_network
  local server
  local peer
  local outsider
  local workdir
  local gateway
  local server_address
  local host_server_dir
  local host_server_log
  local host_server_pid
  local host_server_port
  local host_server_port_file
  local host_server_script
  network="$(unique_name internal-net)"
  other_network="$(unique_name other-net)"
  server="$(unique_name internal-server)"
  peer="$(unique_name internal-peer)"
  outsider="$(unique_name internal-outsider)"
  workdir="$(new_workdir)"
  register_network_cleanup "$network"
  register_network_cleanup "$other_network"
  register_container_cleanup "$server"
  register_container_cleanup "$peer"
  register_container_cleanup "$outsider"

  ensure_agent_plain_image

  run_capture "$AGENTCTL" network create --internal "$network"
  assert_status 0
  run_capture "$AGENTCTL" network create --internal "$other_network"
  assert_status 0
  run_capture "$AGENTCTL" network list
  assert_status 0
  assert_contains "$network"
  assert_contains "yes"

  run_capture "$AGENTCTL" run --name "$server" --image agent-plain --workdir "$workdir" --network "$network" --cmd true
  assert_status 0
  run_capture "$AGENTCTL" start --name "$server"
  assert_status 0
  log "host-only: checking same-network connectivity"
  run_capture "$AGENTCTL" exec --name "$server" --no-tty -- sh -lc 'nohup node -e '\''require("http").createServer((_request, response) => response.end("ok")).listen(18080, "0.0.0.0")'\'' >/tmp/agentctl-network-server.log 2>&1 &'
  assert_status 0
  run_capture "$CONTAINER_CMD" inspect "$server"
  assert_status 0
  if ! server_address="$(printf '%s' "$RUN_OUTPUT" | jq -er --arg network "$network" '
    (if type == "array" then .[0] else . end)
    | first(
        (.networks // .status.networks // [])[]
        | select((.network // .name // .id) == $network)
        | (.address // .ipv4Address // empty)
        | split("/")[0]
      )
  ')"; then
    fail "Unable to parse server address on network $network from container inspect: $RUN_OUTPUT"
  fi
  [ -n "$server_address" ] || fail "Unable to determine server address on network $network"
  sleep 1
  run_capture "$AGENTCTL" exec --name "$server" --no-tty -- curl -fsS --connect-timeout 3 --max-time 5 http://127.0.0.1:18080
  if [ "$RUN_STATUS" -ne 0 ]; then
    printf '%s\n' "$RUN_OUTPUT" >&2
    "$AGENTCTL" exec --name "$server" --no-tty -- sh -lc 'ps -ef; cat /tmp/agentctl-network-server.log 2>/dev/null || true' >&2 || true
    fail "Expected the network test server to answer inside its own container"
  fi

  # Apple container's own host-only test attaches the client after the server
  # and network are running. Preserve that ordering because vmnet attachment
  # initialization can otherwise race peer reachability.
  run_capture "$AGENTCTL" run --name "$peer" --image agent-plain --workdir "$workdir" --network "$network" --cmd true
  assert_status 0
  run_capture "$AGENTCTL" run --name "$outsider" --image agent-plain --workdir "$workdir" --network "$other_network" --cmd true
  assert_status 0
  run_capture "$AGENTCTL" start --name "$peer"
  assert_status 0
  run_capture "$AGENTCTL" start --name "$outsider"
  assert_status 0
  run_capture "$AGENTCTL" exec --name "$peer" --no-tty -- curl -fsS --retry 10 --retry-connrefused --retry-delay 1 --connect-timeout 3 --max-time 20 "http://$server_address:18080"
  if [ "$RUN_STATUS" -ne 0 ]; then
    printf '%s\n' "$RUN_OUTPUT" >&2
    "$AGENTCTL" exec --name "$server" --no-tty -- sh -lc 'ps -ef; printf "\n--- server log ---\n"; cat /tmp/agentctl-network-server.log 2>/dev/null || true' >&2 || true
    "$CONTAINER_CMD" inspect "$server" "$peer" >&2 || true
    fail "Expected same-network connection to $server_address:18080 to succeed"
  fi

  log "host-only: checking cross-network and external isolation"
  run_capture "$AGENTCTL" exec --name "$outsider" --no-tty -- curl -fsS --connect-timeout 3 --max-time 5 "http://$server_address:18080"
  [ "$RUN_STATUS" -ne 0 ] || fail "Expected distinct host-only networks to be isolated"
  run_capture "$AGENTCTL" exec --name "$peer" --no-tty -- curl -fsS --connect-timeout 3 --max-time 5 https://example.com/
  [ "$RUN_STATUS" -ne 0 ] || fail "Expected a host-only network to have no external route"
  log "host-only: checking online-mode rejection and host alias"
  run_capture "$AGENTCTL" run --name "$peer" --online --cmd true
  assert_status 1
  assert_contains "Online mode cannot use a host-only network"

  run_capture "$AGENTCTL" host-address --network "$network"
  assert_status 0
  gateway="$RUN_OUTPUT"
  [ -n "$gateway" ] || fail "Expected a host gateway for network $network"
  run_capture "$AGENTCTL" exec --name "$peer" --no-tty -- awk -v gateway="$gateway" '$1 == gateway && $2 == "host.container.internal" { found=1 } END { exit !found }' /etc/hosts
  assert_status 0

  log "host-only: checking connectivity to a host service"
  command -v python3 >/dev/null 2>&1 || fail "The host-only host-service test requires python3 on the macOS host"
  host_server_dir="$(new_workdir)"
  host_server_script="$host_server_dir/server.py"
  host_server_port_file="$host_server_dir/port"
  host_server_log="$host_server_dir/server.log"
  printf 'host-only gateway reached\n' >"$host_server_dir/index.html"
  cat >"$host_server_script" <<'PY'
import http.server
import pathlib
import sys

address, port_file, directory = sys.argv[1:]
handler = lambda *args, **kwargs: http.server.SimpleHTTPRequestHandler(
    *args, directory=directory, **kwargs
)
server = http.server.ThreadingHTTPServer((address, 0), handler)
pathlib.Path(port_file).write_text(str(server.server_port), encoding="utf-8")
server.serve_forever()
PY
  python3 "$host_server_script" "$gateway" "$host_server_port_file" "$host_server_dir" >"$host_server_log" 2>&1 &
  host_server_pid=$!
  register_pid_cleanup "$host_server_pid"
  for _ in 1 2 3 4 5; do
    [ -s "$host_server_port_file" ] && break
    kill -0 "$host_server_pid" >/dev/null 2>&1 || break
    sleep 1
  done
  if [ ! -s "$host_server_port_file" ]; then
    cat "$host_server_log" >&2 || true
    fail "Unable to start a host HTTP server on host-only gateway $gateway"
  fi
  host_server_port="$(cat "$host_server_port_file")"
  run_capture "$AGENTCTL" exec --name "$peer" --no-tty -- curl -fsS --connect-timeout 3 --max-time 10 "http://host.container.internal:$host_server_port/"
  if [ "$RUN_STATUS" -ne 0 ]; then
    printf '%s\n' "$RUN_OUTPUT" >&2
    cat "$host_server_log" >&2 || true
    fail "Expected host-only container to reach the host service at $gateway:$host_server_port"
  fi
  assert_contains "host-only gateway reached"

  log "host-only: checking upgrade preservation and deletion safety"
  run_capture "$AGENTCTL" upgrade --name "$peer" --image agent-plain --no-backup
  assert_status 0
  run_capture "$CONTAINER_CMD" inspect "$peer"
  assert_status 0
  printf '%s' "$RUN_OUTPUT" | jq -e --arg network "$network" '
    (if type == "array" then .[0] else . end)
    | ((.configuration.networks // .status.networks // .networks // []) | tostring)
    | contains($network)
  ' >/dev/null || fail "Expected upgrade to preserve network $network"

  run_capture "$AGENTCTL" network rm "$network"
  [ "$RUN_STATUS" -ne 0 ] || fail "Expected deletion of an attached network to fail"
}

main() {
  require_host_prereqs

  log "Using agentctl at $AGENTCTL"
  log "Using agentctl implementation at $AGENTCTL_IMPL"
  log "Using container runtime command $CONTAINER_CMD"
  log "Running host test tier: $TEST_TIER"
  log "macOS may prompt for Local Network access. Allow access if prompted so the networking checks can run."
  if [ -n "$TEST_FILTER" ]; then
    log "Filtering host tests by: $TEST_FILTER"
  fi
  if [ -n "$TEST_START_FROM" ]; then
    log "Running host tests from: $TEST_START_FROM"
  fi
  start_leak_tracking

  run_selected_test test_temp_run_removes_container "run --temp removes the named container" smoke
  run_selected_test test_named_run_persists_until_rm "named run persists until explicit removal" smoke
  run_selected_test test_pid1_reaps_zombies "new containers reap zombies after start and restart" smoke
  run_selected_test test_upgrade_enables_zombie_reaping "upgrading a sleep-only container enables zombie reaping and preserves state" full
  run_selected_test test_build_rebuild_stops_buildkit "build --rebuild stops buildkit after a successful build" full
  run_selected_test test_images_prune_preserves_container_referenced_digest "images prune preserves every ref for a stopped container digest" full
  run_selected_test test_upgrade_no_backup_preserves_state "upgrade --no-backup preserves state without creating backup images" full
  run_selected_test test_upgrade_restores_tagged_apk_packages_through_recovery "upgrade defers tagged APK packages and restores them interactively or with --restore=all" full
  run_selected_test test_upgrade_recovery_unavailable_dpkg_and_stopped_status "upgrade recovery skips unavailable DPKG requests and preserves stopped state" full
  run_selected_test test_upgrade_batches_dpkg_recovery "upgrade restores DPKG packages in one recovery transaction" full
  run_selected_test test_upgrade_with_backup_creates_recovery_image "upgrade creates a backup image by default" full
  run_selected_test test_upgrade_backup_restores_home_and_boots_rescue_image "upgrade backup restores home state and creates a bootable full-rootfs rescue image" full
  run_selected_test test_codex_state_migration_round_trip "Codex state migration captures managed backups, preserves directory access, and restores into a fresh container" full
  run_selected_test test_codex_state_migration_managed_mcp "Codex state migration restores into a stopped managed MCP target" full
  run_selected_test test_upgrade_preflight_failure_keeps_container "upgrade preflight failure leaves the original container intact" full
  run_selected_test test_codex_defaults_cleanup "Codex defaults cleanup preserves active configuration until reset" smoke
  run_selected_test test_run_reset_config_restores_image_defaults "run --reset-config restores config, models, and AGENTS symlink" smoke
  run_selected_test test_refresh_reset_config_restores_defaults_and_stopped_state "refresh --reset-config restores defaults and preserves stopped state" smoke
  run_selected_test test_image_contains_runtime_defaults_and_version_markers "image contains normalized defaults and separate version markers" smoke
  run_selected_test test_upgrade_overwrite_config_restores_image_defaults "upgrade --overwrite-config restores config, models, and AGENTS symlink" full
  run_selected_test test_system_manifest_requested_packages_on_agent_plain_apk "system manifest reports requested apk packages on agent-plain" full
  run_selected_test test_system_manifest_requested_packages_on_agent_swift_dpkg "system manifest reports requested dpkg packages on agent-swift" full
  run_selected_test test_runtime_management_commands_work_for_existing_container "runtime list, info, capabilities, and use work for an existing container" smoke
  run_selected_test test_refresh_pushes_runtime_registry_into_existing_container "refresh updates the runtime registry in an existing container" smoke
  run_selected_test test_runtime_info_claude_works_after_refresh_on_stopped_container "runtime info claude works after refresh when the container is stopped" smoke
  run_selected_test test_tool_home_smoke_codex_external_home "tool-home smoke keeps Codex tools outside mounted home" smoke
  run_selected_test test_tool_home_smoke_claude_external_home_when_installed "tool-home smoke keeps Claude tools outside mounted home when installed" smoke
  run_selected_test test_feature_office_install_works_on_agent_python "feature install office works on agent-python" full
  run_selected_test test_build_local_dependency_reference "local dependency builds use the current registry-qualified image" full
  run_selected_test test_ssh_feature_build_and_forwarding_lifecycle "SSH forwarding feature preinstall survives upgrade and can be disabled" full
  run_selected_test test_host_socket_mount_lifecycle "host Unix socket mount survives restart, upgrade, replacement, copy, and removal" full
  run_selected_test test_managed_mcp_bridge_lifecycle "managed MCP bridge exchanges traffic and survives start, restart, upgrade, and disable" full
  run_selected_test test_host_artifacts_lifecycle "host-artifacts imports authorized files and survives managed lifecycle changes" full
  run_selected_test test_published_socket_lifecycle "container Unix socket publishing survives lifecycle and upgrade changes" full
  run_selected_test test_bootstrap_works_on_existing_alpine_container "bootstrap works on an existing Alpine container" full
  run_selected_test test_bootstrap_can_create_and_bootstrap_new_alpine_container "bootstrap can create and bootstrap a new Alpine container" full
  run_selected_test test_bootstrap_works_on_existing_debian_container "bootstrap works on an existing Debian container" full
  run_selected_test test_host_only_network_lifecycle_isolation_and_upgrade "host-only networks isolate external and cross-network traffic and survive upgrade" full
  assert_selected_tests_ran

  log "PASS: all host integration tests completed"
}

main "$@"
