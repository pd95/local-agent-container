#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
# shellcheck source=tests/testlib.sh
. "$SCRIPT_DIR/testlib.sh"

trap cleanup EXIT

usage() {
  cat <<'EOF'
Usage: ./tests/run-unit-tests.sh [--filter TEXT] [--from TEXT]
       ./tests/run-unit-tests.sh [TEXT]

Options:
  --filter TEXT  Run only tests whose function name or description contains TEXT
  --from TEXT    Run all tests starting at the first test whose function name or description contains TEXT

If a single positional TEXT argument is provided, it is treated like --filter TEXT.
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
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

load_agentctl_functions() {
  local harness

  # Some lifecycle tests stub the trap builtin. Do not let that test double
  # leak into subsequently loaded production functions.
  unset -f trap 2>/dev/null || true

  harness="$(mktemp "${TMPDIR:-/tmp}/agentctl-unit.XXXXXX")"
  register_dir_cleanup "$harness"

  sed -e "s#^SCRIPT_DIR=.*#SCRIPT_DIR=\"$TEST_ROOT\"#" \
    -e '/^cmd="${1:-}"/,$d' \
    "$AGENTCTL_IMPL" >"$harness"
  # shellcheck source=/dev/null
  . "$harness"
}

stub_doctor_transport_checks() {
  container_published_sockets() { :; }
  doctor_socket_mount_status() { printf '%s\n' 'no user-managed host Unix-socket mappings configured'; }
  doctor_published_socket_status() { printf '%s\n' 'no container-to-host published sockets configured'; }
  doctor_mcp_status() { printf '%s\n' 'managed MCP bridge is disabled'; }
}

run_agent_sh_capture() {
  local temp_home="$1"
  shift

  run_agent_sh_capture_env "$temp_home" -- "$@"
}

run_agent_sh_capture_env() {
  local temp_home="$1"
  shift
  local env_args=()
  local run_cmd_args=()

  while [ $# -gt 0 ]; do
    case "$1" in
      --)
        shift
        break
        ;;
      *=*)
        env_args+=("$1")
        shift
        ;;
      *)
        break
        ;;
    esac
  done

  run_cmd_args=(
    env -i
    "HOME=$temp_home/home"
    "XDG_CONFIG_HOME=$temp_home/config"
    "PATH=/usr/bin:/bin"
    "AGENTCTL_TOOLS_HOME=$temp_home/tools"
    "AGENTCTL_RUNTIME_REGISTRY_DIR=$TEST_ROOT/runtimes.d"
    "AGENTCTL_RUNTIME_ADAPTER_DIR=$TEST_ROOT/runtimes"
    "AGENTCTL_FEATURE_REGISTRY_DIR=$TEST_ROOT/features.d"
    "AGENTCTL_FEATURE_ADAPTER_DIR=$TEST_ROOT/features"
    "AGENTCTL_FEATURE_STATE_DIR=$temp_home/state"
    "AGENTCTL_CODEX_DEFAULT_CONFIG_DIR=$temp_home/defaults/codex"
  )
  if [ "${#env_args[@]}" -gt 0 ]; then
    run_cmd_args+=("${env_args[@]}")
  fi
  run_cmd_args+=(/bin/bash "$TEST_ROOT/agent.sh" "$@")

  run_capture "${run_cmd_args[@]}"
}

make_fake_runtime_bin() {
  local temp_home="$1"
  local runtime="$2"
  local fake_bin="$temp_home/bin"

  mkdir -p "$fake_bin"
  cat >"$fake_bin/$runtime" <<EOF
#!/bin/sh
exit 0
EOF
  chmod +x "$fake_bin/$runtime"
  printf '%s\n' "$fake_bin"
}

make_fake_managed_codex() {
  local temp_home="$1"
  local system_status="$2"
  local bundled_status="$3"
  local fake_bin="$temp_home/bin"
  local tools_home="$temp_home/tools"
  local standalone="$tools_home/codex/packages/standalone/current"
  local probe_log="$temp_home/codex-probe.log"

  mkdir -p "$fake_bin" "$tools_home/bin" "$standalone/bin" "$standalone/codex-resources"
  printf '%s\n' "$system_status" >"$temp_home/system-bwrap.status"
  printf '%s\n' "$bundled_status" >"$temp_home/bundled-bwrap.status"
  cat >"$fake_bin/bwrap" <<'EOF'
#!/bin/sh
if [ "${1:-}" = --version ]; then
  printf '%s\n' 'bubblewrap system-test'
fi
exit 0
EOF
  cat >"$standalone/codex-resources/bwrap" <<'EOF'
#!/bin/sh
exit 0
EOF
  cat >"$standalone/bin/codex" <<EOF
#!/bin/sh
selected_bwrap="\$(command -v bwrap 2>/dev/null || true)"
case "\${1:-}" in
  sandbox)
    printf 'probe:%s\n' "\$selected_bwrap" >>"$probe_log"
    case "\$selected_bwrap" in
      "$standalone/codex-resources/bwrap") status="\$(cat "$temp_home/bundled-bwrap.status")" ;;
      *) status="\$(cat "$temp_home/system-bwrap.status")" ;;
    esac
    if [ "\$status" -ne 0 ]; then
      if [ "\$status" -eq 2 ]; then
        printf '%s\n' 'bwrap: No permissions to create a new namespace, likely because the kernel does not allow non-privileged user namespaces.' >&2
      else
        printf 'sandbox probe failed through %s\n' "\$selected_bwrap" >&2
      fi
    fi
    exit "\$status"
    ;;
  update)
    printf 'update:CODEX_HOME=%s:CODEX_INSTALL_DIR=%s\n' "\${CODEX_HOME:-}" "\${CODEX_INSTALL_DIR:-}" >>"$probe_log"
    exit 0
    ;;
  *)
    printf 'run:%s:%s\n' "\$selected_bwrap" "\$*" >>"$probe_log"
    exit 0
    ;;
esac
EOF
  chmod +x "$fake_bin/bwrap" "$standalone/codex-resources/bwrap" "$standalone/bin/codex"
  ln -s "$standalone/bin/codex" "$tools_home/bin/codex"
}

file_mtime() {
  local path="$1"

  stat -c %Y "$path" 2>/dev/null \
    || stat -f %m "$path"
}

file_mode() {
  local path="$1"

  stat -c %a "$path" 2>/dev/null \
    || stat -f %Lp "$path"
}

test_run_config_wires_runtime_config_json() {
  begin_test "run_cmd wires repeated --config values into the launched agent.sh command"

  load_agentctl_functions

  local captured_pre_exec=""
  local captured_cmd=""
  local workdir

  workdir="$(new_workdir)"

  require_container() { return 0; }
  default_name() { printf 'unit-test-container\n'; }
  run_container() {
    captured_pre_exec="${10}"
    shift 12
    captured_cmd="$(printf '%s\n' "$*")"
  }

  run_cmd --name unit-test-container --workdir "$workdir" -c profile=gemma -c dangerously-skip-permissions=true

  [ -z "$captured_pre_exec" ] || fail "Did not expect host-side pre_exec for local runtime config wiring, got: $captured_pre_exec"
  printf '%s\n' "$captured_cmd" | grep -Fq 'AGENTCTL_RUN_MODE=' || fail "Expected agent.sh launch wrapper, got: $captured_cmd"
  printf '%s\n' "$captured_cmd" | grep -Fq 'AGENTCTL_RUNTIME_CONFIG_JSON=' || fail "Expected runtime config JSON to be passed to agent.sh, got: $captured_cmd"
  printf '%s\n' "$captured_cmd" | grep -Fq '"profile":"gemma"' || fail "Expected profile launch config in runtime config JSON, got: $captured_cmd"
  printf '%s\n' "$captured_cmd" | grep -Fq '"dangerously-skip-permissions":"true"' || fail "Expected repeated runtime config entries in runtime config JSON, got: $captured_cmd"
  printf '%s\n' "$captured_cmd" | grep -Fq 'AGENTCTL_MODEL_OVERRIDE=' || fail "Expected model override env slot to be present, got: $captured_cmd"
  printf '%s\n' "$captured_cmd" | grep -Fq '/usr/local/bin/agent.sh run' || fail "Expected agent.sh run launch path, got: $captured_cmd"
  if printf '%s\n' "$captured_cmd" | grep -Fq -- '--cd /workdir'; then
    fail "Did not expect codex-specific --cd flag in generic host launch path: $captured_cmd"
  fi
}

test_run_project_cwd_maps_the_current_host_directory() {
  begin_test "run --project-cwd resolves nested mounts and preserves the guest path argument"

  load_agentctl_functions
  local fixture worktree
  fixture="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-project-cwd.XXXXXX")"
  register_dir_cleanup "$fixture"
  worktree="$fixture/project one"
  mkdir -p "$worktree/docs/chapter one" "$fixture/project one-old"
  ln -s "$worktree" "$fixture/project alias"
  jq -n --arg root "$worktree" --arg home "$fixture" '[{configuration:{mounts:[
    {source:$root,destination:"/workdir"},
    {source:$root,destination:"/mnt/project"},
    {source:($root + "/docs"),destination:"/mnt/nested docs"},
    {source:$home,destination:"/home/coder"}
  ]}}]' >"$fixture/inspect.json"

  require_container() { :; }
  container_exists() { return 0; }
  container_network_names() { printf 'default\n'; }
  CONTAINER_CMD=container
  container() {
    [ "$1" = inspect ] || fail "Unexpected container invocation: $*"
    cat "$fixture/inspect.json"
  }
  run_container() {
    printf 'pre <%s> post <%s> forced auth <%s>\n' "${10}" "${11}" "$RUN_FORCE_RUNTIME_AUTH"
    shift 16
    printf 'argument <%s>\n' "$@"
  }
  run_project() (
    CDPATH= cd -- "$1"
    shift
    run_cmd --name unit-test-container "$@"
  )

  run_capture run_project "$fixture/project alias/docs/chapter one" --project-cwd
  assert_status 0
  assert_contains 'run --project-cwd "$5"'
  assert_contains 'argument </mnt/nested docs/chapter one>'
  assert_contains 'argument <AGENTCTL_RUNTIME_OVERRIDE=codex>'

  run_capture run_project "$worktree" --project-cwd
  assert_status 0
  assert_contains 'argument </mnt/project>'

  run_capture run_project "$worktree" --online --project-cwd
  assert_status 0
  assert_contains 'pre <run_pre_exec> post <run_post_exec> forced auth <0>'
  assert_contains 'argument <online>'

  run_capture run_project "$worktree" --runtime claude --project-cwd
  assert_status 1
  assert_contains '--project-cwd is available for Codex'

  run_capture run_project "$fixture/project one-old" --project-cwd
  assert_status 1
  assert_contains 'outside the container'

  jq --arg root "$worktree" '.[0].configuration.mounts += [{source:$root,destination:"/mnt/duplicate"}]' \
    "$fixture/inspect.json" >"$fixture/duplicate.json"
  mv "$fixture/duplicate.json" "$fixture/inspect.json"
  run_capture run_project "$worktree" --project-cwd
  assert_status 1
  assert_contains 'matches multiple project mounts'

  run_capture run_project "$worktree" --cmd codex resume --all
  assert_status 0
  assert_contains 'argument <resume>'
  assert_not_contains --project-cwd

  jq --arg root "$fixture/project one-old" '.[0].configuration.mounts += [
    {source:$root,destination:"/mnt/nested docs/chapter one"}
  ]' "$fixture/inspect.json" >"$fixture/shadowed.json"
  mv "$fixture/shadowed.json" "$fixture/inspect.json"
  run_capture run_project "$worktree/docs/chapter one" --project-cwd
  assert_status 1
  assert_contains 'A nested container mount covers the mapped project directory'
  unset -f container
}

test_run_cmd_wires_ollama_host_to_custom_command() {
  begin_test "run_cmd wires Ollama host config and env into custom command"

  load_agentctl_functions

  local captured_cmd=""
  local workdir

  workdir="$(new_workdir)"

  require_container() { return 0; }
  default_name() { printf 'unit-test-container\n'; }
  run_container() {
    shift 13
    captured_cmd="$(printf '%s\n' "$*")"
  }

  OLLAMA_HOST=http://192.168.64.1:11439 run_cmd \
    --name unit-test-container \
    --workdir "$workdir" \
    -c ollama_host=http://192.168.64.1:11439 \
    --cmd agent.sh run exec

  printf '%s\n' "$captured_cmd" | grep -Fq 'env' || fail "Expected custom command to be wrapped with env, got: $captured_cmd"
  printf '%s\n' "$captured_cmd" | grep -Fq 'OLLAMA_HOST=http://192.168.64.1:11439' || fail "Expected OLLAMA_HOST to be forwarded, got: $captured_cmd"
  printf '%s\n' "$captured_cmd" | grep -Fq 'AGENTCTL_RUNTIME_CONFIG_JSON=' || fail "Expected runtime config JSON to be passed to custom command, got: $captured_cmd"
  printf '%s\n' "$captured_cmd" | grep -Fq '"ollama_host":"http://192.168.64.1:11439"' || fail "Expected ollama_host launch config in custom command env, got: $captured_cmd"
  printf '%s\n' "$captured_cmd" | grep -Fq 'agent.sh' || fail "Expected custom command to be preserved, got: $captured_cmd"
  printf '%s\n' "$captured_cmd" | grep -Fq 'run' || fail "Expected custom command args to be preserved, got: $captured_cmd"
}

test_run_help_reports_runtime_options() {
  begin_test "run help reports runtime selection options"

  run_capture "$AGENTCTL" run --help
  assert_status 0
  assert_contains "--runtime NAME  Preferred runtime to launch"
  assert_contains "--home PATH     Host directory to mount at /home/coder"
  assert_contains "--install-runtime  Install the selected runtime before launch"
  assert_contains "--model NAME    Override the launch model for the selected runtime"
  assert_contains "--start-ollama  Start a host Ollama listener"
  assert_contains "--online        Use the runtime's online/provider-backed mode"
  assert_contains "--stdio         With --cmd, keep stdin open without a TTY"
  assert_contains "--shm-size SIZE Size of /dev/shm"
  assert_contains "--yes           Confirm --reset-config without prompting"
}

test_run_reset_config_requires_confirmation_or_yes() (
  begin_test "run --reset-config requires confirmation or --yes"

  load_agentctl_functions

  local run_mode_calls=0
  require_container() { :; }
  container_exists() { return 1; }
  run_mode() { run_mode_calls=$((run_mode_calls + 1)); }
  attempt_without_confirmation() ( run_cmd --name unit-test-container --workdir "$TEST_ROOT" --reset-config --cmd true )

  run_capture attempt_without_confirmation
  assert_status 1
  assert_contains "Refusing to reset active configuration without confirmation"
  assert_contains "Re-run with --yes to confirm."
  [ "$run_mode_calls" -eq 0 ] || fail "Did not expect run mode after declined reset"

  run_cmd --name unit-test-container --workdir "$TEST_ROOT" --reset-config --yes --cmd true
  [ "$run_mode_calls" -eq 1 ] || fail "Expected --yes to allow reset-config run"
)

test_reset_config_yes_requires_reset_config() (
  begin_test "--yes is rejected without --reset-config"

  load_agentctl_functions

  require_container() { :; }
  container_exists() { return 1; }
  attempt_run() ( run_cmd --name unit-test-container --workdir "$TEST_ROOT" --yes --cmd true )
  attempt_refresh() ( refresh_cmd --name unit-test-container --yes )

  run_capture attempt_run
  assert_status 1
  assert_contains "--yes requires --reset-config"
  run_capture attempt_refresh
  assert_status 1
  assert_contains "--yes requires --reset-config"
)

test_ollama_help_reports_lifecycle_commands() {
  begin_test "ollama help reports managed listener lifecycle commands"

  run_capture "$AGENTCTL" ollama --help
  assert_status 0
  assert_contains "Usage: agentctl ollama <start|status|stop>"
  assert_contains "start   Start a listener for an existing container's default-route gateway"
  assert_contains "stop    Stop every Ollama listener started and tracked by agentctl"
  assert_contains "--gateway IP  Limit the command to one container gateway"
  assert_contains "--debug-level 0|1|2"
  assert_contains "--log-requests"
  assert_contains "--request-log-dir DIR"
  assert_contains "request logs may contain sensitive prompts"
}

test_run_start_ollama_accepts_diagnostics() (
  begin_test "run_cmd passes managed Ollama diagnostics into host pre-exec state"

  load_agentctl_functions

  local temp_dir capture_file workdir request_dir
  temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-run-ollama-diagnostics.XXXXXX")"
  register_dir_cleanup "$temp_dir"
  capture_file="$temp_dir/captured"
  request_dir="$temp_dir/request logs"
  workdir="$(new_workdir)"
  require_container() { return 0; }
  default_name() { printf 'unit-test-container\n'; }
  run_mode() {
    printf '%s\n%s\n%s\n%s\n' \
      "$RUN_START_OLLAMA" \
      "$OLLAMA_LISTENER_DEBUG_LEVEL" \
      "$OLLAMA_LISTENER_LOG_REQUESTS" \
      "$OLLAMA_LISTENER_REQUEST_LOG_PARENT" >"$capture_file"
  }

  run_capture run_cmd --name unit-test-container --workdir "$workdir" \
    --start-ollama --debug-level 2 --log-requests --request-log-dir "$request_dir"

  assert_status 0
  assert_contains "may contain sensitive prompts"
  [ -d "$request_dir" ] || fail "Expected request-log parent to be created"
  [ "$(sed -n '1p' "$capture_file")" = 1 ] || fail "Expected managed listener startup"
  [ "$(sed -n '2p' "$capture_file")" = 2 ] || fail "Expected Ollama trace level"
  [ "$(sed -n '3p' "$capture_file")" = 1 ] || fail "Expected Ollama request logging"
  [ "$(sed -n '4p' "$capture_file")" = "$(CDPATH= cd -- "$request_dir" && pwd -P)" ] \
    || fail "Expected canonical request-log parent"
)

test_run_ollama_diagnostics_validate_dependencies() (
  begin_test "run_cmd validates managed Ollama diagnostics options"

  load_agentctl_functions

  local workdir
  workdir="$(new_workdir)"
  require_container() { return 0; }
  default_name() { printf 'unit-test-container\n'; }
  diagnostics_wrapper() { ( run_cmd --name unit-test-container --workdir "$workdir" "$@" ); }

  run_capture diagnostics_wrapper --debug-level 1
  assert_status 1
  assert_contains "require --start-ollama"

  run_capture diagnostics_wrapper --start-ollama --debug-level 3
  assert_status 1
  assert_contains "must be 0, 1, or 2"

  run_capture diagnostics_wrapper --start-ollama --request-log-dir "$workdir/logs"
  assert_status 1
  assert_contains "--request-log-dir requires --log-requests"

  run_capture diagnostics_wrapper --start-ollama --debug-level 1 --debug-level 2
  assert_status 1
  assert_contains "--debug-level may only be specified once"
)

test_run_start_ollama_wires_host_pre_exec() {
  begin_test "run_cmd wires --start-ollama into host pre-exec"

  load_agentctl_functions

  local captured_pre_exec=""
  local workdir

  workdir="$(new_workdir)"
  require_container() { return 0; }
  default_name() { printf 'unit-test-container\n'; }
  run_container() { captured_pre_exec="${10}"; }

  run_cmd --name unit-test-container --workdir "$workdir" --start-ollama

  [ "$captured_pre_exec" = run_pre_exec ] || fail "Expected --start-ollama to request host pre-exec, got: $captured_pre_exec"
  [ "$RUN_START_OLLAMA" -eq 1 ] || fail "Expected --start-ollama run state to be enabled"
}

test_run_start_ollama_rejects_incompatible_options() {
  begin_test "run_cmd rejects incompatible --start-ollama options"

  load_agentctl_functions

  local workdir
  workdir="$(new_workdir)"
  require_container() { return 0; }
  default_name() { printf 'unit-test-container\n'; }
  start_ollama_wrapper() { ( run_cmd --name unit-test-container --workdir "$workdir" "$@" ); }

  run_capture start_ollama_wrapper --start-ollama --online
  assert_status 1
  assert_contains "--start-ollama cannot be combined with --online"

  run_capture start_ollama_wrapper --start-ollama --shell
  assert_status 1
  assert_contains "--start-ollama cannot be combined with --shell"

  run_capture start_ollama_wrapper --start-ollama --cmd true
  assert_status 1
  assert_contains "--start-ollama cannot be combined with --cmd"

  OLLAMA_HOST=http://127.0.0.1:11434 run_capture start_ollama_wrapper --start-ollama
  assert_status 1
  assert_contains "--start-ollama cannot be combined with OLLAMA_HOST"

  run_capture start_ollama_wrapper --start-ollama -c ollama_host=http://127.0.0.1:11434
  assert_status 1
  assert_contains "--start-ollama cannot be combined with -c ollama_host"
}

test_ollama_listener_starts_gateway_bound_server() {
  begin_test "Ollama listener starts a gateway-bound detached server when unavailable"

  load_agentctl_functions

  local temp_dir fake_bin capture_file health=0
  temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-ollama-listener.XXXXXX")"
  register_dir_cleanup "$temp_dir"
  fake_bin="$temp_dir/bin"
  capture_file="$temp_dir/ollama-host"
  mkdir -p "$fake_bin"
  apply_fake_ollama_listener() {
    cat >"$fake_bin/ollama" <<EOF
#!/bin/sh
printf '%s\n%s\n%s\n' "\$OLLAMA_HOST" "\$OLLAMA_DEBUG" "\$OLLAMA_DEBUG_LOG_REQUESTS" >"$capture_file"
EOF
    chmod +x "$fake_bin/ollama"
  }
  apply_fake_ollama_listener

  CONTAINER_CMD=container
  container() {
    [ "$1" = exec ] || fail "Expected container exec, got: $*"
    printf '192.168.64.1\n'
  }
  mcp_runtime_dir() { printf '%s\n' "$temp_dir/runtime"; }
  mcp_prepare_private_dir() { mkdir -p "$1"; chmod 700 "$1"; }
  mcp_prepare_log_file() { : >"$1"; chmod 600 "$1"; }
  mcp_identity_hash() { printf 'listener\n'; }
  ollama_listener_healthy() { [ "$health" -eq 1 ]; }
  ollama_listener_write_metadata() { :; }
  ollama_listener_wait_for_health() {
    local tries=0
    while [ "$tries" -lt 20 ] && [ ! -f "$capture_file" ]; do sleep 0.05; tries=$((tries + 1)); done
    [ -f "$capture_file" ] || return 1
    health=1
  }

  OLLAMA_DEBUG=2 OLLAMA_DEBUG_LOG_REQUESTS=1 PATH="$fake_bin:$PATH" ollama_ensure_listener unit-test-container

  [ "$(sed -n '1p' "$capture_file")" = "http://192.168.64.1:11434" ] \
    || fail "Expected gateway-bound OLLAMA_HOST, got: $(cat "$capture_file" 2>/dev/null || true)"
  [ "$(sed -n '2p' "$capture_file")" = 0 ] \
    || fail "Expected inherited OLLAMA_DEBUG to be disabled"
  [ "$(sed -n '3p' "$capture_file")" = 0 ] \
    || fail "Expected inherited request logging to be disabled"
  [ -z "$OLLAMA_LISTENER_LOCK_DIR" ] || fail "Expected listener startup lock to be released"
  unset -f container
}

test_ollama_listener_passes_diagnostics_to_server() {
  begin_test "Ollama listener passes requested diagnostics to the server process"

  load_agentctl_functions

  local temp_dir fake_bin capture_file request_dir health=0
  temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-ollama-listener-diagnostics.XXXXXX")"
  register_dir_cleanup "$temp_dir"
  fake_bin="$temp_dir/bin"
  capture_file="$temp_dir/ollama-env"
  request_dir="$temp_dir/request-logs"
  mkdir -p "$fake_bin"
  cat >"$fake_bin/ollama" <<EOF
#!/bin/sh
printf '%s\n%s\n%s\n' "\$OLLAMA_DEBUG" "\$OLLAMA_DEBUG_LOG_REQUESTS" "\$TMPDIR" >"$capture_file"
EOF
  chmod +x "$fake_bin/ollama"

  CONTAINER_CMD=container
  container() { printf '192.168.64.1\n'; }
  mcp_runtime_dir() { printf '%s\n' "$temp_dir/runtime"; }
  mcp_prepare_private_dir() { mkdir -p "$1"; chmod 700 "$1"; }
  mcp_prepare_log_file() { : >"$1"; chmod 600 "$1"; }
  mcp_identity_hash() { printf 'diagnostics\n'; }
  ollama_listener_healthy() { [ "$health" -eq 1 ]; }
  ollama_listener_write_metadata() { :; }
  ollama_listener_wait_for_health() {
    local tries=0
    while [ "$tries" -lt 20 ] && [ ! -f "$capture_file" ]; do sleep 0.05; tries=$((tries + 1)); done
    [ -f "$capture_file" ] || return 1
    health=1
  }

  ollama_configure_diagnostics 2 1 1 "$request_dir"
  PATH="$fake_bin:$PATH" ollama_ensure_listener unit-test-container

  [ "$(sed -n '1p' "$capture_file")" = 2 ] || fail "Expected OLLAMA_DEBUG=2"
  [ "$(sed -n '2p' "$capture_file")" = 1 ] || fail "Expected OLLAMA_DEBUG_LOG_REQUESTS=1"
  [ "$(sed -n '3p' "$capture_file")" = "$(CDPATH= cd -- "$request_dir" && pwd -P)" ] \
    || fail "Expected TMPDIR to use request-log parent"
  unset -f container
}

test_ollama_listener_uses_container_default_route_gateway() {
  begin_test "Ollama listener derives the container default-route gateway"

  load_agentctl_functions

  local temp_dir container_args
  temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-ollama-route.XXXXXX")"
  register_dir_cleanup "$temp_dir"
  container_args="$temp_dir/container-args"
  CONTAINER_CMD=container
  container() {
    printf '%s\n' "$*" >"$container_args"
    [ "$1" = exec ] || fail "Expected container exec, got: $*"
    printf '10.42.0.1\n'
  }
  container_network_names() { fail "Ollama listener must not use the first attached network"; }

  [ "$(ollama_listener_gateway_for_container unit-test-container)" = "10.42.0.1" ] \
    || fail "Expected container default gateway for Ollama listener"
  grep -Fq 'awk' "$container_args" \
    || fail "Expected default gateway lookup to run awk inside the container"
  grep -Fq '/proc/net/route' "$container_args" \
    || fail "Expected default gateway lookup to inspect /proc/net/route"
  unset -f container container_network_names
}

test_ollama_listener_skips_healthy_gateway() {
  begin_test "Ollama listener serializes reuse when the gateway is already healthy"

  load_agentctl_functions

  local started=0
  ollama_listener_gateway_for_container() { printf '192.168.64.1\n'; }
  ollama_listener_healthy() { return 0; }
  ollama_listener_lock_acquire() { started=1; return 0; }

  ollama_ensure_listener unit-test-container

  [ "$started" -eq 1 ] || fail "Expected healthy listener reuse to be serialized through the startup lock"
}

test_ollama_listener_reports_missing_host_cli() {
  begin_test "Ollama listener reports a missing host CLI before launch"

  load_agentctl_functions

  local temp_dir
  temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-ollama-missing.XXXXXX")"
  register_dir_cleanup "$temp_dir"
  CONTAINER_CMD=container
  container() {
    [ "$1" = exec ] || fail "Expected container exec, got: $*"
    printf '192.168.64.1\n'
  }
  mcp_runtime_dir() { printf '%s\n' "$temp_dir/runtime"; }
  mcp_prepare_private_dir() { mkdir -p "$1"; chmod 700 "$1"; }
  mcp_identity_hash() { printf 'missing\n'; }
  ollama_listener_healthy() { return 1; }
  command() {
    if [ "${1:-}" = -v ] && [ "${2:-}" = ollama ]; then return 1; fi
    builtin command "$@"
  }
  missing_ollama_wrapper() { ( ollama_ensure_listener unit-test-container ); }

  run_capture missing_ollama_wrapper
  assert_status 1
  assert_contains "Missing host Ollama CLI required by --start-ollama"
  [ -z "$OLLAMA_LISTENER_LOCK_DIR" ] || fail "Expected missing CLI path to release the startup lock"
  unset -f command container
}

test_ollama_listener_timeout_kills_unhealthy_process() {
  begin_test "Ollama listener cleans up an unhealthy process after the readiness deadline"

  load_agentctl_functions

  local temp_dir fake_bin pid_file deadline_calls=0
  temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-ollama-timeout.XXXXXX")"
  register_dir_cleanup "$temp_dir"
  fake_bin="$temp_dir/bin"
  pid_file="$temp_dir/ollama.pid"
  mkdir -p "$fake_bin"
  cat >"$fake_bin/ollama" <<EOF
#!/bin/sh
printf '%s\n' "\$\$" >"$pid_file"
while :; do sleep 1; done
EOF
  chmod +x "$fake_bin/ollama"

  CONTAINER_CMD=container
  container() {
    [ "$1" = exec ] || fail "Expected container exec, got: $*"
    printf 'Iface\tDestination\tGateway\neth0\t00000000\t0140A8C0\n'
  }
  mcp_runtime_dir() { printf '%s\n' "$temp_dir/runtime"; }
  mcp_prepare_private_dir() { mkdir -p "$1"; chmod 700 "$1"; }
  mcp_prepare_log_file() { : >"$1"; chmod 600 "$1"; }
  mcp_identity_hash() { printf 'timeout\n'; }
  ollama_listener_healthy() { return 1; }
  ollama_listener_deadline_expired() {
    # The listener is launched in the background. Do not let the synthetic
    # deadline win the scheduling race before the fixture has executed.
    [ -f "$pid_file" ] || return 1
    deadline_calls=$((deadline_calls + 1))
    [ "$deadline_calls" -ge 2 ]
  }
  timeout_wrapper() { ( PATH="$fake_bin:$PATH" ollama_ensure_listener unit-test-container ); }

  run_capture timeout_wrapper
  assert_status 1
  assert_contains "did not become ready"
  [ -f "$pid_file" ] || fail "Expected fake Ollama process to record its PID"
  ! kill -0 "$(cat "$pid_file")" 2>/dev/null || fail "Expected unhealthy Ollama process to be stopped"
  unset -f container
}

test_ollama_listener_lock_recovers_stale_owner_and_observes_competing_health() {
  begin_test "Ollama listener lock recovers stale owners and waits for a competing startup"

  load_agentctl_functions

  local temp_dir lock release_pid
  temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-ollama-lock.XXXXXX")"
  register_dir_cleanup "$temp_dir"
  mcp_runtime_dir() { printf '%s\n' "$temp_dir/runtime"; }
  mcp_prepare_private_dir() { mkdir -p "$1"; chmod 700 "$1"; }
  mcp_identity_hash() { printf 'lock\n'; }
  ollama_listener_healthy() { return 1; }
  lock="$(ollama_listener_lock_path 192.168.64.1)"
  mkdir -p "$lock"
  printf '999999\n' >"$lock/pid"

  ollama_listener_lock_acquire 192.168.64.1 http://192.168.64.1:11434
  [ "$OLLAMA_LISTENER_LOCK_DIR" = "$lock" ] || fail "Expected stale Ollama startup lock to be recovered"
  ollama_listener_lock_release

  mkdir -p "$lock"
  printf '%s %s\n' "$$" "$(mcp_process_token "$$")" >"$lock/pid"
  (
    sleep 0.1
    rm -f "$lock/pid"
    rmdir "$lock"
  ) &
  release_pid=$!
  ollama_listener_healthy() { return 0; }
  ollama_listener_lock_acquire 192.168.64.1 http://192.168.64.1:11434
  wait "$release_pid"
  [ "$OLLAMA_LISTENER_LOCK_DIR" = "$lock" ] \
    || fail "Expected startup to wait for and then acquire the competing listener lock"
  ollama_listener_lock_release
}

test_ollama_listener_status_and_stop_manage_owned_listener() {
  begin_test "ollama status and stop manage an owned gateway listener"

  load_agentctl_functions

  local temp_dir ollama_test_runtime_dir listener_pid metadata log
  temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-ollama-control.XXXXXX")"
  register_dir_cleanup "$temp_dir"
  ollama_test_runtime_dir="$temp_dir/runtime"
  log="$temp_dir/ollama.log"
  mcp_runtime_dir() { printf '%s\n' "$ollama_test_runtime_dir"; }
  mcp_prepare_private_dir() { mkdir -p "$1"; chmod 700 "$1"; }
  mcp_process_token() { printf 'token-%s\n' "$1"; }
  ollama_listener_healthy() { return 0; }
  mcp_prepare_private_dir "$ollama_test_runtime_dir"
  sleep 60 &
  listener_pid=$!
  register_pid_cleanup "$listener_pid"
  OLLAMA_LISTENER_DEBUG_LEVEL=2
  OLLAMA_LISTENER_LOG_REQUESTS=1
  OLLAMA_LISTENER_REQUEST_LOG_PARENT="$temp_dir/requests"
  ollama_listener_write_metadata 192.168.64.1 http://192.168.64.1:11434 "$listener_pid" "$log" agentctl-ollama-1-1-1
  metadata="$(ollama_listener_metadata_path 192.168.64.1)"
  [ -f "$metadata" ] || fail "Expected owned listener metadata"
  ollama_listener_process_owned() { kill -0 "$1" 2>/dev/null; }

  run_capture ollama_listener_status_cmd
  assert_status 0
  assert_contains "Ollama listener: http://192.168.64.1:11434 (PID $listener_pid, running)"
  assert_contains "Server log: $log"
  assert_contains "Diagnostics: debug level 2; request logging on"
  assert_contains "Request log parent: $temp_dir/requests"

  run_capture ollama_cmd stop
  assert_status 0
  assert_contains "Stopped agentctl Ollama listener: http://192.168.64.1:11434"
  ! kill -0 "$listener_pid" 2>/dev/null || fail "Expected owned Ollama listener to stop"
  [ ! -e "$metadata" ] || fail "Expected ownership metadata to be removed"
  wait "$listener_pid" 2>/dev/null || true
}

test_ollama_listener_control_cleans_stale_and_preserves_unowned_processes() {
  begin_test "ollama lifecycle control removes stale records without signaling unowned processes"

  load_agentctl_functions

  local temp_dir ollama_test_runtime_dir listener_pid metadata log
  temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-ollama-stale.XXXXXX")"
  register_dir_cleanup "$temp_dir"
  ollama_test_runtime_dir="$temp_dir/runtime"
  log="$temp_dir/ollama.log"
  mcp_runtime_dir() { printf '%s\n' "$ollama_test_runtime_dir"; }
  mcp_prepare_private_dir() { mkdir -p "$1"; chmod 700 "$1"; }
  mcp_process_token() { printf 'token-%s\n' "$1"; }
  ollama_listener_healthy() { return 0; }
  mcp_prepare_private_dir "$ollama_test_runtime_dir"
  sleep 60 &
  listener_pid=$!
  register_pid_cleanup "$listener_pid"
  ollama_listener_write_metadata 192.168.64.1 http://192.168.64.1:11434 "$listener_pid" "$log" agentctl-ollama-1-1-1
  metadata="$(ollama_listener_metadata_path 192.168.64.1)"
  ollama_listener_process_owned() { return 1; }

  run_capture ollama_cmd stop
  assert_status 0
  assert_contains "Removed stale agentctl Ollama listener record"
  kill -0 "$listener_pid" 2>/dev/null || fail "Did not expect an unverified process to be signaled"
  [ ! -e "$metadata" ] || fail "Expected stale ownership metadata to be removed"
  kill "$listener_pid" 2>/dev/null || true
  wait "$listener_pid" 2>/dev/null || true
}

test_ollama_listener_reports_dangling_session() {
  begin_test "ollama listener reports when a run leaves its started listener behind"

  load_agentctl_functions

  RUN_START_OLLAMA=1
  OLLAMA_LISTENER_STARTED_BASE_URL=http://192.168.64.1:11434
  run_capture ollama_listener_report_dangling
  assert_status 0
  assert_contains "Ollama listener remains running at http://192.168.64.1:11434 after this session"
  assert_contains "$CLI_NAME ollama stop"
}

test_ollama_start_restores_a_stopped_container() {
  begin_test "ollama start restores a container that it started for route discovery"

  load_agentctl_functions

  local running=0 starts=0 stops=0
  container_exists() { return 0; }
  container_running() { [ "$running" -eq 1 ]; }
  start_existing_container_safely() { running=1; starts=$((starts + 1)); }
  stop_existing_container_safely() { running=0; stops=$((stops + 1)); }
  ollama_ensure_listener() { OLLAMA_LISTENER_STARTED_BASE_URL=http://192.168.64.1:11434; }

  run_capture ollama_start_cmd unit-test-container
  assert_status 0
  assert_contains "Started agentctl Ollama listener: http://192.168.64.1:11434"
  [ "$starts" -eq 1 ] || fail "Expected ollama start to start the stopped container"
  [ "$stops" -eq 1 ] || fail "Expected ollama start to restore the stopped container"
  [ "$running" -eq 0 ] || fail "Expected container to be stopped after route discovery"
}

test_ollama_cmd_dispatches_start_and_limits_name_option() {
  begin_test "ollama command dispatches start with a selected container"

  load_agentctl_functions

  local selected_name=""
  require_container() { return 0; }
  ollama_start_cmd() { selected_name="$1"; }

  ollama_cmd start --name named-container
  [ "$selected_name" = named-container ] || fail "Expected ollama start to receive --name"

  status_name_wrapper() { ( ollama_cmd status --name named-container ); }
  run_capture status_name_wrapper
  assert_status 1
  assert_contains "--name is only supported by ollama start"

  local selected_gateway=""
  ollama_listener_status_cmd() { selected_gateway="$1"; }
  ollama_cmd status --gateway 192.168.64.1
  [ "$selected_gateway" = 192.168.64.1 ] || fail "Expected ollama status to receive --gateway"

  invalid_gateway_wrapper() { ( ollama_cmd status --gateway $'192.168.64.1\n10.0.0.1' ); }
  run_capture invalid_gateway_wrapper
  assert_status 1
  assert_contains "Invalid Ollama gateway address"

  duplicate_gateway_wrapper() { ( ollama_cmd status --gateway 192.168.64.1 --gateway 10.0.0.1 ); }
  run_capture duplicate_gateway_wrapper
  assert_status 1
  assert_contains "--gateway may only be specified once"
}

test_ollama_start_accepts_diagnostics() (
  begin_test "ollama start accepts and validates diagnostics options"

  load_agentctl_functions

  local temp_dir request_dir capture_file
  temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-ollama-command-diagnostics.XXXXXX")"
  register_dir_cleanup "$temp_dir"
  request_dir="$temp_dir/request-logs"
  capture_file="$temp_dir/captured"
  require_container() { :; }
  ollama_start_cmd() {
    printf '%s\n%s\n%s\n%s\n' "$1" "$OLLAMA_LISTENER_DEBUG_LEVEL" \
      "$OLLAMA_LISTENER_LOG_REQUESTS" "$OLLAMA_LISTENER_REQUEST_LOG_PARENT" >"$capture_file"
  }

  run_capture ollama_cmd start --name named-container --debug-level 1 \
    --log-requests --request-log-dir "$request_dir"
  assert_status 0
  assert_contains "may contain sensitive prompts"
  [ "$(sed -n '1p' "$capture_file")" = named-container ] || fail "Expected selected container"
  [ "$(sed -n '2p' "$capture_file")" = 1 ] || fail "Expected debug level 1"
  [ "$(sed -n '3p' "$capture_file")" = 1 ] || fail "Expected request logging enabled"
  [ "$(sed -n '4p' "$capture_file")" = "$(CDPATH= cd -- "$request_dir" && pwd -P)" ] \
    || fail "Expected canonical request-log parent"

  status_diagnostics_wrapper() { ( ollama_cmd status --debug-level 1 ); }
  run_capture status_diagnostics_wrapper
  assert_status 1
  assert_contains "only supported by ollama start"
)

test_ollama_listener_metadata_supports_diagnostics_and_legacy_records() (
  begin_test "managed Ollama metadata records diagnostics and accepts legacy records"

  load_agentctl_functions

  local temp_dir runtime_dir metadata listener_pid
  temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-ollama-metadata.XXXXXX")"
  register_dir_cleanup "$temp_dir"
  runtime_dir="$temp_dir/runtime"
  mcp_runtime_dir() { printf '%s\n' "$runtime_dir"; }
  mcp_prepare_private_dir() { mkdir -p "$1"; chmod 700 "$1"; }
  mcp_process_token() { printf 'token-%s\n' "$1"; }
  mcp_identity_hash() { printf 'metadata\n'; }
  mcp_prepare_private_dir "$runtime_dir"
  sleep 60 &
  listener_pid=$!
  register_pid_cleanup "$listener_pid"

  OLLAMA_LISTENER_DEBUG_LEVEL=2
  OLLAMA_LISTENER_LOG_REQUESTS=1
  OLLAMA_LISTENER_REQUEST_LOG_PARENT="$temp_dir/requests"
  ollama_listener_write_metadata 192.168.64.1 http://192.168.64.1:11434 \
    "$listener_pid" "$temp_dir/server.log" agentctl-ollama-1-1-1
  metadata="$(ollama_listener_metadata_path 192.168.64.1)"
  jq -e --arg parent "$temp_dir/requests" \
    '.schema_version == 2 and .debug_level == 2 and .log_requests == true and .request_log_parent == $parent' \
    "$metadata" >/dev/null || fail "Expected diagnostics in managed listener metadata"
  ollama_listener_metadata_matches_diagnostics "$metadata" \
    || fail "Expected matching diagnostics metadata"

  jq -n --argjson pid "$listener_pid" --arg token "token-$listener_pid" \
    '{schema_version:1,gateway:"192.168.64.1",base_url:"http://192.168.64.1:11434",pid:$pid,
      process_token:$token,process_marker:"agentctl-ollama-1-1-1",log_path:"/tmp/legacy.log"}' >"$metadata"
  chmod 600 "$metadata"
  ollama_listener_metadata_validate "$metadata"
  OLLAMA_LISTENER_DEBUG_LEVEL=0
  OLLAMA_LISTENER_LOG_REQUESTS=0
  OLLAMA_LISTENER_REQUEST_LOG_PARENT=""
  ollama_listener_metadata_matches_diagnostics "$metadata" \
    || fail "Expected schema-v1 metadata to represent default diagnostics"
)

test_ollama_listener_rejects_diagnostics_mismatch() (
  begin_test "managed Ollama listener rejects diagnostics that cannot be applied"

  load_agentctl_functions

  local temp_dir runtime_dir metadata listener_pid
  temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-ollama-mismatch.XXXXXX")"
  register_dir_cleanup "$temp_dir"
  runtime_dir="$temp_dir/runtime"
  mcp_runtime_dir() { printf '%s\n' "$runtime_dir"; }
  mcp_prepare_private_dir() { mkdir -p "$1"; chmod 700 "$1"; }
  mcp_process_token() { printf 'token-%s\n' "$1"; }
  mcp_identity_hash() { printf 'mismatch\n'; }
  ollama_listener_gateway_for_container() { printf '192.168.64.1\n'; }
  ollama_listener_healthy() { return 0; }
  ollama_listener_process_owned() { return 0; }
  mcp_prepare_private_dir "$runtime_dir"
  sleep 60 &
  listener_pid=$!
  register_pid_cleanup "$listener_pid"
  ollama_listener_write_metadata 192.168.64.1 http://192.168.64.1:11434 \
    "$listener_pid" "$temp_dir/server.log" agentctl-ollama-1-1-1
  metadata="$(ollama_listener_metadata_path 192.168.64.1)"
  [ -f "$metadata" ] || fail "Expected listener metadata"

  OLLAMA_LISTENER_DEBUG_LEVEL=2
  OLLAMA_LISTENER_DIAGNOSTICS_REQUESTED=1
  mismatch_wrapper() { ( ollama_ensure_listener unit-test-container ); }
  run_capture mismatch_wrapper
  assert_status 1
  assert_contains "uses different diagnostics"
  assert_contains "ollama stop --gateway 192.168.64.1"

  OLLAMA_LISTENER_DEBUG_LEVEL=1
  OLLAMA_LISTENER_LOG_REQUESTS=1
  OLLAMA_LISTENER_REQUEST_LOG_PARENT="$temp_dir/requests"
  ollama_listener_write_metadata 192.168.64.1 http://192.168.64.1:11434 \
    "$listener_pid" "$temp_dir/server.log" agentctl-ollama-1-1-1
  OLLAMA_LISTENER_DEBUG_LEVEL=0
  OLLAMA_LISTENER_LOG_REQUESTS=0
  OLLAMA_LISTENER_REQUEST_LOG_PARENT=""
  OLLAMA_LISTENER_DIAGNOSTICS_REQUESTED=0
  run_capture mismatch_wrapper
  assert_status 1
  assert_contains "request logging is active"
  assert_contains "may contain sensitive prompts"
)

test_ollama_listener_rejects_diagnostics_for_unmanaged_server() (
  begin_test "managed Ollama diagnostics reject an existing unmanaged server"

  load_agentctl_functions

  local temp_dir
  temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-ollama-unmanaged.XXXXXX")"
  register_dir_cleanup "$temp_dir"
  mcp_runtime_dir() { printf '%s\n' "$temp_dir/runtime"; }
  mcp_identity_hash() { printf 'unmanaged\n'; }
  ollama_listener_gateway_for_container() { printf '192.168.64.1\n'; }
  ollama_listener_healthy() { return 0; }
  OLLAMA_LISTENER_DEBUG_LEVEL=1
  OLLAMA_LISTENER_DIAGNOSTICS_REQUESTED=1

  unmanaged_wrapper() { ( ollama_ensure_listener unit-test-container ); }
  run_capture unmanaged_wrapper
  assert_status 1
  assert_contains "not managed by agentctl"
  assert_contains "Stop it manually"
)

test_ollama_stop_gateway_filter_leaves_other_listener_untouched() {
  begin_test "ollama stop gateway filter leaves other listener records untouched"

  load_agentctl_functions

  local temp_dir stopped_path=""
  temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-ollama-filter.XXXXXX")"
  register_dir_cleanup "$temp_dir"
  mcp_runtime_dir() { printf '%s\n' "$temp_dir/runtime"; }
  mcp_prepare_private_dir() { mkdir -p "$1"; chmod 700 "$1"; }
  ollama_listener_metadata_validate() { :; }
  ollama_listener_stop_one() { stopped_path="$1"; }
  mkdir -p "$temp_dir/runtime"
  printf '%s\n' '{"gateway":"192.168.64.1"}' >"$temp_dir/runtime/ollama-first.process.json"
  printf '%s\n' '{"gateway":"10.42.0.1"}' >"$temp_dir/runtime/ollama-second.process.json"

  ollama_cmd stop --gateway 10.42.0.1
  [ "$stopped_path" = "$temp_dir/runtime/ollama-second.process.json" ] \
    || fail "Expected only the requested gateway listener to be stopped"
}

test_ollama_listener_lock_recovers_pid_token_mismatch() {
  begin_test "ollama lifecycle lock recovers a reused PID with a mismatched token"

  load_agentctl_functions

  local temp_dir lock
  temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-ollama-lock-token.XXXXXX")"
  register_dir_cleanup "$temp_dir"
  mcp_runtime_dir() { printf '%s\n' "$temp_dir/runtime"; }
  mcp_prepare_private_dir() { mkdir -p "$1"; chmod 700 "$1"; }
  mcp_identity_hash() { printf 'lock-token\n'; }
  mcp_process_token() { printf 'current-token\n'; }
  ollama_listener_healthy() { return 1; }
  lock="$(ollama_listener_lock_path 192.168.64.1)"
  mkdir -p "$lock"
  printf '%s stale-token\n' "$$" >"$lock/pid"

  ollama_listener_lock_acquire 192.168.64.1 http://192.168.64.1:11434
  [ "$OLLAMA_LISTENER_LOCK_DIR" = "$lock" ] || fail "Expected token-mismatched lock to be recovered"
  ollama_listener_lock_release
}

test_ollama_listener_requires_its_unique_process_marker() {
  begin_test "ollama listener ownership requires the agentctl process marker"

  load_agentctl_functions

  mcp_process_token() { printf 'start-token\n'; }
  ps() { printf 'agentctl-ollama-marker serve\n'; }
  kill() { [ "$1" = -0 ] && return 0; return 0; }

  ollama_listener_process_owned 123 start-token agentctl-ollama-marker \
    || fail "Expected matching marker and token to identify the owned process"
  if ollama_listener_process_owned 123 start-token different-marker; then
    fail "Expected a mismatched marker to reject process ownership"
  fi
  unset -f ps kill
}

test_exec_help_reports_stdio_option() {
  begin_test "exec help reports stdio protocol option"

  run_capture "$AGENTCTL" exec --help
  assert_status 0
  assert_contains "--stdio      Keep stdin open without a TTY"
  assert_contains "With --stdio, provide an explicit command after --"
}

test_remote_control_help_reports_experimental_commands() {
  begin_test "remote-control help reports the detached experimental workflow"

  run_capture "$AGENTCTL" remote-control --help
  assert_status 0
  assert_contains "remote-control <enable|disable|start|status|pair|stop>"
  assert_contains "--json"
  assert_contains "experimental"
}

test_remote_control_status_json_reports_missing_container() {
  begin_test "remote-control status JSON has a stable missing-container state"

  load_agentctl_functions
  container_exists() { return 1; }

  local result
  result="$(remote_control_status_json unit-remote)"
  [ "$(printf '%s' "$result" | jq -r .schema_version)" = 1 ] || fail "Expected schema version 1: $result"
  [ "$(printf '%s' "$result" | jq -r .state)" = missing_container ] || fail "Expected missing_container: $result"
  [ "$(printf '%s' "$result" | jq -r .codex_home)" = /home/coder/.codex ] || fail "Expected user Codex home: $result"
}

test_remote_control_status_json_normalizes_connected_protocol_state() {
  begin_test "remote-control status JSON normalizes App Server connection metadata"

  load_agentctl_functions
  local temp_home
  local result
  temp_home="$(new_workdir)"
  HOME="$temp_home"
  container_exists() { return 0; }
  container_running() { return 0; }
  remote_control_local_healthy() { return 0; }
  remote_control_direct_owned() { return 0; }
  remote_control_boot_owned() { return 0; }
  remote_control_guest_status() {
    printf '%s\n' '{"remote_status":"connected","installation_id":"install-1","server_name":"devbox","environment_id":"env-1"}'
  }
  remote_control_prepare_registry_dir
  printf '%s\n' '{"schema_version":1,"container":"unit-remote","backend":"direct","desired":true,"container_started_by_remote":false,"boot_token":"1","installation_id":"install-1"}' >"$(remote_control_registry_path unit-remote)"
  chmod 600 "$(remote_control_registry_path unit-remote)"

  result="$(remote_control_status_json unit-remote)"
  [ "$(printf '%s' "$result" | jq -r .state)" = connected ] || fail "Expected connected: $result"
  [ "$(printf '%s' "$result" | jq -r .backend)" = direct ] || fail "Expected direct backend: $result"
  [ "$(printf '%s' "$result" | jq -r .installation_id)" = install-1 ] || fail "Expected installation identity: $result"
  [ "$(printf '%s' "$result" | jq -r .log_path)" = /tmp/agentctl-remote-control/service.log ] || fail "Expected direct log path: $result"
}

test_remote_control_status_json_reports_healthy_server_as_running() {
  begin_test "remote-control separates healthy local service from unavailable remote status"

  load_agentctl_functions
  local temp_home
  local result
  temp_home="$(new_workdir)"
  HOME="$temp_home"
  container_exists() { return 0; }
  container_running() { return 0; }
  remote_control_local_healthy() { return 0; }
  remote_control_direct_owned() { return 0; }
  remote_control_boot_owned() { return 0; }
  remote_control_guest_status() { printf '%s\n' '{"remote_status":"unknown"}'; }
  remote_control_prepare_registry_dir
  printf '%s\n' '{"schema_version":1,"container":"unit-remote","backend":"direct","desired":true,"container_started_by_remote":false,"boot_token":"1","installation_id":"install-1"}' >"$(remote_control_registry_path unit-remote)"
  chmod 600 "$(remote_control_registry_path unit-remote)"

  result="$(remote_control_status_json unit-remote)"
  [ "$(printf '%s' "$result" | jq -r .state)" = running ] || fail "Expected running local service: $result"
  [ "$(printf '%s' "$result" | jq -r '.remote_status == null')" = true ] || fail "Expected unavailable remote status: $result"
  run_capture remote_control_print_status "$result" 0
  assert_status 0
  assert_contains "Remote Control for unit-remote: running"
  if printf '%s' "$RUN_OUTPUT" | grep -Fq "Remote connection status:"; then
    fail "Absent remote telemetry should be omitted from human output: $RUN_OUTPUT"
  fi
}

test_remote_control_login_exec_preserves_arguments_and_codex_home() (
  begin_test "Remote Control login exec safely loads the configured login environment"

  load_agentctl_functions
  local captured_args=()
  DEFAULT_LOGIN_SHELL=zsh
  SETPRIV_ARGS=(setpriv-test)
  CONTAINER_CMD=container
  container() { captured_args=("$@"); }

  remote_control_runtime_login_exec unit-remote codex app-server 'argument with spaces' '$(not-a-command)'

  [ "${captured_args[0]}" = exec ] || fail "Expected container exec: ${captured_args[*]}"
  [ "${captured_args[1]}" = unit-remote ] || fail "Expected target container: ${captured_args[*]}"
  [ "${captured_args[2]}" = setpriv-test ] || fail "Expected privilege wrapper: ${captured_args[*]}"
  [ "${captured_args[3]}" = zsh ] || fail "Expected configured login shell: ${captured_args[*]}"
  [ "${captured_args[4]}" = -lc ] || fail "Expected login command mode: ${captured_args[*]}"
  [ "${captured_args[5]}" = 'export CODEX_HOME="$1"; shift; exec "$@"' ] || fail "Expected parameter-safe launch script: ${captured_args[*]}"
  [ "${captured_args[6]}" = sh ] || fail "Expected login shell argv placeholder: ${captured_args[*]}"
  [ "${captured_args[7]}" = /home/coder/.codex ] || fail "Expected managed CODEX_HOME: ${captured_args[*]}"
  [ "${captured_args[8]}" = codex ] || fail "Expected Codex command: ${captured_args[*]}"
  [ "${captured_args[9]}" = app-server ] || fail "Expected Codex subcommand: ${captured_args[*]}"
  [ "${captured_args[10]}" = 'argument with spaces' ] || fail "Expected spaced argument to remain intact: ${captured_args[*]}"
  [ "${captured_args[11]}" = '$(not-a-command)' ] || fail "Expected shell syntax to remain data: ${captured_args[*]}"
)

test_remote_control_start_uses_login_environment_for_all_backends() (
  begin_test "Remote Control starts native and direct backends with the login environment"

  load_agentctl_functions
  local backend=""
  local calls_file=""
  local login_calls=""
  local platform=alpine
  calls_file="$(new_workdir)/login-calls"
  CONTAINER_CMD=container
  container() {
    if [ "$platform" = alpine ]; then return 0; fi
    return 1
  }
  remote_control_runtime_login_exec() {
    printf '%s\n' "$*" >>"$calls_file"
    return 0
  }
  remote_control_capture_modern_or_rollback() { return 0; }

  backend="$(remote_control_start_backend unit-remote)"
  [ "$backend" = direct ] || fail "Expected direct backend, got: $backend"
  login_calls="$(<"$calls_file")"
  printf '%s' "$login_calls" | grep -Fq 'unit-remote sh -c' || fail "Expected direct backend to use login exec: $login_calls"

  platform=modern
  : >"$calls_file"
  backend="$(remote_control_start_backend unit-remote)"
  [ "$backend" = modern ] || fail "Expected modern backend, got: $backend"
  login_calls="$(<"$calls_file")"
  printf '%s' "$login_calls" | grep -Fq 'unit-remote codex remote-control start --help' || fail "Expected native probe to use login exec: $login_calls"
  printf '%s' "$login_calls" | grep -Fq 'unit-remote codex remote-control start' || fail "Expected native start to use login exec: $login_calls"
)

test_remote_control_native_standalone_failure_falls_back_to_direct() (
  begin_test "Remote Control falls back to the managed direct backend after the known native standalone failure"

  load_agentctl_functions
  local backend="" calls_file=""
  calls_file="$(new_workdir)/remote-calls"
  CONTAINER_CMD=container
  container() { return 1; }
  remote_control_runtime_login_exec() {
    printf '%s\n' "$*" >>"$calls_file"
    case "$*" in
      *'codex remote-control start --help') return 0 ;;
      *'codex remote-control start')
        printf '%s\n' 'managed standalone Codex install not found at /home/coder/.codex/packages/standalone/current/codex' >&2
        return 1
        ;;
      *'sh -c') return 0 ;;
    esac
    return 0
  }
  remote_control_capture_modern_or_rollback() { printf '%s\n' capture >>"$calls_file"; }
  remote_control_stop_backend() { printf '%s\n' "stop:$*" >>"$calls_file"; }

  backend="$(remote_control_start_backend unit-remote)"
  [ "$backend" = direct ] || fail "Expected direct fallback backend, got: $backend"
  grep -Fx capture "$calls_file" >/dev/null || fail "Expected native partial-state capture: $(cat "$calls_file")"
  grep -Fx 'stop:unit-remote modern' "$calls_file" >/dev/null || fail "Expected native partial-state cleanup: $(cat "$calls_file")"
  grep -F 'unit-remote sh -c' "$calls_file" >/dev/null || fail "Expected detached direct launcher: $(cat "$calls_file")"
  grep -F -- '--listen unix://' "$calls_file" >/dev/null || fail "Expected direct launcher control socket: $(cat "$calls_file")"
)

test_remote_control_lock_recovers_abandoned_owner() {
  begin_test "remote-control lock recovers an abandoned owner"

  load_agentctl_functions
  local temp_runtime
  local lock
  temp_runtime="$(new_workdir)"
  local TMPDIR="$temp_runtime"
  mcp_process_token() { return 0; }
  lock="$(remote_control_lock_path unit-remote)"
  mkdir -p "$lock"
  printf '%s %s\n' 999999 stale-token >"$lock/owner"

  remote_control_lock_acquire unit-remote
  [ -f "$lock/owner" ] || fail "Expected replacement lock owner metadata"
  [ "$(awk '{print $1}' "$lock/owner")" = "$$" ] || fail "Expected current process to own recovered lock"
  remote_control_lock_release
  [ ! -e "$lock" ] || fail "Expected recovered lock to be released"
}

test_remote_control_quiesce_stops_before_auth_sync() {
  begin_test "remote-control quiesce stops App Server before syncing auth to Keychain"

  load_agentctl_functions
  local temp_home
  local events_file
  temp_home="$(new_workdir)"
  HOME="$temp_home"
  events_file="$temp_home/events"
  remote_control_prepare_registry_dir
  printf '%s\n' '{"schema_version":1,"container":"unit-remote","backend":"direct","desired":true,"container_started_by_remote":false,"boot_token":"1","installation_id":"install-1"}' >"$(remote_control_registry_path unit-remote)"
  chmod 600 "$(remote_control_registry_path unit-remote)"
  container_running() { return 0; }
  remote_control_stop_backend() {
    [ "$1" = unit-remote ] || fail "Unexpected stop container: $1"
    [ "$2" = direct ] || fail "Unexpected stop backend: $2"
    printf '%s\n' stop >>"$events_file"
  }
  sync_runtime_auth_from_container() {
    [ "$1" = unit-remote ] || fail "Unexpected sync container: $1"
    [ "$2" = codex ] || fail "Unexpected sync runtime: $2"
    [ "$3" = json_refresh_token ] || fail "Unexpected sync format: $3"
    printf '%s\n' sync >>"$events_file"
  }

  remote_control_quiesce_preserving_desired unit-remote
  [ "$(cat "$events_file")" = $'stop\nsync' ] || fail "Expected stop before auth sync, got: $(cat "$events_file")"

  sync_runtime_auth_from_container() { return 1; }
  quiesce_wrapper() { ( remote_control_quiesce_preserving_desired "$@" ); }
  run_capture quiesce_wrapper unit-remote
  assert_status 1
}

test_remote_control_registry_rejects_traversal_and_unsafe_files() {
  begin_test "remote-control registry rejects path traversal and unsafe records"

  load_agentctl_functions
  local temp_home
  temp_home="$(new_workdir)"
  HOME="$temp_home"
  registry_path_wrapper() { ( remote_control_registry_path "$1" ); }
  run_capture registry_path_wrapper ../victim
  assert_status 1
  assert_contains "Invalid Remote Control container name"

  remote_control_prepare_registry_dir
  printf '%s\n' '{"schema_version":1,"container":"unit-remote","backend":"direct","desired":true,"container_started_by_remote":false,"boot_token":"1","installation_id":"install-1"}' >"$(remote_control_registry_path unit-remote)"
  chmod 644 "$(remote_control_registry_path unit-remote)"
  registry_available_wrapper() { ( remote_control_registry_available "$1" ); }
  run_capture registry_available_wrapper unit-remote
  assert_status 1
  assert_contains "must be inaccessible to group and other users"
}

test_remote_control_modern_stop_propagates_and_verifies_failures() {
  begin_test "remote-control modern stop propagates command and health failures"

  load_agentctl_functions
  local calls_file
  calls_file="$(new_workdir)/calls"
  remote_control_runtime_exec() {
    printf '%s\n' "$*" >>"$calls_file"
    return 1
  }
  remote_control_local_healthy() { return 0; }
  modern_stop_wrapper() { ( remote_control_stop_backend unit-remote modern ); }
  run_capture modern_stop_wrapper
  assert_status 1
  [ "$(wc -l <"$calls_file" | tr -d ' ')" -eq 1 ] || fail "Expected stop to abort after disable failure"

  : >"$calls_file"
  remote_control_runtime_exec() { printf '%s\n' "$*" >>"$calls_file"; return 0; }
  sleep() { :; }
  run_capture modern_stop_wrapper
  unset -f sleep
  assert_status 1
  [ "$(wc -l <"$calls_file" | tr -d ' ')" -eq 2 ] || fail "Expected both modern stop commands before failed health verification"
}

test_remote_control_direct_stop_uses_owned_pid_when_health_is_down() {
  begin_test "remote-control direct stop uses owned PID when local health is down"

  load_agentctl_functions
  local calls_file
  calls_file="$(new_workdir)/calls"
  remote_control_local_healthy() { return 1; }
  remote_control_runtime_exec() { printf '%s\n' "$*" >>"$calls_file"; return 0; }

  remote_control_stop_backend unit-remote direct
  grep -F 'unit-remote sh -c' "$calls_file" >/dev/null || fail "Expected verified in-container direct shutdown: $(cat "$calls_file")"
  grep -F 'kill "$p"' "$calls_file" >/dev/null || fail "Expected PID termination script despite failed health probe: $(cat "$calls_file")"
}

test_remote_control_modern_capture_filters_candidates_and_rolls_back_failure() {
  begin_test "remote-control modern ownership filters candidates and rolls back capture failure"

  load_agentctl_functions
  local capture_script=""
  local calls_file
  calls_file="$(new_workdir)/calls"
  remote_control_runtime_exec() { capture_script="$*"; return 0; }
  remote_control_capture_owned_process unit-remote
  printf '%s' "$capture_script" | grep -F 'test "$p" != "$$"' >/dev/null || fail "Expected scanner self-exclusion"
  printf '%s' "$capture_script" | grep -F 'codex app-server proxy' >/dev/null || fail "Expected proxy exclusion"
  printf '%s' "$capture_script" | grep -F 'codex app-server daemon' >/dev/null || fail "Expected diagnostic-client exclusion"
  printf '%s' "$capture_script" | grep -F 'codex app-server --remote-control' >/dev/null || fail "Expected strict server candidate"

  remote_control_capture_owned_process() { return 1; }
  remote_control_runtime_exec() { printf '%s\n' "$*" >>"$calls_file"; return 0; }
  capture_wrapper() { ( remote_control_capture_modern_or_rollback unit-remote ); }
  run_capture capture_wrapper
  assert_status 1
  grep -F 'codex app-server daemon disable-remote-control' "$calls_file" >/dev/null || fail "Expected disable rollback: $(cat "$calls_file")"
  grep -F 'codex remote-control stop' "$calls_file" >/dev/null || fail "Expected native stop rollback: $(cat "$calls_file")"
}

test_remote_control_start_rolls_back_auto_started_container() {
  begin_test "remote-control start rolls back an auto-started container after preflight failure"

  load_agentctl_functions
  local temp_home
  local stopped_marker
  temp_home="$(new_workdir)"
  local HOME="$temp_home" TMPDIR="$temp_home"
  stopped_marker="$temp_home/stopped"
  require_container() { :; }
  container_exists() { return 0; }
  container_running() { [ -f "$stopped_marker.running" ]; }
  remote_control_registry_available() { return 1; }
  start_existing_container_safely() { : >"$stopped_marker.running"; }
  stop_existing_container_safely() { : >"$stopped_marker"; }
  runtime_info_in_container() { printf '%s\n' '{"installed":false}'; }
  start_wrapper() { ( remote_control_cmd start --name unit-remote ); }

  run_capture start_wrapper
  assert_status 1
  assert_contains "Codex runtime is not installed"
  [ -f "$stopped_marker" ] || fail "Expected auto-started container rollback"
}

test_remote_control_start_restores_mcp_for_stopped_container() {
  begin_test "remote-control start restores the managed MCP relay and guest proxy for a stopped container"

  load_agentctl_functions
  local temp_home mcp_test_registry backend_started_file lifecycle="" running=0
  temp_home="$(new_workdir)"
  local HOME="$temp_home" TMPDIR="$temp_home"
  mcp_test_registry="$temp_home/mcp.json"
  backend_started_file="$temp_home/backend-started"
  printf '%s\n' '{"schema_version":1,"container":"unit-remote","port":47123,"servers":[]}' >"$mcp_test_registry"
  chmod 600 "$mcp_test_registry"
  require_container() { :; }
  container_exists() { return 0; }
  container_running() { [ "$running" -eq 1 ]; }
  container_has_mcp_wiring() { return 0; }
  mcp_registry_path() { printf '%s\n' "$mcp_test_registry"; }
  remote_control_registry_available() { return 1; }
  remote_control_lock_acquire() { :; }
  remote_control_lock_release() { :; }
  mcp_lock_acquire() { lifecycle="${lifecycle}mcp-lock\n"; }
  mcp_lock_release() { lifecycle="${lifecycle}mcp-unlock\n"; }
  mcp_require_no_active_leases() { :; }
  mcp_stop_managed() { lifecycle="${lifecycle}relay-stop\n"; }
  mcp_start_from_registry() { lifecycle="${lifecycle}relay-start\n"; }
  start_existing_container_safely() { running=1; lifecycle="${lifecycle}container-start\n"; }
  mcp_configure_guest() { lifecycle="${lifecycle}proxy-start\n"; }
  sync_codex_managed_mcp_from_registry() { lifecycle="${lifecycle}codex-sync\n"; }
  runtime_info_in_container() { printf '%s\n' '{"installed":true}'; }
  sync_runtime_auth_to_container() { :; }
  remote_control_install_helper() { :; }
  remote_control_status_json() {
    if [ -f "$backend_started_file" ]; then printf '%s\n' '{"state":"running"}'; else printf '%s\n' '{"state":"stopped"}'; fi
  }
  remote_control_installation_id() { printf '%s\n' install-1; }
  remote_control_duplicate_active() { return 1; }
  remote_control_start_backend() { : >"$backend_started_file"; printf '%s\n' direct; }
  remote_control_boot_token() { printf '%s\n' boot-1; }
  remote_control_registry_write() { :; }
  remote_control_print_status() { :; }

  remote_control_cmd start --name unit-remote
  [ "$lifecycle" = 'mcp-lock\nrelay-stop\nrelay-start\ncontainer-start\nproxy-start\ncodex-sync\nmcp-unlock\n' ] \
    || fail "Unexpected Remote Control MCP lifecycle: $lifecycle"
}

test_remote_control_start_cleans_mcp_after_proxy_failure() {
  begin_test "remote-control start cleans its MCP relay after guest proxy startup failure"

  load_agentctl_functions
  local temp_home mcp_test_registry lifecycle_file running_file lifecycle=""
  temp_home="$(new_workdir)"
  local HOME="$temp_home" TMPDIR="$temp_home"
  mcp_test_registry="$temp_home/mcp.json"
  lifecycle_file="$temp_home/lifecycle"
  running_file="$temp_home/running"
  printf '%s\n' '{"schema_version":1,"container":"unit-remote","port":47123,"servers":[]}' >"$mcp_test_registry"
  chmod 600 "$mcp_test_registry"
  require_container() { :; }
  container_exists() { return 0; }
  container_running() { [ -f "$running_file" ]; }
  container_has_mcp_wiring() { return 0; }
  mcp_registry_path() { printf '%s\n' "$mcp_test_registry"; }
  remote_control_registry_available() { return 1; }
  remote_control_lock_acquire() { printf '%s\n' remote-lock >>"$lifecycle_file"; }
  remote_control_lock_release() { printf '%s\n' remote-unlock >>"$lifecycle_file"; }
  mcp_lock_acquire() { printf '%s\n' mcp-lock >>"$lifecycle_file"; }
  mcp_lock_release() { printf '%s\n' mcp-unlock >>"$lifecycle_file"; }
  mcp_require_no_active_leases() { printf '%s\n' lease-check >>"$lifecycle_file"; }
  mcp_stop_managed() { printf '%s\n' relay-stop >>"$lifecycle_file"; }
  mcp_start_from_registry() { printf '%s\n' relay-start >>"$lifecycle_file"; }
  start_existing_container_safely() { : >"$running_file"; printf '%s\n' container-start >>"$lifecycle_file"; }
  stop_existing_container_safely() { rm -f "$running_file"; printf '%s\n' container-stop >>"$lifecycle_file"; }
  mcp_configure_guest() { printf '%s\n' proxy-start >>"$lifecycle_file"; return 1; }
  start_wrapper() { ( remote_control_cmd start --name unit-remote ); }

  run_capture start_wrapper
  assert_status 1
  [ ! -f "$running_file" ] || fail "Expected failed Remote Control startup to stop its container"
  lifecycle="$(cat "$lifecycle_file")"
  [ "$lifecycle" = $'remote-lock\nmcp-lock\nlease-check\nrelay-stop\nrelay-start\ncontainer-start\nproxy-start\ncontainer-stop\nrelay-stop\nmcp-unlock\nremote-unlock' ] \
    || fail "Unexpected Remote Control MCP failure cleanup: $lifecycle"
}

test_remote_control_stop_refuses_unowned_direct_server() {
  begin_test "remote-control stop refuses an unowned direct App Server"

  load_agentctl_functions
  local temp_home
  temp_home="$(new_workdir)"
  local HOME="$temp_home" TMPDIR="$temp_home"
  remote_control_prepare_registry_dir
  printf '%s\n' '{"schema_version":1,"container":"unit-remote","backend":"direct","desired":true,"container_started_by_remote":false,"boot_token":"1","installation_id":"install-1"}' >"$(remote_control_registry_path unit-remote)"
  chmod 600 "$(remote_control_registry_path unit-remote)"
  require_container() { :; }
  container_running() { return 0; }
  remote_control_local_healthy() { return 0; }
  remote_control_boot_owned() { return 0; }
  remote_control_direct_owned() { return 1; }
  stop_wrapper() { ( remote_control_cmd stop --name unit-remote ); }

  run_capture stop_wrapper
  assert_status 1
  assert_contains "not verifiably owned by agentctl"
  [ -f "$(remote_control_registry_path unit-remote)" ] || fail "Expected ownership registry to remain after refused stop"
}

test_remote_control_pair_json_normalizes_codex_response() {
  begin_test "remote-control pair JSON normalizes the Codex pairing response"

  load_agentctl_functions
  require_container() { :; }
  remote_control_status_json() { printf '%s\n' '{"state":"running"}'; }
  remote_control_runtime_exec() { printf '%s\n' '{"manual_code":"ABCD-EFGH","expires_at":"tomorrow"}'; }

  run_capture remote_control_cmd pair --name unit-remote --json
  assert_status 0
  [ "$(printf '%s' "$RUN_OUTPUT" | jq -r .pairing.code)" = ABCD-EFGH ] || fail "Expected normalized pairing code: $RUN_OUTPUT"
  [ "$(printf '%s' "$RUN_OUTPUT" | jq -r .container)" = unit-remote ] || fail "Expected container in pairing JSON: $RUN_OUTPUT"
}

test_run_cmd_wires_home_mount() {
  begin_test "run_cmd wires --home into container creation"

  load_agentctl_functions

  local workdir
  local home_mount
  local expected_home_mount
  local captured_home_mount=""

  workdir="$(new_workdir)"
  home_mount="$(new_workdir)"
  expected_home_mount="$(CDPATH= cd -- "$home_mount" && pwd)"

  require_container() { return 0; }
  default_name() { printf 'unit-test-container\n'; }
  container_exists() { return 1; }
  run_container() {
    captured_home_mount="$9"
  }

  run_cmd --name unit-test-container --workdir "$workdir" --home "$home_mount" --cmd true

  [ "$captured_home_mount" = "$expected_home_mount" ] || fail "Expected home mount $expected_home_mount, got: $captured_home_mount"
}

test_doctor_help_reports_fix_option() {
  begin_test "doctor help reports state repair options"

  run_capture "$AGENTCTL" doctor --help
  assert_status 0
  assert_contains "Usage: agentctl doctor [options]"
  assert_contains "--fix"
  assert_contains "--host"
  assert_contains "user-state ownership"
}

test_agentctl_version_matches_version_file() {
  begin_test "agentctl version matches the repository VERSION file"

  local expected_version
  expected_version="$(cat "$TEST_ROOT/VERSION")"

  run_capture "$AGENTCTL" --version
  assert_status 0
  [ "$RUN_OUTPUT" = "agentctl $expected_version" ] \
    || fail "Expected agentctl $expected_version, got: $RUN_OUTPUT"

  run_capture "$AGENTCTL" version
  assert_status 0
  [ "$RUN_OUTPUT" = "agentctl $expected_version" ] \
    || fail "Expected version subcommand to report agentctl $expected_version, got: $RUN_OUTPUT"
}

test_doctor_host_reports_runtime_and_capabilities() {
  begin_test "doctor --host reports runtime and capabilities"

  load_agentctl_functions
  host_doctor_mcp_status() { printf '%s\n' 'Managed MCP relays' '  state                    none configured'; }
  host_doctor_ollama_status() { printf '%s\n' 'Managed Ollama listeners' '  state                    none configured'; }

  require_container() { return 0; }
  command() {
    if [ "$1" = "-v" ] && [ "$2" = "mock_container" ]; then
      printf '/opt/homebrew/bin/container\n'
      return 0
    fi
    builtin command "$@"
  }
  mock_container() {
    case "$*" in
      "--version")
        printf 'container CLI version 1.1.0 (build: release, commit: test)\n'
        ;;
      "system version --format json")
        printf '[{"name":"container-apiserver","version":"1.1.0"}]\n'
        ;;
      "system df --help")
        printf '%s\n' '  --format <format>'
        ;;
      "system df --format json")
        printf '%s\n' '{"containers":{"active":1,"reclaimable":221802872832,"sizeInBytes":223992311808,"total":12},"images":{"active":4,"reclaimable":80104914944,"sizeInBytes":88524947456,"total":31},"volumes":{"active":0,"reclaimable":107920809984,"sizeInBytes":107920809984,"total":2}}'
        ;;
      "list --help")
        printf '%s\n' '  --quiet' '  --format <format>'
        ;;
      "export --help")
        printf '%s\n' '  --output <output>'
        ;;
      "run --help")
        printf '%s\n' '  --ssh' '  --publish-socket <spec>' '  --shm-size <size>'
        ;;
      "--help")
        printf '%s\n' '  copy, cp  Copy files' '  machine  Manage machines'
        ;;
      *)
        fail "Unexpected container invocation: $*"
        ;;
    esac
  }
  CONTAINER_CMD="mock_container"

  run_capture doctor_cmd --host
  assert_status 0
  assert_contains "/opt/homebrew/bin/container"
  assert_contains "Host JSON processor"
  assert_contains "supported                yes"
  assert_contains "container CLI version 1.1.0"
  assert_contains '"container-apiserver"'
  assert_contains "container copy           yes"
  assert_contains "SSH agent forwarding     yes"
  assert_contains "container machine        yes"
  assert_contains "storage accounting       yes"
  assert_contains "Container storage"
  assert_contains "Images              31       4"
  assert_contains "Containers          12       1"
  assert_contains "Reclaimable does not mean safe to delete"
  assert_contains "Managed Ollama listeners"
  host_doctor_ollama_status() { printf '%s\n' 'Managed Ollama listeners' '  state                    unhealthy'; return 1; }
  run_capture doctor_cmd --host
  assert_status 1
  assert_contains "Managed Ollama listeners"
  assert_contains "unhealthy"
  CONTAINER_CMD=container
  unset -f command
}

test_storage_usage_parser_rejects_invalid_data_and_renders_valid_data() {
  begin_test "storage diagnostics validate Apple container JSON and render stable rows"

  load_agentctl_functions

  mock_storage_container() {
    printf '%s\n' '{"images":{"total":31,"active":4,"sizeInBytes":88524947456,"reclaimable":80104914944},"containers":{"total":12,"active":1,"sizeInBytes":223992311808,"reclaimable":221802872832},"volumes":{"total":2,"active":0,"sizeInBytes":107920809984,"reclaimable":107920809984}}'
  }
  CONTAINER_CMD=mock_storage_container

  local storage_json=""
  storage_json="$(container_storage_usage_json)"
  run_capture print_container_storage_usage "$storage_json"
  assert_status 0
  assert_contains "Images              31       4"
  assert_contains "82.4 GiB"
  assert_contains "Containers          12       1"
  assert_contains "Volumes              2       0"

  mock_storage_container() {
    printf '%s\n' '{"images":{"total":-1}}'
  }
  storage_parser_wrapper() { ( container_storage_usage_json ); }
  run_capture storage_parser_wrapper
  assert_status 5
  assert_contains "invalid container system df JSON"
}

test_doctor_host_tolerates_unsupported_storage_accounting() {
  begin_test "doctor --host treats unsupported storage accounting as informational"

  load_agentctl_functions
  host_doctor_mcp_status() { printf '%s\n' 'Managed MCP relays' '  state                    none configured'; }
  host_doctor_ollama_status() { printf '%s\n' 'Managed Ollama listeners' '  state                    none configured'; }

  command() {
    if [ "$1" = "-v" ] && [ "$2" = "mock_container" ]; then
      printf '/opt/homebrew/bin/container\n'
      return 0
    fi
    builtin command "$@"
  }
  mock_container() {
    case "$*" in
      "--version") printf 'container CLI version 0.12.3\n' ;;
      "system version --format json") printf '[]\n' ;;
      *"--help") return 1 ;;
      *) fail "Unexpected container invocation: $*" ;;
    esac
  }
  CONTAINER_CMD=mock_container

  run_capture doctor_cmd --host
  assert_status 0
  assert_contains "storage accounting       no"
  assert_contains "unavailable: container system df is not supported"
  unset -f command
}

test_doctor_host_rejects_malformed_supported_storage_data() {
  begin_test "doctor --host fails when supported storage accounting returns malformed JSON"

  load_agentctl_functions
  host_doctor_mcp_status() { printf '%s\n' 'Managed MCP relays' '  state                    none configured'; }
  host_doctor_ollama_status() { printf '%s\n' 'Managed Ollama listeners' '  state                    none configured'; }

  command() {
    if [ "$1" = "-v" ] && [ "$2" = "mock_container" ]; then
      printf '/opt/homebrew/bin/container\n'
      return 0
    fi
    builtin command "$@"
  }
  host_capability() { :; }
  mock_container() {
    case "$*" in
      "--version") printf 'container CLI version 1.1.0\n' ;;
      "system version --format json") printf '[]\n' ;;
      "system df --help") printf '%s\n' '  --format <format>' ;;
      "system df --format json") printf '%s\n' '{"images":{}}' ;;
      *) fail "Unexpected container invocation: $*" ;;
    esac
  }
  CONTAINER_CMD=mock_container

  run_capture doctor_cmd --host
  assert_status 1
  assert_contains "Container storage"
  assert_contains "invalid container system df JSON"
  unset -f command
}

test_jq_dependency_version_checks() {
  begin_test "host jq dependency rejects missing and unsupported versions"

  load_agentctl_functions
  jq_version_supported "1.6"
  jq_version_supported "1.7.1-apple"
  ! jq_version_supported "1.5"
  ! jq_version_supported "not-a-version"

  command() {
    if [ "$1" = "-v" ] && [ "$2" = "jq" ]; then return 1; fi
    builtin command "$@"
  }
  require_jq_wrapper() { ( require_jq ); }
  run_capture require_jq_wrapper
  assert_status 1
  assert_contains "Missing 'jq' command"
  unset -f command

  jq_version() { printf '1.5\n'; }
  run_capture require_jq_wrapper
  assert_status 1
  assert_contains "Unsupported jq version: 1.5"
}

test_host_address_reads_container_1_1_gateway() {
  begin_test "host-address reads the Apple container 1.1 network gateway"

  load_agentctl_functions

  local output
  CONTAINER_CMD=container
  container() {
    case "$*" in
      "--version") return 0 ;;
      "ls -a") return 0 ;;
      "network inspect default")
        printf '%s\n' '[{"id":"default","configuration":{},"status":{"ipv4Subnet":"192.168.65.0/24","ipv4Gateway":"192.168.65.1"}}]'
        ;;
      *) fail "Unexpected container invocation: $*" ;;
    esac
  }

  output="$(host_address_cmd)"
  [ "$output" = "192.168.65.1" ] || fail "Expected 192.168.65.1, got: $output"
  unset -f container
}

test_host_address_supports_custom_network_subnet_fallback() {
  begin_test "host-address supports custom networks and subnet fallback"

  load_agentctl_functions

  local output
  CONTAINER_CMD=container
  container() {
    case "$*" in
      "--version") return 0 ;;
      "ls -a") return 0 ;;
      "network inspect mcp")
        printf '%s\n' '{"id":"mcp","status":{"ipv4Subnet":"10.42.7.0/24"}}'
        ;;
      *) fail "Unexpected container invocation: $*" ;;
    esac
  }

  output="$(host_address_cmd --network mcp)"
  [ "$output" = "10.42.7.1" ] || fail "Expected 10.42.7.1, got: $output"
  unset -f container
}

test_host_address_handles_non_24_and_rejects_malformed_networks() {
  begin_test "host-address calculates non-/24 networks and rejects malformed input"

  load_agentctl_functions
  require_container() { return 0; }
  CONTAINER_CMD=container
  container() {
    case "$*" in
      "network inspect broad") printf '%s\n' '{"status":{"ipv4Subnet":"10.42.7.99/20"}}' ;;
      "network inspect malformed") printf '%s\n' '{"status":{"ipv4Subnet":"10.42.7.0/not-a-prefix"}}' ;;
      "network inspect empty") printf '%s\n' 'not-json' ;;
      *) fail "Unexpected container invocation: $*" ;;
    esac
  }
  [ "$(host_address_cmd --network broad)" = "10.42.0.1" ] || fail "Expected /20 network host address"
  host_address_wrapper() { ( host_address_cmd "$@" ); }
  run_capture host_address_wrapper --network malformed
  assert_status 1
  assert_contains "no usable IPv4 gateway"
  run_capture host_address_wrapper --network empty
  assert_status 1
  assert_contains "no usable IPv4 gateway"
  unset -f container
}

test_network_json_normalization_reports_mode_subnets_and_ownership() {
  begin_test "network JSON normalization reports mode, subnets, and agentctl ownership"

  load_agentctl_functions

  local normalized
  normalized="$(printf '%s' '[{"id":"isolated","configuration":{"mode":"hostOnly","labels":{"agentctl.managed":"true"}},"status":{"ipv4Subnet":"10.20.0.0/24"}},{"name":"shared","mode":"nat","subnet":"10.21.0.0/24","labels":{}}]' | network_normalized_json)"
  [ "$(printf '%s' "$normalized" | jq -r '.[0] | [.name,.mode,.ipv4Subnet,.managed] | @tsv')" = $'isolated\thostOnly\t10.20.0.0/24\ttrue' ] \
    || fail "Expected managed host-only network normalization, got: $normalized"
  [ "$(printf '%s' "$normalized" | jq -r '.[1] | [.name,.mode,.ipv4Subnet,.managed] | @tsv')" = $'shared\tnat\t10.21.0.0/24\tfalse' ] \
    || fail "Expected unmanaged NAT network normalization, got: $normalized"
}

test_network_create_adds_ownership_and_standard_options() {
  begin_test "network create adds ownership and forwards standard vmnet options"

  load_agentctl_functions

  local create_args=""
  require_custom_network_support() { return 0; }
  require_host_only_network_support() { return 0; }
  network_exists() { return 1; }
  CONTAINER_CMD=container
  container() { create_args="$*"; }

  network_create_cmd --internal --subnet 10.30.0.0/24 --subnet-v6 fd00:30::/64 --label purpose=test isolated
  [ "$create_args" = "network create --label $AGENTCTL_NETWORK_LABEL=true --internal --subnet 10.30.0.0/24 --subnet-v6 fd00:30::/64 --label purpose=test isolated" ] \
    || fail "Unexpected network create arguments: $create_args"

  create_args=""
  network_create_cmd --internal unlabeled
  [ "$create_args" = "network create --label $AGENTCTL_NETWORK_LABEL=true --internal unlabeled" ] \
    || fail "Unexpected unlabeled network create arguments: $create_args"
}

test_network_selection_enforces_host_only_isolation() {
  begin_test "network selection rejects missing, duplicate, and mixed host-only attachments"

  load_agentctl_functions

  require_custom_network_support() { return 0; }
  network_exists() { [ "$1" != "missing" ]; }
  network_mode() { [ "$1" = "isolated" ] && printf 'hostOnly\n' || printf 'nat\n'; }
  validate_network_wrapper() { ( validate_network_selection "$@" ); }

  run_capture validate_network_wrapper missing
  assert_status 1
  assert_contains "Container network not found: missing"
  run_capture validate_network_wrapper shared shared
  assert_status 1
  assert_contains "Duplicate network attachment: shared"
  run_capture validate_network_wrapper isolated shared
  assert_status 1
  assert_contains "cannot be combined with another network"
  run_capture validate_network_wrapper isolated
  assert_status 0
}

test_network_remove_refuses_foreign_networks() {
  begin_test "network rm refuses networks not owned by agentctl"

  load_agentctl_functions

  local delete_args=""
  require_custom_network_support() { return 0; }
  network_exists() { return 0; }
  network_is_managed() { [ "$1" = "managed" ]; }
  CONTAINER_CMD=container
  container() { delete_args="$*"; }
  network_remove_wrapper() { ( network_remove_cmd "$@" ); }

  run_capture network_remove_wrapper foreign
  assert_status 1
  assert_contains "Refusing to delete network not managed by agentctl: foreign"
  network_remove_cmd managed
  [ "$delete_args" = "network delete managed" ] || fail "Expected managed network deletion, got: $delete_args"
}

test_container_network_specs_preserve_attachment_options() {
  begin_test "container network inspection preserves explicit options but not runtime MACs"

  load_agentctl_functions

  CONTAINER_CMD=container
  container() {
    [ "$1" = "inspect" ] || fail "Unexpected container invocation: $*"
    printf '%s\n' '{"configuration":{"networks":[{"network":"frontend","options":{"macAddress":"02:00:00:00:00:11","mtu":1400}},{"network":"services","options":{"hostname":"unit-test"}}]}}'
  }

  [ "$(container_network_specs unit-test-container)" = $'frontend,mac=02:00:00:00:00:11,mtu=1400\nservices' ] \
    || fail "Expected ordered network attachment options to be preserved"

  container() {
    [ "$1" = "inspect" ] || fail "Unexpected container invocation: $*"
    printf '%s\n' '{"status":{"networks":[{"network":"frontend","macAddress":"02:00:00:00:00:99","mtu":1280}]}}'
  }
  [ "$(container_network_specs unit-test-container)" = 'frontend,mtu=1280' ] \
    || fail "Expected runtime-assigned status MAC to be omitted"
}

test_container_network_names_propagates_inspect_failure() {
  begin_test "container network names propagates malformed inspect failures"

  load_agentctl_functions

  CONTAINER_CMD=container
  container() { printf 'not-json\n'; }
  if container_network_names unit-test-container >/dev/null 2>&1; then
    fail "Expected malformed container inspect data to fail network discovery"
  fi
}

test_online_run_and_host_alias_fail_closed_on_network_inspect_errors() {
  begin_test "online run and host alias fail closed when network inspection fails"

  load_agentctl_functions

  require_container() { return 0; }
  container_exists() { return 0; }
  image_ref_for_runtime() { printf '%s\n' "$1"; }
  warn_legacy_compat_image_usage() { :; }
  container_network_names() { return 1; }
  run_mode() { fail "Online run should not launch when network inspection fails"; }
  online_run_wrapper() { ( run_cmd "$@" ); }
  host_alias_wrapper() { ( configure_container_host_alias "$@" ); }

  run_capture online_run_wrapper --name unit-test-container --image agent-plain --workdir "$TEST_ROOT" --online --cmd true
  assert_status 1
  assert_contains "Unable to determine network attachments for online container: unit-test-container"

  run_capture host_alias_wrapper unit-test-container
  assert_status 1
  assert_contains "Unable to determine network attachment for host alias configuration: unit-test-container"
}

test_network_text_names_emits_readable_ordered_records() {
  begin_test "network argument text emits newline-terminated ordered records"

  load_agentctl_functions

  local captured=""
  local network=""
  while IFS= read -r network; do
    captured="${captured}${network},"
  done < <(network_text_names $'frontend\nservices')
  [ "$captured" = "frontend,services," ] \
    || fail "Expected both network records to reach a while-read consumer, got: $captured"
}

test_inspect_json_helpers_handle_schema_shapes_and_invalid_input() {
  begin_test "inspect JSON helpers handle objects, arrays, and invalid input"

  load_agentctl_functions
  [ "$(printf '%s' '{"configuration":{"mounts":[{"destination":"/workdir","options":"ro"}]}}' | container_mount_mode)" = "ro" ] \
    || fail "Expected object inspect mount mode"
  [ "$(printf '%s' '[{"mounts":[{"dst":"/workdir","options":[]}]}]' | container_mount_mode)" = "rw" ] \
    || fail "Expected array inspect mount mode"
  [ "$(printf '%s' 'not-json' | container_mount_mode)" = "unknown" ] || fail "Expected invalid inspect fallback"
  [ "$(printf '%s' '[{"configuration":{"image":{"name":"agent-plain:latest"},"resources":{"cpus":2,"memoryInBytes":4294967296},"mounts":[{"target":"/workdir","src":"/tmp/work","options":["readonly"]}]}}]' | container_upgrade_info)" = $'agent-plain:latest\t/tmp/work\tro\t2\t4294967296' ] \
    || fail "Expected upgrade inspect tuple"
  [ "$(printf '%s' '' | container_upgrade_info)" = $'\t\t\t\t' ] || fail "Expected empty inspect tuple"
}

test_socket_mapping_helpers_validate_parse_and_merge() {
  begin_test "socket mappings validate, parse inspect shapes, and merge by destination"

  load_agentctl_functions
  local temp_dir socket_one socket_two requested preserved merged removal long_path mappings
  temp_dir="$(mktemp -d /tmp/agentctl-sockets.XXXXXX)"
  temp_dir="$(CDPATH= cd -- "$temp_dir" && pwd -P)"
  register_dir_cleanup "$temp_dir"
  socket_one="$temp_dir/one.sock"
  socket_two="$temp_dir/two.sock"
  python3 -c 'import socket,sys; s=socket.socket(socket.AF_UNIX); s.bind(sys.argv[1]); s.close()' "$socket_one"
  python3 -c 'import socket,sys; s=socket.socket(socket.AF_UNIX); s.bind(sys.argv[1]); s.close()' "$socket_two"

  requested="$(parse_socket_mapping "$socket_one:/run/services/one.sock")"
  [ "$requested" = "$socket_one"$'\t''/run/services/one.sock' ] || fail "Unexpected parsed socket mapping: $requested"
  preserved="$socket_two"$'\t''/run/services/one.sock'$'\n'"$socket_one"$'\t''/run/services/old.sock'
  merged="$(merge_socket_mappings "$preserved" "$requested")"
  [ "$merged" = "$socket_one"$'\t''/run/services/old.sock'$'\n'"$socket_one"$'\t''/run/services/one.sock' ] \
    || fail "Expected destination replacement while retaining other mappings, got: $merged"

  [ "$(printf '%s' '{"configuration":{"mounts":[{"source":"/tmp/work","destination":"/workdir"},{"src":"/tmp/a.sock","dst":"/run/a.sock"}]}}' | container_extra_mounts)" = $'/tmp/work\t/workdir\n/tmp/a.sock\t/run/a.sock' ] \
    || fail "Expected current Apple inspect mount fields"
  [ "$(printf '%s' '[{"mounts":[{"hostPath":"/tmp/b.sock","containerPath":"/run/b.sock"}]}]' | container_extra_mounts)" = $'/tmp/b.sock\t/run/b.sock' ] \
    || fail "Expected legacy inspect mount fields"

  parse_socket_mapping_wrapper() { ( parse_socket_mapping "$@" ); }
  run_capture parse_socket_mapping_wrapper "relative:/run/service.sock"
  assert_status 1
  assert_contains "must be absolute"
  run_capture parse_socket_mapping_wrapper "$socket_one:/workdir/service.sock"
  assert_status 1
  assert_contains "reserved"
  ln -s "$socket_one" "$temp_dir/link.sock"
  run_capture parse_socket_mapping_wrapper "$temp_dir/link.sock:/run/service.sock"
  assert_status 1
  assert_contains "must not be a symlink"

  printf 'not a socket\n' >"$temp_dir/file"
  run_capture parse_socket_mapping_wrapper "$temp_dir/file:/run/service.sock"
  assert_status 1
  assert_contains "not a Unix socket"
  run_capture parse_socket_mapping_wrapper "$temp_dir/missing.sock:/run/service.sock"
  assert_status 1
  assert_contains "does not exist"
  run_capture parse_socket_mapping_wrapper "$socket_one:/run/service,sock"
  assert_status 1
  assert_contains "unsupported"
  run_capture parse_socket_mapping_wrapper "$socket_one:/run/service:socket"
  assert_status 1
  assert_contains "unsupported"
  long_path="/$(printf '%0110d' 0)"
  run_capture parse_socket_mapping_wrapper "$long_path:/run/service.sock"
  assert_status 1
  assert_contains "exceeds the Unix-socket path limit"

  removal="$(socket_unmount_record /run/services/one.sock)"
  [ "$removal" = $'\t/run/services/one.sock' ] || fail "Expected a tab-prefixed removal record, got: $removal"
  [ "$(socket_mapping_destination "$removal")" = /run/services/one.sock ] || fail "Expected removal destination parsing"

  mappings="$requested"$'\n'"$socket_two"$'\t/run/services/one.sock'
  validate_socket_mappings_wrapper() { ( validate_requested_socket_mappings "$@" ); }
  run_capture validate_socket_mappings_wrapper "$mappings"
  assert_status 1
  assert_contains "Duplicate socket container path"

  CONTAINER_CMD=container
  container() {
    [ "$1" = inspect ] || fail "Unexpected container invocation: $*"
    printf '%s\n' "[{\"configuration\":{\"mounts\":[{\"source\":\"$TEST_ROOT\",\"destination\":\"/workdir\"},{\"source\":\"/missing-ssh.sock\",\"destination\":\"/var/host-services/ssh-auth.sock\"},{\"source\":\"$socket_one\",\"destination\":\"/run/services/one.sock\"}]}}]"
  }
  [ "$(container_socket_mounts unit-test-container)" = "$requested" ] \
    || fail "Expected workdir and managed SSH relay mounts to be excluded"
  [ "$(container_socket_mounts unit-test-container '' "$TEST_ROOT"$'\t/run/services/one.sock')" = "$requested" ] \
    || fail "A directory replacement must leave an existing socket visible to collision checks"

  upgrade_socket_options_wrapper() { ( upgrade_cmd "$@" ); }
  run_capture upgrade_socket_options_wrapper --mount-socket
  assert_status 1
  assert_contains "Missing value for --mount-socket"
  run_capture upgrade_socket_options_wrapper \
    --mount-socket "$socket_one:/run/services/one.sock" \
    --mount-socket "$socket_two:/run/services/one.sock"
  assert_status 1
  assert_contains "Duplicate socket container path"
  run_capture upgrade_socket_options_wrapper \
    --mount-socket "$socket_one:/run/services/one.sock" \
    --unmount-socket /run/services/one.sock
  assert_status 1
  assert_contains "Cannot mount and unmount the same socket container path"
  run_capture upgrade_socket_options_wrapper --publish-socket
  assert_status 1
  assert_contains "Missing value for --publish-socket"
  run_capture upgrade_socket_options_wrapper --unpublish-socket
  assert_status 1
  assert_contains "Missing value for --unpublish-socket"
  run_capture upgrade_socket_options_wrapper \
    --publish-socket "$temp_dir/published.sock:/run/services/published.sock" \
    --unpublish-socket "$temp_dir/published.sock"
  assert_status 1
  assert_contains "Cannot publish and unpublish the same socket host path"
  run_capture parse_socket_mapping_wrapper "$socket_one:"$'/run/service\n.sock'
  assert_status 1
  assert_contains "unsupported"
  unset -f container
}

test_run_container_passes_socket_mount_as_one_exact_argument() {
  begin_test "run_container preserves spaces and passes one exact volume argument per socket"

  load_agentctl_functions
  local temp_dir socket_path create_args_file expected_mount
  # Darwin limits AF_UNIX paths to 104 bytes and its per-user TMPDIR is long.
  # Keep this fixture under /tmp while retaining spaces in both path components.
  temp_dir="$(mktemp -d "/tmp/agentctl socket.XXXXXX")"
  register_dir_cleanup "$temp_dir"
  socket_path="$temp_dir/service socket.sock"
  python3 -c 'import socket,sys; s=socket.socket(socket.AF_UNIX); s.bind(sys.argv[1]); s.close()' "$socket_path"
  SOCKET_MOUNTS_TEXT="$(parse_socket_mapping "$socket_path:/run/services/service socket.sock")"
  DIRECTORY_MOUNTS_TEXT="$(parse_directory_mount "$temp_dir:/mnt/migration sources:ro")"
  create_args_file="$temp_dir/create-args"
  expected_mount="$socket_path:/run/services/service socket.sock"

  container_exists() { return 1; }
  container_running() { return 1; }
  persist_container_system_manifest_baseline_from_image() { :; }
  configure_container_host_alias() { :; }
  warn_if_container_agentctl_versions_differ() { :; }
  CONTAINER_CMD=container
  container() {
    case "$1" in
      create) shift; printf '%s\n' "$@" >"$create_args_file" ;;
      start|stop|exec) ;;
      *) fail "Unexpected container invocation: $*" ;;
    esac
  }

  run_capture run_container unit-test-container agent-plain 0 0 "" "" 0 "$TEST_ROOT" "" "" "" 0 0 "" "" 0 true
  assert_status 0
  [ "$(grep -Fxc -- "$expected_mount" "$create_args_file")" -eq 1 ] \
    || fail "Expected one exact socket volume argument; got: $(tr '\n' '|' <"$create_args_file")"
  [ "$(grep -Fxc -- '--volume' "$create_args_file")" -eq 1 ] \
    || fail "Expected one --volume flag for the socket mapping"
  grep -Fx -- "type=bind,src=$(cd "$temp_dir" && pwd -P),dst=/mnt/migration sources,readonly" "$create_args_file" >/dev/null \
    || fail "Expected an exact read-only directory mount argument"
  unset -f container
}

test_published_socket_helpers_validate_parse_merge_and_inspect() {
  begin_test "published socket helpers enforce private host paths and merge by host path"

  load_agentctl_functions
  local private_dir host_one host_two mappings merged parsed
  private_dir="$(mktemp -d '/tmp/agentctl published.XXXXXX')"
  private_dir="$(CDPATH= cd -- "$private_dir" && pwd -P)"
  register_dir_cleanup "$private_dir"
  chmod 700 "$private_dir"
  host_one="$private_dir/one socket.sock"
  host_two="$private_dir/two.sock"

  parsed="$(parse_published_socket_mapping "$host_one:/run/services/one socket.sock")"
  [ "$parsed" = "$host_one"$'\t''/run/services/one socket.sock' ] \
    || fail "Unexpected published socket mapping: $parsed"
  mappings="$parsed"$'\n'"$host_two"$'\t''/run/services/shared.sock'
  validate_requested_published_sockets "$mappings"
  validate_published_container_collisions "$mappings" ""

  merged="$(merge_published_sockets "$mappings" "$host_one"$'\t' "$host_one"$'\t''/run/services/replaced.sock')"
  [ "$merged" = "$host_two"$'\t''/run/services/shared.sock'$'\n'"$host_one"$'\t''/run/services/replaced.sock' ] \
    || fail "Expected host-path replacement after removal, got: $merged"

  [ "$(printf '%s' '{"configuration":{"publishedSockets":[{"hostPath":"/tmp/a.sock","containerPath":"/run/a.sock"}]}}' | container_published_sockets_from_inspect)" = $'/tmp/a.sock\t/run/a.sock' ] \
    || fail "Expected object inspect publishedSockets parsing"
  [ "$(printf '%s' '[{"configuration":{"publishedSockets":[{"host_path":"/tmp/b.sock","container_path":"/run/b.sock"}]}}]' | container_published_sockets_from_inspect)" = $'/tmp/b.sock\t/run/b.sock' ] \
    || fail "Expected array inspect publishedSockets parsing"

  published_wrapper() { ( parse_published_socket_mapping "$@" ); }
  published_start_wrapper() { ( validate_published_host_paths_for_start "$@" ); }
  published_requested_wrapper() { ( validate_requested_published_sockets "$@" ); }
  published_records_wrapper() { ( validate_published_socket_records "$@" ); }
  published_collision_wrapper() { ( validate_published_container_collisions "$@" ); }
  run_capture published_wrapper "relative:/run/service.sock"
  assert_status 1
  assert_contains "must be absolute"
  chmod 750 "$private_dir"
  run_capture published_wrapper "$host_one:/run/service.sock"
  assert_status 1
  assert_contains "inaccessible to group and other users"
  chmod 700 "$private_dir"
  : >"$host_one"
  run_capture published_start_wrapper "$parsed"
  assert_status 1
  assert_contains "already exists"
  rm -f "$host_one"
  mkdir "$host_one"
  run_capture published_start_wrapper "$parsed"
  assert_status 1
  assert_contains "already exists"
  rmdir "$host_one"
  ln -s "$host_two" "$host_one"
  run_capture published_start_wrapper "$parsed"
  assert_status 1
  assert_contains "already exists"
  rm -f "$host_one"
  python3 -c 'import socket,sys; s=socket.socket(socket.AF_UNIX); s.bind(sys.argv[1]); s.close()' "$host_one"
  run_capture published_start_wrapper "$parsed"
  assert_status 1
  assert_contains "already exists"
  rm -f "$host_one"

  run_capture published_requested_wrapper "$parsed"$'\n'"$host_one"$'\t''/run/other.sock'
  assert_status 1
  assert_contains "Duplicate published socket host path"
  run_capture published_collision_wrapper "$parsed" "$host_two"$'\t''/run/services/one socket.sock'
  assert_status 1
  assert_contains "collides with a mounted host socket destination"
  run_capture published_records_wrapper "$host_two"$'\t''/workdir/foreign.sock'
  assert_status 1
  assert_contains "Socket container path is reserved by agentctl"

  [ "$(published_socket_unpublish_record /missing/private/service.sock)" = $'/missing/private/service.sock\t' ] \
    || fail "Unpublish should not require the removed path's parent to exist"
  validate_published_upgrade_preflight $'/missing/private/service.sock\t/run/service.sock' "" 0
}

test_published_socket_safe_lifecycle_helpers_refuse_collisions_and_report_leftovers() {
  begin_test "published socket lifecycle helpers validate starts and never delete leftovers"

  load_agentctl_functions
  local private_dir host_path mapping start_calls=0 stop_calls=0
  private_dir="$(mktemp -d /tmp/agentctl-published-lifecycle.XXXXXX)"
  private_dir="$(CDPATH= cd -- "$private_dir" && pwd -P)"
  register_dir_cleanup "$private_dir"
  chmod 700 "$private_dir"
  host_path="$private_dir/service.sock"
  mapping="$host_path"$'\t''/run/service.sock'
  container_published_sockets() { printf '%s\n' "$mapping"; }
  CONTAINER_CMD=container
  container() {
    case "$1" in
      start) start_calls=$((start_calls + 1)) ;;
      stop) stop_calls=$((stop_calls + 1)) ;;
      *) fail "Unexpected container invocation: $*" ;;
    esac
  }

  : >"$host_path"
  safe_start_wrapper() { ( start_existing_container_safely unit-test-container ); }
  run_capture safe_start_wrapper
  assert_status 1
  assert_contains "already exists"
  [ "$start_calls" -eq 0 ] || fail "Collision validation must happen before container start"

  run_capture stop_existing_container_safely unit-test-container
  assert_status 0
  assert_contains "not removing it"
  [ -f "$host_path" ] || fail "Safe stop helper deleted a user-owned leftover"
  [ "$stop_calls" -eq 1 ] || fail "Expected exactly one stop call"
  unset -f container container_published_sockets
}

test_run_container_passes_published_socket_as_one_exact_argument() {
  begin_test "run_container preserves spaces and passes one exact published-socket argument"

  load_agentctl_functions
  local private_dir host_path args_file expected
  private_dir="$(mktemp -d '/tmp/agentctl published args.XXXXXX')"
  private_dir="$(CDPATH= cd -- "$private_dir" && pwd -P)"
  register_dir_cleanup "$private_dir"
  chmod 700 "$private_dir"
  host_path="$private_dir/service socket.sock"
  expected="$host_path:/run/services/service socket.sock"
  PUBLISHED_SOCKETS_TEXT="$(parse_published_socket_mapping "$expected")"
  args_file="$private_dir/create-args"

  container_exists() { return 1; }
  container_running() { return 1; }
  persist_container_system_manifest_baseline_from_image() { :; }
  configure_container_host_alias() { :; }
  warn_if_container_agentctl_versions_differ() { :; }
  CONTAINER_CMD=container
  container() {
    case "$1" in
      create) shift; printf '%s\n' "$@" >"$args_file" ;;
      start|stop|exec) ;;
      *) fail "Unexpected container invocation: $*" ;;
    esac
  }

  run_capture run_container unit-test-container agent-plain 0 0 "" "" 0 "$TEST_ROOT" "" "" "" 0 0 "" "" 0 true
  assert_status 0
  [ "$(grep -Fxc -- '--publish-socket' "$args_file")" -eq 1 ] \
    || fail "Expected one --publish-socket flag"
  [ "$(grep -Fxc -- "$expected" "$args_file")" -eq 1 ] \
    || fail "Expected one exact published socket argument; got: $(tr '\n' '|' <"$args_file")"
  [ ! -e "$host_path" ] || fail "Unit mock unexpectedly created or retained the host path"
  unset -f container
}

test_shared_memory_size_helpers_normalize_and_compare_values() {
  begin_test "shared-memory helpers normalize documented units and compare existing containers"

  load_agentctl_functions

  [ "$(shared_memory_size_to_bytes 1G)" = "1073741824" ] || fail "Expected 1G normalization"
  [ "$(shared_memory_size_to_bytes 1024MiB)" = "1073741824" ] || fail "Expected MiB normalization"
  [ "$(shared_memory_size_to_bytes 2gib)" = "2147483648" ] || fail "Expected case-insensitive GiB normalization"
  [ "$(shared_memory_size_to_bytes 1GB)" = "1073741824" ] || fail "Expected Apple-compatible GB normalization"
  [ "$(shared_memory_size_to_bytes 1.5G)" = "1610612736" ] || fail "Expected fractional G normalization"
  [ "$(shared_memory_size_to_bytes 0.25GiB)" = "268435456" ] || fail "Expected fractional GiB normalization"
  [ "$(shared_memory_size_to_bytes 1PiB)" = "1125899906842624" ] || fail "Expected PiB normalization"
  [ "$(shared_memory_size_to_bytes 1.000000000G)" = "1073741824" ] || fail "Expected trailing fractional zeroes to normalize"
  if shared_memory_size_to_bytes 1.0000000001G >/dev/null 2>&1; then
    fail "Did not expect excessive fractional precision to normalize"
  fi
  if shared_memory_size_to_bytes 99999999999999999999P >/dev/null 2>&1; then
    fail "Did not expect overflowing shared-memory sizes to normalize"
  fi

  container_shm_size() { printf '1073741824\n'; }
  run_capture validate_existing_container_shm_size unit-test-container 1024MiB
  assert_status 0
  container_shm_size() { printf '1610612736\n'; }
  run_capture validate_existing_container_shm_size unit-test-container 1.5G
  assert_status 0
  container_shm_size() { printf '1073741824\n'; }
  validate_shm_wrapper() { ( validate_existing_container_shm_size "$@" ); }
  run_capture validate_shm_wrapper unit-test-container 2G
  assert_status 1
  assert_contains "uses /dev/shm size 1G, not 2G"
  assert_contains "upgrade --name unit-test-container --shm-size 2G"
}

test_container_shm_size_reads_apple_container_inspect_shape() {
  begin_test "shared-memory inspect helper reads Apple container 1.1 configuration"

  load_agentctl_functions
  mock_container() {
    printf '%s\n' '[{"configuration":{"shmSize":536870912}}]'
  }
  CONTAINER_CMD=mock_container

  [ "$(container_shm_size unit-test-container)" = "536870912" ] \
    || fail "Expected shared-memory byte count from inspect"
}

test_container_ssh_enabled_reads_inspect_shapes() {
  begin_test "SSH forwarding inspect helper reads current and legacy shapes"

  load_agentctl_functions
  local inspect_json='{}'
  CONTAINER_CMD=mock_container
  mock_container() {
    [ "$1" = "inspect" ] || fail "Unexpected container invocation: $*"
    printf '%s\n' "$inspect_json"
  }

  inspect_json='[{"configuration":{"ssh":true}}]'
  [ "$(container_ssh_enabled unit-test-container)" = "true" ] || fail "Expected configured SSH forwarding"
  inspect_json='{"ssh":true}'
  [ "$(container_ssh_enabled unit-test-container)" = "true" ] || fail "Expected legacy top-level SSH forwarding"
  inspect_json='[{"configuration":{}}]'
  [ "$(container_ssh_enabled unit-test-container)" = "false" ] || fail "Expected missing SSH field to default false"
  inspect_json='[{"configuration":{"ssh":"yes"}}]'
  if container_ssh_enabled unit-test-container >/dev/null 2>&1; then
    fail "Expected malformed SSH value to fail"
  fi
}

test_configure_container_ssh_socket_preserves_private_access() {
  begin_test "SSH socket setup grants the default guest user private access and rejects symlinks"
  load_agentctl_functions
  local socket_dir socket_file socket_pid ssh_test_enabled=true ssh_fixture_identity
  local old_container_cmd="$CONTAINER_CMD" attempts=0
  # Earlier fixtures may nest TMPDIR beyond Unix socket path length limits.
  socket_dir="$(mktemp -d /tmp/agentctl-ssh-test.XXXXXX)"; socket_file="$socket_dir/agent.sock"
  register_dir_cleanup "$socket_dir"
  ssh_fixture_identity="$(id -u):$(id -g)"
  node -e 'require("node:net").createServer().listen(process.argv[1])' "$socket_file" &
  socket_pid=$!
  register_pid_cleanup "$socket_pid"
  until [ -S "$socket_file" ]; do
    attempts=$((attempts+1)); [ "$attempts" -lt 30 ] || fail 'Socket fixture did not start'
    command sleep 0.1
  done
  chmod 666 "$socket_file"
  container_ssh_enabled() { printf '%s\n' "$ssh_test_enabled"; }
  CONTAINER_CMD=container
  container() {
    [ "$1" = exec ] || fail "Unexpected SSH invocation: $*"
    if [ "$2" = -u ]; then
      [ "$3" = 0 ] || fail 'Socket setup did not use root'
      local script="$7"
      shift 8
      [ "$1" = /var/host-services/ssh-auth.sock ] || fail 'Unexpected guest socket path'
      bash -ec "$script" sh "$socket_file" "$2" "$3"
    else
      printf '%s\n' "$ssh_fixture_identity"
    fi
  }
  attempt_ssh_setup() { (configure_container_ssh_socket "$@"); }
  run_capture attempt_ssh_setup unit-test-container
  assert_status 0
  node -e 'const s=require("node:fs").statSync(process.argv[1]); if((s.mode&511)!==384 || s.uid!==process.getuid() || s.gid!==process.getgid()) process.exit(1)' "$socket_file" || fail 'Socket was not private to the guest identity'
  mv "$socket_file" "$socket_dir/original.sock"
  ln -s original.sock "$socket_file"
  run_capture attempt_ssh_setup unit-test-container
  assert_status 1
  assert_contains 'Refusing symlink'
  rm "$socket_file"
  run_capture attempt_ssh_setup unit-test-container
  assert_status 0
  ssh_test_enabled=false
  container() { fail 'Disabled SSH invoked guest exec'; }
  run_capture attempt_ssh_setup unit-test-container
  assert_status 0
  kill "$socket_pid" 2>/dev/null || true
  wait "$socket_pid" 2>/dev/null || true
  CONTAINER_CMD="$old_container_cmd"
}

test_upgrade_ssh_feature_preservation_decision() {
  begin_test "upgrade ensures SSH client when forwarding is requested or preserved"

  load_agentctl_functions
  local probe_base probe_dir
  upgrade_should_ensure_ssh_feature true 1 '' \
    || fail "Expected explicit --ssh to ensure the feature"
  upgrade_should_ensure_ssh_feature true 0 '{"installed_features":["office","ssh"]}' \
    || fail "Expected preserved forwarding to retain a source SSH feature"
  if upgrade_should_ensure_ssh_feature true 0 '{"installed_features":["office"]}'; then
    fail "Did not expect an absent source SSH feature to be installed implicitly"
  fi
  if upgrade_should_ensure_ssh_feature false 0 '{"installed_features":["ssh"]}'; then
    fail "Did not expect --no-ssh to force SSH feature installation"
  fi

  probe_base="$(command mktemp -d "${TMPDIR:-/tmp}/agentctl-ssh-export-probe.XXXXXX")"
  register_dir_cleanup "$probe_base"
  probe_dir="$probe_base/probe"
  mktemp() {
    [ "$1" = "-d" ] || fail "Unexpected mktemp invocation: $*"
    mkdir -p "$probe_dir"
    printf '%s\n' "$probe_dir"
  }
  report_backup_storage_diagnostics() { :; }
  CONTAINER_CMD=container
  container() {
    [ "$1" = "export" ] || fail "Unexpected container invocation: $*"
    [ "$3" = "--output" ] || fail "Expected export output flag: $*"
    printf '%s\n' 'not-a-tar-archive' >"$4"
  }
  if exported_container_ssh_feature_installed unit-test-container; then
    fail "Expected malformed export inspection to fail"
  else
    [ "$?" -eq 2 ] || fail "Expected malformed export inspection status 2"
  fi
  [ ! -e "$probe_dir" ] || fail "Expected malformed-export probe directory cleanup"
  unset -f mktemp container report_backup_storage_diagnostics

  exported_container_ssh_feature_installed() { return 0; }
  upgrade_source_ssh_feature_installed unit-test-container '' 1 \
    || fail "Expected the stopped-export fallback to detect SSH"
  if upgrade_source_ssh_feature_installed unit-test-container '' 0; then
    fail "Did not expect export inspection outside the missing-workdir fallback"
  fi
  exported_container_ssh_feature_installed() { return 2; }
  run_capture upgrade_source_ssh_feature_installed unit-test-container '' 1
  assert_status 2
}

test_shared_memory_support_check_fails_before_use() {
  begin_test "shared-memory support check rejects older Apple container runtimes"

  load_agentctl_functions
  container_help_contains() { return 1; }
  require_shm_wrapper() { ( require_container_shm_size_support ); }

  run_capture require_shm_wrapper
  assert_status 1
  assert_contains "Shared-memory sizing requires an Apple container runtime"
}

test_run_container_passes_shared_memory_size_to_create() {
  begin_test "run_container passes shared-memory size to container create"

  load_agentctl_functions

  local create_log=""
  container_exists() { return 1; }
  container_running() { return 1; }
  require_container_shm_size_support() { return 0; }
  persist_container_system_manifest_baseline_from_image() { :; }
  configure_container_host_alias() { :; }
  warn_if_container_agentctl_versions_differ() { :; }
  CONTAINER_CMD=container
  container() {
    case "$1" in
      create)
        shift
        create_log="$(printf '%s ' "$@")"
        ;;
      start|stop|exec) ;;
      *) fail "Unexpected container invocation: $*" ;;
    esac
  }

  run_capture run_container unit-test-container agent-plain 0 0 "" "" 0 "$TEST_ROOT" "" "" "" 0 0 1GiB "" 0 true
  assert_status 0
  case "$create_log" in
    "-t --init "*'agent-plain sh -c sleep infinity '*) ;;
    *) fail "Expected --init before the image and keepalive command, got: $create_log" ;;
  esac
  printf '%s\n' "$create_log" | grep -Fq -- "--shm-size 1GiB" \
    || fail "Expected shared-memory create flag, got: $create_log"
}

test_run_container_passes_ssh_to_create() {
  begin_test "run_container passes SSH forwarding to container create"

  load_agentctl_functions
  local create_log=""
  container_exists() { return 1; }
  container_running() { return 1; }
  require_container_ssh_support() { return 0; }
  require_host_ssh_socket() { return 0; }
  persist_container_system_manifest_baseline_from_image() { :; }
  configure_container_host_alias() { :; }
  warn_if_container_agentctl_versions_differ() { :; }
  CONTAINER_CMD=container
  container() {
    case "$1" in
      create) shift; create_log="$(printf '%s ' "$@")" ;;
      start|stop|exec) ;;
      *) fail "Unexpected container invocation: $*" ;;
    esac
  }

  run_capture run_container unit-test-container agent-plain 0 0 "" "" 0 "$TEST_ROOT" "" "" "" 0 0 "" "" 1 true
  assert_status 0
  printf '%s\n' "$create_log" | grep -Fq -- "--ssh" || fail "Expected SSH create flag, got: $create_log"
}

test_create_cmd_delegates_initial_setup_to_the_first_run_path() {
  begin_test "create configures through the first-run path and refuses duplicate names"

  load_agentctl_functions
  local captured="" create_mode=""
  container_exists() { return 1; }
  run_cmd() { create_mode="$CREATE_MODE"; captured="$(printf '%s\n' "$@")"; }

  create_cmd --name unit-test-container --image agent-plain
  [ "$create_mode" = 1 ] || fail "Expected create mode while configuring a new container"
  printf '%s\n' "$captured" | grep -Fxq -- '--cmd' || fail "Expected create to use the foreground setup path"
  printf '%s\n' "$captured" | grep -Fxq -- true || fail "Expected create to execute only true"

}

test_run_container_stops_its_remote_control_and_mcp_lifecycle() {
  begin_test "run_container stops services it started, including Remote Control and MCP"

  load_agentctl_functions
  local registry running=0
  registry="$(mktemp "${TMPDIR:-/tmp}/agentctl-remote-control.XXXXXX")"
  register_dir_cleanup "$registry"
  printf '%s\n' '{"desired":true}' >"$registry"
  MCP_REQUESTED=1
  CLI_NAME=agentctl
  container_exists() { return 0; }
  container_running() { [ "$running" -eq 1 ]; }
  validate_mount_mode() { :; }
  validate_existing_container_shm_size() { :; }
  validate_existing_container_networks() { :; }
  validate_existing_container_ssh() { :; }
  validate_existing_socket_mappings() { :; }
  validate_existing_published_sockets() { :; }
  validate_container_socket_sources() { :; }
  validate_published_host_paths_for_start() { :; }
  warn_if_ssh_forwarding_unavailable_on_start() { :; }
  mcp_configure_guest() { :; }
  mcp_persist_registry() { :; }
  mcp_stop_managed() { :; }
  configure_container_host_alias() { :; }
  warn_if_container_agentctl_versions_differ() { :; }
  remote_control_restore_if_desired() { :; }
  remote_control_quiesce_preserving_desired() { :; }
  remote_control_registry_available() { return 0; }
  remote_control_registry_path() { printf '%s\n' "$registry"; }
  CONTAINER_CMD=container
  container() {
    case "$1" in
      start) running=1 ;;
      stop) running=0 ;;
      exec) : ;;
      *) fail "Unexpected container invocation: $*" ;;
    esac
  }

  run_capture run_container unit-test-container agent-plain 0 0 "" "" 0 "$TEST_ROOT" "" "" "" 0 0 "" "" 0 true
  assert_status 0
  assert_contains "Stopping container: unit-test-container"
}

test_configure_container_host_alias_replaces_stale_entry() {
  begin_test "container host alias replaces a stale gateway entry"

  load_agentctl_functions
  configure_container_ssh_socket() { :; }

  local temp_dir
  local hosts_file
  local update_script=""
  local update_address=""
  local update_hostname=""
  temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-host-alias.XXXXXX")"
  register_dir_cleanup "$temp_dir"
  hosts_file="$temp_dir/hosts"
  printf '%s\n' \
    '127.0.0.1 localhost' \
    '192.168.64.1 host.container.internal old-alias' \
    '10.0.0.2 unrelated.internal' >"$hosts_file"

  container_network_host_address() { printf '%s\n' 192.168.65.1; }
  CONTAINER_CMD=container
  container() {
    [ "$1" = "exec" ] || fail "Expected container exec, got: $*"
    [ "$2" = "--user" ] && [ "$3" = "root" ] || fail "Expected root exec, got: $*"
    [ "$4" = "unit-test-container" ] || fail "Expected target container, got: $*"
    update_script="$7"
    update_address="$9"
    update_hostname="${10}"
  }

  configure_container_host_alias unit-test-container default
  sh -c "$update_script" sh "$update_address" "$update_hostname" "$hosts_file"

  awk '$1 == "192.168.65.1" && $2 == "host.container.internal" { found = 1 } END { exit !found }' "$hosts_file" \
    || fail "Expected refreshed host alias: $(cat "$hosts_file")"
  if grep -Fq '192.168.64.1' "$hosts_file"; then
    fail "Did not expect stale host gateway: $(cat "$hosts_file")"
  fi
  grep -Fqx '10.0.0.2 unrelated.internal' "$hosts_file" \
    || fail "Expected unrelated host entry to remain"
  unset -f container
}

test_migrate_legacy_runtime_config_files() {
  begin_test "legacy runtime defaults migrate into the agentctl layout"

  load_agentctl_functions

  local temp_root
  local fake_bin
  local migration_script=""
  temp_root="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-legacy-codex.XXXXXX")"
  register_dir_cleanup "$temp_root"
  mkdir -p "$temp_root/etc/codexctl" "$temp_root/etc/claudectl" \
    "$temp_root/etc/opencodectl" "$temp_root/etc/qwenctl" "$temp_root/etc/pictl" \
    "$temp_root/etc/agentctl/codex" "$temp_root/home/coder/.codex"
  printf '%s\n' legacy-image >"$temp_root/etc/codexctl/image.md"
  printf '%s\n' legacy-codex-config >"$temp_root/etc/codexctl/config.toml"
  printf '%s\n' custom-unknown >"$temp_root/etc/codexctl/custom.txt"
  printf '%s\n' canonical-codex-config >"$temp_root/etc/agentctl/codex/config.toml"
  printf '%s\n' legacy-config >"$temp_root/etc/agentctl/config.toml"
  ln -s "$temp_root/etc/codexctl/image.md" "$temp_root/etc/agentctl/image.md"
  ln -s /etc/codexctl/image.md "$temp_root/home/coder/.codex/AGENTS.md"
  printf '%s\n' claude-default >"$temp_root/etc/claudectl/settings.json"
  mkdir -p "$temp_root/etc/agentctl/claude"
  printf '%s\n' canonical-claude >"$temp_root/etc/agentctl/claude/settings.json"
  printf '%s\n' opencode-default >"$temp_root/etc/opencodectl/config.json"
  printf '%s\n' qwen-default >"$temp_root/etc/qwenctl/settings.json"
  printf '%s\n' pi-default >"$temp_root/etc/pictl/config.json"

  CONTAINER_CMD=container
  container() {
    [ "$1" = "exec" ] || fail "Expected container exec, got: $*"
    migration_script="$7"
  }

  migrate_legacy_runtime_config_files unit-test-container
  run_capture sh -c "$migration_script" sh "$temp_root"
  assert_status 0
  assert_contains "preserved legacy Codex defaults at /etc/agentctl/migration-backups/codexctl"
  assert_contains "preserved conflicting legacy defaults at /etc/agentctl/migration-backups/claudectl"

  [ ! -e "$temp_root/etc/codexctl" ] || fail "Expected legacy /etc/codexctl to be removed"
  [ "$(cat "$temp_root/etc/agentctl/codex/config.toml")" = "canonical-codex-config" ] \
    || fail "Expected canonical Codex config to win migration conflicts"
  [ "$(cat "$temp_root/etc/agentctl/migration-backups/codexctl/config.toml")" = "legacy-codex-config" ] \
    || fail "Expected conflicting legacy Codex config to be preserved"
  [ "$(cat "$temp_root/etc/agentctl/migration-backups/codexctl/custom.txt")" = "custom-unknown" ] \
    || fail "Expected unknown legacy Codex files to be preserved"
  [ ! -e "$temp_root/etc/agentctl/config.toml" ] || fail "Expected misplaced generic Codex config to be removed"
  [ ! -L "$temp_root/etc/agentctl/image.md" ] || fail "Expected image metadata symlink to become a regular file"
  [ "$(cat "$temp_root/etc/agentctl/image.md")" = "legacy-image" ] || fail "Expected image metadata to survive migration"
  [ "$(readlink "$temp_root/home/coder/.codex/AGENTS.md")" = "/etc/agentctl/image.md" ] \
    || fail "Expected legacy AGENTS.md symlink to use the agentctl image path"
  [ "$(cat "$temp_root/etc/agentctl/claude/settings.json")" = "canonical-claude" ] \
    || fail "Expected canonical Claude defaults to win migration conflicts"
  [ "$(cat "$temp_root/etc/agentctl/migration-backups/claudectl/settings.json")" = "claude-default" ] \
    || fail "Expected conflicting legacy Claude defaults to be preserved in a backup"
  [ "$(cat "$temp_root/etc/agentctl/opencode/config.json")" = "opencode-default" ] \
    || fail "Expected OpenCode defaults to migrate"
  [ "$(cat "$temp_root/etc/agentctl/qwen/settings.json")" = "qwen-default" ] \
    || fail "Expected Qwen defaults to migrate"
  [ "$(cat "$temp_root/etc/agentctl/pi/config.json")" = "pi-default" ] \
    || fail "Expected Pi defaults to migrate"
  for legacy_dir in claudectl opencodectl qwenctl pictl; do
    [ ! -e "$temp_root/etc/$legacy_dir" ] || fail "Expected legacy /etc/$legacy_dir to be removed"
  done
  unset -f container
}

test_migrate_legacy_runtime_config_files_preserves_source_on_copy_failure() {
  begin_test "legacy runtime migration preserves source after copy failure"

  load_agentctl_functions

  local temp_root
  local migration_script=""
  temp_root="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-legacy-failure.XXXXXX")"
  register_dir_cleanup "$temp_root"
  fake_bin="$temp_root/bin"
  mkdir -p "$fake_bin" "$temp_root/etc/opencodectl" "$temp_root/etc/agentctl/opencode" "$temp_root/home/coder/.codex"
  printf '%s\n' irreplaceable >"$temp_root/etc/opencodectl/config.json"
  printf '%s\n' canonical >"$temp_root/etc/agentctl/opencode/config.json"
  cat >"$fake_bin/cp" <<'EOF'
#!/bin/sh
exit 73
EOF
  chmod +x "$fake_bin/cp"

  CONTAINER_CMD=container
  container() {
    [ "$1" = "exec" ] || fail "Expected container exec, got: $*"
    migration_script="$7"
  }

  migrate_legacy_runtime_config_files unit-test-container
  run_capture env PATH="$fake_bin:/usr/bin:/bin" sh -c "$migration_script" sh "$temp_root"
  [ "$RUN_STATUS" -ne 0 ] || fail "Expected migration copy failure"
  [ -e "$temp_root/etc/opencodectl/config.json" ] \
    || fail "Expected legacy source to remain after copy failure"
  [ "$(cat "$temp_root/etc/agentctl/opencode/config.json")" = "canonical" ] \
    || fail "Expected canonical target to remain intact after copy failure"
  unset -f container
}

test_runtime_default_files_apply_local_overrides() {
  begin_test "runtime defaults apply ignored host-local overrides"

  load_agentctl_functions

  local temp_dir
  local refresh_log=""
  temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-local-defaults.XXXXXX")"
  register_dir_cleanup "$temp_dir"
  DEFAULTS_DIR="$temp_dir/defaults"
  LOCAL_DEFAULTS_DIR="$temp_dir/defaults.local"
  mkdir -p "$DEFAULTS_DIR/codex" "$DEFAULTS_DIR/claude" \
    "$DEFAULTS_DIR/opencode" "$DEFAULTS_DIR/qwen" "$DEFAULTS_DIR/pi" \
    "$LOCAL_DEFAULTS_DIR/codex" "$LOCAL_DEFAULTS_DIR/claude" \
    "$LOCAL_DEFAULTS_DIR/opencode" "$LOCAL_DEFAULTS_DIR/qwen" "$LOCAL_DEFAULTS_DIR/pi"
  printf '%s\n' baseline >"$DEFAULTS_DIR/codex/config.toml"
  printf '%s\n' profile >"$DEFAULTS_DIR/codex/base.config.toml"
  printf '%s\n' models >"$DEFAULTS_DIR/codex/local_models.json"
  printf '%s\n' local >"$LOCAL_DEFAULTS_DIR/codex/config.toml"
  printf '%s\n' custom-profile >"$LOCAL_DEFAULTS_DIR/codex/custom.config.toml"
  printf '%s\n' baseline-claude >"$DEFAULTS_DIR/claude/settings.json"
  printf '%s\n' local-claude >"$LOCAL_DEFAULTS_DIR/claude/settings.json"
  printf '%s\n' local-opencode >"$LOCAL_DEFAULTS_DIR/opencode/opencode.json"
  printf '%s\n' local-qwen >"$LOCAL_DEFAULTS_DIR/qwen/settings.json"
  printf '%s\n' local-pi >"$LOCAL_DEFAULTS_DIR/pi/models.json"

  refresh_container_file() {
    refresh_log="${refresh_log}$2 -> $3\n"
  }

  refresh_codex_config_files unit-test-container /etc/agentctl/codex root:root
  refresh_optional_runtime_default_files unit-test-container

  printf '%b' "$refresh_log" | grep -Fq "$DEFAULTS_DIR/codex/config.toml -> /etc/agentctl/codex/config.toml" \
    || fail "Expected tracked Codex baseline to be refreshed"
  printf '%b' "$refresh_log" | grep -Fq "$LOCAL_DEFAULTS_DIR/codex/config.toml -> /etc/agentctl/codex/config.toml" \
    || fail "Expected local Codex config to override the baseline"
  printf '%b' "$refresh_log" | grep -Fq "$LOCAL_DEFAULTS_DIR/codex/custom.config.toml -> /etc/agentctl/codex/custom.config.toml" \
    || fail "Expected additional local Codex profiles to be refreshed"
  [ "$(runtime_default_file claude settings.json)" = "$LOCAL_DEFAULTS_DIR/claude/settings.json" ] \
    || fail "Expected local Claude settings to override the baseline"
  printf '%b' "$refresh_log" | grep -Fq "$LOCAL_DEFAULTS_DIR/opencode/opencode.json -> /etc/agentctl/opencode/opencode.json" \
    || fail "Expected local OpenCode defaults to be refreshed"
  printf '%b' "$refresh_log" | grep -Fq "$LOCAL_DEFAULTS_DIR/qwen/settings.json -> /etc/agentctl/qwen/settings.json" \
    || fail "Expected local Qwen defaults to be refreshed"
  printf '%b' "$refresh_log" | grep -Fq "$LOCAL_DEFAULTS_DIR/pi/models.json -> /etc/agentctl/pi/models.json" \
    || fail "Expected local Pi defaults to be refreshed"
  unset -f refresh_container_file
}

test_run_container_refreshes_host_alias_before_exec() {
  begin_test "run_container refreshes the host alias before agent exec"

  load_agentctl_functions

  local configured_name=""
  require_container() { :; }
  container_exists() { return 0; }
  container_running() { return 0; }
  validate_mount_mode() { :; }
  configure_container_host_alias() { configured_name="$1"; }
  warn_if_container_agentctl_versions_differ() { :; }
  CONTAINER_CMD=container
  container() {
    [ "$1" = "exec" ] || fail "Expected agent exec, got: $*"
  }

  run_capture run_container unit-test-container agent-plain 0 0 "" "" 0 "$TEST_ROOT" "" "" "" 0 0 "" "" 0 true
  assert_status 0
  [ "$configured_name" = "unit-test-container" ] \
    || fail "Expected host alias refresh before exec, got: $configured_name"
  unset -f container
}

test_container_agentctl_version_warning_distinguishes_image_and_tooling() {
  begin_test "container version warning distinguishes image and refreshed tooling"

  load_agentctl_functions

  local current_version
  current_version="$(cat "$TEST_ROOT/VERSION")"
  CONTAINER_CMD=container
  container() {
    case "$*" in
      *tooling-version*) printf '%s\n' "$current_version" ;;
      *image-version*) printf '%s\n' 0.1.0 ;;
      *) return 1 ;;
    esac
  }

  run_capture warn_if_container_agentctl_versions_differ unit-test-container
  assert_status 0
  assert_not_contains "uses agentctl tooling"
  assert_contains "was built with agentctl 0.1.0"
  assert_contains "Consider rebuilding and upgrading its image"

  container() {
    case "$*" in
      *tooling-version*|*image-version*) printf '%s\n' __missing__ ;;
      *) return 1 ;;
    esac
  }
  run_capture warn_if_container_agentctl_versions_differ unit-test-container
  assert_contains "predates agentctl version tracking"
  assert_contains "has no image build version"

  container() {
    case "$*" in
      *tooling-version*) printf '%s\n' 0.1.0 ;;
      *image-version*) printf '%s\n' "$current_version" ;;
      *) return 1 ;;
    esac
  }
  run_capture warn_if_container_agentctl_versions_differ unit-test-container
  assert_contains "uses agentctl tooling 0.1.0"
  assert_contains "refresh --name unit-test-container"
  unset -f container
}

test_new_container_launch_checks_agentctl_versions() {
  begin_test "new container launch checks image and tooling versions"

  load_agentctl_functions

  local checked_name=""
  container_exists() { return 1; }
  container_running() { return 1; }
  persist_container_system_manifest_baseline_from_image() { :; }
  configure_container_host_alias() { :; }
  warn_if_container_agentctl_versions_differ() { checked_name="$1"; }
  CONTAINER_CMD=container
  container() {
    case "$1" in
      create|start|stop) return 0 ;;
      exec) return 0 ;;
      *) fail "Unexpected container invocation: $*" ;;
    esac
  }

  run_capture run_container unit-test-container agent-plain 0 0 "" "" 0 "$TEST_ROOT" "" "" "" 0 0 "" "" 0 true
  assert_status 0
  assert_contains "Creating container..."
  assert_contains "Starting container: unit-test-container"
  assert_contains "Stopping container: unit-test-container"
  [ "$checked_name" = "unit-test-container" ] \
    || fail "Expected version check on first launch, got: ${checked_name:-none}"
  unset -f container
}

test_start_and_restart_refresh_host_alias() {
  begin_test "start and restart refresh the container host alias"

  load_agentctl_functions

  local action_log=""
  local alias_log=""
  local sync_log=""
  require_container() { :; }
  container_exists() { [ "$1" = "unit-test-container" ]; }
  configure_container_host_alias() { alias_log="${alias_log}$1"$'\n'; }
  validate_container_socket_sources() { :; }
  container_published_sockets() { :; }
  container_has_mcp_wiring() { return 1; }
  mcp_require_no_active_leases() { :; }
  sync_codex_managed_mcp_from_registry() { sync_log="${sync_log}$1"$'\n'; }
  CONTAINER_CMD=container
  container() { action_log="${action_log}$1:$2"$'\n'; }

  simple_name_cmd start --name unit-test-container
  simple_name_cmd restart --name unit-test-container

  [ "${action_log%$'\n'}" = $'start:unit-test-container\nstop:unit-test-container\nstart:unit-test-container' ] \
    || fail "Expected start and restart actions, got: $action_log"
  [ "${alias_log%$'\n'}" = $'unit-test-container\nunit-test-container' ] \
    || fail "Expected alias refresh after both actions, got: $alias_log"
  [ "${sync_log%$'\n'}" = $'unit-test-container\nunit-test-container' ] \
    || fail "Expected Codex MCP reconciliation after both actions, got: $sync_log"
  unset -f container
}

test_rescue_help_reports_backup_image_options() {
  begin_test "rescue help reports backup image options"

  run_capture "$AGENTCTL" rescue --help
  assert_status 0
  assert_contains "Usage: agentctl rescue --image IMAGE"
  assert_contains "--keep"
  assert_contains "--cmd ..."
  assert_contains "--shm-size SIZE"
  assert_contains "backup image"
}

test_run_model_wires_selected_model() {
  begin_test "run_cmd wires --model into the launched agent.sh command"

  load_agentctl_functions

  local captured_cmd=""
  local workdir

  workdir="$(new_workdir)"

  require_container() { return 0; }
  default_name() { printf 'unit-test-container\n'; }
  run_container() {
    shift 12
    captured_cmd="$(printf '%s\n' "$*")"
  }

  run_cmd --name unit-test-container --workdir "$workdir" --model qwen3:14b

  printf '%s\n' "$captured_cmd" | grep -Fq 'AGENTCTL_MODEL_OVERRIDE=' || fail "Expected model override to be passed to agent.sh, got: $captured_cmd"
  printf '%s\n' "$captured_cmd" | grep -Fq 'qwen3:14b' || fail "Expected selected model in launch wrapper, got: $captured_cmd"
}

test_run_rejects_non_url_ollama_host() {
  begin_test "run rejects a bind-style OLLAMA_HOST without a URL scheme"

  load_agentctl_functions

  local output_file
  local reject_expected=1
  local workdir

  workdir="$(new_workdir)"
  output_file="$workdir/output"

  require_container() { return 0; }
  default_name() { printf 'unit-test-container\n'; }
  container_exists() { return 1; }
  container_network_host_address() { printf '192.168.64.1\n'; }
  run_container() {
    [ "$reject_expected" -eq 0 ] || fail "Invalid OLLAMA_HOST must fail before launching the container"
  }

  if (OLLAMA_HOST=192.168.64.1:11434 run_cmd --name unit-test-container --workdir "$workdir") >"$output_file" 2>&1; then
    fail "Expected bind-style OLLAMA_HOST to be rejected"
  fi

  grep -Fq 'OLLAMA_HOST must be an HTTP(S) base URL' "$output_file" \
    || fail "Expected an actionable OLLAMA_HOST validation error, got: $(cat "$output_file")"
  grep -Fq 'http://192.168.64.1:11434' "$output_file" \
    || fail "Expected the validation error to include the detected host address, got: $(cat "$output_file")"

  : >"$output_file"
  if (OLLAMA_HOST=http://:11434 run_cmd --name unit-test-container --workdir "$workdir") >"$output_file" 2>&1; then
    fail "Expected OLLAMA_HOST without a host to be rejected"
  fi
  grep -Fq 'OLLAMA_HOST must be an HTTP(S) base URL' "$output_file" \
    || fail "Expected malformed OLLAMA_HOST to report a base URL error, got: $(cat "$output_file")"

  : >"$output_file"
  if (OLLAMA_HOST=http://host:65536 run_cmd --name unit-test-container --workdir "$workdir") >"$output_file" 2>&1; then
    fail "Expected OLLAMA_HOST with an out-of-range port to be rejected"
  fi
  grep -Fq 'OLLAMA_HOST port must be between 1 and 65535' "$output_file" \
    || fail "Expected invalid OLLAMA_HOST port to report its range, got: $(cat "$output_file")"

  : >"$output_file"
  if (OLLAMA_HOST=http://host:999999999999999999999999 run_cmd --name unit-test-container --workdir "$workdir") >"$output_file" 2>&1; then
    fail "Expected oversized OLLAMA_HOST port to be rejected"
  fi
  grep -Fq 'OLLAMA_HOST port must be between 1 and 65535' "$output_file" \
    || fail "Expected oversized OLLAMA_HOST port to report its range, got: $(cat "$output_file")"
  if grep -Fq 'integer expression expected' "$output_file"; then
    fail "Oversized OLLAMA_HOST port must not reach shell integer parsing: $(cat "$output_file")"
  fi

  reject_expected=0
  OLLAMA_HOST=192.168.64.1:11434 run_cmd \
    --name unit-test-container --workdir "$workdir" \
    -c ollama_host=http://192.168.64.1:11439
  OLLAMA_HOST=192.168.64.1:11434 run_cmd \
    --name unit-test-container --workdir "$workdir" --online
}

test_build_help_reports_primary_base_images() {
  begin_test "build help reports the primary base images"

  run_capture "$AGENTCTL" build --help
  assert_status 0
  assert_contains "--runtimes"
  assert_contains "--default-runtime"
  assert_contains "--features"
  assert_contains "agent-plain"
  assert_contains "agent-python"
  assert_contains "agent-swift"
  assert_contains "agent-office remains available only as a legacy compatibility image"
}

test_image_reference_prefers_exact_registry_image() {
  begin_test "image references bypass stale short-name annotations and retain legacy fallback"
  load_agentctl_functions
  local fixture
  fixture="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-image-ref.XXXXXX")"
  register_dir_cleanup "$fixture"
  local registry="docker.io/library"
  local canonical_present=1
  local inspect_calls="$fixture/inspect-calls"
  mock_image_reference_container() {
    printf '%s\n' "$*" >>"$inspect_calls"
    [ "$1 $2" = 'image inspect' ] || return 1
    case "$3" in
      agent-plain|agent-plain:latest)
        jq -cn --arg ref "$registry/agent-plain:latest" '[{configuration:{name:"agent-plain:latest",descriptor:{digest:"old",annotations:{"io.containerd.image.name":$ref}}}}]'
        ;;
      "$registry/agent-plain:latest")
        [ "$canonical_present" -eq 1 ] || return 1
        jq -cn --arg ref "$3" '[{configuration:{name:$ref,descriptor:{digest:"new",annotations:{"io.containerd.image.name":$ref}}}}]'
        ;;
      *) return 1 ;;
    esac
  }
  CONTAINER_CMD=mock_image_reference_container
  [ "$(image_ref_for_runtime agent-plain)" = docker.io/library/agent-plain:latest ] || fail "Expected exact new image"
  [ "$(image_ref_for_runtime codex)" = docker.io/library/agent-plain:latest ] || fail "Expected family alias to select exact new image"
  canonical_present=0
  [ "$(image_ref_for_runtime agent-plain)" = agent-plain ] || fail "Expected legacy-only image fallback"
  canonical_present=1
  registry="registry.example:5000/team"
  [ "$(image_ref_for_runtime agent-plain)" = registry.example:5000/team/agent-plain:latest ] || fail "Expected registry metadata rather than a hardcoded default"
  : >"$inspect_calls"
  [ "$(image_unambiguous_reference registry.example:5000/team/agent-plain:pinned)" = registry.example:5000/team/agent-plain:pinned ] || fail "Explicit qualified refs must be preserved"
  [ ! -s "$inspect_calls" ] || fail "Explicit refs must not be reinterpreted"
  registry="docker.io/library"
  image_list_json() {
    cat <<'JSON'
[
  {"configuration":{"name":"agent-plain:latest","descriptor":{"digest":"old"}}},
  {"configuration":{"name":"agent-plain:20261105-220000","descriptor":{"digest":"old"}}},
  {"configuration":{"name":"docker.io/library/agent-plain:latest","descriptor":{"digest":"new"}}},
  {"configuration":{"name":"docker.io/library/agent-plain:20261106-080000","descriptor":{"digest":"new"}}}
]
JSON
  }
  [ "$(image_matching_timestamp_ref agent-plain)" = agent-plain:20261106-080000 ] || fail "Expected timestamp matching exact current image, not stale short-name digest"
  mock_image_reference_container() {
    case "$3" in
      agent-plain:pinned)
        printf '%s\n' '[{"configuration":{"name":"docker.io/library/agent-plain:pinned","descriptor":{"annotations":{"io.containerd.image.name":"docker.io/library/agent-plain:latest"}}}}]'
        ;;
      docker.io/library/agent-plain:pinned)
        printf '%s\n' '[{"configuration":{"name":"docker.io/library/agent-plain:pinned"}}]'
        ;;
      *) fail "Pinned reference must not resolve through latest: $*" ;;
    esac
  }
  [ "$(image_unambiguous_reference agent-plain:pinned)" = docker.io/library/agent-plain:pinned ] || fail "Expected pin preserved despite inherited latest annotation"
  mock_image_reference_container() {
    printf '%s\n' '[{"configuration":{"name":"library/agent-plain:latest","descriptor":{"annotations":{"io.containerd.image.name":"library/agent-plain:latest"}}}}]'
  }
  [ "$(image_unambiguous_reference agent-plain)" = agent-plain ] || fail "Namespace-only names are not registry-qualified references"
  mock_image_reference_container() { printf '%s\n' invalid-json; }
  [ "$(image_unambiguous_reference agent-plain)" = agent-plain ] || fail "Expected malformed metadata to retain original ref"
}

test_build_cmd_uses_exact_images_and_propagates_failures() {
  begin_test "build selects exact images for tags and dependencies and propagates failures"
  load_agentctl_functions
  local fixture
  fixture="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-build-reference.XXXXXX")"
  register_dir_cleanup "$fixture"
  local SCRIPT_DIR="$fixture/context"
  mkdir -p "$SCRIPT_DIR/runtimes.d" "$SCRIPT_DIR/features.d"
  cp "$TEST_ROOT/DockerFile" "$TEST_ROOT/DockerFile.python" "$SCRIPT_DIR/"
  cp "$TEST_ROOT/runtimes.d/codex.json" "$SCRIPT_DIR/runtimes.d/"
  cp "$TEST_ROOT/features.d/ssh.json" "$SCRIPT_DIR/features.d/"
  printf '%s\n' excluded-file >"$SCRIPT_DIR/DockerFile.python.dockerignore"
  local calls="$fixture/calls"
  local mock_build_exit_status=0
  local mock_tag_exit_status=0
  require_container() { return 0; }
  image_exists() { return 0; }
  stop_buildkit_container() { printf '%s\n' cleanup >>"$calls"; }
  image_unambiguous_reference() { printf 'docker.io/library/%s:latest\n' "$1"; }
  mock_build_reference_container() {
    printf '%s\n' "$*" >>"$calls"
    case "$1" in
      build)
        cp "$5" "$fixture/$3.Dockerfile"
        if [ -f "$5.dockerignore" ]; then cp "$5.dockerignore" "$fixture/$3.dockerignore"; fi
        printf '%s\n' "$5" >>"$fixture/build-files"
        return "$mock_build_exit_status"
        ;;
      image) return "$mock_tag_exit_status" ;;
      *) return 1 ;;
    esac
  }
  CONTAINER_CMD=mock_build_reference_container
  run_capture build_cmd --image agent-plain --features ssh --rebuild
  assert_status 0
  grep -F 'image tag docker.io/library/agent-plain:latest agent-plain:' "$calls" >/dev/null || fail "Expected timestamp tag from new exact image"
  grep -F -- '--build-arg AGENT_FEATURES=ssh' "$calls" >/dev/null || fail "Expected SSH build feature"

  : >"$calls"
  mock_build_exit_status=42
  run_capture build_cmd --image agent-python --rebuild
  assert_status 42
  assert_contains 'image build failed for agent-plain'
  if grep -F 'image tag' "$calls" >/dev/null || grep -F 'build -t agent-python' "$calls" >/dev/null; then
    fail "Failed dependency must not be tagged or followed by dependent builds"
  fi
  grep -Fxq cleanup "$calls" || fail "Expected builder cleanup after failed build"

  : >"$calls"
  mock_build_exit_status=0
  mock_tag_exit_status=19
  run_capture build_cmd --image agent-plain --rebuild
  assert_status 1
  assert_contains 'failed to timestamp-tag'
  grep -Fxq cleanup "$calls" || fail "Expected builder cleanup after failed tag"

  : >"$calls"
  run_capture build_cmd --image agent-plain --snapshot
  assert_status 19
  if grep -F 'build -t' "$calls" >/dev/null; then fail "Snapshot must not build an image"; fi

  : >"$calls"
  : >"$fixture/build-files"
  mock_tag_exit_status=0
  run_capture build_cmd --image agent-python --rebuild
  assert_status 0
  grep -Fxq 'FROM docker.io/library/agent-plain:latest' "$fixture/agent-python.Dockerfile" || fail "Expected exact local base in dependent build"
  grep -Fxq excluded-file "$fixture/agent-python.dockerignore" || fail "Expected DockerFile-specific ignore rules preserved"
  grep -Fxq 'FROM agent-plain' "$TEST_ROOT/DockerFile.python" || fail "Repository DockerFile must remain portable to legacy stores"
  local build_file=""
  while IFS= read -r build_file; do
    case "$build_file" in
      "$SCRIPT_DIR"/*) ;;
      *)
        [ ! -e "$build_file" ] && [ ! -e "$build_file.dockerignore" ] || fail "Expected temporary DockerFile and ignore cleanup"
        ;;
    esac
  done <"$fixture/build-files"
  : >"$calls"
  : >"$fixture/build-files"
  mock_build_exit_status=43
  image_exists() { [ "$1" = agent-plain ]; }
  image_matching_timestamp_ref() { printf '%s\n' agent-plain:20261106-080000; }
  # Build the dependent image without rebuilding its already-present base.
  run_capture build_cmd --image agent-python
  assert_status 43
  if grep -F 'image tag' "$calls" >/dev/null; then fail "Failed rewritten build must not be tagged"; fi
  build_file="$(tail -n 1 "$fixture/build-files")"
  [ ! -e "$build_file" ] || fail "Expected temporary DockerFile cleanup after failure"
}

test_build_cmd_passes_feature_list_only_to_requested_image() {
  begin_test "build_cmd passes features only to the requested final image"

  load_agentctl_functions
  local build_calls=""
  require_container() { return 0; }
  image_exists() { return 1; }
  stop_buildkit_container() { :; }
  mock_container() {
    if [ "$1" = "build" ]; then
      build_calls="${build_calls}$*"$'\n'
    fi
  }
  CONTAINER_CMD=mock_container

  run_capture build_cmd --image agent-python --features ssh
  assert_status 0
  printf '%s\n' "$build_calls" | grep -F -- 'build -t agent-plain ' | grep -Fq -- '--build-arg AGENT_FEATURES=' \
    || fail "Expected dependency build to receive an empty feature list: $build_calls"
  printf '%s\n' "$build_calls" | grep -F -- 'build -t agent-plain ' | grep -Fqv -- '--build-arg AGENT_FEATURES=ssh' \
    || fail "Did not expect SSH in the dependency image: $build_calls"
  printf '%s\n' "$build_calls" | grep -F -- 'build -t agent-python ' | grep -Fq -- '--build-arg AGENT_FEATURES=ssh' \
    || fail "Expected SSH in the requested image: $build_calls"
}

test_build_cmd_rejects_incompatible_feature() {
  begin_test "build_cmd rejects features unsupported by the requested image"

  load_agentctl_functions
  require_container() { return 0; }
  image_exists() { return 1; }
  stop_buildkit_container() { :; }
  mock_container() { :; }
  CONTAINER_CMD=mock_container

  run_capture build_cmd --image agent-plain --features office
  assert_status 1
  assert_contains "Feature office is not supported by image agent-plain"
}

test_build_cmd_passes_runtime_list_build_args() {
  begin_test "build_cmd passes the configured runtime list into container builds"

  load_agentctl_functions

  local build_call=""

  require_container() { return 0; }
  image_exists() { return 1; }
  stop_buildkit_container() { :; }
  mock_container() {
    if [ "$1" = "build" ]; then
      build_call="$(printf '%s\n' "$*")"
    fi
  }
  CONTAINER_CMD="mock_container"

  run_capture build_cmd --image agent-plain --runtimes codex,claude --default-runtime claude
  assert_status 0
  printf '%s\n' "$build_call" | grep -Fq -- '--build-arg AGENT_RUNTIMES=codex,claude' || fail "Expected build arg for runtime list, got: $build_call"
  printf '%s\n' "$build_call" | grep -Fq -- '--build-arg AGENT_DEFAULT_RUNTIME=claude' || fail "Expected build arg for default runtime, got: $build_call"
  printf '%s\n' "$build_call" | grep -Eq -- '--build-arg BUILD_TIME=[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z' || fail "Expected shared build time build arg, got: $build_call"
}

test_build_cmd_expands_all_registered_runtimes() {
  begin_test "build_cmd expands all registered runtimes"

  load_agentctl_functions

  local build_call=""

  require_container() { return 0; }
  image_exists() { return 1; }
  stop_buildkit_container() { :; }
  mock_container() {
    if [ "$1" = "build" ]; then
      build_call="$(printf '%s\n' "$*")"
    fi
  }
  CONTAINER_CMD="mock_container"

  run_capture build_cmd --image agent-plain --runtimes all
  assert_status 0
  printf '%s\n' "$build_call" | grep -Fq -- '--build-arg AGENT_RUNTIMES=codex,claude,opencode,pi,qwen' \
    || fail "Expected every registered runtime in the build arg, got: $build_call"
  printf '%s\n' "$build_call" | grep -Fq -- '--build-arg AGENT_DEFAULT_RUNTIME=codex' \
    || fail "Expected the normal default runtime to remain codex, got: $build_call"
}

test_build_cmd_all_rejects_manifest_filename_id_mismatch() {
  begin_test "build_cmd all rejects runtime manifest filename and id mismatch"

  local temp_dir
  local unit_script
  temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-runtime-manifest.XXXXXX")"
  register_dir_cleanup "$temp_dir"
  unit_script="$temp_dir/check.sh"
  mkdir -p "$temp_dir/runtimes.d"
  printf '%s\n' '{"id":"different"}' >"$temp_dir/runtimes.d/example.json"

  cat >"$unit_script" <<EOF
#!/usr/bin/env bash
set -euo pipefail
source "$AGENTCTL_IMPL"
SCRIPT_DIR="$temp_dir"
build_cmd --image agent-plain --runtimes all
EOF
  chmod +x "$unit_script"

  run_capture bash "$unit_script"
  assert_status 1
  assert_contains "Runtime manifest filename must match id 'different'"
}

test_build_cmd_uses_first_runtime_as_default_when_unspecified() {
  begin_test "build_cmd uses the first runtime as default when unspecified"

  load_agentctl_functions

  local build_call=""

  require_container() { return 0; }
  image_exists() { return 1; }
  stop_buildkit_container() { :; }
  mock_container() {
    if [ "$1" = "build" ]; then
      build_call="$(printf '%s\n' "$*")"
    fi
  }
  CONTAINER_CMD="mock_container"

  run_capture build_cmd --image agent-plain --runtimes claude,codex
  assert_status 0
  printf '%s\n' "$build_call" | grep -Fq -- '--build-arg AGENT_RUNTIMES=claude,codex' || fail "Expected build arg for runtime list, got: $build_call"
  printf '%s\n' "$build_call" | grep -Fq -- '--build-arg AGENT_DEFAULT_RUNTIME=claude' || fail "Expected first runtime to become default, got: $build_call"
}

test_build_cmd_default_runtime_alone_installs_only_that_runtime() {
  begin_test "build_cmd preserves single-runtime default-runtime behavior"

  load_agentctl_functions

  local build_call=""

  require_container() { return 0; }
  image_exists() { return 1; }
  stop_buildkit_container() { :; }
  mock_container() {
    if [ "$1" = "build" ]; then
      build_call="$(printf '%s\n' "$*")"
    fi
  }
  CONTAINER_CMD="mock_container"

  run_capture build_cmd --image agent-plain --default-runtime claude
  assert_status 0
  printf '%s\n' "$build_call" | grep -Fq -- '--build-arg AGENT_RUNTIMES=claude' || fail "Expected single-runtime list to follow --default-runtime, got: $build_call"
  printf '%s\n' "$build_call" | grep -Fq -- '--build-arg AGENT_DEFAULT_RUNTIME=claude' || fail "Expected default runtime build arg, got: $build_call"
}

test_build_cmd_rebuilds_existing_image_when_runtime_selection_is_overridden() {
  begin_test "build_cmd rebuilds when runtime selection is overridden"

  load_agentctl_functions

  local build_calls=0

  require_container() { return 0; }
  image_exists() { return 0; }
  stop_buildkit_container() { :; }
  mock_container() {
    if [ "$1" = "build" ]; then
      build_calls=$((build_calls + 1))
    fi
  }
  CONTAINER_CMD="mock_container"

  run_capture build_cmd --image agent-plain --runtimes codex,claude --default-runtime claude
  assert_status 0
  [ "$build_calls" -eq 1 ] || fail "Expected one build call when overriding the runtime selection, got: $build_calls"
}

test_build_cmd_rebuilds_and_snapshots_local_dependencies() {
  begin_test "build_cmd rebuilds and snapshots local image dependencies"

  load_agentctl_functions

  local build_calls=""
  local build_times=""
  local tag_calls=""

  require_container() { return 0; }
  image_exists() { return 0; }
  stop_buildkit_container() { :; }
  mock_container() {
    case "$*" in
      build\ -t\ agent-plain\ *)
        build_calls="${build_calls}agent-plain"$'\n'
        build_times="${build_times}$(printf '%s\n' "$*" | sed -n 's/.*--build-arg BUILD_TIME=\([^ ]*\).*/\1/p')"$'\n'
        printf '%s\n' "$*" | grep -Fq -- '--no-cache' || fail "Expected agent-plain rebuild to use --no-cache, got: $*"
        ;;
      build\ -t\ agent-python\ *)
        build_calls="${build_calls}agent-python"$'\n'
        build_times="${build_times}$(printf '%s\n' "$*" | sed -n 's/.*--build-arg BUILD_TIME=\([^ ]*\).*/\1/p')"$'\n'
        printf '%s\n' "$*" | grep -Fq -- '--no-cache' || fail "Expected agent-python rebuild to use --no-cache, got: $*"
        ;;
      image\ tag\ agent-plain\ agent-plain:*)
        tag_calls="${tag_calls}agent-plain"$'\n'
        ;;
      image\ tag\ agent-python\ agent-python:*)
        tag_calls="${tag_calls}agent-python"$'\n'
        ;;
      *)
        fail "Unexpected container invocation: $*"
        ;;
    esac
  }
  CONTAINER_CMD="mock_container"

  run_capture build_cmd --image agent-python --rebuild
  assert_status 0
  [ "$build_calls" = $'agent-plain\nagent-python\n' ] || fail "Expected agent-plain then agent-python rebuilds, got: $build_calls"
  [ "$tag_calls" = $'agent-plain\nagent-python\n' ] || fail "Expected timestamp tags for both rebuilt images, got: $tag_calls"
  [ "$(printf '%s' "$build_times" | sort -u | wc -l | tr -d ' ')" = "1" ] || fail "Expected one shared build time across rebuilt images, got: $build_times"
  CONTAINER_CMD=container
}

test_build_cmd_snapshots_existing_image_when_timestamp_missing() {
  begin_test "build_cmd snapshots existing image when latest has no timestamp tag"

  load_agentctl_functions

  local tag_call=""

  require_container() { return 0; }
  image_exists() { return 0; }
  stop_buildkit_container() { :; }
  mock_container() {
    case "$*" in
      "image ls --format json")
        cat <<'EOF'
[
  {"descriptor":{"digest":"sha256:plain-latest"},"reference":"agent-plain:latest"},
  {"descriptor":{"digest":"sha256:older"},"reference":"docker.io/library/agent-plain:20260607-150156"}
]
EOF
        ;;
      image\ tag\ agent-plain\ agent-plain:*)
        tag_call="$(printf '%s\n' "$*")"
        ;;
      *)
        fail "Unexpected container invocation: $*"
        ;;
    esac
  }
  CONTAINER_CMD="mock_container"

  run_capture build_cmd --image agent-plain
  assert_status 0
  assert_contains "Snapshotting missing image tag: agent-plain, agent-plain:"
  printf '%s\n' "$tag_call" | grep -Eq '^image tag agent-plain agent-plain:[0-9]{8}-[0-9]{6}$' || fail "Expected snapshot tag call, got: $tag_call"
  CONTAINER_CMD=container
}

test_build_cmd_skips_existing_image_when_timestamp_matches() {
  begin_test "build_cmd skips existing image when latest already has a timestamp tag"

  load_agentctl_functions

  local tag_calls=0

  require_container() { return 0; }
  image_exists() { return 0; }
  stop_buildkit_container() { :; }
  mock_container() {
    case "$*" in
      "image ls --format json")
        cat <<'EOF'
[
  {"descriptor":{"digest":"sha256:plain-latest"},"reference":"agent-plain:latest"},
  {"descriptor":{"digest":"sha256:plain-latest"},"reference":"docker.io/library/agent-plain:20260607-150156"}
]
EOF
        ;;
      image\ tag*)
        tag_calls=$((tag_calls + 1))
        ;;
      *)
        fail "Unexpected container invocation: $*"
        ;;
    esac
  }
  CONTAINER_CMD="mock_container"

  run_capture build_cmd --image agent-plain
  assert_status 0
  assert_contains "Image already exists: agent-plain (use --rebuild to rebuild)"
  [ "$tag_calls" -eq 0 ] || fail "Did not expect snapshot tag call, got $tag_calls"
  CONTAINER_CMD=container
}

test_build_cmd_recognizes_container_1_image_snapshot_schema() {
  begin_test "build_cmd recognizes timestamp tags in container 1 image JSON"

  load_agentctl_functions

  local tag_calls=0

  require_container() { return 0; }
  image_exists() { return 0; }
  stop_buildkit_container() { :; }
  mock_container() {
    case "$*" in
      "image ls --format json")
        cat <<'EOF'
[
  {
    "configuration":{"name":"agent-plain:latest","descriptor":{"digest":"sha256:plain-latest"}},
    "variants":[{"digest":"sha256:plain-variant","platform":{"architecture":"arm64","os":"linux"}}]
  },
  {
    "configuration":{"name":"docker.io/library/agent-plain:20260718-120000","descriptor":{"digest":"sha256:plain-latest"}},
    "variants":[{"digest":"sha256:plain-variant","platform":{"architecture":"arm64","os":"linux"}}]
  }
]
EOF
        ;;
      image\ tag*)
        tag_calls=$((tag_calls + 1))
        ;;
      *)
        fail "Unexpected container invocation: $*"
        ;;
    esac
  }
  CONTAINER_CMD="mock_container"

  run_capture build_cmd --image agent-plain
  assert_status 0
  assert_contains "Image already exists: agent-plain (use --rebuild to rebuild)"
  [ "$tag_calls" -eq 0 ] || fail "Did not expect snapshot tag call, got $tag_calls"
  CONTAINER_CMD=container
}

test_container_lookup_uses_quiet_exact_ids() {
  begin_test "container lookup uses quiet output and exact IDs"

  load_agentctl_functions

  mock_container() {
    case "$*" in
      "ls -a --quiet")
        printf '%s\n' agent-project agent-project-copy
        ;;
      "ls --quiet")
        printf '%s\n' agent-project-copy
        ;;
      *)
        fail "Unexpected container invocation: $*"
        ;;
    esac
  }
  CONTAINER_CMD="mock_container"

  container_exists agent-project || fail "Expected exact container ID to exist"
  if container_exists project; then
    fail "Did not expect a partial container ID to match"
  fi
  container_running agent-project-copy || fail "Expected running container ID"
  if container_running agent-project; then
    fail "Did not expect stopped container to be reported as running"
  fi
  CONTAINER_CMD=container
}

test_run_cmd_runtime_selection_does_not_auto_install_for_new_container() {
  begin_test "run_cmd does not auto-install a selected runtime for a new container"

  load_agentctl_functions

  local captured_pre_exec=""
  local captured_mem=""
  local workdir

  workdir="$(new_workdir)"

  require_container() { return 0; }
  default_name() { printf 'unit-test-container\n'; }
  run_container() {
    captured_pre_exec="${10}"
    captured_mem="$6"
  }

  container_exists() { return 1; }

  run_cmd --name unit-test-container --workdir "$workdir" --runtime claude --shell

  [ "$captured_pre_exec" = "run_pre_exec" ] || fail "Expected run_pre_exec, got: $captured_pre_exec"
  [ "$RUN_SELECTED_RUNTIME" = "claude" ] || fail "Expected runtime claude, got: $RUN_SELECTED_RUNTIME"
  [ "$RUN_INSTALL_RUNTIME" -eq 0 ] || fail "Did not expect runtime auto-install for a new container"
  [ "$RUN_SYNC_RUNTIME_AUTH" -eq 0 ] || fail "Did not expect online auth sync for local Claude shell launch"
  [ "$RUN_LOCAL_MODEL_PREFLIGHT" -eq 0 ] || fail "Did not expect local-model preflight for Claude shell launch"
  [ -z "$captured_mem" ] || fail "Did not expect Claude install memory override without explicit install, got: $captured_mem"
}

test_run_cmd_runtime_selection_does_not_auto_install_for_existing_container() {
  begin_test "run_cmd does not auto-install a selected runtime for an existing container"

  load_agentctl_functions

  local captured_pre_exec=""
  local captured_mem=""
  local workdir

  workdir="$(new_workdir)"

  require_container() { return 0; }
  default_name() { printf 'unit-test-container\n'; }
  container_exists() { [ "$1" = "unit-test-container" ]; }
  run_container() {
    captured_pre_exec="${10}"
    captured_mem="$6"
  }

  run_cmd --name unit-test-container --workdir "$workdir" --runtime claude --shell

  [ "$captured_pre_exec" = "run_pre_exec" ] || fail "Expected run_pre_exec, got: $captured_pre_exec"
  [ "$RUN_SELECTED_RUNTIME" = "claude" ] || fail "Expected runtime claude, got: $RUN_SELECTED_RUNTIME"
  [ "$RUN_INSTALL_RUNTIME" -eq 0 ] || fail "Did not expect runtime auto-install for an existing container"
  [ -z "$captured_mem" ] || fail "Did not expect Claude auto-install memory override for an existing container, got: $captured_mem"
}

test_run_cmd_warns_for_legacy_office_image() {
  begin_test "run_cmd warns when using the legacy office image"

  load_agentctl_functions

  local workdir

  workdir="$(new_workdir)"

  require_container() { return 0; }
  default_name() { printf 'unit-test-container\n'; }
  run_container() { :; }

  run_capture run_cmd --name unit-test-container --workdir "$workdir" --image agent-office --shell
  assert_status 0
  assert_contains "legacy compatibility image"
  assert_contains "agent-python"
}

test_build_cmd_warns_for_legacy_office_image() {
  begin_test "build_cmd warns when building the legacy office image explicitly"

  load_agentctl_functions

  require_container() { return 0; }
  image_exists() { return 0; }
  stop_buildkit_container() { :; }
  mock_container() { :; }
  CONTAINER_CMD="mock_container"

  run_capture build_cmd --image agent-office --snapshot
  assert_status 0
  assert_contains "legacy compatibility image"
}

test_build_cmd_rejects_runtime_override_snapshot_combo() {
  begin_test "build_cmd rejects combining runtime overrides with snapshot"

  local temp_dir
  local unit_script

  temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-build-invalid.XXXXXX")"
  register_dir_cleanup "$temp_dir"
  unit_script="$temp_dir/check.sh"

  cat >"$unit_script" <<EOF
#!/usr/bin/env bash
set -euo pipefail
source "$AGENTCTL_IMPL"
require_container() { return 0; }
build_cmd --image agent-plain --runtimes codex,claude --default-runtime claude --snapshot
EOF
  chmod +x "$unit_script"

  run_capture bash "$unit_script"
  assert_status 1
  assert_contains "--runtimes and --default-runtime cannot be combined with --snapshot"
}

test_build_cmd_rejects_default_runtime_outside_runtime_list() {
  begin_test "build_cmd rejects a default runtime outside the runtime list"

  local temp_dir
  local unit_script

  temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-build-invalid.XXXXXX")"
  register_dir_cleanup "$temp_dir"
  unit_script="$temp_dir/check.sh"

  cat >"$unit_script" <<EOF
#!/usr/bin/env bash
set -euo pipefail
source "$AGENTCTL_IMPL"
require_container() { return 0; }
build_cmd --image agent-plain --runtimes codex --default-runtime claude
EOF
  chmod +x "$unit_script"

  run_capture bash "$unit_script"
  assert_status 1
  assert_contains "--default-runtime must be included in --runtimes"
}

test_run_cmd_rejects_invalid_runtime_config() {
  begin_test "run_cmd rejects malformed runtime config entries"

  local temp_dir
  local unit_script

  temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-run-invalid.XXXXXX")"
  register_dir_cleanup "$temp_dir"
  unit_script="$temp_dir/check.sh"

  cat >"$unit_script" <<EOF
#!/usr/bin/env bash
set -euo pipefail
source "$AGENTCTL_IMPL"
require_container() { return 0; }
run_cmd --runtime claude --config profile
EOF
  chmod +x "$unit_script"

  run_capture bash "$unit_script"
  assert_status 1
  assert_contains "Invalid runtime config: profile (expected key=value)"
}

test_run_cmd_rejects_install_runtime_without_runtime() {
  begin_test "run_cmd rejects --install-runtime without --runtime"

  local temp_dir
  local unit_script

  temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-run-invalid.XXXXXX")"
  register_dir_cleanup "$temp_dir"
  unit_script="$temp_dir/check.sh"

  cat >"$unit_script" <<EOF
#!/usr/bin/env bash
set -euo pipefail
source "$AGENTCTL_IMPL"
require_container() { return 0; }
run_cmd --install-runtime
EOF
  chmod +x "$unit_script"

  run_capture bash "$unit_script"
  assert_status 1
  assert_contains "--install-runtime requires --runtime"
}

test_run_cmd_rejects_auth_without_online() {
  begin_test "run_cmd rejects --auth without --online"

  local temp_dir
  local unit_script

  temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-run-invalid.XXXXXX")"
  register_dir_cleanup "$temp_dir"
  unit_script="$temp_dir/check.sh"

  cat >"$unit_script" <<EOF
#!/usr/bin/env bash
set -euo pipefail
source "$AGENTCTL_IMPL"
require_container() { return 0; }
run_cmd --runtime claude --auth
EOF
  chmod +x "$unit_script"

  run_capture bash "$unit_script"
  assert_status 1
  assert_contains "--auth requires --online"
}

test_run_pre_exec_syncs_selected_runtime_auth_when_available() {
  begin_test "run_pre_exec syncs selected runtime auth when online mode is enabled"

  load_agentctl_functions

  local call_log=""
  RUN_SELECTED_RUNTIME="claude"
  RUN_INSTALL_RUNTIME=1
  RUN_SYNC_RUNTIME_AUTH=1
  RUN_SYNC_POST_RUNTIME_AUTH=0
  RUN_FORCE_RUNTIME_AUTH=0
  RUN_LOCAL_MODEL_PREFLIGHT=0
  RUN_UPDATE_CODEX=0
  RUN_REQUESTED_IMAGE="agent-plain"
  RUN_PERSIST_RUNTIME_SELECTION=0

  run_agent_sh_in_container() {
    call_log="${call_log}user:$1:$2:${3:-}:${4:-}"$'\n'
  }
  runtime_info_in_container() {
    printf '{"runtime":"claude","installed":true,"auth_formats":["claude_ai_oauth_json"],"capabilities":{"auth_login":true,"auth_read":true,"auth_write":true}}'
  }
  keychain_auth_info() { printf 'refresh-token\t1776462236852\n'; }
  sync_runtime_auth_to_container() { call_log="${call_log}sync:$1:$2:$3"$'\n'; }

  run_capture run_pre_exec unit-test-container
  assert_status 0
  printf '%s' "$call_log" | grep -Fq $'user:unit-test-container:runtime:install:claude' || fail "Expected user runtime install call, got: $call_log"
  printf '%s' "$call_log" | grep -Fq $'user:unit-test-container:preferred:set' && fail "run session unexpectedly changed preferred runtime: $call_log"
  printf '%s' "$call_log" | grep -Fq $'sync:unit-test-container:claude:claude_ai_oauth_json' || fail "Expected runtime auth sync call, got: $call_log"
}

test_exec_cmd_no_tty_omits_interactive_flags() {
  begin_test "exec --no-tty omits interactive container flags"

  load_agentctl_functions

  local exec_log=""
  local old_container_cmd="$CONTAINER_CMD"

  require_container() { return 0; }
  default_name() { printf 'unit-test-container\n'; }
  container_running() { [ "$1" = "unit-test-container" ]; }
  configure_container_host_alias() { :; }
  CONTAINER_CMD=container
  container() {
    case "$1" in
      exec)
        shift
        exec_log="$(printf '%s\n' "$*")"
        ;;
      *)
        fail "Unexpected container invocation: $*"
        ;;
    esac
  }

  run_capture exec_cmd --name unit-test-container --no-tty -- bash -lc 'true'
  assert_status 0
  if printf '%s\n' "$exec_log" | grep -Fq -- '-it'; then
    fail "Did not expect -it for --no-tty exec, got: $exec_log"
  fi
  printf '%s\n' "$exec_log" | grep -Fq -- 'unit-test-container' || fail "Expected exec target container, got: $exec_log"
  printf '%s\n' "$exec_log" | grep -Fq -- 'bash' || fail "Expected exec command, got: $exec_log"
  CONTAINER_CMD="$old_container_cmd"
}

test_exec_cmd_stdio_uses_interactive_without_tty() {
  begin_test "exec --stdio keeps stdin open without tty flags"

  load_agentctl_functions

  local exec_log=""
  local old_container_cmd="$CONTAINER_CMD"

  require_container() { return 0; }
  container_running() { [ "$1" = "unit-test-container" ]; }
  configure_container_host_alias() { :; }
  CONTAINER_CMD=container
  container() {
    case "$1" in
      exec)
        shift
        exec_log="$(printf '%s\n' "$*")"
        ;;
      *)
        fail "Unexpected container invocation: $*"
        ;;
    esac
  }

  run_capture exec_cmd --name unit-test-container --stdio -- sh -lc 'printf ok'
  assert_status 0
  printf '%s\n' "$exec_log" | grep -Fq -- '--interactive' || fail "Expected --interactive for --stdio exec, got: $exec_log"
  if printf '%s\n' "$exec_log" | grep -Eq -- '(^|[[:space:]])(-it|-t|--tty)([[:space:]]|$)'; then
    fail "Did not expect tty flags for --stdio exec, got: $exec_log"
  fi
  printf '%s\n' "$exec_log" | grep -Fq -- 'unit-test-container' || fail "Expected exec target container, got: $exec_log"
  printf '%s\n' "$exec_log" | grep -Fq -- 'sh' || fail "Expected explicit command, got: $exec_log"
  printf '%s\n' "$exec_log" | grep -Fq -- 'printf ok' || fail "Expected command arguments to be preserved, got: $exec_log"
  CONTAINER_CMD="$old_container_cmd"
}

test_exec_cmd_stdio_requires_delimiter_and_command() {
  begin_test "exec --stdio requires command after delimiter"

  local temp_dir
  local harness
  local unit_script

  temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-stdio-invalid.XXXXXX")"
  register_dir_cleanup "$temp_dir"
  harness="$temp_dir/harness.sh"

  sed -e "s#^SCRIPT_DIR=.*#SCRIPT_DIR=\"$TEST_ROOT\"#" \
    -e '/^cmd="${1:-}"/,$d' \
    "$AGENTCTL_IMPL" >"$harness"

  unit_script="$temp_dir/no-delimiter.sh"
  cat >"$unit_script" <<EOF
#!/usr/bin/env bash
set -euo pipefail
source "$harness"
require_container() { return 0; }
container_running() { [ "\$1" = "unit-test-container" ]; }
exec_cmd --name unit-test-container --stdio sh -lc true
EOF
  chmod +x "$unit_script"

  run_capture bash "$unit_script"
  assert_status 1
  assert_contains "exec --stdio requires an explicit command after --"

  unit_script="$temp_dir/no-command.sh"
  cat >"$unit_script" <<EOF
#!/usr/bin/env bash
set -euo pipefail
source "$harness"
require_container() { return 0; }
container_running() { [ "\$1" = "unit-test-container" ]; }
exec_cmd --name unit-test-container --stdio --
EOF
  chmod +x "$unit_script"

  run_capture bash "$unit_script"
  assert_status 1
  assert_contains "Missing command after --"
}

test_exec_cmd_stdio_requires_running_container() {
  begin_test "exec --stdio requires running container"

  local temp_dir
  local harness
  local unit_script

  temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-stdio-stopped.XXXXXX")"
  register_dir_cleanup "$temp_dir"
  harness="$temp_dir/harness.sh"

  sed -e "s#^SCRIPT_DIR=.*#SCRIPT_DIR=\"$TEST_ROOT\"#" \
    -e '/^cmd="${1:-}"/,$d' \
    "$AGENTCTL_IMPL" >"$harness"

  unit_script="$temp_dir/stopped.sh"
  cat >"$unit_script" <<EOF
#!/usr/bin/env bash
set -euo pipefail
source "$harness"
require_container() { return 0; }
container_running() { return 1; }
exec_cmd --name stopped-container --stdio -- cat
EOF
  chmod +x "$unit_script"

  run_capture bash "$unit_script"
  assert_status 1
  assert_contains "Container not running: stopped-container"
}

test_run_cmd_stdio_uses_interactive_without_tty() {
  begin_test "run --stdio uses interactive exec without tty flags"

  load_agentctl_functions

  local exec_log=""
  local old_container_cmd="$CONTAINER_CMD"
  local workdir

  workdir="$(new_workdir)"

  require_container() { return 0; }
  container_exists() { [ "$1" = "unit-test-container" ]; }
  container_running() { [ "$1" = "unit-test-container" ]; }
  configure_container_host_alias() { :; }
  validate_mount_mode() { :; }
  CONTAINER_CMD=container
  container() {
    case "$1" in
      exec)
        shift
        exec_log="$(printf '%s\n' "$*")"
        ;;
      *)
        fail "Unexpected container invocation: $*"
        ;;
    esac
  }

  run_capture run_cmd --name unit-test-container --workdir "$workdir" --stdio --cmd sh -lc 'printf ok'
  assert_status 0
  printf '%s\n' "$exec_log" | grep -Fq -- '--interactive' || fail "Expected --interactive for run --stdio, got: $exec_log"
  if printf '%s\n' "$exec_log" | grep -Eq -- '(^|[[:space:]])(-it|-t|--tty)([[:space:]]|$)'; then
    fail "Did not expect tty flags for run --stdio, got: $exec_log"
  fi
  printf '%s\n' "$exec_log" | grep -Fq -- 'unit-test-container' || fail "Expected exec target container, got: $exec_log"
  printf '%s\n' "$exec_log" | grep -Fq -- 'sh' || fail "Expected explicit command, got: $exec_log"
  printf '%s\n' "$exec_log" | grep -Fq -- 'printf ok' || fail "Expected command arguments to be preserved, got: $exec_log"
  CONTAINER_CMD="$old_container_cmd"
}

test_run_cmd_stdio_suppresses_lifecycle_stdout() {
  begin_test "run --stdio suppresses lifecycle command stdout"

  load_agentctl_functions

  local old_container_cmd="$CONTAINER_CMD"
  local workdir

  workdir="$(new_workdir)"

  require_container() { return 0; }
  container_exists() { return 1; }
  container_running() { return 1; }
  configure_container_host_alias() { :; }
  persist_container_system_manifest_baseline_from_image() { :; }
  validate_mount_mode() { :; }
  CONTAINER_CMD=container
  container() {
    case "$1" in
      create)
        printf 'container-create-stdout\n'
        ;;
      start)
        printf 'container-start-stdout\n'
        ;;
      exec)
        printf 'protocol-stdout\n'
        ;;
      stop)
        :
        ;;
      *)
        fail "Unexpected container invocation: $*"
        ;;
    esac
  }

  run_capture run_cmd --name unit-test-container --workdir "$workdir" --stdio --cmd cat
  assert_status 0
  assert_contains "protocol-stdout"
  if printf '%s\n' "$RUN_OUTPUT" | grep -Fq -- 'container-create-stdout'; then
    fail "Did not expect create stdout in run --stdio output: $RUN_OUTPUT"
  fi
  if printf '%s\n' "$RUN_OUTPUT" | grep -Fq -- 'container-start-stdout'; then
    fail "Did not expect start stdout in run --stdio output: $RUN_OUTPUT"
  fi
  CONTAINER_CMD="$old_container_cmd"
}

test_run_cmd_stdio_suppresses_existing_start_stdout() {
  begin_test "run --stdio keeps restarted container names out of protocol stdout"
  load_agentctl_functions
  local workdir old_container_cmd="$CONTAINER_CMD"
  workdir="$(new_workdir)"
  require_container() { :; }
  container_exists() { return 0; }
  container_running() { return 1; }
  validate_mount_mode() { :; }
  validate_existing_container_shm_size() { :; }
  validate_existing_container_networks() { :; }
  validate_existing_container_ssh() { :; }
  configure_container_host_alias() { :; }
  remote_control_lock_acquire() { :; }
  remote_control_lock_release() { :; }
  mcp_lock_acquire() { :; }
  mcp_lock_release() { :; }
  mcp_require_no_active_leases() { :; }
  start_existing_container_managed() { printf 'container-start-stdout\n'; }
  CONTAINER_CMD=container
  container() {
    case "$1" in
      exec) printf 'protocol-stdout\n'; return 21 ;;
      stop) : ;;
      *) fail "Unexpected container invocation: $*" ;;
    esac
  }
  run_capture run_cmd --name unit-test-container --workdir "$workdir" --stdio --cmd cat
  assert_status 21
  assert_contains 'protocol-stdout'
  assert_not_contains 'container-start-stdout'
  CONTAINER_CMD="$old_container_cmd"
}

test_run_container_stdio_detaches_pre_exec_stdin() {
  begin_test "run --stdio keeps protocol stdin away from pre-exec"

  local temp_dir
  local unit_script

  temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-run-stdio-preexec.XXXXXX")"
  register_dir_cleanup "$temp_dir"
  unit_script="$temp_dir/check.sh"

  cat >"$unit_script" <<EOF
#!/usr/bin/env bash
set -euo pipefail
source "$AGENTCTL_IMPL"
require_container() { return 0; }
container_exists() { [ "\$1" = "unit-test-container" ]; }
container_running() { [ "\$1" = "unit-test-container" ]; }
validate_mount_mode() { :; }
validate_existing_socket_mappings() { :; }
validate_existing_published_sockets() { :; }
validate_running_published_listeners() { :; }
configure_container_host_alias() { :; }
pre_reads_stdin() {
  local line=""
  if IFS= read -r line; then
    printf 'pre:%s\n' "\$line"
  fi
}
CONTAINER_CMD=container
container() {
  case "\$1" in
    exec)
      local line=""
      if IFS= read -r line; then
        printf 'exec:%s\n' "\$line"
      fi
      ;;
    *)
      printf 'unexpected:%s\n' "\$*" >&2
      return 1
      ;;
  esac
}
printf 'protocol-input\n' | run_container unit-test-container agent-python 0 0 "" "" 0 "$TEST_ROOT" "" pre_reads_stdin "" 0 1 "" "" 0 cat
EOF
  chmod +x "$unit_script"

  run_capture bash "$unit_script"
  assert_status 0
  assert_contains "exec:protocol-input"
  if printf '%s\n' "$RUN_OUTPUT" | grep -Fq -- 'pre:protocol-input'; then
    fail "pre-exec consumed protocol stdin: $RUN_OUTPUT"
  fi
}

test_run_cmd_stdio_requires_cmd() {
  begin_test "run --stdio requires --cmd"

  local temp_dir
  local unit_script

  temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-run-stdio-invalid.XXXXXX")"
  register_dir_cleanup "$temp_dir"
  unit_script="$temp_dir/check.sh"

  cat >"$unit_script" <<EOF
#!/usr/bin/env bash
set -euo pipefail
source "$AGENTCTL_IMPL"
require_container() { return 0; }
run_cmd --stdio
EOF
  chmod +x "$unit_script"

  run_capture bash "$unit_script"
  assert_status 1
  assert_contains "--stdio requires --cmd"
}

test_run_cmd_stdio_rejects_shell() {
  begin_test "run --stdio rejects --shell"

  local temp_dir
  local unit_script

  temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-run-stdio-shell.XXXXXX")"
  register_dir_cleanup "$temp_dir"
  unit_script="$temp_dir/check.sh"

  cat >"$unit_script" <<EOF
#!/usr/bin/env bash
set -euo pipefail
source "$AGENTCTL_IMPL"
require_container() { return 0; }
run_cmd --stdio --shell --cmd true
EOF
  chmod +x "$unit_script"

  run_capture bash "$unit_script"
  assert_status 1
  assert_contains "Cannot combine --shell with --cmd"
}

test_run_pre_exec_updates_codex_via_runtime_helper() {
  begin_test "run_pre_exec updates codex via the runtime user helper"

  load_agentctl_functions

  local helper_log=""
  local helper_log_file=""
  local temp_dir=""
  RUN_SELECTED_RUNTIME=""
  RUN_INSTALL_RUNTIME=0
  RUN_SYNC_RUNTIME_AUTH=0
  RUN_SYNC_POST_RUNTIME_AUTH=0
  RUN_FORCE_RUNTIME_AUTH=0
  RUN_LOCAL_MODEL_PREFLIGHT=0
  RUN_UPDATE_CODEX=1
  RUN_REQUESTED_IMAGE="agent-plain"

  run_agent_sh_in_container() {
    helper_log="${helper_log}user:$1:$2:$3:$4"$'\n'
  }

  run_capture run_pre_exec unit-test-container
  assert_status 0
  printf '%s' "$helper_log" | grep -Fq $'user:unit-test-container:runtime:update:codex' || fail "Expected runtime update user helper call, got: $helper_log"
}

test_run_pre_exec_updates_legacy_npm_codex_via_root_helper() {
  begin_test "run_pre_exec updates legacy npm-global codex via the runtime root helper"

  load_agentctl_functions

  local helper_log=""
  RUN_SELECTED_RUNTIME=""
  RUN_INSTALL_RUNTIME=0
  RUN_SYNC_RUNTIME_AUTH=0
  RUN_SYNC_POST_RUNTIME_AUTH=0
  RUN_FORCE_RUNTIME_AUTH=0
  RUN_LOCAL_MODEL_PREFLIGHT=0
  RUN_UPDATE_CODEX=1
  RUN_REQUESTED_IMAGE="agent-plain"
  temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-legacy-update.XXXXXX")"
  register_dir_cleanup "$temp_dir"
  helper_log_file="$temp_dir/helper.log"
  : >"$helper_log_file"

  run_agent_sh_in_container() {
    printf 'user:%s:%s:%s:%s\n' "$1" "$2" "$3" "${4:-}" >>"$helper_log_file"
    if [ "$2" = "runtime" ] && [ "$3" = "info" ] && [ "${4:-}" = "codex" ]; then
      printf '{"runtime":"codex","install_method":"npm-global"}\n'
    fi
  }
  run_agent_sh_in_container_root() {
    printf 'root:%s:%s:%s:%s\n' "$1" "$2" "$3" "$4" >>"$helper_log_file"
  }

  run_capture run_pre_exec unit-test-container
  helper_log="$(cat "$helper_log_file")"
  assert_status 0
  assert_contains "Using root Codex update for legacy npm-global install in unit-test-container"
  printf '%s' "$helper_log" | grep -Fq $'user:unit-test-container:runtime:info:codex' || fail "Expected runtime info probe, got: $helper_log"
  printf '%s' "$helper_log" | grep -Fq $'root:unit-test-container:runtime:update:codex' || fail "Expected legacy runtime update root helper call, got: $helper_log"
  if printf '%s' "$helper_log" | grep -Fq $'user:unit-test-container:runtime:update:codex'; then
    fail "Did not expect user update for legacy npm-global codex, got: $helper_log"
  fi
}

test_run_container_reset_config_uses_runtime_helper() {
  begin_test "run_container reset-config uses the runtime reset helper"

  load_agentctl_functions

  local helper_log=""

  RUN_SELECTED_RUNTIME=""
  require_container() { return 0; }
  container_exists() { [ "$1" = "unit-test-container" ]; }
  container_running() { return 0; }
  validate_mount_mode() { :; }
  configure_container_host_alias() { :; }
  local CONTAINER_CMD=mock_reset_config_container
  mock_reset_config_container() {
    case "$1" in
      start) : ;;
      stop) : ;;
      exec) : ;;
      *) fail "Unexpected container invocation: $*" ;;
    esac
  }
  reset_runtime_config_in_container() {
    helper_log="${helper_log}$1:$2"$'\n'
  }
  sync_codex_managed_mcp_from_registry() {
    helper_log="${helper_log}$1:mcp-sync"$'\n'
  }
  run_agent_sh_in_container() {
    if [ "$2" = "preferred" ] && [ "$3" = "get" ]; then
      printf '%s\n' codex
      return 0
    fi
    if [ "$2" = "preferred" ] && [ "$3" = "set" ] && [ "$4" = "codex" ]; then
      helper_log="${helper_log}$1:preferred-set:$4"$'\n'
      return 0
    fi
    fail "Unexpected agent.sh invocation: $*"
  }

  run_capture run_container unit-test-container agent-plain 0 0 "" "" 0 "$TEST_ROOT" "" "" "" 1 0 "" "" 0 true
  assert_status 0
  printf '%s' "$helper_log" | grep -Fq $'unit-test-container:codex' || fail "Expected runtime reset-config helper call, got: $helper_log"
  printf '%s' "$helper_log" | grep -Fq $'unit-test-container:preferred-set:codex' || fail "Expected preferred runtime to be preserved, got: $helper_log"
  [ "$helper_log" = $'unit-test-container:codex\nunit-test-container:preferred-set:codex\nunit-test-container:mcp-sync\n' ] \
    || fail "Expected managed MCP reconciliation after config reset, got: $helper_log"
}

test_run_container_reset_config_uses_selected_runtime() {
  begin_test "run_container reset-config uses the selected runtime when provided"

  load_agentctl_functions

  local helper_log=""

  RUN_SELECTED_RUNTIME="opencode"
  require_container() { return 0; }
  container_exists() { [ "$1" = "unit-test-container" ]; }
  container_running() { return 0; }
  validate_mount_mode() { :; }
  configure_container_host_alias() { :; }
  local CONTAINER_CMD=mock_reset_config_container
  mock_reset_config_container() {
    case "$1" in
      start) : ;;
      stop) : ;;
      exec) : ;;
      *) fail "Unexpected container invocation: $*" ;;
    esac
  }
  reset_runtime_config_in_container() {
    helper_log="${helper_log}$1:$2"$'\n'
  }
  run_agent_sh_in_container() {
    if [ "$2" = "preferred" ] && [ "$3" = "set" ] && [ "$4" = "opencode" ]; then
      helper_log="${helper_log}$1:preferred-set:$4"$'\n'
      return 0
    fi
    fail "Did not expect preferred runtime lookup when selected runtime is set: $*"
  }

  run_capture run_container unit-test-container agent-plain 0 0 "" "" 0 "$TEST_ROOT" "" "" "" 1 0 "" "" 0 true
  assert_status 0
  printf '%s' "$helper_log" | grep -Fq $'unit-test-container:opencode' || fail "Expected selected runtime reset-config helper call, got: $helper_log"
  printf '%s' "$helper_log" | grep -Fq $'unit-test-container:preferred-set:opencode' || fail "Expected selected runtime to be preserved, got: $helper_log"
}

test_run_container_reset_config_preserves_preferred_runtime() {
  begin_test "run_container reset-config preserves the resolved preferred runtime"

  load_agentctl_functions

  local helper_log=""

  RUN_SELECTED_RUNTIME=""
  require_container() { return 0; }
  container_exists() { [ "$1" = "unit-test-container" ]; }
  container_running() { return 0; }
  validate_mount_mode() { :; }
  configure_container_host_alias() { :; }
  local CONTAINER_CMD=mock_reset_config_container
  mock_reset_config_container() {
    case "$1" in
      start) : ;;
      stop) : ;;
      exec) : ;;
      *) fail "Unexpected container invocation: $*" ;;
    esac
  }
  reset_runtime_config_in_container() {
    helper_log="${helper_log}$1:reset:$2"$'\n'
  }
  run_agent_sh_in_container() {
    if [ "$2" = "preferred" ] && [ "$3" = "get" ]; then
      printf '%s\n' opencode
      return 0
    fi
    if [ "$2" = "preferred" ] && [ "$3" = "set" ] && [ "$4" = "opencode" ]; then
      helper_log="${helper_log}$1:preferred-set:$4"$'\n'
      return 0
    fi
    fail "Unexpected agent.sh invocation: $*"
  }

  run_capture run_container unit-test-container agent-plain 0 0 "" "" 0 "$TEST_ROOT" "" "" "" 1 0 "" "" 0 true
  assert_status 0
  printf '%s' "$helper_log" | grep -Fq $'unit-test-container:reset:opencode' || fail "Expected preferred runtime reset-config helper call, got: $helper_log"
  printf '%s' "$helper_log" | grep -Fq $'unit-test-container:preferred-set:opencode' || fail "Expected preferred runtime to be restored after reset, got: $helper_log"
}

test_run_pre_exec_syncs_auth_for_preferred_runtime_when_unspecified() {
  begin_test "run_pre_exec syncs auth for the preferred runtime when online mode is enabled"

  load_agentctl_functions

  local call_log=""

  RUN_SELECTED_RUNTIME=""
  RUN_INSTALL_RUNTIME=0
  RUN_SYNC_RUNTIME_AUTH=1
  RUN_SYNC_POST_RUNTIME_AUTH=0
  RUN_FORCE_RUNTIME_AUTH=0
  RUN_LOCAL_MODEL_PREFLIGHT=0
  RUN_UPDATE_CODEX=0
  RUN_REQUESTED_IMAGE="agent-plain"

  run_agent_sh_in_container() {
    if [ "$2" = "preferred" ] && [ "$3" = "get" ]; then
      printf 'claude\n'
      return 0
    fi
    call_log="${call_log}$1:$2:$3"$'\n'
  }
  runtime_info_in_container() {
    printf '{"runtime":"claude","installed":true,"auth_formats":["claude_ai_oauth_json"],"capabilities":{"auth_login":true,"auth_read":true,"auth_write":true}}'
  }
  keychain_auth_info() { printf 'refresh-token\t1776462236852\n'; }
  sync_runtime_auth_to_container() { call_log="${call_log}sync:$1:$2:$3"$'\n'; }

  run_capture run_pre_exec unit-test-container
  assert_status 0
  printf '%s' "$call_log" | grep -Fq $'sync:unit-test-container:claude:claude_ai_oauth_json' || fail "Expected runtime auth sync for preferred claude, got: $call_log"
}

test_run_pre_exec_runs_local_model_preflight_for_preferred_claude() {
  begin_test "run_pre_exec leaves local-mode preflight to agent.sh for claude"

  load_agentctl_functions

  local preflight_called=0

  RUN_SELECTED_RUNTIME=""
  RUN_INSTALL_RUNTIME=0
  RUN_SYNC_RUNTIME_AUTH=0
  RUN_SYNC_POST_RUNTIME_AUTH=0
  RUN_FORCE_RUNTIME_AUTH=0
  RUN_LOCAL_MODEL_PREFLIGHT=1
  RUN_UPDATE_CODEX=0

  run_agent_sh_in_container() {
    if [ "$2" = "preferred" ] && [ "$3" = "get" ]; then
      printf 'claude\n'
      return 0
    fi
    return 0
  }
  local_runtime_preflight() {
    preflight_called=1
  }

  run_capture run_pre_exec unit-test-container
  assert_status 0
  [ "$preflight_called" -eq 0 ] || fail "Expected agent.sh to own local-mode preflight for claude"
}

test_run_pre_exec_runs_local_model_preflight_for_preferred_codex() {
  begin_test "run_pre_exec leaves local-mode preflight to agent.sh for codex"

  load_agentctl_functions

  local preflight_called=0

  RUN_SELECTED_RUNTIME=""
  RUN_INSTALL_RUNTIME=0
  RUN_SYNC_RUNTIME_AUTH=0
  RUN_SYNC_POST_RUNTIME_AUTH=0
  RUN_FORCE_RUNTIME_AUTH=0
  RUN_LOCAL_MODEL_PREFLIGHT=1
  RUN_UPDATE_CODEX=0

  run_agent_sh_in_container() {
    if [ "$2" = "preferred" ] && [ "$3" = "get" ]; then
      printf 'codex\n'
      return 0
    fi
    return 0
  }
  local_runtime_preflight() {
    preflight_called=1
  }

  run_capture run_pre_exec unit-test-container
  assert_status 0
  [ "$preflight_called" -eq 0 ] || fail "Expected agent.sh to own local-mode preflight for codex"
}

test_run_cmd_default_entrypoint_enables_local_runtime_preflight() {
  begin_test "run_cmd lets agent.sh handle local runtime preflight"

  load_agentctl_functions

  local captured_pre_exec=""
  local workdir

  workdir="$(new_workdir)"

  require_container() { return 0; }
  default_name() { printf 'unit-test-container\n'; }
  run_container() {
    captured_pre_exec="${10}"
  }

  run_cmd --name unit-test-container --workdir "$workdir"

  [ -z "$captured_pre_exec" ] || fail "Did not expect host-side run_pre_exec for local preflight, got: $captured_pre_exec"
  [ "$RUN_SYNC_RUNTIME_AUTH" -eq 0 ] || fail "Did not expect online auth sync for local default run"
  [ "$RUN_LOCAL_MODEL_PREFLIGHT" -eq 0 ] || fail "Expected local-model preflight to be handled by agent.sh"
}

test_sync_runtime_auth_to_container_if_available_skips_missing_keychain() {
  begin_test "sync_runtime_auth_to_container_if_available skips runtimes without keychain auth"

  load_agentctl_functions

  local sync_called=0
  runtime_info_in_container() {
    printf '{"runtime":"claude","installed":true,"auth_formats":["claude_ai_oauth_json"],"capabilities":{"auth_read":true,"auth_write":true}}'
  }
  ensure_keychain() { return 1; }
  sync_runtime_auth_to_container() { sync_called=1; }

  run_capture sync_runtime_auth_to_container_if_available unit-test-container claude
  assert_status 0
  [ "$sync_called" -eq 0 ] || fail "Did not expect runtime auth sync without keychain auth"
}

test_auth_cmd_warns_for_legacy_office_image() {
  begin_test "auth_cmd warns when using the legacy office image"

  load_agentctl_functions

  require_container() { return 0; }
  default_name() { printf 'unit-auth-container\n'; }
  run_auth_flow() { :; }

  run_capture auth_cmd --image agent-office
  assert_status 0
  assert_contains "legacy compatibility image"
  assert_contains "agent-python"
}

test_feature_cmd_installs_via_root_helper() {
  begin_test "feature_cmd install uses the root helper path"

  load_agentctl_functions

  local helper_log=""

  require_container() { return 0; }
  default_name() { printf 'unit-feature-container\n'; }
  run_agent_sh_in_container() {
    helper_log="${helper_log}user:$1:$2:$3"$'\n'
  }
  run_agent_sh_in_container_root() {
    helper_log="${helper_log}root:$1:$2:$3"$'\n'
  }

  run_capture feature_cmd --name unit-feature-container install office
  assert_status 0
  printf '%s' "$helper_log" | grep -Fq $'root:unit-feature-container:feature:install' || fail "Expected root feature helper call, got: $helper_log"
}

test_runtime_cmd_install_uses_user_helper() {
  begin_test "runtime_cmd install uses the user helper path"

  load_agentctl_functions

  local helper_log=""

  require_container() { return 0; }
  default_name() { printf 'unit-runtime-container\n'; }
  run_agent_sh_in_container() {
    helper_log="${helper_log}user:$1:$2:$3:$4"$'\n'
  }
  run_agent_sh_in_container_root() {
    helper_log="${helper_log}root:$1:$2:$3:$4"$'\n'
  }

  run_capture runtime_cmd --name unit-runtime-container install codex
  assert_status 0
  printf '%s' "$helper_log" | grep -Fq $'user:unit-runtime-container:runtime:install:codex' || fail "Expected user runtime helper call, got: $helper_log"
}

test_runtime_cmd_install_claude_warns_on_undersized_container() {
  begin_test "runtime_cmd install claude warns on an undersized existing container"

  load_agentctl_functions

  local helper_log=""

  require_container() { return 0; }
  default_name() { printf 'unit-runtime-container\n'; }
  mock_container() {
    case "$1" in
      inspect)
        cat <<'JSON'
[{"configuration":{"resources":{"memoryInBytes":1073741824}}}]
JSON
        ;;
      *)
        echo "Unexpected container invocation: $*" >&2
        return 1
        ;;
    esac
  }
  CONTAINER_CMD="mock_container"
  run_agent_sh_in_container() {
    helper_log="${helper_log}user:$1:$2:$3:$4"$'\n'
  }

  run_capture runtime_cmd --name unit-runtime-container install claude
  assert_status 0
  assert_contains "Container unit-runtime-container is limited to 1G."
  assert_contains "Claude install may be killed by memory pressure"
  assert_contains "upgrade --name unit-runtime-container --mem 4G"
  printf '%s' "$helper_log" | grep -Fq $'user:unit-runtime-container:runtime:install:claude' || fail "Expected user runtime helper call, got: $helper_log"
}

test_runtime_cmd_install_claude_reports_memory_guidance_on_failure() {
  begin_test "runtime_cmd install claude reports memory guidance after an undersized failure"

  local harness
  local script

  harness="$(mktemp "${TMPDIR:-/tmp}/agentctl-unit.XXXXXX")"
  register_dir_cleanup "$harness"
  sed -e "s#^SCRIPT_DIR=.*#SCRIPT_DIR=\"$TEST_ROOT\"#" \
    -e '/^cmd="${1:-}"/,$d' \
    "$AGENTCTL_IMPL" >"$harness"

  script="$(mktemp "${TMPDIR:-/tmp}/agentctl-unit-script.XXXXXX")"
  register_dir_cleanup "$script"
  cat >"$script" <<EOF
#!/usr/bin/env bash
set -euo pipefail
. "$harness"
require_container() { return 0; }
default_name() { printf 'unit-runtime-container\n'; }
mock_container() {
  case "\$1" in
    inspect)
      cat <<'JSON'
[{"configuration":{"resources":{"memoryInBytes":1073741824}}}]
JSON
      ;;
    *)
      echo "Unexpected container invocation: \$*" >&2
      return 1
      ;;
  esac
}
CONTAINER_CMD="mock_container"
run_agent_sh_in_container() {
  return 137
}
runtime_cmd --name unit-runtime-container install claude
EOF
  chmod +x "$script"

  run_capture bash "$script"
  assert_status 1
  assert_contains "Container unit-runtime-container is limited to 1G."
  assert_contains "Claude runtime install failed in unit-runtime-container."
  assert_contains "installer can be killed by memory pressure"
  assert_contains "upgrade --name unit-runtime-container --mem 4G"
}

test_runtime_cmd_update_uses_user_helper() {
  begin_test "runtime_cmd update uses the user helper path"

  load_agentctl_functions

  local helper_log=""

  require_container() { return 0; }
  default_name() { printf 'unit-runtime-container\n'; }
  run_agent_sh_in_container() {
    helper_log="${helper_log}user:$1:$2:$3:$4"$'\n'
  }
  run_agent_sh_in_container_root() {
    helper_log="${helper_log}root:$1:$2:$3:$4"$'\n'
  }

  run_capture runtime_cmd --name unit-runtime-container update codex
  assert_status 0
  printf '%s' "$helper_log" | grep -Fq $'user:unit-runtime-container:runtime:update:codex' || fail "Expected user runtime helper call, got: $helper_log"
}

test_bootstrap_cmd_bootstraps_alpine_container_and_restores_stopped_state() {
  begin_test "bootstrap_cmd bootstraps an Alpine container and restores stopped state"

  load_agentctl_functions

  local start_calls=0
  local stop_calls=0
  local running=0
  local exec_log=""

  require_container() { return 0; }
  default_name() { printf 'unit-bootstrap-container\n'; }
  container_exists() { [ "$1" = "unit-bootstrap-container" ]; }
  container_running() { return 1; }
  persist_container_system_manifest_baseline_from_live_state() { :; }
  refresh_container_file() { exec_log="${exec_log}file:$3"$'\n'; }
  refresh_container_tree() { exec_log="${exec_log}tree:$3"$'\n'; }
  CONTAINER_CMD=container
  container() {
    case "$1" in
      start)
        start_calls=$((start_calls + 1))
        running=1
        ;;
      stop)
        stop_calls=$((stop_calls + 1))
        running=0
        ;;
      exec)
        shift
        if [ "${1:-}" = "-u" ]; then
          shift 2
        fi
        if [ "${1:-}" = "unit-bootstrap-container" ]; then
          shift
        fi
        exec_log="${exec_log}exec:$(printf '%s ' "$@")"$'\n'
        if [ "$*" = "sh -lc if command -v apk >/dev/null 2>&1; then echo apk; elif command -v apt-get >/dev/null 2>&1; then echo apt-get; else echo unsupported; fi" ]; then
          printf 'apk\n'
        fi
        ;;
      *)
        fail "Unexpected container invocation: $*"
        ;;
    esac
  }

  run_capture bootstrap_cmd --name unit-bootstrap-container
  assert_status 0
  assert_contains "Bootstrap complete: unit-bootstrap-container"
  [ "$start_calls" -eq 1 ] || fail "Expected 1 start call, got: $start_calls"
  [ "$stop_calls" -eq 1 ] || fail "Expected 1 stop call, got: $stop_calls"
  grep -Fq "apk add --no-cache bash zsh file curl git ripgrep jq util-linux bubblewrap nodejs npm" <<<"$exec_log" || fail "Expected root bootstrap install commands"
  grep -Fq "file:/usr/local/bin/agent.sh" <<<"$exec_log" || fail "Expected bootstrap to install agent.sh"
  grep -Fq "tree:/etc/agentctl/runtimes.d" <<<"$exec_log" || fail "Expected bootstrap to install runtime manifests"
  grep -Fq "tree:/etc/agentctl/features.d" <<<"$exec_log" || fail "Expected bootstrap to install feature manifests"
  grep -Fq "file:/etc/agentctl/image.md" <<<"$exec_log" || fail "Expected bootstrap to install image metadata"
}

test_bootstrap_cmd_creates_and_bootstraps_new_alpine_container() {
  begin_test "bootstrap_cmd can create and bootstrap a new Alpine container"

  load_agentctl_functions

  local start_calls=0
  local stop_calls=0
  local create_log=""
  local exec_log=""
  local workdir
  local expected_workdir
  local published_dir
  local published_path

  workdir="$(new_workdir)"
  expected_workdir="$(CDPATH= cd -- "$workdir" && pwd)"
  published_dir="$(mktemp -d /tmp/agentctl-bootstrap-published.XXXXXX)"
  published_dir="$(CDPATH= cd -- "$published_dir" && pwd -P)"
  register_dir_cleanup "$published_dir"
  chmod 700 "$published_dir"
  published_path="$published_dir/service.sock"

  require_container() { return 0; }
  require_container_shm_size_support() { return 0; }
  container_exists() { return 1; }
  container_running() { return 1; }
  persist_container_system_manifest_baseline_from_live_state() { :; }
  refresh_container_file() { exec_log="${exec_log}file:$3"$'\n'; }
  refresh_container_tree() { exec_log="${exec_log}tree:$3"$'\n'; }
  CONTAINER_CMD=container
  container() {
    case "$1" in
      create)
        shift
        create_log="$(printf '%s ' "$@")"
        ;;
      start)
        start_calls=$((start_calls + 1))
        ;;
      stop)
        stop_calls=$((stop_calls + 1))
        ;;
      exec)
        shift
        if [ "${1:-}" = "-u" ]; then
          shift 2
        fi
        if [ "${1:-}" = "unit-bootstrap-container" ]; then
          shift
        fi
        exec_log="${exec_log}exec:$(printf '%s ' "$@")"$'\n'
        if [ "$*" = "sh -lc if command -v apk >/dev/null 2>&1; then echo apk; elif command -v apt-get >/dev/null 2>&1; then echo apt-get; else echo unsupported; fi" ]; then
          printf 'apk\n'
        fi
        ;;
      *)
        fail "Unexpected container invocation: $*"
        ;;
    esac
  }

  run_capture bootstrap_cmd --name unit-bootstrap-container --image docker.io/library/alpine:latest --workdir "$workdir" --cpu 2 --mem 3G --shm-size 1G \
    --publish-socket "$published_path:/run/bootstrap-service.sock"
  assert_status 0
  assert_contains "Bootstrap container ready: unit-bootstrap-container"
  assert_contains "Bootstrap complete: unit-bootstrap-container"
  [ "$start_calls" -eq 1 ] || fail "Expected 1 start call, got: $start_calls"
  [ "$stop_calls" -eq 1 ] || fail "Expected 1 stop call, got: $stop_calls"
  printf '%s\n' "$create_log" | grep -Fq -- "--name unit-bootstrap-container" || fail "Expected create to include container name"
  printf '%s\n' "$create_log" | grep -Fq -- "--mount" || fail "Expected create to include a workdir mount"
  printf '%s\n' "$create_log" | grep -Fq -- "src=$expected_workdir" || fail "Expected create mount to include source workdir"
  printf '%s\n' "$create_log" | grep -Fq -- "dst=/workdir" || fail "Expected create mount to target /workdir"
  printf '%s\n' "$create_log" | grep -Fq -- "-c 2 -m 3G" || fail "Expected create to include cpu/mem settings"
  printf '%s\n' "$create_log" | grep -Fq -- "--shm-size 1G" || fail "Expected create to include shared-memory size"
  printf '%s\n' "$create_log" | grep -Fq -- "--publish-socket $published_path:/run/bootstrap-service.sock" \
    || fail "Expected create to include the exact published socket mapping"
  printf '%s\n' "$create_log" | grep -Fq -- "docker.io/library/alpine:latest sh -c sleep infinity" || fail "Expected create to use requested image"
  grep -Fq "file:/usr/local/bin/agent.sh" <<<"$exec_log" || fail "Expected bootstrap to install agent.sh"
}

test_bootstrap_cmd_bootstraps_apt_container() {
  begin_test "bootstrap_cmd bootstraps a Debian/Ubuntu container"

  load_agentctl_functions

  local start_calls=0
  local stop_calls=0
  local exec_log=""

  require_container() { return 0; }
  default_name() { printf 'unit-bootstrap-container\n'; }
  container_exists() { [ "$1" = "unit-bootstrap-container" ]; }
  container_running() { return 1; }
  persist_container_system_manifest_baseline_from_live_state() { :; }
  refresh_container_file() { exec_log="${exec_log}file:$3"$'\n'; }
  refresh_container_tree() { exec_log="${exec_log}tree:$3"$'\n'; }
  CONTAINER_CMD=container
  container() {
    case "$1" in
      start)
        start_calls=$((start_calls + 1))
        ;;
      stop)
        stop_calls=$((stop_calls + 1))
        ;;
      exec)
        shift
        if [ "${1:-}" = "-u" ]; then
          shift 2
        fi
        if [ "${1:-}" = "unit-bootstrap-container" ]; then
          shift
        fi
        exec_log="${exec_log}exec:$(printf '%s ' "$@")"$'\n'
        if [ "$*" = "sh -lc if command -v apk >/dev/null 2>&1; then echo apk; elif command -v apt-get >/dev/null 2>&1; then echo apt-get; else echo unsupported; fi" ]; then
          printf 'apt-get\n'
        fi
        ;;
      *)
        fail "Unexpected container invocation: $*"
        ;;
    esac
  }

  run_capture bootstrap_cmd --name unit-bootstrap-container
  assert_status 0
  assert_contains "Bootstrap complete: unit-bootstrap-container"
  [ "$start_calls" -eq 1 ] || fail "Expected 1 start call, got: $start_calls"
  [ "$stop_calls" -eq 1 ] || fail "Expected 1 stop call, got: $stop_calls"
  grep -Fq "apt-get install -y --no-install-recommends bash zsh file curl git ripgrep jq util-linux bubblewrap nodejs npm ca-certificates" <<<"$exec_log" || fail "Expected apt bootstrap install commands"
  grep -Fq "file:/usr/local/bin/agent.sh" <<<"$exec_log" || fail "Expected bootstrap to install agent.sh"
  grep -Fq "tree:/etc/agentctl/runtimes.d" <<<"$exec_log" || fail "Expected bootstrap to install runtime manifests"
  grep -Fq "tree:/etc/agentctl/features.d" <<<"$exec_log" || fail "Expected bootstrap to install feature manifests"
}

test_bootstrap_cmd_rejects_unsupported_base() {
  begin_test "bootstrap_cmd rejects unsupported container bases"

  load_agentctl_functions

  require_container() { return 0; }
  default_name() { printf 'unit-bootstrap-container\n'; }
  container_exists() { [ "$1" = "unit-bootstrap-container" ]; }
  container_running() { return 0; }
  CONTAINER_CMD=container
  container() {
    case "$1" in
      start|stop)
        return 0
        ;;
      exec)
        shift
        if [ "${1:-}" = "-u" ]; then
          shift 2
        fi
        if [ "${1:-}" = "unit-bootstrap-container" ]; then
          shift
        fi
        if [ "$*" = "sh -lc if command -v apk >/dev/null 2>&1; then echo apk; elif command -v apt-get >/dev/null 2>&1; then echo apt-get; else echo unsupported; fi" ]; then
          printf 'unsupported\n'
          return 0
        fi
        ;;
      *)
        fail "Unexpected container invocation: $*"
        ;;
    esac
  }

  capture_bootstrap_unsupported() {
    ( bootstrap_cmd --name unit-bootstrap-container )
  }

  run_capture capture_bootstrap_unsupported
  assert_status 1
  assert_contains "Unsupported bootstrap container base for current bootstrap slice"
}

test_run_help_reports_generic_runtime_config() {
  begin_test "run help reports the generic runtime config flag"

  run_capture "$AGENTCTL" run --help
  assert_status 0
  assert_contains "-c, --config KEY=VALUE  Pass runtime-specific launch config (repeatable)"
}

test_agentctl_wrapper_usage_banner() {
  begin_test "agentctl wrapper prints its command name"

  run_capture "$AGENTCTL" --help
  assert_status 0
  assert_contains "Usage: agentctl <command> [options]"
}

test_host_test_filter_normalizes_case_hyphens_spaces_and_underscores() {
  begin_test "host test filter normalizes case, hyphens, spaces, and underscores"

  local original_filter="$TEST_FILTER"
  local original_start_from="$TEST_START_FROM"
  local original_start_active="$TEST_START_ACTIVE"

  TEST_FILTER="TAGGED-APK"
  test_matches_filter \
    test_upgrade_restores_tagged_apk_packages_through_recovery \
    "upgrade defers and restores tagged APK packages through recovery" \
    || fail "Expected a mixed-case hyphenated filter to match underscore and space separators"

  TEST_START_FROM="Tagged-Apk"
  TEST_START_ACTIVE=0
  test_matches_start_from \
    test_upgrade_restores_tagged_apk_packages_through_recovery \
    "upgrade defers and restores tagged APK packages through recovery" \
    || fail "Expected a mixed-case hyphenated --from value to match underscore and space separators"
  [ "$TEST_START_ACTIVE" -eq 1 ] \
    || fail "Expected a matching --from value to activate subsequent tests"

  TEST_FILTER="$original_filter"
  TEST_START_FROM="$original_start_from"
  TEST_START_ACTIVE="$original_start_active"
}

test_host_leak_snapshot_preserves_running_buildkit() {
  begin_test "host leak snapshots omit only the stopped BuildKit support container"

  local CONTAINER_CMD=fixture_container
  local builder_state=stopped

  fixture_container() {
    [ "$1" = ls ] && [ "$2" = -a ] || fail "Unexpected container invocation: $*"
    printf '%s\n' 'ID IMAGE OS ARCH STATE ADDR CPUS MEMORY STARTED'
    printf 'buildkit ghcr.io/apple/container-builder-shim/builder:0.11.0 linux arm64 %s\n' "$builder_state"
    printf '%s\n' 'fixture agent-plain linux arm64 stopped'
  }

  [ "$(snapshot_container_names)" = fixture ] || fail "Expected an ordinary stopped container to remain visible"
  builder_state=running
  [ "$(snapshot_container_names)" = $'buildkit\nfixture' ] || fail "Expected a running builder to remain visible"
  builder_state=unknown
  [ "$(snapshot_container_names)" = $'buildkit\nfixture' ] || fail "Expected an unknown builder state to remain visible"
  unset -f fixture_container
}

test_upgrade_help_reports_package_detail_option() {
  begin_test "upgrade help reports opt-in package details"

  run_capture "$AGENTCTL" upgrade --help
  assert_status 0
  assert_contains "--package-details"
  assert_contains "Show complete dependency-level package differences during preflight"
}

test_refresh_help_reports_new_command() {
  begin_test "refresh help is available via the public CLI"

  run_capture "$AGENTCTL" refresh --help
  assert_status 0
  assert_contains "Usage: agentctl refresh [--name NAME] [--reset-config]"
  assert_contains "--reset-config   Replace active Codex configuration with refreshed defaults (asks for confirmation)"
  assert_contains "--yes            Confirm --reset-config without prompting"
}

test_bootstrap_help_reports_new_command() {
  begin_test "bootstrap help is available via the public CLI"

  run_capture "$AGENTCTL" bootstrap --help
  assert_status 0
  assert_contains "Usage: agentctl bootstrap [options]"
  assert_contains "--image IMAGE   Create the container from IMAGE first if it does not exist"
  assert_contains "--shm-size SIZE Size of /dev/shm"
  assert_contains "supports Alpine and Debian/Ubuntu-based containers"
}

test_system_manifest_help_reports_new_command() {
  begin_test "system-manifest help is available via the public CLI"

  run_capture "$AGENTCTL" system-manifest --help
  assert_status 0
  assert_contains "Usage: agentctl system-manifest [options]"
}

test_runtime_help_reports_new_command() {
  begin_test "runtime help is available via the public CLI"

  run_capture "$AGENTCTL" runtime --help
  assert_status 0
  assert_contains "Usage: agentctl runtime <list|info|capabilities|install|update|reset-config|use> [options] [runtime]"
  assert_contains "runtime use codex"
}

test_feature_help_reports_new_command() {
  begin_test "feature help is available via the public CLI"

  run_capture "$AGENTCTL" feature --help
  assert_status 0
  assert_contains "Usage: agentctl feature <list|info|install|remove|update> [options] [feature]"
}

test_use_help_reports_new_command() {
  begin_test "use help is available via the public CLI"

  run_capture "$AGENTCTL" use --help
  assert_status 0
  assert_contains "Usage: agentctl use <runtime> [options]"
}

test_images_help_reports_subcommand_options() {
  begin_test "images help reports subcommand option sections"

  run_capture "$AGENTCTL" images --help
  assert_status 0
  assert_contains "Usage: agentctl images [options]"
  assert_contains "Options for images:"
  assert_contains "Options for images prune:"
  assert_contains "Options for images rm:"
  assert_not_contains "command not found"
  assert_not_contains "Options for :"
}

test_images_print_sorted_keeps_compact_output() {
  begin_test "raw images listing keeps compact output"

  load_agentctl_functions

  run_capture images_print_sorted $'agent-python:20260718-180539\nagent-plain:20260718-180539\nagent-project-backup-20260718174529\nagent-python\nagent-plain' 0 "" 0

  assert_status 0
  [ "$RUN_OUTPUT" = $'agent-plain\nagent-plain:20260718-180539\nagent-python\nagent-python:20260718-180539\nagent-project-backup-20260718174529' ] \
    || fail "Expected compact image output, got: $RUN_OUTPUT"
}

test_images_print_metadata_uses_runtime_image_details() {
  begin_test "images metadata uses runtime creation, size, platform, and digest details"

  load_agentctl_functions

  run_capture images_print_metadata $'agent-plain\nagent-plain:20260718-180539\nlocalhost:5000/team/image' '[
    {"configuration":{"name":"agent-plain:latest","creationDate":"2026-07-18T18:05:54Z","descriptor":{"digest":"sha256:7726e80cafd612345678","size":374}},"variants":[{"platform":{"os":"linux","architecture":"arm64"},"size":179522222}]},
    {"configuration":{"name":"docker.io/library/agent-plain:20260718-180539","creationDate":"2026-07-18T18:05:54Z","descriptor":{"digest":"sha256:7726e80cafd612345678","size":374}},"variants":[{"platform":{"os":"linux","architecture":"arm64"},"size":179522222}]},
    {"configuration":{"name":"localhost:5000/team/image:latest","creationDate":"2026-07-18T19:00:00Z","descriptor":{"digest":"sha256:abcdef1234567890"}},"variants":[{"platform":{"os":"linux","architecture":"arm64"}}]}
  ]'

  assert_status 0
  assert_contains "IMAGE"
  assert_contains "CREATED"
  assert_contains "SIZE"
  assert_contains "PLATFORM"
  assert_contains "IMAGE ID"
  assert_contains "agent-plain"
  assert_contains "2026-07-18 18:05:54Z"
  assert_contains "171.2 MiB"
  assert_contains "linux/arm64"
  assert_contains "7726e80cafd6"
  assert_contains "localhost:5000/team/image"
  assert_contains "2026-07-18 19:00:00Z"
  printf '%s\n' "$RUN_OUTPUT" | grep -E '^localhost:5000/team/image +2026-07-18 19:00:00Z +unknown +linux/arm64 +abcdef123456$' >/dev/null \
    || fail "Expected registry-port image metadata with unknown size, got: $RUN_OUTPUT"
}

test_images_list_defaults_to_metadata_and_supports_raw_output() {
  begin_test "images list defaults to metadata and supports raw output"

  load_agentctl_functions

  require_container() { :; }
  parse_image_list() {
    printf '%s\n' agent-plain agent-plain:20260718-180539 agent-project-backup-20260718174529
  }
  image_list_json() {
    printf '%s\n' '[
      {"configuration":{"name":"agent-plain:latest","creationDate":"2026-07-18T18:05:54Z","descriptor":{"digest":"sha256:7726e80cafd612345678"}},"variants":[{"platform":{"os":"linux","architecture":"arm64"},"size":179522222}]},
      {"configuration":{"name":"agent-plain:20260718-180539","creationDate":"2026-07-18T18:05:54Z","descriptor":{"digest":"sha256:7726e80cafd612345678"}},"variants":[{"platform":{"os":"linux","architecture":"arm64"},"size":179522222}]},
      {"configuration":{"name":"agent-project-backup-20260718174529:latest","creationDate":"2026-07-18T17:47:51Z","descriptor":{"digest":"sha256:77ac1f1455a712345678"}},"variants":[{"platform":{"os":"linux","architecture":"arm64"},"size":3139973763}]}
    ]'
  }

  run_capture images_list_cmd
  assert_status 0
  assert_contains "CREATED"
  assert_contains "171.2 MiB"
  assert_contains "2.9 GiB"

  image_list_json() { fail "raw image listing should not request JSON metadata"; }
  run_capture images_list_cmd --raw
  assert_status 0
  assert_not_contains "CREATED"
  assert_contains $'agent-plain\nagent-plain:20260718-180539\nagent-project-backup-20260718174529'
}

test_images_list_uses_resolved_latest_image_metadata() {
  begin_test "images list reports the same latest reference as upgrade"

  load_agentctl_functions
  local image_rows='[
    {"configuration":{"name":"agent-plain:latest","creationDate":"2026-11-05T22:24:18Z","descriptor":{"digest":"sha256:cafb4a5803c1","annotations":{"io.containerd.image.name":"docker.io/library/agent-plain:latest"}}}},
    {"configuration":{"name":"docker.io/library/agent-plain:latest","creationDate":"2026-12-09T21:32:41Z","descriptor":{"digest":"sha256:b4d0a62c2f54"}}},
    {"configuration":{"name":"docker.io/library/agent-plain:20261209-180417","creationDate":"2026-12-09T18:04:50Z","descriptor":{"digest":"sha256:0f591578bcf9"}}}
  ]'

  require_container() { :; }
  parse_image_list() { printf '%s\n' agent-plain agent-plain agent-plain:20261209-180417; }
  image_list_json() { printf '%s\n' "$image_rows"; }
  mock_images_container() {
    [ "$1 $2" = "image inspect" ] || return 1
    printf '%s\n' "$image_rows" | jq -e --arg ref "$3" '
      map(select(.configuration.name == $ref)) | select(length > 0)
    '
  }
  CONTAINER_CMD=mock_images_container

  run_capture images_list_cmd --image agent-plain
  assert_status 0
  assert_matches '^agent-plain +2026-12-09 21:32:41Z .* b4d0a62c2f54$'
  assert_matches '^agent-plain:20261209-180417 +2026-12-09 18:04:50Z .* 0f591578bcf9$'
  assert_not_contains "cafb4a5803c1"

  run_capture images_list_cmd --image agent-plain --latest
  assert_status 0
  assert_matches '^agent-plain +2026-12-09 21:32:41Z .* b4d0a62c2f54$'

  image_rows="$(printf '%s\n' "$image_rows" | jq 'map(select(.configuration.name != "docker.io/library/agent-plain:latest"))')"
  run_capture images_list_cmd --image agent-plain
  assert_status 0
  assert_matches '^agent-plain +2026-11-05 22:24:18Z .* cafb4a5803c1$'
}

test_images_list_falls_back_to_refs_when_metadata_is_unavailable() {
  begin_test "images list falls back to refs when metadata is unavailable"

  load_agentctl_functions

  require_container() { :; }
  parse_image_list() { printf '%s\n' agent-plain agent-python; }
  image_list_json() { printf '%s\n' 'not-json'; }

  run_capture images_list_cmd
  assert_status 0
  assert_contains "Warning: Image metadata is unavailable; showing image refs only"
  assert_contains $'agent-plain\nagent-python'
  assert_not_contains "0 B"
  assert_not_contains "CREATED"
}

test_images_prune_keeps_refs_for_container_digests() {
  begin_test "images prune keeps all refs for running and stopped container digests"

  load_agentctl_functions

  local removed=""

  require_container() { return 0; }
  parse_image_list() {
    printf '%s\n' \
      agent-python \
      agent-python:20260103-000000 \
      agent-python:20260102-000000 \
      agent-python:20260101-000000 \
      agent-python:20251231-000000 \
      agent-python:20251230-000000
  }
  image_list_json_required() {
    cat <<'EOF'
[
  {"configuration":{"name":"agent-python:latest","descriptor":{"digest":"sha256:new"}}},
  {"configuration":{"name":"agent-python:20260103-000000","descriptor":{"digest":"sha256:new"}}},
  {"configuration":{"name":"docker.io/library/agent-python:20260102-000000","descriptor":{"digest":"sha256:used"}}},
  {"configuration":{"name":"agent-python:20260101-000000","descriptor":{"digest":"sha256:used"}}},
  {"configuration":{"name":"agent-python:20251231-000000","descriptor":{"digest":"sha256:running"}}},
  {"configuration":{"name":"agent-python:20251230-000000","descriptor":{"digest":"sha256:unused"}}}
]
EOF
  }
  remove_image_ref() {
    removed="${removed}${1}"$'\n'
  }
  CONTAINER_CMD=container
  container() {
    case "$*" in
      "ls -a --quiet") printf '%s\n' unit-stopped unit-running ;;
      "inspect unit-stopped")
        printf '%s\n' '[{"configuration":{"image":{"reference":"agent-python:latest","descriptor":{"digest":"sha256:used"}}},"status":{"state":"stopped"}}]'
        ;;
      "inspect unit-running")
        printf '%s\n' '[{"configuration":{"image":{"reference":"agent-plain:latest","descriptor":{"digest":"sha256:running"}}},"status":{"state":"running"}}]'
        ;;
      *) fail "Unexpected container invocation: $*" ;;
    esac
  }

  run_capture images_prune_cmd --image agent-python --keep 1 --dry-run
  assert_status 0
  assert_contains "Keeping image used by existing container: agent-python:20260102-000000"
  assert_contains "Keeping image used by existing container: agent-python:20260101-000000"
  assert_contains "Keeping image used by existing container: agent-python:20251231-000000"
  assert_contains "Would remove image: agent-python:20251230-000000"
  assert_not_contains "Would remove image: agent-python:20260102-000000"
  [ -z "$removed" ] || fail "Dry-run unexpectedly removed images: $removed"

  run_capture images_prune_cmd --image agent-python --keep 1
  assert_status 0
  assert_contains "Removed image: agent-python:20251230-000000"
  [ "$removed" = $'agent-python:20251230-000000\n' ] \
    || fail "Expected only the unused digest ref to be removed, got: $removed"
}

test_images_prune_without_containers_keeps_existing_behavior() {
  begin_test "images prune removes normal candidates when no containers exist"

  load_agentctl_functions

  local removed=""

  require_container() { return 0; }
  parse_image_list() {
    printf '%s\n' agent-python:20260102-000000 agent-python:20260101-000000
  }
  container_image_digests_in_use() { return 0; }
  image_list_json_required() { fail "Prune should not request image metadata without containers"; }
  remove_image_ref() { removed="${removed}${1}"$'\n'; }

  run_capture images_prune_cmd --image agent-python --keep 1
  assert_status 0
  assert_contains "Removed image: agent-python:20260101-000000"
  [ "$removed" = $'agent-python:20260101-000000\n' ] \
    || fail "Expected normal prune behavior without containers, got: $removed"
}

test_image_refs_matching_container_digests_normalizes_backups_and_variants() {
  begin_test "prune digest matching normalizes backup latest refs and variant digests"

  load_agentctl_functions

  matching_refs_wrapper() {
    printf '%s\n' '[{"configuration":{"name":"agent-project-backup-20260101120000:latest","descriptor":{"digest":"sha256:backup-used"}}},{"reference":"agent-python:20260101-000000","variants":[{"descriptor":{"digest":"sha256:variant-used"}}]}]' \
      | image_refs_matching_container_digests "$1" "$2"
  }

  run_capture matching_refs_wrapper \
    $'agent-project-backup-20260101120000\nagent-python:20260101-000000' \
    $'sha256:backup-used\nsha256:variant-used'
  assert_status 0
  [ "$RUN_OUTPUT" = $'agent-project-backup-20260101120000\nagent-python:20260101-000000' ] \
    || fail "Expected normalized backup and variant matches, got: $RUN_OUTPUT"
}

test_images_prune_fails_closed_when_usage_metadata_is_unavailable() {
  begin_test "images prune fails closed when container or image metadata is unavailable"

  load_agentctl_functions

  local removal_log
  removal_log="$(mktemp "${TMPDIR:-/tmp}/agentctl-prune-removals.XXXXXX")"
  register_dir_cleanup "$removal_log"

  require_container() { return 0; }
  parse_image_list() {
    printf '%s\n' agent-python:20260102-000000 agent-python:20260101-000000
  }
  remove_image_ref() { printf '%s\n' "$1" >>"$removal_log"; }
  container_image_digests_in_use() { return 1; }
  prune_wrapper() { ( images_prune_cmd --image agent-python --keep 1 ); }

  run_capture prune_wrapper
  assert_status 1
  assert_contains "Unable to determine image digests used by existing containers; refusing to prune images"
  [ ! -s "$removal_log" ] || fail "Prune removed an image after container metadata failure"

  container_image_digests_in_use() { printf '%s\n' sha256:used; }
  image_list_json_required() { return 1; }

  run_capture prune_wrapper
  assert_status 1
  assert_contains "Unable to read image metadata needed for safe pruning; refusing to prune images"
  [ ! -s "$removal_log" ] || fail "Prune removed an image after image metadata read failure"

  image_list_json_required() { printf '%s\n' 'not-json'; }

  run_capture prune_wrapper
  assert_status 1
  assert_contains "Unable to match prune candidates to container image digests; refusing to prune images"
  [ ! -s "$removal_log" ] || fail "Prune removed an image after image metadata failure"

  image_list_json_required() { printf '%s\n' '[]'; }

  run_capture prune_wrapper
  assert_status 1
  assert_contains "Unable to match prune candidates to container image digests; refusing to prune images"
  [ ! -s "$removal_log" ] || fail "Prune removed an unresolved image candidate"
}

test_rm_help_reports_force_option() {
  begin_test "rm help reports the force option"

  run_capture "$AGENTCTL" rm --help
  assert_status 0
  assert_contains '--force      For `rm`, stop the container first if it is running'
}

test_agent_sh_runtime_info_reports_registry_metadata() {
  begin_test "agent.sh runtime info reports registry metadata"

  local temp_home
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"

  run_agent_sh_capture "$temp_home" runtime info codex
  assert_status 0
  printf '%s' "$RUN_OUTPUT" | jq -er '.runtime == "codex" and .install_method == "standalone-installer" and .default_config_dir == "/etc/agentctl/codex" and (.auth_formats | index("json_refresh_token") != null) and .launch_configs.profile.type == "string" and .launch_configs.profile.default == "gpt-oss"' >/dev/null || fail "Expected runtime info JSON for codex, got: $RUN_OUTPUT"
}

test_agent_sh_codex_mcp_sync_reconciles_only_owned_servers() {
  begin_test "agent.sh Codex MCP sync reconciles owned servers without removing user servers"

  local temp_home fake_bin state_file fail_marker desired ownership
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  fake_bin="$temp_home/bin"
  state_file="$temp_home/codex-mcp.json"
  fail_marker="$temp_home/fail-next-update"
  mkdir -p "$fake_bin"
  printf '%s\n' '{"custom":{"name":"custom","enabled":true,"transport":{"type":"stdio","command":"custom-server","args":[],"env":null,"env_vars":[]},"enabled_tools":null,"disabled_tools":null,"startup_timeout_sec":null,"tool_timeout_sec":null}}' >"$state_file"
  cat >"$fake_bin/codex" <<'EOF'
#!/bin/sh
set -eu
case "$1:$2" in
  mcp:get)
    jq -e --arg name "$3" '.[$name]' "$MCP_FAKE_STATE"
    ;;
  mcp:list)
    jq '[.[]]' "$MCP_FAKE_STATE"
    ;;
  mcp:add)
    if [ -n "${MCP_FAIL_MARKER:-}" ] && [ "$5" = "http://127.0.0.1:48124/mcp/xcode" ] && [ ! -e "$MCP_FAIL_MARKER" ]; then
      : >"$MCP_FAIL_MARKER"
      exit 1
    fi
    jq --arg name "$3" --arg url "$5" '. + {($name):{name:$name,enabled:true,transport:{type:"streamable_http",url:$url,bearer_token_env_var:null,http_headers:null,env_http_headers:null,http_headers_helper:null},enabled_tools:null,disabled_tools:null,startup_timeout_sec:null,tool_timeout_sec:null}}' "$MCP_FAKE_STATE" >"$MCP_FAKE_STATE.tmp"
    mv "$MCP_FAKE_STATE.tmp" "$MCP_FAKE_STATE"
    ;;
  mcp:remove)
    jq --arg name "$3" 'del(.[$name])' "$MCP_FAKE_STATE" >"$MCP_FAKE_STATE.tmp"
    mv "$MCP_FAKE_STATE.tmp" "$MCP_FAKE_STATE"
    ;;
  *) exit 1 ;;
esac
EOF
  chmod +x "$fake_bin/codex"

  desired='[{"name":"xcode","url":"http://127.0.0.1:47123/mcp/xcode"}]'
  run_agent_sh_capture_env "$temp_home" "PATH=$fake_bin:/usr/bin:/bin" "MCP_FAKE_STATE=$state_file" "MCP_FAIL_MARKER=$fail_marker" -- runtime mcp-sync codex "$desired"
  assert_status 0
  jq -e '.custom.transport.type == "stdio" and .xcode.transport.url == "http://127.0.0.1:47123/mcp/xcode"' "$state_file" >/dev/null \
    || fail "Expected managed Xcode route and preserved custom route: $(cat "$state_file")"

  desired='[{"name":"xcode","url":"http://127.0.0.1:48124/mcp/xcode"}]'
  run_agent_sh_capture_env "$temp_home" "PATH=$fake_bin:/usr/bin:/bin" "MCP_FAKE_STATE=$state_file" "MCP_FAIL_MARKER=$fail_marker" -- runtime mcp-sync codex "$desired"
  assert_status 1
  ownership="$temp_home/home/.config/agentctl/codex-managed-mcp.json"
  jq -e '.servers[0].status == "pending-update" and .servers[0].fingerprint != null' "$ownership" >/dev/null \
    || fail "Expected retryable pending update ownership: $(cat "$ownership")"

  run_agent_sh_capture_env "$temp_home" "PATH=$fake_bin:/usr/bin:/bin" "MCP_FAKE_STATE=$state_file" "MCP_FAIL_MARKER=$fail_marker" -- runtime mcp-sync codex "$desired"
  assert_status 0
  jq -e '.custom.transport.type == "stdio" and .xcode.transport.url == "http://127.0.0.1:48124/mcp/xcode"' "$state_file" >/dev/null \
    || fail "Expected interrupted update to finish on retry: $(cat "$state_file")"
  jq -e '.schema_version == 2 and .servers[0].name == "xcode" and .servers[0].status == "installed" and (.servers[0].fingerprint|length) == 64' "$ownership" >/dev/null \
    || fail "Expected fingerprinted managed ownership state: $(cat "$ownership")"

  jq '.xcode.transport.http_headers={"x-user":"custom"}' "$state_file" >"$state_file.tmp"
  mv "$state_file.tmp" "$state_file"
  desired='[{"name":"helper","url":"http://127.0.0.1:47123/mcp/helper"}]'
  run_agent_sh_capture_env "$temp_home" "PATH=$fake_bin:/usr/bin:/bin" "MCP_FAKE_STATE=$state_file" "MCP_FAIL_MARKER=$fail_marker" -- runtime mcp-sync codex "$desired"
  assert_status 1
  assert_contains "preserving user-modified Codex MCP server: xcode"
  jq -e '.custom.transport.type == "stdio" and .xcode.transport.http_headers["x-user"] == "custom" and .helper.transport.url == "http://127.0.0.1:47123/mcp/helper"' "$state_file" >/dev/null \
    || fail "Expected user-modified and unowned routes to be preserved: $(cat "$state_file")"
}

test_agent_sh_codex_mcp_sync_conservatively_adopts_legacy_route() {
  begin_test "agent.sh Codex MCP sync adopts only an exact plain legacy managed route"

  local temp_home fake_bin state_file legacy desired ownership
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  fake_bin="$temp_home/bin"; state_file="$temp_home/codex-mcp.json"; mkdir -p "$fake_bin"
  printf '%s\n' '{"xcode":{"name":"xcode","enabled":true,"transport":{"type":"streamable_http","url":"http://127.0.0.1:47123/mcp/xcode","bearer_token_env_var":null,"http_headers":null,"env_http_headers":null,"http_headers_helper":null},"enabled_tools":null,"disabled_tools":null,"startup_timeout_sec":null,"tool_timeout_sec":null}}' >"$state_file"
  cat >"$fake_bin/codex" <<'EOF'
#!/bin/sh
set -eu
case "$1:$2" in
  mcp:get) jq -e --arg name "$3" '.[$name]' "$MCP_FAKE_STATE" ;;
  mcp:list) jq '[.[]]' "$MCP_FAKE_STATE" ;;
  mcp:add|mcp:remove) exit 88 ;;
  *) exit 1 ;;
esac
EOF
  chmod +x "$fake_bin/codex"
  desired='[{"name":"xcode","url":"http://127.0.0.1:47123/mcp/xcode"}]'; legacy="$desired"
  run_agent_sh_capture_env "$temp_home" "PATH=$fake_bin:/usr/bin:/bin" "MCP_FAKE_STATE=$state_file" -- runtime mcp-sync codex "$desired" "$legacy"
  assert_status 0
  ownership="$temp_home/home/.config/agentctl/codex-managed-mcp.json"
  jq -e '.schema_version == 2 and .servers[0].name == "xcode" and .servers[0].status == "installed"' "$ownership" >/dev/null \
    || fail "Expected exact legacy route adoption: $(cat "$ownership")"
  chmod 644 "$ownership"
  run_agent_sh_capture_env "$temp_home" "PATH=$fake_bin:/usr/bin:/bin" "MCP_FAKE_STATE=$state_file" -- runtime mcp-sync codex "$desired" "$legacy"
  assert_status 0
  [ "$(file_mode "$ownership")" = 600 ] || fail "Expected owner-only managed MCP state permissions"
  jq '.servers += [.servers[0]]' "$ownership" >"$ownership.tmp"; mv "$ownership.tmp" "$ownership"
  run_agent_sh_capture_env "$temp_home" "PATH=$fake_bin:/usr/bin:/bin" "MCP_FAKE_STATE=$state_file" -- runtime mcp-sync codex "$desired" "$legacy"
  assert_status 1
  assert_contains "invalid managed Codex MCP state"
}

test_agentctl_codex_mcp_sync_uses_registry_port_and_capability_contract() {
  begin_test "agentctl Codex MCP sync uses persisted definitions, port, and guest capability"

  load_agentctl_functions
  local temp_dir registry_file invocation=""
  temp_dir="$(new_workdir)"; registry_file="$temp_dir/registry.json"
  printf '%s\n' '{"schema_version":2,"container":"unit","port":48124,"servers":[{"name":"xcode","transport":"stdio","command":"xcrun","args":[],"env":{},"env_vars":[]},{"name":"private","transport":"http","url":"https://example.test/mcp","headers":{},"header_env_vars":{},"header_keychain_credentials":{},"bearer_token_env_var":null,"bearer_token_keychain":"private-token"}]}' >"$registry_file"
  chmod 600 "$registry_file"
  mcp_registry_path() { printf '%s\n' "$registry_file"; }
  mcp_validate_private_file() { :; }
  runtime_info_in_container() { printf '%s\n' '{"installed":true,"commands":["runtime mcp-sync codex DESIRED_JSON"]}'; }
  run_agent_sh_in_container() { invocation="$*"; }

  sync_codex_managed_mcp_from_registry unit 1
  printf '%s' "$invocation" | grep -Fq 'runtime mcp-sync codex' || fail "Expected runtime sync invocation: $invocation"
  printf '%s' "$invocation" | grep -Fq 'http://127.0.0.1:48124/mcp/xcode' || fail "Expected persisted Xcode loopback URL: $invocation"
  printf '%s' "$invocation" | grep -Fq 'http://127.0.0.1:48124/mcp/private' || fail "Expected persisted private loopback URL: $invocation"

  runtime_info_in_container() { printf '%s\n' '{"installed":true,"commands":[]}'; }
  run_capture sync_codex_managed_mcp_from_registry unit 0
  assert_status 0
  assert_contains "run: $CLI_NAME refresh --name unit"
  run_capture sync_codex_managed_mcp_from_registry unit 1
  assert_status 1
  assert_contains "does not support managed Codex MCP synchronization"

  runtime_info_in_container() { printf '%s\n' '{"installed":true,"commands":["runtime mcp-sync codex DESIRED_JSON"]}'; }
  run_agent_sh_in_container() { return 1; }
  run_capture sync_codex_managed_mcp_from_registry unit 0
  assert_status 0
  assert_contains "reported conflicts or errors"
  run_capture sync_codex_managed_mcp_from_registry unit 1
  assert_status 1
}

test_run_pre_exec_does_not_reconcile_from_mutated_mcp_lifecycle_state() {
  begin_test "run pre-exec keeps explicit MCP intent separate from restored registry state"

  load_agentctl_functions
  local sync_calls=0
  RUN_SELECTED_RUNTIME=""; RUN_INSTALL_RUNTIME=0; RUN_SYNC_RUNTIME_AUTH=0; RUN_SYNC_POST_RUNTIME_AUTH=0
  RUN_FORCE_RUNTIME_AUTH=0; RUN_UPDATE_CODEX=0; RUN_START_OLLAMA=0; RUN_ENSURE_SSH_FEATURE=0
  RUN_MCP_CONFIG_JSON='[]'; RUN_MCP_SYNC_REQUESTED=0
  MCP_REQUESTED=1
  sync_codex_managed_mcp() { sync_calls=$((sync_calls + 1)); }

  run_pre_exec unit
  [ "$sync_calls" -eq 0 ] || fail "Restored MCP lifecycle state must not trigger stale run-pre-exec reconciliation"
  RUN_MCP_SYNC_REQUESTED=1
  run_pre_exec unit
  [ "$sync_calls" -eq 1 ] || fail "Explicit run MCP intent should trigger reconciliation exactly once"
}

test_agent_sh_feature_list_reports_declared_features() {
  begin_test "agent.sh feature list reports declared features"

  local temp_home
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"

  run_agent_sh_capture "$temp_home" feature list
  assert_status 0
  assert_contains "office"
}

test_agent_sh_feature_info_reports_manifest_metadata() {
  begin_test "agent.sh feature info reports manifest metadata"

  local temp_home
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"

  run_agent_sh_capture "$temp_home" feature info office
  assert_status 0
  printf '%s' "$RUN_OUTPUT" | jq -er '.feature == "office" and .display_name == "Office Compatibility Tooling" and .installed == false and .capabilities.install == true and .install_method == "apk+npm+pip"' >/dev/null || fail "Expected feature info JSON for office, got: $RUN_OUTPUT"
}

test_agent_sh_feature_install_office_creates_feature_state() {
  begin_test "agent.sh feature install office creates feature state"

  local temp_home
  local fake_bin
  local venv_dir
  local profile_dir
  local state_dir
  local install_log
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  fake_bin="$temp_home/bin"
  venv_dir="$temp_home/venv"
  profile_dir="$temp_home/profile.d"
  state_dir="$temp_home/state"
  install_log="$temp_home/install.log"
  mkdir -p "$fake_bin" "$venv_dir/bin" "$profile_dir" "$state_dir"

  cat >"$fake_bin/apk" <<EOF
#!/bin/sh
printf 'apk %s\n' "\$*" >>"$install_log"
exit 0
EOF
  cat >"$fake_bin/npm" <<EOF
#!/bin/sh
printf 'npm %s\n' "\$*" >>"$install_log"
exit 0
EOF
  cat >"$fake_bin/chown" <<EOF
#!/bin/sh
printf 'chown %s\n' "\$*" >>"$install_log"
exit 0
EOF
  cat >"$venv_dir/bin/pip" <<EOF
#!/bin/sh
printf 'pip %s\n' "\$*" >>"$install_log"
exit 0
EOF
  chmod +x "$fake_bin/apk" "$fake_bin/npm" "$fake_bin/chown" "$venv_dir/bin/pip"

  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" \
    AGENTCTL_FEATURE_OFFICE_SKIP_ROOT_CHECK=1 \
    AGENTCTL_FEATURE_OFFICE_VENV_DIR="$venv_dir" \
    AGENTCTL_FEATURE_OFFICE_PROFILE_DIR="$profile_dir" \
    AGENTCTL_FEATURE_STATE_DIR="$state_dir" \
    -- feature install office
  assert_status 0
  [ -f "$state_dir/office/install-complete" ] || fail "Expected office feature marker file"
  [ -f "$profile_dir/node_path.sh" ] || fail "Expected office feature to write node_path profile"
  grep -Fq "apk add --no-cache" "$install_log" || fail "Expected office feature to install apk packages"
  grep -Fq " npm " "$install_log" || fail "Expected office feature to install npm package"
  grep -Fq " py3-pypdf py3-pdfminer " "$install_log" || fail "Expected office feature to install available PDF apk packages"
  if grep -Fq "py3-mupdf" "$install_log"; then
    fail "Did not expect unavailable py3-mupdf package in office feature install"
  fi
  grep -Fq "npm install -g pptxgenjs" "$install_log" || fail "Expected office feature to install pptxgenjs"
  grep -Fq "pip install --no-cache-dir python-docx python-pptx xlrd pdfplumber" "$install_log" || fail "Expected office feature to install pip packages"
}

test_agent_sh_feature_install_ssh_supports_apk() {
  begin_test "agent.sh feature install ssh supports Alpine apk"

  local temp_home fake_bin state_dir install_log
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-ssh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  fake_bin="$temp_home/bin"
  state_dir="$temp_home/state"
  install_log="$temp_home/install.log"
  mkdir -p "$fake_bin" "$state_dir"
  cat >"$fake_bin/apk" <<EOF
#!/bin/sh
printf 'apk %s\n' "\$*" >>"$install_log"
EOF
  cat >"$fake_bin/ssh" <<'EOF'
#!/bin/sh
exit 0
EOF
  chmod +x "$fake_bin/apk" "$fake_bin/ssh"

  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" \
    AGENTCTL_FEATURE_SSH_SKIP_ROOT_CHECK=1 \
    AGENTCTL_FEATURE_STATE_DIR="$state_dir" \
    -- feature install ssh
  assert_status 0
  grep -Fq "apk add --no-cache ca-certificates openssh-client" "$install_log" || fail "Expected SSH apk packages"
  [ -f "$state_dir/ssh/install-complete" ] || fail "Expected SSH feature marker"
}

test_agent_sh_feature_install_ssh_supports_apt() {
  begin_test "agent.sh feature install ssh supports Debian apt-get"

  local temp_home fake_bin state_dir install_log
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-ssh-apt-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  fake_bin="$temp_home/bin"
  state_dir="$temp_home/state"
  install_log="$temp_home/install.log"
  mkdir -p "$fake_bin" "$state_dir"
  cat >"$fake_bin/apt-get" <<EOF
#!/bin/sh
printf 'apt-get %s\n' "\$*" >>"$install_log"
EOF
  cat >"$fake_bin/ssh" <<'EOF'
#!/bin/sh
exit 0
EOF
  chmod +x "$fake_bin/apt-get" "$fake_bin/ssh"

  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" \
    AGENTCTL_FEATURE_SSH_SKIP_ROOT_CHECK=1 \
    AGENTCTL_FEATURE_STATE_DIR="$state_dir" \
    -- feature install ssh
  assert_status 0
  grep -Fq "apt-get update" "$install_log" || fail "Expected apt-get update"
  grep -Fq "apt-get install -y --no-install-recommends ca-certificates openssh-client" "$install_log" || fail "Expected SSH apt packages"
}

test_agent_sh_feature_info_reports_installed_after_office_install() {
  begin_test "agent.sh feature info reports installed after office install"

  local temp_home
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  mkdir -p "$temp_home/state/office"
  printf '%s\n' installed >"$temp_home/state/office/install-complete"

  run_agent_sh_capture_env "$temp_home" \
    PATH="/usr/bin:/bin" \
    AGENTCTL_FEATURE_STATE_DIR="$temp_home/state" \
    -- feature info office
  assert_status 0
  printf '%s' "$RUN_OUTPUT" | jq -er '.feature == "office" and .installed == true and .capabilities.install == true and .install_method == "apk+npm+pip"' >/dev/null || fail "Expected installed feature info JSON for office, got: $RUN_OUTPUT"
}

test_agent_sh_runtime_list_reports_installed_runtimes_only() {
  begin_test "agent.sh runtime list reports installed runtimes only"

  local temp_home
  local fake_bin
  local config_mtime_before
  local catalog_mtime_before
  local config_mtime_after
  local catalog_mtime_after
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  fake_bin="$(make_fake_runtime_bin "$temp_home" codex)"

  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" \
    -- runtime list
  assert_status 0
  assert_contains "codex"
  assert_not_contains "claude"
}

test_agent_sh_runtime_list_ignores_dangling_runtime_launcher() {
  begin_test "agent.sh runtime list ignores a dangling runtime launcher"

  local temp_home
  local fake_bin
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  fake_bin="$temp_home/bin"
  mkdir -p "$fake_bin"
  ln -s "$temp_home/missing/codex" "$fake_bin/codex"

  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" \
    AGENTCTL_TOOLS_HOME="$temp_home/tools" \
    -- runtime list
  assert_status 0
  assert_not_contains "codex"
  assert_not_contains "claude"
}

test_agent_sh_runtime_info_prefers_tool_bin_over_user_path() {
  begin_test "agent.sh runtime info prefers tool bin over user-local launcher"

  local temp_home
  local tools_home
  local user_bin
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  tools_home="$temp_home/tools"
  user_bin="$temp_home/home/.local/bin"
  mkdir -p "$tools_home/bin" "$user_bin"

  printf '#!/bin/sh\nexit 0\n' >"$tools_home/bin/codex"
  printf '#!/bin/sh\nexit 0\n' >"$user_bin/codex"
  chmod +x "$tools_home/bin/codex" "$user_bin/codex"

  run_agent_sh_capture_env "$temp_home" \
    PATH="$user_bin:/usr/bin:/bin" \
    AGENTCTL_TOOLS_HOME="$tools_home" \
    -- runtime info codex
  assert_status 0
  printf '%s' "$RUN_OUTPUT" | jq -er --arg path "$tools_home/bin/codex" --arg tools "$tools_home" '.installed == true and .command_path == $path and .tools_home == $tools and .tools_bin_dir == ($tools + "/bin") and .runtime_tool_home == ($tools + "/codex")' >/dev/null || fail "Expected runtime info to prefer tool bin, got: $RUN_OUTPUT"
}

test_agent_sh_runtime_capabilities_reports_manifest_commands() {
  begin_test "agent.sh runtime capabilities reports manifest-backed commands"

  local temp_home
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"

  run_agent_sh_capture "$temp_home" runtime capabilities codex
  assert_status 0
  printf '%s' "$RUN_OUTPUT" | jq -er '.runtime == "codex" and (.commands | index("runtime install codex") != null) and (.commands | index("runtime capabilities codex") != null) and (.auth_formats | index("json_refresh_token") != null) and .capabilities.auth_login == true and .capabilities.auth_read == true and .capabilities.auth_write == true and .capabilities.local_mode == true and .capabilities.online_mode == true and .launch_configs.profile.type == "string"' >/dev/null || fail "Expected runtime capabilities JSON for codex, got: $RUN_OUTPUT"
}

test_agent_sh_claude_runtime_info_reports_skeleton_metadata() {
  begin_test "agent.sh runtime info reports claude runtime metadata"

  local temp_home
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"

  run_agent_sh_capture "$temp_home" runtime info claude
  assert_status 0
  printf '%s' "$RUN_OUTPUT" | jq -er '.runtime == "claude" and .installed == false and .install_method == "native-installer" and .default_config_dir == "/etc/agentctl/claude" and .capabilities.install == true and .capabilities.update == true and .capabilities.reset_config == true and .capabilities.auth_login == true and .capabilities.auth_read == true and .capabilities.auth_write == true and .capabilities.local_mode == true and .capabilities.online_mode == true and (.auth_formats | index("claude_ai_oauth_json") != null) and (.commands | index("runtime install claude") != null) and (.commands | index("auth login claude") != null)' >/dev/null || fail "Expected runtime info JSON for claude runtime, got: $RUN_OUTPUT"
}

test_agent_sh_opencode_runtime_info_reports_local_only_metadata() {
  begin_test "agent.sh runtime info reports opencode local-only metadata"

  local temp_home
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"

  run_agent_sh_capture "$temp_home" runtime info opencode
  assert_status 0
  printf '%s' "$RUN_OUTPUT" | jq -er '.runtime == "opencode" and .installed == false and .install_method == "npm-prefix" and .default_config_dir == "/etc/agentctl/opencode" and .auth_formats == [] and .capabilities.install == true and .capabilities.update == true and .capabilities.reset_config == true and .capabilities.auth_login == false and .capabilities.auth_read == false and .capabilities.auth_write == false and .capabilities.local_mode == true and .capabilities.online_mode == false and (.commands | index("runtime install opencode") != null)' >/dev/null || fail "Expected runtime info JSON for opencode runtime, got: $RUN_OUTPUT"
}

test_agent_sh_qwen_runtime_info_reports_local_only_metadata() {
  begin_test "agent.sh runtime info reports qwen local-only metadata"

  local temp_home
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"

  run_agent_sh_capture "$temp_home" runtime info qwen
  assert_status 0
  printf '%s' "$RUN_OUTPUT" | jq -er '.runtime == "qwen" and .installed == false and .install_method == "npm-prefix" and .default_config_dir == "/etc/agentctl/qwen" and .auth_formats == [] and .capabilities.install == true and .capabilities.update == true and .capabilities.reset_config == true and .capabilities.auth_login == false and .capabilities.auth_read == false and .capabilities.auth_write == false and .capabilities.local_mode == true and .capabilities.online_mode == false and (.commands | index("runtime install qwen") != null)' >/dev/null || fail "Expected runtime info JSON for qwen runtime, got: $RUN_OUTPUT"
}

test_agent_sh_pi_runtime_info_reports_local_only_metadata() {
  begin_test "agent.sh runtime info reports pi local-only metadata"

  local temp_home
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"

  run_agent_sh_capture "$temp_home" runtime info pi
  assert_status 0
  printf '%s' "$RUN_OUTPUT" | jq -er '.runtime == "pi" and .installed == false and .install_method == "npm-prefix" and .default_config_dir == "/etc/agentctl/pi" and .auth_formats == [] and .capabilities.install == true and .capabilities.update == true and .capabilities.reset_config == true and .capabilities.auth_login == false and .capabilities.auth_read == false and .capabilities.auth_write == false and .capabilities.local_mode == true and .capabilities.online_mode == false and (.commands | index("runtime install pi") != null)' >/dev/null || fail "Expected runtime info JSON for pi runtime, got: $RUN_OUTPUT"
}

test_agent_sh_system_manifest_includes_runtime_feature_and_preference_state() {
  begin_test "agent.sh system manifest includes installed runtimes, features, and preferred runtime state"

  local temp_home
  local fake_bin
  local tools_home
  local state_dir
  local image_version_file
  local tooling_version_file
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  tools_home="$temp_home/tools"
  fake_bin="$(make_fake_runtime_bin "$temp_home" codex)"
  make_fake_runtime_bin "$temp_home" claude >/dev/null
  state_dir="$temp_home/state"
  image_version_file="$temp_home/image-version"
  tooling_version_file="$temp_home/tooling-version"
  mkdir -p "$state_dir/office" "$temp_home/config/agentctl"
  printf '%s\n' installed >"$state_dir/office/install-complete"
  printf '%s\n' claude >"$temp_home/config/agentctl/preferred-runtime"
  printf '%s\n' 0.2.0 >"$image_version_file"
  printf '%s\n' 0.2.1 >"$tooling_version_file"

  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" \
    AGENTCTL_TOOLS_HOME="$tools_home" \
    AGENTCTL_FEATURE_STATE_DIR="$state_dir" \
    AGENTCTL_IMAGE_VERSION_FILE="$image_version_file" \
    AGENTCTL_TOOLING_VERSION_FILE="$tooling_version_file" \
    -- system manifest
  assert_status 0
  printf '%s' "$RUN_OUTPUT" | jq -er --arg tools "$tools_home" '.installed_runtimes == ["claude","codex"] and .installed_features == ["office"] and .default_runtime == "codex" and .preferred_runtime == "claude" and .tools_home == $tools and .tools_bin_dir == ($tools + "/bin") and .image_version == "0.2.0" and .tooling_version == "0.2.1"' >/dev/null || fail "Expected richer system manifest JSON, got: $RUN_OUTPUT"
}

test_agent_sh_system_manifest_reports_unknown_version_markers() {
  begin_test "agent.sh system manifest reports unknown missing version markers"

  local temp_home
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"

  run_agent_sh_capture_env "$temp_home" \
    AGENTCTL_IMAGE_VERSION_FILE="$temp_home/missing-image-version" \
    AGENTCTL_TOOLING_VERSION_FILE="$temp_home/missing-tooling-version" \
    -- system manifest
  assert_status 0
  printf '%s' "$RUN_OUTPUT" | jq -er '.image_version == "unknown" and .tooling_version == "unknown"' >/dev/null \
    || fail "Expected unknown version markers, got: $RUN_OUTPUT"
}

test_agent_sh_system_manifest_reports_apk_requested_packages() {
  begin_test "agent.sh system manifest reports apk requested packages"

  local temp_home
  local fake_bin
  local apk_world_file
  local apk_repositories_file
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  fake_bin="$temp_home/bin"
  apk_world_file="$temp_home/world"
  apk_repositories_file="$temp_home/repositories"
  mkdir -p "$fake_bin"

  cat >"$fake_bin/apk" <<'EOF'
#!/bin/sh
if [ "$1" = "info" ] && [ "$2" = "-q" ]; then
  printf '%s\n' bash git libc-utils
fi
EOF
  chmod +x "$fake_bin/apk"
  printf '%s\n' git bash >"$apk_world_file"
  printf '%s\n' \
    'https://dl-cdn.alpinelinux.org/alpine/v3.22/main' \
    '@edgecommunity https://dl-cdn.alpinelinux.org/alpine/edge/community' \
    >"$apk_repositories_file"

  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" \
    AGENTCTL_APK_WORLD_FILE="$apk_world_file" \
    AGENTCTL_APK_REPOSITORIES_FILE="$apk_repositories_file" \
    -- system manifest
  assert_status 0
  printf '%s' "$RUN_OUTPUT" | jq -er '.package_manager == "apk" and .packages == ["bash","git","libc-utils"] and .requested_packages == ["bash","git"] and (.apk_repositories | index("@edgecommunity https://dl-cdn.alpinelinux.org/alpine/edge/community"))' >/dev/null || fail "Expected apk requested packages and repositories in system manifest, got: $RUN_OUTPUT"
}

test_agent_sh_system_manifest_reports_dpkg_requested_packages() {
  begin_test "agent.sh system manifest reports dpkg requested packages"

  local temp_home
  local fake_bin
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  fake_bin="$temp_home/bin"
  mkdir -p "$fake_bin"

  cat >"$fake_bin/dpkg-query" <<'EOF'
#!/bin/sh
printf '%s\n' bash libc6 tree
EOF
  cat >"$fake_bin/apt-mark" <<'EOF'
#!/bin/sh
if [ "$1" = "showmanual" ]; then
  printf '%s\n' bash tree
fi
EOF
  chmod +x "$fake_bin/dpkg-query" "$fake_bin/apt-mark"

  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" \
    -- system manifest
  assert_status 0
  printf '%s' "$RUN_OUTPUT" | jq -er '.package_manager == "dpkg" and .packages == ["bash","libc6","tree"] and .requested_packages == ["bash","tree"]' >/dev/null || fail "Expected dpkg requested packages in system manifest, got: $RUN_OUTPUT"
}

test_agent_sh_claude_runtime_install_runs_native_installer() {
  begin_test "agent.sh claude runtime install runs the native installer"

  local temp_home
  local fake_bin
  local tools_home
  local install_log
  local expected_owner
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  fake_bin="$temp_home/bin"
  tools_home="$temp_home/tools"
  install_log="$temp_home/install.log"
  expected_owner="$(id -u):$(id -g)"
  mkdir -p "$fake_bin"

  cat >"$fake_bin/apk" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >>"$install_log"
if [ "\$1" = "info" ] && [ "\$2" = "-e" ]; then
  exit 0
fi
exit 1
EOF
  chmod +x "$fake_bin/apk"

  cat >"$fake_bin/curl" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >>"$install_log"
cat <<'SCRIPT'
#!/bin/sh
echo installer-ran >/dev/null
SCRIPT
EOF
  chmod +x "$fake_bin/curl"

  cat >"$fake_bin/bash" <<EOF
#!/bin/sh
cat >/dev/null
printf 'installer-bash HOME=%s PATH=%s\n' "\$HOME" "\$PATH" >>"$install_log"
mkdir -p "\$HOME/.local/bin"
cat >"\$HOME/.local/bin/claude" <<'SCRIPT'
#!/bin/sh
exit 0
SCRIPT
chmod +x "\$HOME/.local/bin/claude"
EOF
  chmod +x "$fake_bin/bash"

  cat >"$fake_bin/id" <<'EOF'
#!/bin/sh
if [ "$1" = "-u" ]; then
  printf '%s\n' 0
  exit 0
fi
exec /usr/bin/id "$@"
EOF
  chmod +x "$fake_bin/id"

  cat >"$fake_bin/chown" <<EOF
#!/bin/sh
printf 'chown %s\n' "\$*" >>"$install_log"
exit 0
EOF
  chmod +x "$fake_bin/chown"

  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" \
    AGENTCTL_TOOLS_HOME="$tools_home" \
    -- runtime install claude
  assert_status 0
  [ -L "$tools_home/bin/claude" ] || fail "Expected Claude launcher symlink in tool bin"
  [ "$(readlink "$tools_home/bin/claude")" = "$tools_home/claude/.local/bin/claude" ] || fail "Expected Claude launcher to point at tool home"
  grep -Fq 'info -e libgcc' "$install_log" || fail "Expected Alpine dependency verification for libgcc"
  grep -Fq 'info -e libstdc++' "$install_log" || fail "Expected Alpine dependency verification for libstdc++"
  grep -Fq 'info -e ripgrep' "$install_log" || fail "Expected Alpine dependency verification for ripgrep"
  grep -Fq "installer-bash HOME=$tools_home/claude" "$install_log" || fail "Expected native installer to run with Claude tool home"
  grep -Fq "chown -R $expected_owner $temp_home/home/.claude" "$install_log" || fail "Expected Claude install to hand .claude ownership back to the container user"
  jq -er '.env.USE_BUILTIN_RIPGREP == "0"' "$temp_home/home/.claude/settings.json" >/dev/null || fail "Expected Claude settings.json to disable builtin ripgrep"

  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" \
    AGENTCTL_TOOLS_HOME="$tools_home" \
    -- preferred get
  assert_status 0
  assert_contains "claude"
}

test_agent_sh_claude_runtime_update_calls_claude_update() {
  begin_test "agent.sh claude runtime update calls claude update"

  local temp_home
  local fake_bin
  local tools_home
  local update_log
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  fake_bin="$temp_home/bin"
  tools_home="$temp_home/tools"
  update_log="$temp_home/update.log"
  mkdir -p "$fake_bin" "$tools_home/bin"

  cat >"$tools_home/bin/claude" <<EOF
#!/bin/sh
printf 'HOME=%s\nPATH=%s\nARGS=%s\n' "\$HOME" "\$PATH" "\$*" >"$update_log"
exit 0
EOF
  chmod +x "$tools_home/bin/claude"

  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" \
    AGENTCTL_TOOLS_HOME="$tools_home" \
    -- runtime update claude
  assert_status 0
  grep -Fxq "HOME=$tools_home/claude" "$update_log" || fail "Expected claude update to run with tool home"
  grep -Fxq 'ARGS=update' "$update_log" || fail "Expected claude update to be invoked"
  run_agent_sh_capture_env "$temp_home" \
    PATH="$temp_home/home/.local/bin:/usr/bin:/bin" \
    AGENTCTL_TOOLS_HOME="$tools_home" \
    -- runtime info claude
  assert_status 0
  printf '%s' "$RUN_OUTPUT" | jq -er --arg path "$tools_home/bin/claude" '.installed == true and .command_path == $path' >/dev/null || fail "Expected Claude to remain resolved from tool bin after update, got: $RUN_OUTPUT"
}

test_agent_sh_codex_runtime_install_runs_standalone_installer() {
  begin_test "agent.sh codex runtime install runs the standalone installer"

  local temp_home
  local fake_bin
  local tools_home
  local install_log
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  fake_bin="$temp_home/bin"
  tools_home="$temp_home/tools"
  install_log="$temp_home/install.log"
  mkdir -p "$fake_bin"

  cat >"$fake_bin/curl" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >>"$install_log"
cat <<'SCRIPT'
#!/bin/sh
exit 0
SCRIPT
EOF
  chmod +x "$fake_bin/curl"

  cat >"$fake_bin/sh" <<EOF
#!/bin/sh
cat >/dev/null
printf 'sh CODEX_HOME=%s\nCODEX_INSTALL_DIR=%s\nCODEX_NON_INTERACTIVE=%s\nPATH=%s\n' "\${CODEX_HOME:-}" "\${CODEX_INSTALL_DIR:-}" "\${CODEX_NON_INTERACTIVE:-}" "\$PATH" >>"$install_log"
mkdir -p "\$CODEX_INSTALL_DIR" "\$CODEX_HOME/packages/standalone/current/bin" "\$CODEX_HOME/packages/standalone/current/codex-resources"
cat >"\$CODEX_HOME/packages/standalone/current/bin/codex" <<'SCRIPT'
#!/bin/sh
exit 0
SCRIPT
cat >"\$CODEX_HOME/packages/standalone/current/codex-resources/bwrap" <<'SCRIPT'
#!/bin/sh
exit 0
SCRIPT
chmod +x "\$CODEX_HOME/packages/standalone/current/bin/codex" "\$CODEX_HOME/packages/standalone/current/codex-resources/bwrap"
ln -s "\$CODEX_HOME/packages/standalone/current/bin/codex" "\$CODEX_INSTALL_DIR/codex"
EOF
  chmod +x "$fake_bin/sh"

  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" \
    AGENTCTL_TOOLS_HOME="$tools_home" \
    -- runtime install codex
  assert_status 0
  grep -Fq 'https://chatgpt.com/codex/install.sh' "$install_log" || fail "Expected Codex standalone installer URL"
  grep -Fxq "sh CODEX_HOME=$tools_home/codex" "$install_log" || fail "Expected Codex installer to use tool CODEX_HOME"
  grep -Fxq "CODEX_INSTALL_DIR=$tools_home/codex/bin" "$install_log" || fail "Expected Codex installer to use private runtime bin dir"
  grep -Fxq 'CODEX_NON_INTERACTIVE=1' "$install_log" || fail "Expected non-interinteractive Codex installer"
  [ -L "$tools_home/bin/codex" ] || fail "Expected public Codex launcher symlink"
  [ "$(readlink "$tools_home/bin/codex")" = "$tools_home/codex/launcher/codex" ] || fail "Expected public Codex launcher to be agentctl-owned"
  [ "$(cat "$tools_home/codex/launcher/bwrap-mode")" = system ] || fail "Expected successful system probe to select system bwrap"

  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" \
    AGENTCTL_TOOLS_HOME="$tools_home" \
    -- preferred get
  assert_status 0
  assert_contains "codex"
}

test_agent_sh_codex_runtime_install_falls_back_to_direct_package() {
  begin_test "agent.sh codex runtime install falls back to direct package assets"

  local temp_home
  local fake_bin
  local tools_home
  local install_log
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  fake_bin="$temp_home/bin"
  tools_home="$temp_home/tools"
  install_log="$temp_home/install.log"
  mkdir -p "$fake_bin"

  cat >"$fake_bin/curl" <<EOF
#!/bin/sh
printf 'curl %s\n' "\$*" >>"$install_log"
case "\$*" in
  *"https://chatgpt.com/codex/install.sh"*)
    cat <<'SCRIPT'
#!/bin/sh
printf '%s\n' 'Could not find Codex package or platform npm release assets for Codex 0.139.0.' >&2
exit 1
SCRIPT
    ;;
  *"https://api.github.com/repos/openai/codex/releases/latest"*)
    printf '{"tag_name":"rust-v0.139.0"}\n'
    ;;
  *"codex-package_SHA256SUMS"*)
    output=""
    while [ "\$#" -gt 0 ]; do
      if [ "\$1" = "-o" ]; then
        output="\$2"
        shift 2
        continue
      fi
      shift
    done
    printf '%s  codex-package-aarch64-unknown-linux-musl.tar.gz\n' "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" >"\$output"
    ;;
  *"codex-package-aarch64-unknown-linux-musl.tar.gz"*)
    output=""
    while [ "\$#" -gt 0 ]; do
      if [ "\$1" = "-o" ]; then
        output="\$2"
        shift 2
        continue
      fi
      shift
    done
    printf 'archive' >"\$output"
    ;;
  *)
    exit 1
    ;;
esac
EOF
  chmod +x "$fake_bin/curl"

  cat >"$fake_bin/uname" <<'EOF'
#!/bin/sh
case "$1" in
  -s) printf '%s\n' Linux ;;
  -m) printf '%s\n' aarch64 ;;
  *) /usr/bin/uname "$@" ;;
esac
EOF
  chmod +x "$fake_bin/uname"

  cat >"$fake_bin/sha256sum" <<'EOF'
#!/bin/sh
printf '%s  %s\n' "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" "$1"
EOF
  chmod +x "$fake_bin/sha256sum"

  cat >"$fake_bin/tar" <<'EOF'
#!/bin/sh
target=""
while [ "$#" -gt 0 ]; do
  if [ "$1" = "-C" ]; then
    target="$2"
    shift 2
    continue
  fi
  shift
done
mkdir -p "$target/bin" "$target/codex-path" "$target/codex-resources"
printf '#!/bin/sh\nexit 0\n' >"$target/bin/codex"
printf '#!/bin/sh\nexit 0\n' >"$target/codex-path/rg"
printf '#!/bin/sh\nexit 0\n' >"$target/codex-resources/bwrap"
printf '{}\n' >"$target/codex-package.json"
EOF
  chmod +x "$fake_bin/tar"

  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" \
    AGENTCTL_TOOLS_HOME="$tools_home" \
    -- runtime install codex
  assert_status 0
  [ -L "$tools_home/bin/codex" ] || fail "Expected fallback install to create tool-bin codex symlink"
  [ "$(readlink "$tools_home/bin/codex")" = "$tools_home/codex/launcher/codex" ] || fail "Expected fallback install to expose the managed launcher"
  [ -x "$tools_home/codex/packages/standalone/releases/0.139.0-aarch64-unknown-linux-musl/bin/codex" ] || fail "Expected fallback install to extract Codex package under tool home"
  [ ! -e "$temp_home/home/.codex/packages" ] || fail "Did not expect fallback install to write package cache under user Codex state"
  assert_contains "Falling back to direct Codex standalone package install."
}

test_codex_restored_daemon_startup() (
  begin_test "Codex startup repairs restored daemon state and respects bypasses"
  . "$TEST_ROOT/runtimes/codex.sh"
  local fixture calls=0 arg
  fixture="$(mktemp -d)"
  register_dir_cleanup "$fixture"
  export AGENTCTL_ALPINE_RELEASE_FILE="$fixture/absent"
  codex_home_dir() { printf '%s\n' "$fixture/home"; }
  codex_repair_missing_daemon() { calls=$((calls + 1)); return 0; }
  codex_prepare_restored_daemon fixture_codex
  [ "$calls" -eq 0 ] || fail "A fresh home must use native initialization"
  mkdir -p "$fixture/home/packages/standalone"
  ln -s "$fixture/absent-package" "$fixture/home/packages/standalone/current"
  codex_prepare_restored_daemon fixture_codex
  [ "$calls" -eq 0 ] || fail "A dangling CLI cache alone must not trigger daemon repair"
  rm "$fixture/home/packages/standalone/current"
  mkdir -p "$fixture/home/packages/standalone/current/bin"
  touch "$fixture/home/packages/standalone/current/bin/codex"
  chmod +x "$fixture/home/packages/standalone/current/bin/codex"
  codex_prepare_restored_daemon fixture_codex
  [ "$calls" -eq 0 ] || fail "An executable CLI cache alone must use native initialization"
  mkdir -p "$fixture/home/app-server-daemon"
  touch "$fixture/home/app-server-daemon/daemon.stderr.log"
  codex_prepare_restored_daemon fixture_codex --profile online
  codex_prepare_restored_daemon fixture_codex resume --last
  [ "$calls" -eq 2 ] || fail "Expected repair for launch and resume with restored logs"
  codex_prepare_restored_daemon fixture_codex --profile review
  codex_prepare_restored_daemon fixture_codex --cd plugin
  codex_prepare_restored_daemon fixture_codex --profile=doctor
  codex_prepare_restored_daemon fixture_codex -- doctor
  [ "$calls" -eq 6 ] || fail "Option values and literal prompts must not be utilities"
  for arg in --no-daemon --remote=unix:///tmp/server --remote --help --version exec review app-server doctor update plugin help; do
    codex_prepare_restored_daemon fixture_codex "$arg"
  done
  [ "$calls" -eq 6 ] || fail "Explicit bypasses and utilities must skip repair"
  touch "$AGENTCTL_ALPINE_RELEASE_FILE"
  codex_prepare_restored_daemon fixture_codex
  [ "$calls" -eq 6 ] || fail "Alpine must skip native daemon repair"
  rm "$AGENTCTL_ALPINE_RELEASE_FILE"
  codex_repair_missing_daemon() { return 1; }
  if codex_prepare_restored_daemon fixture_codex; then
    fail "Required startup repair failure must propagate"
  fi
  mkdir -p "$fixture/home/packages/app-server-daemon/current/bin"
  touch "$fixture/home/packages/app-server-daemon/current/bin/codex"
  chmod +x "$fixture/home/packages/app-server-daemon/current/bin/codex"
  codex_prepare_restored_daemon fixture_codex
)

test_codex_daemon_selection_and_repair_guards() (
  begin_test "Codex daemon selection preserves working packages and skips Alpine"
  . "$TEST_ROOT/runtimes/codex.sh"
  local fixture
  fixture="$(mktemp -d)"
  register_dir_cleanup "$fixture"
  local fixture_home="$fixture/home"
  mkdir -p "$fixture/bin"
  printf '#!/bin/sh\nexit 0\n' >"$fixture/bin/flock"
  chmod +x "$fixture/bin/flock"
  export PATH="$fixture/bin:$PATH"
  mkdir -p "$fixture_home/packages/standalone/current/bin" "$fixture_home/app-server-daemon"
  printf '#!/bin/sh\nexit 0\n' >"$fixture_home/packages/standalone/current/bin/codex"
  chmod +x "$fixture_home/packages/standalone/current/bin/codex"
  : >"$fixture_home/app-server-daemon/app-server.stderr.log"
  [ "$(codex_daemon_command "$fixture_home")" = "$fixture_home/packages/standalone/current/bin/codex" ] || fail "Expected legacy selection"
  mkdir -p "$fixture_home/packages/app-server-daemon"
  ln -s releases/missing "$fixture_home/packages/app-server-daemon/current"
  [ "$(codex_daemon_command "$fixture_home")" = "$fixture_home/packages/app-server-daemon/current/bin/codex" ] || fail "Expected dangling dedicated selection to take precedence"
  rm "$fixture_home/packages/app-server-daemon/current"
  : >"$fixture_home/app-server-daemon/daemon.stderr.log"
  [ "$(codex_daemon_command "$fixture_home")" = "$fixture_home/packages/app-server-daemon/current/bin/codex" ] || fail "Expected dedicated launch artifact precedence"
  codex_home_dir() { printf '%s\n' "$fixture_home"; }
  curl() { fail "Unexpected installer download"; }
  flock() { command flock "$@"; }
  : >"$fixture/alpine"
  AGENTCTL_ALPINE_RELEASE_FILE="$fixture/alpine" codex_repair_missing_daemon /missing
  AGENTCTL_ALPINE_RELEASE_FILE="$fixture/absent" codex_repair_missing_daemon /missing
  cat >"$fixture/installer" <<'INSTALLER'
# CODEX_INSTALL_DAEMON_ONLY
set -eu
[ "$CODEX_INSTALL_DAEMON_ONLY" = 1 ] || exit 4
[ "$CODEX_RELEASE" = latest ] || exit 5
[ "$CODEX_INSTALL_DEFER_SELECTION" = 0 ] || exit 6
[ "$CODEX_INSTALL_IF_CURRENT" = 1 ] || exit 7
[ "$CODEX_INSTALL_IF_LATEST" = 0 ] || exit 8
root="$CODEX_HOME/packages/app-server-daemon"
exec 9>>"$root/install.lock"
flock -x -w 5 9
[ "$(readlink "$root/current")" = "$root/releases/$CODEX_UPDATE_FROM_RELEASE" ] || exit 9
mkdir -p "$root/releases/installed/bin"
printf '#!/bin/sh\nexit 0\n' >"$root/releases/installed/bin/codex"
chmod +x "$root/releases/installed/bin/codex"
ln -sfn "$root/releases/installed" "$root/current"
INSTALLER
  fixture_codex() { printf '%s\n' --from-cli; }
  curl() { cp "$fixture/installer" "$4"; }
  AGENTCTL_ALPINE_RELEASE_FILE="$fixture/absent" codex_repair_missing_daemon fixture_codex
  [ -x "$fixture_home/packages/app-server-daemon/current/bin/codex" ] || fail "Expected installed daemon"
  curl() { fail "Working daemon must not be replaced"; }
  AGENTCTL_ALPINE_RELEASE_FILE="$fixture/absent" codex_repair_missing_daemon fixture_codex
  rm "$fixture_home/packages/app-server-daemon/current/bin/codex"
  curl() { return 22; }
  if AGENTCTL_ALPINE_RELEASE_FILE="$fixture/absent" codex_repair_missing_daemon fixture_codex; then
    fail "Expected download failure to propagate"
  fi
  printf '# CODEX_INSTALL_DAEMON_ONLY CODEX_INSTALL_IF_CURRENT\nexit 7\n' >"$fixture/installer"
  curl() { cp "$fixture/installer" "$4"; }
  if AGENTCTL_ALPINE_RELEASE_FILE="$fixture/absent" codex_repair_missing_daemon fixture_codex; then
    fail "Expected installer failure to propagate"
  fi
  printf '# CODEX_INSTALL_DAEMON_ONLY CODEX_INSTALL_IF_CURRENT\nexit 0\n' >"$fixture/installer"
  if AGENTCTL_ALPINE_RELEASE_FILE="$fixture/absent" codex_repair_missing_daemon fixture_codex; then
    fail "Expected missing executable verification to fail"
  fi

  [ "$(readlink "$fixture_home/packages/app-server-daemon/current")" = "$fixture_home/packages/app-server-daemon/releases/installed" ] || fail "Expected failed repair to restore prior selection"
  if find "$fixture_home/packages/app-server-daemon/releases" -name 'agentctl-repair.*' | grep .; then
    fail "Expected failed reservation cleanup"
  fi
  # A concurrent package publication supersedes the reservation. Never roll it back.
  cat >"$fixture/installer" <<'INSTALLER'
# CODEX_INSTALL_DAEMON_ONLY CODEX_INSTALL_IF_CURRENT
set -eu
root="$CODEX_HOME/packages/app-server-daemon"
mkdir -p "$root/releases/concurrent/bin"
printf '#!/bin/sh
exit 0
' >"$root/releases/concurrent/bin/codex"
chmod +x "$root/releases/concurrent/bin/codex"
ln -sfn "$root/releases/concurrent" "$root/current"
printf 'preserved pin
' >"$root/pin-marker"
exit 1
INSTALLER
  AGENTCTL_ALPINE_RELEASE_FILE="$fixture/absent" codex_repair_missing_daemon fixture_codex
  [ "$(readlink "$fixture_home/packages/app-server-daemon/current")" = "$fixture_home/packages/app-server-daemon/releases/concurrent" ] || fail "Concurrent selection was overwritten"
  grep -Fxq 'preserved pin' "$fixture_home/packages/app-server-daemon/pin-marker" || fail "Concurrent pin metadata was changed"
  # Termination must also restore a dangling selection and discard our reservation.
  ln -sfn releases/missing "$fixture_home/packages/app-server-daemon/current"
  printf '# CODEX_INSTALL_DAEMON_ONLY CODEX_INSTALL_IF_CURRENT
kill -TERM "$PPID"
exit 143
' >"$fixture/installer"
  if AGENTCTL_ALPINE_RELEASE_FILE="$fixture/absent" codex_repair_missing_daemon fixture_codex; then
    fail "Expected interrupted repair to fail"
  fi
  [ "$(readlink "$fixture_home/packages/app-server-daemon/current")" = releases/missing ] || fail "Expected interrupt rollback"

)

test_agent_sh_codex_update_repairs_daemon_after_launcher_refresh() {
  begin_test "agent.sh native Codex update repairs daemon after launcher refresh"
  local temp_home
  local tools_home
  local fake_bin
  local log
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-daemon-update.XXXXXX")"
  register_dir_cleanup "$temp_home"
  tools_home="$temp_home/tools"
  fake_bin="$temp_home/bin"
  log="$temp_home/calls"
  make_fake_managed_codex "$temp_home" 0 0
  mkdir -p "$temp_home/home/.codex/app-server-daemon"
  : >"$temp_home/home/.codex/app-server-daemon/daemon.stderr.log"
  cat >"$tools_home/codex/packages/standalone/current/bin/codex" <<'CLI'
#!/bin/sh
set -eu
printf 'CLI_HOME=%s ARGS=%s\n' "${CODEX_HOME:-}" "$*" >>"$CODEX_TEST_ROOT/calls"
case "$*" in
  update) exit "${CODEX_TEST_UPDATE_STATUS:-0}" ;;
  'sandbox /bin/true') exit 0 ;;
  'app-server daemon pid-update-loop --check-package-ownership')
    test -x "$CODEX_TEST_ROOT/tools/codex/launcher/codex"
    ;;
  'app-server daemon update --help') printf '%s\n' --from-cli ;;
  '--cd /workdir')
    test -x "$CODEX_HOME/packages/app-server-daemon/current/bin/codex"
    printf '%s\n' launched >>"$CODEX_TEST_ROOT/calls"
    ;;
  *) exit 89 ;;
esac
CLI
  cat >"$fake_bin/flock" <<'LOCK'
#!/bin/sh
printf 'LOCK %s\n' "$*" >>"$CODEX_TEST_ROOT/calls"
exit 0
LOCK
  cat >"$fake_bin/curl" <<'CURL'
#!/bin/sh
printf '%s\n' download >>"$CODEX_TEST_ROOT/calls"
cp "$CODEX_TEST_ROOT/installer" "$4"
CURL
  cat >"$temp_home/installer" <<'INSTALLER'
#!/bin/sh
# CODEX_INSTALL_DAEMON_ONLY
set -eu
test "$CODEX_HOME" = "$CODEX_TEST_ROOT/home/.codex"
test "$CODEX_INSTALL_DAEMON_ONLY" = 1
test "$CODEX_NON_INTERACTIVE" = 1
test "$CODEX_RELEASE" = latest
test "$CODEX_INSTALL_DEFER_SELECTION" = 0
test "$CODEX_INSTALL_IF_CURRENT" = 1
test "$CODEX_INSTALL_IF_LATEST" = 0
root="$CODEX_HOME/packages/app-server-daemon"
test "$(readlink "$root/current")" = "$root/releases/$CODEX_UPDATE_FROM_RELEASE"
mkdir -p "$root/releases/installed/bin"
printf '#!/bin/sh\n[ "$*" = --version ] || exit 99\nprintf "codex-cli fixture\n"\n' >"$root/releases/installed/bin/codex"
chmod +x "$root/releases/installed/bin/codex"
ln -sfn "$root/releases/installed" "$root/current"
printf '%s\n' installed >>"$CODEX_TEST_ROOT/calls"
INSTALLER
  chmod +x "$fake_bin/flock" "$fake_bin/curl" "$tools_home/codex/packages/standalone/current/bin/codex"
  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" AGENTCTL_TOOLS_HOME="$tools_home" \
    CODEX_TEST_ROOT="$temp_home" AGENTCTL_ALPINE_RELEASE_FILE="$temp_home/not-alpine" \
    CODEX_RELEASE=old CODEX_INSTALL_DEFER_SELECTION=1 \
    CODEX_INSTALL_IF_CURRENT=0 CODEX_INSTALL_IF_LATEST=1 CODEX_UPDATE_FROM_RELEASE=old \
    -- runtime update codex
  assert_status 0
  grep -Fxq "CLI_HOME=$tools_home/codex ARGS=update" "$log" || fail "Expected CLI update under tool home"
  grep -Fxq installed "$log" || fail "Expected daemon installer"
  [ -x "$tools_home/codex/launcher/codex" ] || fail "Expected refreshed launcher"
  if grep -E 'ARGS=app-server daemon (start|stop|restart|update --from-cli)' "$log"; then
    fail "Update must not issue lifecycle commands"
  fi
  # Restoring a home excludes packages. Managed startup must repair without update.
  rm "$temp_home/home/.codex/packages/app-server-daemon/current"
  : >"$log"
  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" AGENTCTL_TOOLS_HOME="$tools_home" \
    CODEX_TEST_ROOT="$temp_home" AGENTCTL_ALPINE_RELEASE_FILE="$temp_home/not-alpine" \
    AGENTCTL_RUN_MODE=online AGENTCTL_RUNTIME_OVERRIDE=codex -- run
  assert_status 0
  grep -Fxq installed "$log" || fail "Expected startup to repair restored daemon state"
  grep -Fxq launched "$log" || fail "Expected session launch after repair"
  if grep -Fq 'ARGS=update' "$log"; then fail "Startup must not update the CLI"; fi
  # A working, older daemon requires no installer.
  : >"$log"
  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" AGENTCTL_TOOLS_HOME="$tools_home" \
    CODEX_TEST_ROOT="$temp_home" AGENTCTL_ALPINE_RELEASE_FILE="$temp_home/not-alpine" \
    -- runtime update codex
  assert_status 0
  if grep -Fxq download "$log"; then fail "Working daemon must not be replaced"; fi
  # Working legacy selections also skip repair.
  rm "$temp_home/home/.codex/packages/app-server-daemon/current"
  rm "$temp_home/home/.codex/app-server-daemon/daemon.stderr.log"
  mkdir -p "$temp_home/home/.codex/packages/standalone/current/bin"
  printf '#!/bin/sh\nexit 0\n' >"$temp_home/home/.codex/packages/standalone/current/bin/codex"
  chmod +x "$temp_home/home/.codex/packages/standalone/current/bin/codex"
  : >"$temp_home/home/.codex/app-server-daemon/app-server.stderr.log"
  : >"$log"
  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" AGENTCTL_TOOLS_HOME="$tools_home" \
    CODEX_TEST_ROOT="$temp_home" AGENTCTL_ALPINE_RELEASE_FILE="$temp_home/not-alpine" \
    -- runtime update codex
  assert_status 0
  if grep -Fxq download "$log"; then fail "Working legacy daemon must not be replaced"; fi
  # CLI failure stops before any launcher probe or daemon repair.
  : >"$log"
  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" AGENTCTL_TOOLS_HOME="$tools_home" \
    CODEX_TEST_ROOT="$temp_home" AGENTCTL_ALPINE_RELEASE_FILE="$temp_home/not-alpine" \
    CODEX_TEST_UPDATE_STATUS=42 -- runtime update codex
  assert_status 42
  [ "$(wc -l <"$log" | tr -d ' ')" = 1 ] || fail "CLI failure must prevent subsequent work"
}

test_agent_sh_codex_runtime_update_calls_codex_update() {
  begin_test "agent.sh codex runtime update calls codex update"

  local temp_home
  local fake_bin
  local tools_home
  local update_log
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  fake_bin="$temp_home/bin"
  tools_home="$temp_home/tools"
  update_log="$temp_home/update.log"
  mkdir -p "$fake_bin" "$tools_home/bin"

  cat >"$tools_home/bin/codex" <<EOF
#!/bin/sh
printf 'CODEX_HOME=%s\nCODEX_INSTALL_DIR=%s\nPATH=%s\nARGS=%s\n' "\$CODEX_HOME" "\$CODEX_INSTALL_DIR" "\$PATH" "\$*" >"$update_log"
exit 0
EOF
  chmod +x "$tools_home/bin/codex"

  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" \
    AGENTCTL_TOOLS_HOME="$tools_home" \
    -- runtime update codex
  assert_status 0
  grep -Fxq "CODEX_HOME=$tools_home/codex" "$update_log" || fail "Expected codex update to use tool CODEX_HOME"
  grep -Fxq "CODEX_INSTALL_DIR=$tools_home/bin" "$update_log" || fail "Expected codex update to use tool install dir"
  grep -Fxq 'ARGS=update' "$update_log" || fail "Expected codex update to be invoked"
}

test_agent_sh_codex_refresh_keeps_working_system_bwrap() {
  begin_test "agent.sh Codex refresh keeps a working system bwrap"

  local temp_home
  local fake_bin
  local tools_home
  local probe_log
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-codex-bwrap-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  fake_bin="$temp_home/bin"
  tools_home="$temp_home/tools"
  probe_log="$temp_home/codex-probe.log"
  make_fake_managed_codex "$temp_home" 0 0

  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" \
    AGENTCTL_TOOLS_HOME="$tools_home" \
    -- refresh
  assert_status 0
  [ "$(cat "$tools_home/codex/launcher/bwrap-mode")" = system ] || fail "Expected system bwrap mode"
  [ "$(readlink "$tools_home/bin/codex")" = "$tools_home/codex/launcher/codex" ] || fail "Expected refresh to install the managed launcher"
  assert_not_contains "using Codex bundled bwrap"

  run_capture env PATH="$fake_bin:/usr/bin:/bin" "$tools_home/bin/codex" direct-check 'argument with spaces'
  assert_status 0
  grep -Fxq "run:$fake_bin/bwrap:direct-check argument with spaces" "$probe_log" || fail "Expected direct Codex to retain system bwrap"
}

test_agent_sh_codex_refresh_selects_bundled_bwrap_and_warns() {
  begin_test "agent.sh Codex refresh selects bundled bwrap and warns when system bwrap fails"

  local temp_home
  local fake_bin
  local tools_home
  local resources_dir
  local resolved_resources_dir
  local probe_log
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-codex-bwrap-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  fake_bin="$temp_home/bin"
  tools_home="$temp_home/tools"
  resources_dir="$tools_home/codex/packages/standalone/current/codex-resources"
  probe_log="$temp_home/codex-probe.log"
  make_fake_managed_codex "$temp_home" 1 0
  resolved_resources_dir="$(CDPATH= cd -- "$resources_dir" && pwd -P)"

  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" \
    AGENTCTL_TOOLS_HOME="$tools_home" \
    -- refresh
  assert_status 0
  [ "$(cat "$tools_home/codex/launcher/bwrap-mode")" = bundled ] || fail "Expected bundled bwrap mode"
  assert_contains "system bwrap ($fake_bin/bwrap, bubblewrap system-test) cannot start the Codex sandbox"
  assert_contains "using Codex bundled bwrap at $resources_dir/bwrap"

  run_capture env PATH="$fake_bin:/usr/bin:/bin" "$tools_home/bin/codex" direct-check
  assert_status 0
  grep -Fxq "run:$resolved_resources_dir/bwrap:direct-check" "$probe_log" || fail "Expected direct Codex to prefer bundled bwrap"

  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" \
    AGENTCTL_TOOLS_HOME="$tools_home" \
    AGENTCTL_ALPINE_RELEASE_FILE="$temp_home/not-alpine" \
    AGENTCTL_RUN_MODE=online \
    -- run exec-check
  assert_status 0
  grep -Fq "run:$resolved_resources_dir/bwrap:--cd /workdir exec-check" "$probe_log" || fail "Expected agent.sh Codex launch to prefer bundled bwrap"

  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" \
    AGENTCTL_TOOLS_HOME="$tools_home" \
    -- refresh
  assert_status 0
  assert_contains "cannot start the Codex sandbox"
}

test_agent_sh_codex_refresh_fails_when_both_bwrap_probes_fail() {
  begin_test "agent.sh Codex refresh fails when system and bundled bwrap probes fail"

  local temp_home
  local fake_bin
  local tools_home
  local original_target
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-codex-bwrap-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  fake_bin="$temp_home/bin"
  tools_home="$temp_home/tools"
  make_fake_managed_codex "$temp_home" 1 1
  original_target="$(readlink "$tools_home/bin/codex")"

  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" \
    AGENTCTL_TOOLS_HOME="$tools_home" \
    -- refresh
  assert_status 1
  assert_contains "Codex sandbox failed with both the system and bundled bwrap"
  assert_contains "System bwrap probe stderr:"
  assert_contains "Bundled bwrap probe stderr:"
  [ "$(readlink "$tools_home/bin/codex")" = "$original_target" ] || fail "Expected failed probe to preserve the prior launcher"
  [ ! -e "$tools_home/codex/launcher/bwrap-mode" ] || fail "Did not expect failed probe to persist a mode"
}

test_agent_sh_codex_image_build_defers_blocked_bwrap_probe() {
  begin_test "agent.sh Codex image install defers a BuildKit-blocked bwrap probe"

  local temp_home
  local fake_bin
  local tools_home
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-codex-bwrap-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  fake_bin="$temp_home/bin"
  tools_home="$temp_home/tools"
  make_fake_managed_codex "$temp_home" 2 2

  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" \
    AGENTCTL_TOOLS_HOME="$tools_home" \
    AGENTCTL_CODEX_DEFER_BWRAP_PROBE=1 \
    -- refresh
  assert_status 0
  assert_contains "image build environment blocks user namespaces"
  [ "$(cat "$tools_home/codex/launcher/bwrap-mode")" = pending ] || fail "Expected deferred bwrap mode"
  [ "$(readlink "$tools_home/bin/codex")" = "$tools_home/codex/launcher/codex" ] || fail "Expected deferred probe to install the managed launcher"

  printf '%s\n' 1 >"$temp_home/system-bwrap.status"
  printf '%s\n' 0 >"$temp_home/bundled-bwrap.status"
  run_capture env -i \
    HOME="$temp_home/home" \
    PATH="$fake_bin:/usr/bin:/bin" \
    AGENTCTL_TOOLS_HOME="$tools_home" \
    AGENTCTL_AGENT_SH_PATH="$TEST_ROOT/agent.sh" \
    AGENTCTL_RUNTIME_REGISTRY_DIR="$TEST_ROOT/runtimes.d" \
    AGENTCTL_RUNTIME_ADAPTER_DIR="$TEST_ROOT/runtimes" \
    AGENTCTL_FEATURE_REGISTRY_DIR="$TEST_ROOT/features.d" \
    AGENTCTL_FEATURE_ADAPTER_DIR="$TEST_ROOT/features" \
    "$tools_home/bin/codex" first-launch
  assert_status 0
  assert_contains "using Codex bundled bwrap"
  [ "$(cat "$tools_home/codex/launcher/bwrap-mode")" = bundled ] || fail "Expected first launch to resolve deferred bundled mode"
}

test_agent_sh_codex_updates_reprobe_and_disable_bundled_bwrap() {
  begin_test "agent.sh managed and direct Codex updates re-probe bwrap compatibility"

  local temp_home
  local fake_bin
  local tools_home
  local probe_log
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-codex-bwrap-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  fake_bin="$temp_home/bin"
  tools_home="$temp_home/tools"
  probe_log="$temp_home/codex-probe.log"
  make_fake_managed_codex "$temp_home" 1 0

  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" \
    AGENTCTL_TOOLS_HOME="$tools_home" \
    -- refresh
  assert_status 0
  [ "$(cat "$tools_home/codex/launcher/bwrap-mode")" = bundled ] || fail "Expected initial bundled mode"

  printf '%s\n' 0 >"$temp_home/system-bwrap.status"
  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" \
    AGENTCTL_TOOLS_HOME="$tools_home" \
    -- runtime update codex
  assert_status 0
  [ "$(cat "$tools_home/codex/launcher/bwrap-mode")" = system ] || fail "Expected managed update to disable bundled mode"
  grep -Fxq "update:CODEX_HOME=$tools_home/codex:CODEX_INSTALL_DIR=$tools_home/codex/bin" "$probe_log" || fail "Expected managed update to use private installer paths"

  printf '%s\n' 1 >"$temp_home/system-bwrap.status"
  run_capture env -i \
    HOME="$temp_home/home" \
    PATH="$fake_bin:/usr/bin:/bin" \
    AGENTCTL_TOOLS_HOME="$tools_home" \
    AGENTCTL_AGENT_SH_PATH="$TEST_ROOT/agent.sh" \
    AGENTCTL_RUNTIME_REGISTRY_DIR="$TEST_ROOT/runtimes.d" \
    AGENTCTL_RUNTIME_ADAPTER_DIR="$TEST_ROOT/runtimes" \
    AGENTCTL_FEATURE_REGISTRY_DIR="$TEST_ROOT/features.d" \
    AGENTCTL_FEATURE_ADAPTER_DIR="$TEST_ROOT/features" \
    "$tools_home/bin/codex" update
  assert_status 0
  assert_contains "cannot start the Codex sandbox"
  [ "$(cat "$tools_home/codex/launcher/bwrap-mode")" = bundled ] || fail "Expected direct update to re-enable bundled mode"
}

test_agent_sh_opencode_runtime_install_uses_npm_prefix() {
  begin_test "agent.sh opencode runtime install uses npm prefix and links launcher"

  local temp_home
  local fake_bin
  local tools_home
  local install_log
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  fake_bin="$temp_home/bin"
  tools_home="$temp_home/tools"
  install_log="$temp_home/install.log"
  mkdir -p "$fake_bin"

  cat >"$fake_bin/npm" <<EOF
#!/bin/sh
printf 'npm %s\n' "\$*" >>"$install_log"
prefix=""
while [ "\$#" -gt 0 ]; do
  if [ "\$1" = "--prefix" ]; then
    prefix="\$2"
    shift 2
    continue
  fi
  shift
done
mkdir -p "\$prefix/node_modules/.bin"
cat >"\$prefix/node_modules/.bin/opencode" <<'SCRIPT'
#!/bin/sh
exit 0
SCRIPT
chmod +x "\$prefix/node_modules/.bin/opencode"
EOF
  chmod +x "$fake_bin/npm"

  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" \
    AGENTCTL_TOOLS_HOME="$tools_home" \
    -- runtime install opencode
  assert_status 0
  grep -Fq "npm install --prefix $tools_home/opencode opencode-ai@latest" "$install_log" || fail "Expected OpenCode install to use npm prefix under tool home"
  [ -L "$tools_home/bin/opencode" ] || fail "Expected OpenCode launcher symlink in tool bin"
  [ "$(readlink "$tools_home/bin/opencode")" = "$tools_home/opencode/node_modules/.bin/opencode" ] || fail "Expected OpenCode launcher to point at tool home"

  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" \
    AGENTCTL_TOOLS_HOME="$tools_home" \
    -- preferred get
  assert_status 0
  assert_contains "opencode"
}

test_agent_sh_opencode_runtime_update_uses_npm_prefix() {
  begin_test "agent.sh opencode runtime update reinstalls with npm prefix"

  local temp_home
  local fake_bin
  local tools_home
  local install_log
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  fake_bin="$temp_home/bin"
  tools_home="$temp_home/tools"
  install_log="$temp_home/install.log"
  mkdir -p "$fake_bin" "$tools_home/opencode/node_modules/.bin"
  printf '#!/bin/sh\nexit 0\n' >"$tools_home/opencode/node_modules/.bin/opencode"
  chmod +x "$tools_home/opencode/node_modules/.bin/opencode"
  ln -s "$tools_home/opencode/node_modules/.bin/opencode" "$tools_home/bin/opencode" 2>/dev/null || {
    mkdir -p "$tools_home/bin"
    ln -s "$tools_home/opencode/node_modules/.bin/opencode" "$tools_home/bin/opencode"
  }

  cat >"$fake_bin/npm" <<EOF
#!/bin/sh
printf 'npm %s\n' "\$*" >>"$install_log"
exit 0
EOF
  chmod +x "$fake_bin/npm"

  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" \
    AGENTCTL_TOOLS_HOME="$tools_home" \
    -- runtime update opencode
  assert_status 0
  grep -Fq "npm install --prefix $tools_home/opencode opencode-ai@latest" "$install_log" || fail "Expected OpenCode update to use npm prefix under tool home"
}

test_agent_sh_qwen_runtime_install_uses_npm_prefix() {
  begin_test "agent.sh qwen runtime install uses npm prefix and links launcher"

  local temp_home
  local fake_bin
  local tools_home
  local install_log
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  fake_bin="$temp_home/bin"
  tools_home="$temp_home/tools"
  install_log="$temp_home/install.log"
  mkdir -p "$fake_bin"

  cat >"$fake_bin/node" <<'EOF'
#!/bin/sh
case "$1" in
  -p) printf '%s\n' 24.16.0 ;;
  -e) exit 0 ;;
  *) exit 0 ;;
esac
EOF
  cat >"$fake_bin/npm" <<EOF
#!/bin/sh
printf 'npm %s\n' "\$*" >>"$install_log"
prefix=""
while [ "\$#" -gt 0 ]; do
  if [ "\$1" = "--prefix" ]; then
    prefix="\$2"
    shift 2
    continue
  fi
  shift
done
mkdir -p "\$prefix/node_modules/.bin"
cat >"\$prefix/node_modules/.bin/qwen" <<'SCRIPT'
#!/bin/sh
exit 0
SCRIPT
chmod +x "\$prefix/node_modules/.bin/qwen"
EOF
  chmod +x "$fake_bin/node" "$fake_bin/npm"

  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" \
    AGENTCTL_TOOLS_HOME="$tools_home" \
    -- runtime install qwen
  assert_status 0
  grep -Fq "npm install --prefix $tools_home/qwen @qwen-code/qwen-code@latest" "$install_log" || fail "Expected Qwen install to use npm prefix under tool home"
  [ -L "$tools_home/bin/qwen" ] || fail "Expected Qwen launcher symlink in tool bin"
  [ "$(readlink "$tools_home/bin/qwen")" = "$tools_home/qwen/node_modules/.bin/qwen" ] || fail "Expected Qwen launcher to point at tool home"
}

test_agent_sh_pi_runtime_install_uses_npm_prefix() {
  begin_test "agent.sh pi runtime install uses npm prefix and links launcher"

  local temp_home
  local fake_bin
  local tools_home
  local install_log
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  fake_bin="$temp_home/bin"
  tools_home="$temp_home/tools"
  install_log="$temp_home/install.log"
  mkdir -p "$fake_bin"

  cat >"$fake_bin/node" <<'EOF'
#!/bin/sh
case "$1" in
  -p) printf '%s\n' 24.16.0 ;;
  -e) exit 0 ;;
  *) exit 0 ;;
esac
EOF
  cat >"$fake_bin/npm" <<EOF
#!/bin/sh
printf 'npm %s\n' "\$*" >>"$install_log"
prefix=""
while [ "\$#" -gt 0 ]; do
  if [ "\$1" = "--prefix" ]; then
    prefix="\$2"
    shift 2
    continue
  fi
  shift
done
mkdir -p "\$prefix/node_modules/.bin"
cat >"\$prefix/node_modules/.bin/pi" <<'SCRIPT'
#!/bin/sh
exit 0
SCRIPT
chmod +x "\$prefix/node_modules/.bin/pi"
EOF
  chmod +x "$fake_bin/node" "$fake_bin/npm"

  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" \
    AGENTCTL_TOOLS_HOME="$tools_home" \
    -- runtime install pi
  assert_status 0
  grep -Fq "npm install --prefix $tools_home/pi @earendil-works/pi-coding-agent@latest" "$install_log" || fail "Expected Pi install to use npm prefix under tool home"
  [ -L "$tools_home/bin/pi" ] || fail "Expected Pi launcher symlink in tool bin"
  [ "$(readlink "$tools_home/bin/pi")" = "$tools_home/pi/node_modules/.bin/pi" ] || fail "Expected Pi launcher to point at tool home"
}

test_agent_sh_qwen_runtime_install_rejects_old_node() {
  begin_test "agent.sh qwen runtime install rejects old Node.js"

  local temp_home
  local fake_bin
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  fake_bin="$temp_home/bin"
  mkdir -p "$fake_bin"

  cat >"$fake_bin/node" <<'EOF'
#!/bin/sh
case "$1" in
  -p) printf '%s\n' 21.9.0 ;;
  -e) exit 1 ;;
  *) exit 0 ;;
esac
EOF
  chmod +x "$fake_bin/node"

  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" \
    -- runtime install qwen
  assert_status 1
  assert_contains "Qwen Code requires Node.js >= 22.0.0; found 21.9.0"
}

test_agent_sh_pi_runtime_install_rejects_old_node() {
  begin_test "agent.sh pi runtime install rejects old Node.js"

  local temp_home
  local fake_bin
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  fake_bin="$temp_home/bin"
  mkdir -p "$fake_bin"

  cat >"$fake_bin/node" <<'EOF'
#!/bin/sh
case "$1" in
  -p) printf '%s\n' 22.18.0 ;;
  -e) exit 1 ;;
  *) exit 0 ;;
esac
EOF
  chmod +x "$fake_bin/node"

  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" \
    -- runtime install pi
  assert_status 1
  assert_contains "Pi requires Node.js >= 22.19.0; found 22.18.0"
}

test_agent_sh_qwen_runtime_update_uses_npm_prefix() {
  begin_test "agent.sh qwen runtime update reinstalls with npm prefix"

  local temp_home
  local fake_bin
  local tools_home
  local install_log
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  fake_bin="$temp_home/bin"
  tools_home="$temp_home/tools"
  install_log="$temp_home/install.log"
  mkdir -p "$fake_bin" "$tools_home/qwen/node_modules/.bin" "$tools_home/bin"
  printf '#!/bin/sh\nexit 0\n' >"$tools_home/qwen/node_modules/.bin/qwen"
  chmod +x "$tools_home/qwen/node_modules/.bin/qwen"
  ln -s "$tools_home/qwen/node_modules/.bin/qwen" "$tools_home/bin/qwen"

  cat >"$fake_bin/node" <<'EOF'
#!/bin/sh
case "$1" in
  -p) printf '%s\n' 24.16.0 ;;
  -e) exit 0 ;;
  *) exit 0 ;;
esac
EOF
  cat >"$fake_bin/npm" <<EOF
#!/bin/sh
printf 'npm %s\n' "\$*" >>"$install_log"
exit 0
EOF
  chmod +x "$fake_bin/node" "$fake_bin/npm"

  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" \
    AGENTCTL_TOOLS_HOME="$tools_home" \
    -- runtime update qwen
  assert_status 0
  grep -Fq "npm install --prefix $tools_home/qwen @qwen-code/qwen-code@latest" "$install_log" || fail "Expected Qwen update to use npm prefix under tool home"
}

test_agent_sh_pi_runtime_update_uses_npm_prefix() {
  begin_test "agent.sh pi runtime update reinstalls with npm prefix"

  local temp_home
  local fake_bin
  local tools_home
  local install_log
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  fake_bin="$temp_home/bin"
  tools_home="$temp_home/tools"
  install_log="$temp_home/install.log"
  mkdir -p "$fake_bin" "$tools_home/pi/node_modules/.bin" "$tools_home/bin"
  printf '#!/bin/sh\nexit 0\n' >"$tools_home/pi/node_modules/.bin/pi"
  chmod +x "$tools_home/pi/node_modules/.bin/pi"
  ln -s "$tools_home/pi/node_modules/.bin/pi" "$tools_home/bin/pi"

  cat >"$fake_bin/node" <<'EOF'
#!/bin/sh
case "$1" in
  -p) printf '%s\n' 24.16.0 ;;
  -e) exit 0 ;;
  *) exit 0 ;;
esac
EOF
  cat >"$fake_bin/npm" <<EOF
#!/bin/sh
printf 'npm %s\n' "\$*" >>"$install_log"
exit 0
EOF
  chmod +x "$fake_bin/node" "$fake_bin/npm"

  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" \
    AGENTCTL_TOOLS_HOME="$tools_home" \
    -- runtime update pi
  assert_status 0
  grep -Fq "npm install --prefix $tools_home/pi @earendil-works/pi-coding-agent@latest" "$install_log" || fail "Expected Pi update to use npm prefix under tool home"
}

test_agent_sh_claude_runtime_reset_config_restores_settings() {
  begin_test "agent.sh claude runtime reset-config restores settings"

  local temp_home
  local fake_bin
  local install_log
  local expected_owner
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  fake_bin="$temp_home/bin"
  install_log="$temp_home/install.log"
  expected_owner="$(id -u):$(id -g)"
  mkdir -p "$fake_bin"
  mkdir -p "$temp_home/home/.claude"
  printf '%s' '{"hasCompletedOnboarding":true}' >"$temp_home/home/.claude.json"

  cat >"$fake_bin/id" <<'EOF'
#!/bin/sh
if [ "$1" = "-u" ]; then
  printf '%s\n' 0
  exit 0
fi
exec /usr/bin/id "$@"
EOF
  chmod +x "$fake_bin/id"

  cat >"$fake_bin/chown" <<EOF
#!/bin/sh
printf 'chown %s\n' "\$*" >>"$install_log"
exit 0
EOF
  chmod +x "$fake_bin/chown"

  cat >"$temp_home/home/.claude/settings.json" <<'EOF'
{
  "env": {
    "USE_BUILTIN_RIPGREP": "1"
  },
  "mcpServers": {
    "custom": {
      "command": "custom-mcp"
    }
  }
}
EOF

  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" \
    -- runtime reset-config claude
  assert_status 0
  assert_contains "Warning: resetting Claude configuration will replace ~/.claude/settings.json"
  assert_contains "MCP servers"
  assert_contains "Existing Claude MCP configuration that reset-config will replace:"
  assert_contains '"command": "custom-mcp"'
  grep -Fq "chown -R $expected_owner $temp_home/home/.claude" "$install_log" || fail "Expected reset-config to hand .claude ownership back to the container user"
  grep -Fq "chown $expected_owner $temp_home/home/.claude.json" "$install_log" || fail "Expected reset-config to hand .claude.json ownership back to the container user"
  jq -er '.env.USE_BUILTIN_RIPGREP == "0"' "$temp_home/home/.claude/settings.json" >/dev/null || fail "Expected Claude settings reset to default ripgrep behavior"
}

test_agent_sh_codex_runtime_reset_config_warns_about_lost_configuration() {
  begin_test "agent.sh codex runtime reset-config warns about lost configuration"

  local temp_home
  local fake_bin
  local registry_dir
  local config_dir
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  fake_bin="$temp_home/bin"
  registry_dir="$temp_home/runtimes.d"
  config_dir="$temp_home/default-codex"
  mkdir -p "$fake_bin" "$registry_dir" "$config_dir" "$temp_home/home/.codex"

  cat >"$fake_bin/codex" <<'EOF'
#!/bin/sh
exit 0
EOF
  chmod +x "$fake_bin/codex"

  jq --arg config_dir "$config_dir" '.default_config_dir = $config_dir' \
    "$TEST_ROOT/runtimes.d/codex.json" >"$registry_dir/codex.json"

  cat >"$config_dir/config.toml" <<'EOF'
[model_providers.myollama]
name = "Ollama"
base_url = "http://192.168.64.1:11434/v1"
EOF
  cat >"$config_dir/gpt-oss.config.toml" <<'EOF'
model_provider = "myollama"
model = "gpt-oss:20b"
EOF
  printf '{"models":[]}\n' >"$config_dir/local_models.json"
  printf '# image defaults\n' >"$config_dir/image.md"

  cat >"$temp_home/home/.codex/config.toml" <<'EOF'
[mcp_servers.custom]
command = "custom-mcp"
EOF
  printf '{"models":[{"slug":"custom"}]}\n' >"$temp_home/home/.codex/local_models.json"
  printf '# custom agents\n' >"$temp_home/home/.codex/AGENTS.md"
  mkdir -p "$temp_home/home/.config/agentctl"
  printf '%s\n' '{"schema_version":2,"servers":[]}' >"$temp_home/home/.config/agentctl/codex-managed-mcp.json"

  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" \
    AGENTCTL_RUNTIME_REGISTRY_DIR="$registry_dir" \
    -- runtime reset-config codex
  assert_status 0
  assert_contains "Warning: resetting Codex configuration will replace ~/.codex/config.toml"
  assert_contains "custom profiles, MCP servers, providers, local model metadata, and runtime preference"
  assert_contains "Existing Codex MCP configuration that reset-config will replace:"
  assert_contains "[mcp_servers.custom]"
  assert_contains 'command = "custom-mcp"'
  grep -Fq '[model_providers.myollama]' "$temp_home/home/.codex/config.toml" || fail "Expected Codex config.toml to reset to image defaults"
  grep -Fq 'model = "gpt-oss:20b"' "$temp_home/home/.codex/gpt-oss.config.toml" || fail "Expected Codex profile config to reset to image defaults"
  jq -er '.models == []' "$temp_home/home/.codex/local_models.json" >/dev/null || fail "Expected Codex local_models.json to reset to image defaults"
  [ -L "$temp_home/home/.codex/AGENTS.md" ] || fail "Expected Codex AGENTS.md to reset to a symlink"
  [ "$(readlink "$temp_home/home/.codex/AGENTS.md")" = "/etc/agentctl/image.md" ] || fail "Expected Codex AGENTS.md to point at image defaults"
  [ ! -e "$temp_home/home/.config/agentctl/codex-managed-mcp.json" ] || fail "Expected reset-config to clear managed MCP ownership state"
}

test_agent_sh_opencode_runtime_reset_config_writes_ollama_config() {
  begin_test "agent.sh opencode runtime reset-config writes Ollama provider config"

  local temp_home
  local fake_bin
  local config_file
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  fake_bin="$temp_home/bin"
  config_file="$temp_home/home/.config/opencode/opencode.json"
  mkdir -p "$fake_bin" "$(dirname "$config_file")"
  printf '{"provider":{"custom":{}}}\n' >"$config_file"

  cat >"$fake_bin/curl" <<'EOF'
#!/bin/sh
case "$*" in
  *'/api/show'*) cat >/dev/null; printf '{}\n'; exit 0 ;;
  *) exit 0 ;;
esac
EOF
  chmod +x "$fake_bin/curl"
  cat >"$temp_home/proc-net-route" <<'EOF'
Iface   Destination Gateway     Flags RefCnt Use Metric Mask        MTU Window IRTT
eth0    00000000    0100A8C0    0003  0      0   0      00000000    0   0      0
EOF

  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" \
    AGENTCTL_OLLAMA_ROUTE_FILE="$temp_home/proc-net-route" \
    -- runtime reset-config opencode
  assert_status 0
  assert_contains "Warning: resetting OpenCode configuration will replace ~/.config/opencode/opencode.json"
  jq -er '.model == "ollama/gpt-oss:20b" and .provider.ollama.npm == "@ai-sdk/openai-compatible" and .provider.ollama.options.baseURL == "http://192.168.0.1:11434/v1" and .provider.ollama.options.apiKey == "ollama" and .provider.ollama.models["gpt-oss:20b"].name == "gpt-oss:20b (local)"' "$config_file" >/dev/null || fail "Expected OpenCode reset-config to write Ollama config"
}

test_agent_sh_qwen_runtime_reset_config_writes_ollama_config() {
  begin_test "agent.sh qwen runtime reset-config writes Ollama provider config"

  local temp_home
  local fake_bin
  local settings_file
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  fake_bin="$temp_home/bin"
  settings_file="$temp_home/home/.qwen/settings.json"
  mkdir -p "$fake_bin" "$(dirname "$settings_file")"
  printf '{"model":{"name":"custom"}}\n' >"$settings_file"

  cat >"$fake_bin/curl" <<'EOF'
#!/bin/sh
case "$*" in
  *'/api/show'*) cat >/dev/null; printf '{}\n'; exit 0 ;;
  *) exit 0 ;;
esac
EOF
  chmod +x "$fake_bin/curl"
  cat >"$temp_home/proc-net-route" <<'EOF'
Iface   Destination Gateway     Flags RefCnt Use Metric Mask        MTU Window IRTT
eth0    00000000    0100A8C0    0003  0      0   0      00000000    0   0      0
EOF

  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" \
    AGENTCTL_OLLAMA_ROUTE_FILE="$temp_home/proc-net-route" \
    -- runtime reset-config qwen
  assert_status 0
  assert_contains "Warning: resetting Qwen Code configuration will replace ~/.qwen/settings.json"
  jq -er '.model.name == "gpt-oss:20b" and .security.auth.selectedType == "openai" and .env.OLLAMA_API_KEY == "ollama" and .modelProviders.openai.protocol == "openai" and .modelProviders.openai.models[0].id == "gpt-oss:20b" and .modelProviders.openai.models[0].baseUrl == "http://192.168.0.1:11434/v1" and .modelProviders.openai.models[0].envKey == "OLLAMA_API_KEY" and .telemetry.enabled == false and .privacy.usageStatisticsEnabled == false' "$settings_file" >/dev/null || fail "Expected Qwen reset-config to write Ollama config"
}

test_agent_sh_pi_runtime_reset_config_writes_ollama_config() {
  begin_test "agent.sh pi runtime reset-config writes Ollama provider config"

  local temp_home
  local fake_bin
  local models_file
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  fake_bin="$temp_home/bin"
  models_file="$temp_home/home/.pi/agent/models.json"
  mkdir -p "$fake_bin" "$(dirname "$models_file")"
  printf '{"providers":{"custom":{}}}\n' >"$models_file"

  cat >"$fake_bin/curl" <<'EOF'
#!/bin/sh
case "$*" in
  *'/api/show'*) cat >/dev/null; printf '{}\n'; exit 0 ;;
  *) exit 0 ;;
esac
EOF
  chmod +x "$fake_bin/curl"
  cat >"$temp_home/proc-net-route" <<'EOF'
Iface   Destination Gateway     Flags RefCnt Use Metric Mask        MTU Window IRTT
eth0    00000000    0100A8C0    0003  0      0   0      00000000    0   0      0
EOF

  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" \
    AGENTCTL_OLLAMA_ROUTE_FILE="$temp_home/proc-net-route" \
    -- runtime reset-config pi
  assert_status 0
  assert_contains "Warning: resetting Pi configuration will replace ~/.pi/agent/models.json"
  jq -er '.providers.ollama.baseUrl == "http://192.168.0.1:11434/v1" and .providers.ollama.api == "openai-completions" and .providers.ollama.apiKey == "ollama" and .providers.ollama.compat.supportsDeveloperRole == false and .providers.ollama.models[0].id == "gpt-oss:20b" and .providers.ollama.models[0].name == "gpt-oss:20b (local Ollama)"' "$models_file" >/dev/null || fail "Expected Pi reset-config to write Ollama config"
}

test_agent_sh_codex_run_defaults_to_workdir_cd() {
  begin_test "agent.sh codex run injects Alpine daemon mode and --cd /workdir by default"

  local temp_home
  local alpine_release_file
  local fake_bin
  local run_log
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  alpine_release_file="$temp_home/alpine-release"
  fake_bin="$temp_home/bin"
  run_log="$temp_home/codex-run.log"
  mkdir -p "$fake_bin"
  : >"$alpine_release_file"

  cat >"$fake_bin/codex" <<EOF
#!/bin/sh
printf 'CODEX_HOME=%s\nARGS=%s\nCWD=%s\n' "\$CODEX_HOME" "\$*" "\$(pwd -P)" >"$run_log"
exit 0
EOF
  chmod +x "$fake_bin/codex"

  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" \
    AGENTCTL_ALPINE_RELEASE_FILE="$alpine_release_file" \
    AGENTCTL_RUN_MODE=online \
    -- run
  assert_status 0
  grep -Fxq "CODEX_HOME=$temp_home/home/.codex" "$run_log" || fail "Expected codex run to use user CODEX_HOME"
  grep -Fxq -- 'ARGS=--cd /workdir --no-daemon' "$run_log" || fail "Expected Alpine Codex run to disable the native daemon and include --cd /workdir"
  assert_contains "Codex native background daemon is incompatible with Alpine"

  mkdir "$temp_home/project dir"
  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" \
    AGENTCTL_ALPINE_RELEASE_FILE="$alpine_release_file" \
    AGENTCTL_RUN_MODE=online \
    -- run --project-cwd "$temp_home/project dir"
  assert_status 0
  grep -Fxq "CWD=$(CDPATH= cd -- "$temp_home/project dir" && pwd -P)" "$run_log" \
    || fail "Expected Codex to start in the mapped project directory"
  grep -Fxq -- 'ARGS=-c tui.resume_cwd="session" --no-daemon' "$run_log" \
    || fail "Expected Codex to resume in each session's directory"
}

test_agent_sh_codex_run_repairs_broken_bundled_rg() {
  begin_test "agent.sh codex run repairs broken bundled ripgrep"

  local temp_home
  local fake_bin
  local tools_home
  local run_log
  local bundled_rg
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  fake_bin="$temp_home/bin"
  tools_home="$temp_home/tools"
  run_log="$temp_home/codex-run.log"
  bundled_rg="$tools_home/codex/packages/standalone/current/codex-path/rg"
  mkdir -p "$fake_bin" "$(dirname "$bundled_rg")"

  cat >"$fake_bin/codex" <<EOF
#!/bin/sh
printf 'CODEX_HOME=%s\nARGS=%s\n' "\$CODEX_HOME" "\$*" >"$run_log"
exit 0
EOF
  chmod +x "$fake_bin/codex"

  cat >"$fake_bin/rg" <<'EOF'
#!/bin/sh
case "$1" in
  --version) printf '%s\n' 'ripgrep 15.1.0'; exit 0 ;;
esac
exit 0
EOF
  chmod +x "$fake_bin/rg"

  cat >"$bundled_rg" <<'EOF'
#!/bin/sh
exit 127
EOF
  chmod +x "$bundled_rg"

  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" \
    AGENTCTL_TOOLS_HOME="$tools_home" \
    AGENTCTL_RUN_MODE=online \
    -- run
  assert_status 0
  [ -f "$bundled_rg" ] || fail "Expected broken bundled rg to be replaced with a regular file"
  [ ! -L "$bundled_rg" ] || fail "Expected repaired bundled rg to remain inside the Codex package"
  "$bundled_rg" --version >/dev/null 2>&1 || fail "Expected repaired bundled rg to execute"
  grep -Fxq "CODEX_HOME=$temp_home/home/.codex" "$run_log" || fail "Expected codex run to continue after rg repair"
  assert_contains "Repaired Codex bundled ripgrep from system executable:"
}

test_agent_sh_codex_run_replaces_working_bundled_rg_symlink() {
  begin_test "agent.sh Codex run replaces a working external bundled ripgrep symlink"

  local temp_home
  local fake_bin
  local tools_home
  local run_log
  local bundled_rg
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  fake_bin="$temp_home/bin"
  tools_home="$temp_home/tools"
  run_log="$temp_home/codex-run.log"
  bundled_rg="$tools_home/codex/packages/standalone/current/codex-path/rg"
  mkdir -p "$fake_bin" "$(dirname "$bundled_rg")"

  cat >"$fake_bin/codex" <<EOF
#!/bin/sh
printf 'CODEX_HOME=%s\nARGS=%s\n' "\$CODEX_HOME" "\$*" >"$run_log"
exit 0
EOF
  chmod +x "$fake_bin/codex"

  cat >"$fake_bin/rg" <<'EOF'
#!/bin/sh
case "$1" in
  --version) printf '%s\n' 'ripgrep 15.1.0'; exit 0 ;;
esac
exit 0
EOF
  chmod +x "$fake_bin/rg"
  ln -s "$fake_bin/rg" "$bundled_rg"

  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" \
    AGENTCTL_TOOLS_HOME="$tools_home" \
    AGENTCTL_RUN_MODE=online \
    -- run
  assert_status 0
  [ -f "$bundled_rg" ] || fail "Expected repaired bundled rg to be a regular file"
  [ ! -L "$bundled_rg" ] || fail "Expected the external bundled rg symlink to be replaced"
  "$bundled_rg" --version >/dev/null 2>&1 || fail "Expected migrated bundled rg to execute"
  grep -Fxq "CODEX_HOME=$temp_home/home/.codex" "$run_log" || fail "Expected Codex run to continue after rg symlink migration"
  assert_contains "Repaired Codex bundled ripgrep from system executable:"
}

test_agent_sh_codex_run_uses_running_shared_app_server_on_alpine() {
  begin_test "agent.sh Codex run preserves a running shared App Server on Alpine"

  local temp_home
  local alpine_release_file
  local fake_bin
  local run_log
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  alpine_release_file="$temp_home/alpine-release"
  fake_bin="$temp_home/bin"
  run_log="$temp_home/codex-run.log"
  mkdir -p "$fake_bin"
  : >"$alpine_release_file"

  cat >"$fake_bin/codex" <<EOF
#!/bin/sh
if [ "\$*" = "app-server daemon version" ]; then
  printf '%s\n' '{"status":"running"}'
  exit 0
fi
printf '%s\n' "\$*" >"$run_log"
exit 0
EOF
  chmod +x "$fake_bin/codex"

  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" \
    AGENTCTL_ALPINE_RELEASE_FILE="$alpine_release_file" \
    AGENTCTL_RUN_MODE=online \
    -- run
  assert_status 0
  grep -Fq -- '--cd /workdir' "$run_log" || fail "Expected Codex run to include --cd /workdir"
  if grep -Fq -- '--no-daemon' "$run_log"; then
    fail "Did not expect Codex to bypass a running shared App Server"
  fi
  assert_not_contains "Codex native background daemon is incompatible with Alpine"
}

test_agent_sh_codex_run_keeps_older_cli_compatible_on_alpine() {
  begin_test "agent.sh Codex run does not pass unsupported Alpine daemon option"

  local temp_home
  local alpine_release_file
  local fake_bin
  local run_log
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  alpine_release_file="$temp_home/alpine-release"
  fake_bin="$temp_home/bin"
  run_log="$temp_home/codex-run.log"
  mkdir -p "$fake_bin"
  : >"$alpine_release_file"

  cat >"$fake_bin/codex" <<EOF
#!/bin/sh
if [ "\$*" = "app-server daemon version" ] || [ "\$*" = "--no-daemon --version" ]; then
  exit 2
fi
printf '%s\n' "\$*" >"$run_log"
exit 0
EOF
  chmod +x "$fake_bin/codex"

  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" \
    AGENTCTL_ALPINE_RELEASE_FILE="$alpine_release_file" \
    AGENTCTL_RUN_MODE=online \
    -- run
  assert_status 0
  grep -Fq -- '--cd /workdir' "$run_log" || fail "Expected Codex run to include --cd /workdir"
  if grep -Fq -- '--no-daemon' "$run_log"; then
    fail "Did not expect an unsupported --no-daemon option"
  fi
  assert_not_contains "Codex native background daemon is incompatible with Alpine"
}

test_agent_sh_codex_run_uses_runtime_profile_config() {
  begin_test "agent.sh codex run maps runtime config profile to --profile"

  local temp_home
  local fake_bin
  local run_log
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  fake_bin="$temp_home/bin"
  run_log="$temp_home/codex-run.log"
  mkdir -p "$fake_bin"

  cat >"$fake_bin/codex" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >"$run_log"
exit 0
EOF
  chmod +x "$fake_bin/codex"

  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" \
    AGENTCTL_RUNTIME_CONFIG_JSON='{"profile":"gemma"}' \
    AGENTCTL_RUN_MODE=online \
    -- run
  assert_status 0
  grep -Fq -- '--profile gemma' "$run_log" || fail "Expected codex run to include --profile gemma"
  grep -Fq -- '--cd /workdir' "$run_log" || fail "Expected codex run to include --cd /workdir"
}

test_agent_sh_accepts_explicit_empty_runtime_config_json() {
  begin_test "agent.sh accepts explicit empty runtime config JSON"

  local temp_home
  local fake_bin
  local run_log
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  fake_bin="$temp_home/bin"
  run_log="$temp_home/codex-run.log"
  mkdir -p "$fake_bin"

  cat >"$fake_bin/codex" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >"$run_log"
exit 0
EOF
  chmod +x "$fake_bin/codex"

  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" \
    AGENTCTL_RUNTIME_CONFIG_JSON='{}' \
    AGENTCTL_RUN_MODE=online \
    -- run
  assert_status 0
  grep -Fq -- '--cd /workdir' "$run_log" || fail "Expected codex run to include --cd /workdir"
}

test_agent_sh_codex_run_uses_model_override() {
  begin_test "agent.sh codex run maps the model override to -m"

  local temp_home
  local fake_bin
  local run_log
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  fake_bin="$temp_home/bin"
  run_log="$temp_home/codex-run.log"
  mkdir -p "$fake_bin"

  cat >"$fake_bin/codex" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >"$run_log"
exit 0
EOF
  chmod +x "$fake_bin/codex"

  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" \
    AGENTCTL_MODEL_OVERRIDE="qwen3:14b" \
    AGENTCTL_RUN_MODE=online \
    -- run
  assert_status 0
  grep -Fq -- '-m qwen3:14b' "$run_log" || fail "Expected codex run to include -m qwen3:14b"
  grep -Fq -- '--cd /workdir' "$run_log" || fail "Expected codex run to keep --cd /workdir"
}

test_agent_sh_codex_online_run_skips_catalog_update() {
  begin_test "agent.sh codex online run skips local catalog update"

  local temp_home
  local fake_bin
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  fake_bin="$temp_home/bin"
  mkdir -p "$fake_bin" "$temp_home/home/.codex"

  cat >"$fake_bin/codex" <<'EOF'
#!/bin/sh
exit 0
EOF
  chmod +x "$fake_bin/codex"
  cat >"$temp_home/home/.codex/config.toml" <<'EOF'
[model_providers.myollama]
name = "Ollama"
base_url = "http://old-host:11434/v1"

[profiles.gpt-oss]
model_provider = "myollama"
model = "gpt-oss:20b"
EOF

  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" \
    AGENTCTL_RUN_MODE=online \
    -- run
  assert_status 0
  [ ! -e "$temp_home/home/.codex/local_models.json" ] || fail "Did not expect online run to create local model catalog"
  grep -Fq 'base_url = "http://old-host:11434/v1"' "$temp_home/home/.codex/config.toml" || fail "Did not expect online run to update Codex local provider URL"
}

test_agent_sh_codex_local_run_updates_config_and_catalog() {
  begin_test "agent.sh codex local run updates Ollama config and model catalog"

  local temp_home
  local fake_bin
  local run_log
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  fake_bin="$temp_home/bin"
  run_log="$temp_home/codex-run.log"
  mkdir -p "$fake_bin" "$temp_home/home/.codex"

  cat >"$fake_bin/codex" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >"$run_log"
exit 0
EOF
  chmod +x "$fake_bin/codex"

  cat >"$fake_bin/curl" <<'EOF'
#!/bin/sh
case "$*" in
  *'/api/version'*)
    printf '{"version":"0.0.0"}\n'
    exit 0
    ;;
  *'/api/show'*)
    cat >/dev/null
    cat <<'JSON'
{
  "system": "local instructions",
  "capabilities": ["vision", "thinking"],
  "details": {"format": "gguf"},
  "model_info": {
    "llama.context_length": 4096,
    "qwen3.context_length": 8192
  },
  "parameters": "temperature 0.1\nnum_ctx 32768\n"
}
JSON
    exit 0
    ;;
esac
exit 1
EOF
  chmod +x "$fake_bin/curl"

  cat >"$temp_home/proc-net-route" <<'EOF'
Iface   Destination Gateway     Flags RefCnt Use Metric Mask        MTU Window IRTT
eth0    00000000    0100A8C0    0003  0      0   0      00000000    0   0      0
EOF

  cat >"$temp_home/home/.codex/config.toml" <<'EOF'
[model_providers.myollama]
name = "Ollama"
base_url = "http://old-host:11434/v1"
wire_api = "responses"

[profiles.gpt-oss]
model_provider = "myollama"
model = "gpt-oss:20b"
model_context_window = 131072
EOF

  cat >"$temp_home/home/.codex/gpt-oss.config.toml" <<'EOF'
model_provider = "myollama"
model = "gpt-oss:20b"
model_context_window = 131072
custom_setting = "preserved"
EOF

  cat >"$temp_home/home/.codex/local_models.json" <<'EOF'
{
  "models": [
    {
      "slug": "other:model",
      "unknown": "preserved"
    }
  ]
}
EOF

  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" \
    AGENTCTL_OLLAMA_ROUTE_FILE="$temp_home/proc-net-route" \
    -- run
  assert_status 0
  assert_contains "added model metadata: gpt-oss:20b"
  grep -Fq 'base_url = "http://192.168.0.1:11434/v1"' "$temp_home/home/.codex/config.toml" || fail "Expected Codex myollama base_url to be updated"
  grep -Fq 'wire_api = "responses"' "$temp_home/home/.codex/config.toml" || fail "Expected Codex config fields outside base_url to be preserved"
  jq -er '
    (.models | length) == 2 and
    (.models[] | select(.slug == "other:model").unknown == "preserved") and
    (.models[] | select(.slug == "gpt-oss:20b")
      | .display_name == "gpt-oss:20b"
      and .context_window == 8192
      and .shell_type == "unified_exec"
      and .base_instructions == "local instructions"
      and .input_modalities == ["text", "image"]
      and .supports_reasoning_summaries == true
      and (has("reasoning_summary_format") | not)
      and .default_reasoning_summary == "auto"
      and (.supported_reasoning_levels | length) == 0
      and (has("default_reasoning_level") | not))
  ' "$temp_home/home/.codex/local_models.json" >/dev/null || fail "Expected Codex model catalog metadata to be generated"
  grep -Fq 'model_context_window = 131072' "$temp_home/home/.codex/config.toml" || fail "Expected root config override to be preserved"
  if grep -Fq 'model_context_window = 131072' "$temp_home/home/.codex/gpt-oss.config.toml"; then
    fail "Expected local launch to remove the bundled profile context override"
  fi
  grep -Fq 'custom_setting = "preserved"' "$temp_home/home/.codex/gpt-oss.config.toml" || fail "Expected unrelated profile settings to be preserved"
  grep -Fq -- '--profile gpt-oss --cd /workdir' "$run_log" || fail "Expected codex run to launch after local metadata update"
}

test_agent_sh_codex_ollama_thinking_metadata() {
  begin_test "Codex catalog uses Ollama thinking values and defaults"

  local temp_dir show_file entry_file
  temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-thinking.XXXXXX")"
  register_dir_cleanup "$temp_dir"
  show_file="$temp_dir/show.json"
  entry_file="$temp_dir/entry.json"
  . "$TEST_ROOT/runtimes/codex.sh"

  cat >"$show_file" <<'EOF'
{"capabilities":["thinking"],"thinking":{"values":["minimal","low","turbo"],"default":"turbo"},"details":{"format":"gguf"},"model_info":{"llama.context_length":8192},"parameters":"num_ctx 4096\n"}
EOF
  codex_build_model_entry test:model "$show_file" "$entry_file"
  jq -e '
    .context_window == 4096 and
    [.supported_reasoning_levels[].effort] == ["minimal", "low", "turbo"] and
    .default_reasoning_level == "turbo" and
    .supports_reasoning_summaries == true
  ' "$entry_file" >/dev/null || fail "Expected named Ollama efforts, default, and smaller configured context"

  mkdir -p "$temp_dir/home/.codex"
  cat >"$temp_dir/home/.codex/local_models.json" <<'EOF'
{"models":[{"slug":"test:model","supported_reasoning_levels":[{"effort":"medium","description":"old"}],"default_reasoning_level":"medium","custom":"preserved"}]}
EOF
  HOME="$temp_dir/home" codex_upsert_model_catalog test:model "$entry_file" "$temp_dir"
  jq -e '
    .models[0].custom == "preserved" and
    [.models[0].supported_reasoning_levels[].effort] == ["minimal", "low", "turbo"] and
    .models[0].default_reasoning_level == "turbo"
  ' "$temp_dir/home/.codex/local_models.json" >/dev/null || fail "Expected stale reasoning levels to be replaced without dropping custom catalog fields"

  cat >"$show_file" <<'EOF'
{"capabilities":["thinking"],"thinking":{"values":[false,true],"default":true},"details":{"format":"gguf"},"model_info":{"llama.context_length":8192}}
EOF
  codex_build_model_entry test:model "$show_file" "$entry_file"
  jq -e '
    [.supported_reasoning_levels[].effort] == ["none", "high"] and
    .default_reasoning_level == "high" and
    .supports_reasoning_summaries == true
  ' "$entry_file" >/dev/null || fail "Expected boolean thinking controls to map to none and high"

  cat >"$show_file" <<'EOF'
{"capabilities":["thinking"],"thinking":{"values":[false,true],"default":false},"details":{"format":"safetensors"},"model_info":{"apertus1p5.context_length":262144}}
EOF
  codex_build_model_entry test:model "$show_file" "$entry_file"
  jq -e '
    .context_window == 262144 and
    [.supported_reasoning_levels[].effort] == ["none", "high"] and
    .default_reasoning_level == "none"
  ' "$entry_file" >/dev/null || fail "Expected Apertus boolean controls to default to no thinking"

  cat >"$show_file" <<'EOF'
{"capabilities":["thinking"],"thinking":{"values":[false],"default":false},"details":{"format":"gguf"},"model_info":{"llama.context_length":8192}}
EOF
  codex_build_model_entry test:model "$show_file" "$entry_file"
  jq -e '
    .supported_reasoning_levels == [] and
    .supports_reasoning_summaries == false and
    (has("default_reasoning_level") | not) and
    (has("default_reasoning_summary") | not)
  ' "$entry_file" >/dev/null || fail "Expected false-only metadata to disable reasoning controls"

  cat >"$show_file" <<'EOF'
{"capabilities":["thinking"],"thinking":{"values":[true,"high"],"default":true},"details":{"format":"gguf"},"model_info":{"llama.context_length":8192}}
EOF
  codex_build_model_entry test:model "$show_file" "$entry_file"
  jq -e '
    [.supported_reasoning_levels[].effort] == ["high"] and
    (has("default_reasoning_level") | not)
  ' "$entry_file" >/dev/null || fail "Expected ambiguous high mapping to omit the default"

  cat >"$show_file" <<'EOF'
{"capabilities":["thinking"],"thinking":null,"details":{"format":"safetensors"},"model_info":{"apertus1p5.context_length":262144}}
EOF
  codex_build_model_entry test:model "$show_file" "$entry_file"
  jq -e '
    .context_window == 262144 and
    .supported_reasoning_levels == [] and
    .supports_reasoning_summaries == true and
    (has("default_reasoning_level") | not)
  ' "$entry_file" >/dev/null || fail "Expected absent thinking metadata to avoid invented effort levels"

  cat >"$show_file" <<'EOF'
{"capabilities":[],"details":{"format":"gguf"},"parameters":"num_ctx 2048\n"}
EOF
  codex_build_model_entry test:model "$show_file" "$entry_file"
  jq -e '.context_window == 2048 and .supported_reasoning_levels == []' "$entry_file" >/dev/null || fail "Expected configured context when native length is unavailable"
}

test_agent_sh_codex_removes_bundled_context_overrides() {
  begin_test "Codex local profiles drop only the bundled context override"

  local temp_dir profile_dir
  temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-context.XXXXXX")"
  register_dir_cleanup "$temp_dir"
  profile_dir="$temp_dir/home/.codex"
  mkdir -p "$profile_dir"
  . "$TEST_ROOT/runtimes/codex.sh"

  printf 'model = "edited:model"\nmodel_context_window = 131072\n' >"$profile_dir/gpt-oss.config.toml"
  printf 'model_context_window = 65536\n' >"$profile_dir/qwen.config.toml"
  printf 'model_context_window = 131072\n' >"$profile_dir/gemma.config.toml"
  printf 'model_context_window = 131072\n' >"$profile_dir/custom.config.toml"
  HOME="$temp_dir/home" codex_remove_bundled_context_overrides

  grep -Fq 'model = "edited:model"' "$profile_dir/gpt-oss.config.toml" || fail "Expected edited profile contents to be preserved"
  if grep -Fq 'model_context_window' "$profile_dir/gpt-oss.config.toml" "$profile_dir/gemma.config.toml"; then
    fail "Expected bundled 131072 overrides to be removed"
  fi
  grep -Fq 'model_context_window = 65536' "$profile_dir/qwen.config.toml" || fail "Expected explicit alternate context override to be preserved"
  grep -Fq 'model_context_window = 131072' "$profile_dir/custom.config.toml" || fail "Expected custom profile override to be preserved"
}

test_agent_sh_codex_local_run_uses_ollama_host_env() {
  begin_test "agent.sh codex local run uses OLLAMA_HOST for Ollama config"

  local temp_home
  local fake_bin
  local url_log
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  fake_bin="$temp_home/bin"
  url_log="$temp_home/urls.log"
  mkdir -p "$fake_bin" "$temp_home/home/.codex"

  cat >"$fake_bin/codex" <<'EOF'
#!/bin/sh
exit 0
EOF
  chmod +x "$fake_bin/codex"

  cat >"$fake_bin/curl" <<EOF
#!/bin/sh
last=
for arg in "\$@"; do
  last="\$arg"
done
printf '%s\n' "\$last" >>"$url_log"
case "\$last" in
  http://192.168.64.1:11439/api/version)
    printf '{"version":"0.0.0"}\n'
    exit 0
    ;;
  http://192.168.64.1:11439/api/show)
    cat >/dev/null
    printf '{"system":"","capabilities":[],"details":{"format":"safetensors"},"model_info":{"llama.context_length":4096}}\n'
    exit 0
    ;;
esac
exit 1
EOF
  chmod +x "$fake_bin/curl"

  cat >"$temp_home/home/.codex/config.toml" <<'EOF'
[model_providers.myollama]
name = "Ollama"
base_url = "http://old-host:11434/v1"

[profiles.gpt-oss]
model_provider = "myollama"
model = "gpt-oss:20b"
EOF

  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" \
    OLLAMA_HOST="http://192.168.64.1:11439/" \
    -- run
  assert_status 0
  grep -Fq 'http://192.168.64.1:11439/api/version' "$url_log" || fail "Expected explicit Ollama host version probe"
  grep -Fq 'http://192.168.64.1:11439/api/show' "$url_log" || fail "Expected explicit Ollama host model probe"
  grep -Fq 'base_url = "http://192.168.64.1:11439/v1"' "$temp_home/home/.codex/config.toml" || fail "Expected Codex myollama base_url to use explicit Ollama host"
}

test_agent_sh_codex_local_run_config_ollama_host_overrides_env() {
  begin_test "agent.sh codex local run runtime config ollama_host overrides OLLAMA_HOST"

  local temp_home
  local fake_bin
  local url_log
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  fake_bin="$temp_home/bin"
  url_log="$temp_home/urls.log"
  mkdir -p "$fake_bin" "$temp_home/home/.codex"

  cat >"$fake_bin/codex" <<'EOF'
#!/bin/sh
exit 0
EOF
  chmod +x "$fake_bin/codex"

  cat >"$fake_bin/curl" <<EOF
#!/bin/sh
last=
for arg in "\$@"; do
  last="\$arg"
done
printf '%s\n' "\$last" >>"$url_log"
case "\$last" in
  http://192.168.64.1:11439/api/version)
    printf '{"version":"0.0.0"}\n'
    exit 0
    ;;
  http://192.168.64.1:11439/api/show)
    cat >/dev/null
    printf '{"system":"","capabilities":[],"details":{"format":"safetensors"},"model_info":{"llama.context_length":4096}}\n'
    exit 0
    ;;
  http://wrong-host:11434/*)
    exit 1
    ;;
esac
exit 1
EOF
  chmod +x "$fake_bin/curl"

  cat >"$temp_home/home/.codex/config.toml" <<'EOF'
[model_providers.myollama]
name = "Ollama"
base_url = "http://old-host:11434/v1"

[profiles.gpt-oss]
model_provider = "myollama"
model = "gpt-oss:20b"
EOF

  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" \
    OLLAMA_HOST="http://wrong-host:11434" \
    AGENTCTL_RUNTIME_CONFIG_JSON='{"ollama_host":"http://192.168.64.1:11439/"}' \
    -- run
  assert_status 0
  grep -Fq 'http://192.168.64.1:11439/api/version' "$url_log" || fail "Expected runtime config Ollama host version probe"
  if grep -Fq 'http://wrong-host:11434' "$url_log"; then
    fail "Did not expect OLLAMA_HOST to be used when runtime config ollama_host is set"
  fi
  grep -Fq 'base_url = "http://192.168.64.1:11439/v1"' "$temp_home/home/.codex/config.toml" || fail "Expected Codex myollama base_url to use runtime config Ollama host"
}

test_agent_sh_codex_local_run_reports_unreachable_ollama_host() {
  begin_test "agent.sh codex local run reports unreachable explicit Ollama host"

  local temp_home
  local fake_bin
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  fake_bin="$temp_home/bin"
  mkdir -p "$fake_bin" "$temp_home/home/.codex"

  cat >"$fake_bin/codex" <<'EOF'
#!/bin/sh
exit 0
EOF
  chmod +x "$fake_bin/codex"

  cat >"$fake_bin/curl" <<'EOF'
#!/bin/sh
exit 1
EOF
  chmod +x "$fake_bin/curl"

  cat >"$temp_home/home/.codex/config.toml" <<'EOF'
[model_providers.myollama]
name = "Ollama"
base_url = "http://old-host:11434/v1"

[profiles.gpt-oss]
model_provider = "myollama"
model = "gpt-oss:20b"
EOF

  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" \
    OLLAMA_HOST="http://192.168.64.1:11439" \
    -- run
  assert_status 1
  assert_contains "Configured Ollama host: http://192.168.64.1:11439/api/version"
  assert_contains "Use a URL reachable from inside the container"
}

test_agent_sh_codex_local_run_suggests_managed_ollama_listener() {
  begin_test "agent.sh local run suggests --start-ollama when the gateway is unreachable"

  local temp_home fake_bin route_file
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  fake_bin="$temp_home/bin"
  route_file="$temp_home/proc-net-route"
  mkdir -p "$fake_bin" "$temp_home/home/.codex"

  cat >"$fake_bin/codex" <<'EOF'
#!/bin/sh
exit 0
EOF
  chmod +x "$fake_bin/codex"
  cat >"$fake_bin/curl" <<'EOF'
#!/bin/sh
exit 1
EOF
  chmod +x "$fake_bin/curl"
  cat >"$route_file" <<'EOF'
Iface   Destination Gateway     Flags RefCnt Use Metric Mask        MTU Window IRTT
eth0    00000000    0100A8C0    0003  0      0   0      00000000    0   0      0
EOF
  cat >"$temp_home/home/.codex/config.toml" <<'EOF'
[model_providers.myollama]
name = "Ollama"
base_url = "http://old-host:11434/v1"

[profiles.gpt-oss]
model_provider = "myollama"
model = "gpt-oss:20b"
EOF

  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" \
    AGENTCTL_OLLAMA_ROUTE_FILE="$route_file" \
    -- run
  assert_status 1
  assert_contains "Detected host gateway: http://192.168.0.1:11434/api/version"
  assert_contains "agentctl run --start-ollama"
}

test_agent_sh_codex_local_metadata_status_uses_stderr() {
  begin_test "agent.sh codex local metadata status uses stderr"

  local temp_home
  local fake_bin
  local stdout_log
  local stderr_log
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  fake_bin="$temp_home/bin"
  stdout_log="$temp_home/stdout.log"
  stderr_log="$temp_home/stderr.log"
  mkdir -p "$fake_bin" "$temp_home/home/.codex"

  cat >"$fake_bin/codex" <<'EOF'
#!/bin/sh
printf '{"type":"turn.completed"}\n'
exit 0
EOF
  chmod +x "$fake_bin/codex"
  cat >"$fake_bin/curl" <<'EOF'
#!/bin/sh
case "$*" in
  *'/api/version'*) printf '{"version":"0.0.0"}\n'; exit 0 ;;
  *'/api/show'*)
    cat >/dev/null
    printf '{"system":"","capabilities":[],"details":{"format":"safetensors"},"model_info":{"llama.context_length":4096}}\n'
    exit 0
    ;;
esac
exit 1
EOF
  chmod +x "$fake_bin/curl"
  cat >"$temp_home/proc-net-route" <<'EOF'
Iface   Destination Gateway     Flags RefCnt Use Metric Mask        MTU Window IRTT
eth0    00000000    0100A8C0    0003  0      0   0      00000000    0   0      0
EOF
  cat >"$temp_home/home/.codex/config.toml" <<'EOF'
[model_providers.myollama]
name = "Ollama"

[profiles.gpt-oss]
model_provider = "myollama"
model = "gpt-oss:20b"
EOF

  env -i \
    "HOME=$temp_home/home" \
    "XDG_CONFIG_HOME=$temp_home/config" \
    "PATH=$fake_bin:/usr/bin:/bin" \
    "AGENTCTL_TOOLS_HOME=$temp_home/tools" \
    "AGENTCTL_RUNTIME_REGISTRY_DIR=$TEST_ROOT/runtimes.d" \
    "AGENTCTL_RUNTIME_ADAPTER_DIR=$TEST_ROOT/runtimes" \
    "AGENTCTL_FEATURE_REGISTRY_DIR=$TEST_ROOT/features.d" \
    "AGENTCTL_FEATURE_ADAPTER_DIR=$TEST_ROOT/features" \
    "AGENTCTL_CODEX_DEFAULT_CONFIG_DIR=$temp_home/defaults/codex" \
    "AGENTCTL_OLLAMA_ROUTE_FILE=$temp_home/proc-net-route" \
    /bin/bash "$TEST_ROOT/agent.sh" run --json >"$stdout_log" 2>"$stderr_log"
  jq -c . "$stdout_log" >/dev/null || fail "Expected stdout to remain valid JSONL"
  if grep -Fq 'model metadata' "$stdout_log"; then
    fail "Did not expect model metadata status on stdout"
  fi
  grep -Fq 'added model metadata: gpt-oss:20b' "$stderr_log" || fail "Expected model metadata status on stderr"
}

test_agent_sh_codex_local_run_with_explicit_profile_updates_catalog() {
  begin_test "agent.sh codex local run with explicit profile updates catalog"

  local temp_home
  local fake_bin
  local request_log
  local run_log
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  fake_bin="$temp_home/bin"
  request_log="$temp_home/request.json"
  run_log="$temp_home/codex-run.log"
  mkdir -p "$fake_bin" "$temp_home/home/.codex"

  cat >"$fake_bin/codex" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >"$run_log"
exit 0
EOF
  chmod +x "$fake_bin/codex"
  cat >"$fake_bin/curl" <<EOF
#!/bin/sh
case "\$*" in
  *'/api/version'*) printf '{"version":"0.0.0"}\n'; exit 0 ;;
  *'/api/show'*)
    cat >"$request_log"
    cat <<'JSON'
{"system":"","capabilities":[],"details":{"format":"safetensors"},"model_info":{"llama.context_length":4096},"parameters":""}
JSON
    exit 0
    ;;
esac
exit 1
EOF
  chmod +x "$fake_bin/curl"
  cat >"$temp_home/proc-net-route" <<'EOF'
Iface   Destination Gateway     Flags RefCnt Use Metric Mask        MTU Window IRTT
eth0    00000000    0100A8C0    0003  0      0   0      00000000    0   0      0
EOF
  cat >"$temp_home/home/.codex/config.toml" <<'EOF'
[model_providers.myollama]
name = "Ollama"
EOF
  cat >"$temp_home/home/.codex/gemma.config.toml" <<'EOF'
model_provider = "myollama"
model = "gemma:model"
EOF

  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" \
    AGENTCTL_OLLAMA_ROUTE_FILE="$temp_home/proc-net-route" \
    -- run --profile gemma
  assert_status 0
  jq -er '.model == "gemma:model"' "$request_log" >/dev/null || fail "Expected explicit profile model to be queried"
  jq -er '.models[0].slug == "gemma:model"' "$temp_home/home/.codex/local_models.json" >/dev/null || fail "Expected catalog to use explicit profile model"
  grep -Fq -- '--profile gemma' "$run_log" || fail "Expected explicit profile to be preserved in Codex launch args"
  grep -Fq -- '--cd /workdir' "$run_log" || fail "Expected Codex launch args to keep --cd /workdir"
}

test_agent_sh_codex_local_run_updates_stale_catalog_entry() {
  begin_test "agent.sh codex local run updates stale catalog metadata"

  local temp_home
  local fake_bin
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  fake_bin="$temp_home/bin"
  mkdir -p "$fake_bin" "$temp_home/home/.codex"

  cat >"$fake_bin/codex" <<'EOF'
#!/bin/sh
exit 0
EOF
  chmod +x "$fake_bin/codex"

  cat >"$fake_bin/curl" <<'EOF'
#!/bin/sh
case "$*" in
  *'/api/version'*)
    printf '{"version":"0.0.0"}\n'
    exit 0
    ;;
  *'/api/show'*)
    cat >/dev/null
    cat <<'JSON'
{
  "system": "",
  "capabilities": [],
  "details": {"format": "safetensors"},
  "model_info": {
    "gemma3.context_length": 16384
  },
  "parameters": "num_ctx 32768\n"
}
JSON
    exit 0
    ;;
esac
exit 1
EOF
  chmod +x "$fake_bin/curl"

  cat >"$temp_home/proc-net-route" <<'EOF'
Iface   Destination Gateway     Flags RefCnt Use Metric Mask        MTU Window IRTT
eth0    00000000    0100A8C0    0003  0      0   0      00000000    0   0      0
EOF

  cat >"$temp_home/home/.codex/config.toml" <<'EOF'
[model_providers.myollama]
name = "Ollama"

[profiles.gpt-oss]
model_provider = "myollama"
model = "gpt-oss:20b"
EOF

  cat >"$temp_home/home/.codex/local_models.json" <<'EOF'
{
  "models": [
    {
      "slug": "gpt-oss:20b",
      "display_name": "old name",
      "context_window": 1,
      "apply_patch_tool_type": "function",
      "reasoning_summary_format": "none",
      "default_reasoning_summary": "auto",
      "default_reasoning_level": "medium",
      "custom": "keep"
    }
  ]
}
EOF

  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" \
    AGENTCTL_OLLAMA_ROUTE_FILE="$temp_home/proc-net-route" \
    -- run
  assert_status 0
  assert_contains "updated model metadata: gpt-oss:20b fields="
  jq -er '
    .models == [
      (.models[0])
    ] and
    .models[0].slug == "gpt-oss:20b" and
    .models[0].display_name == "gpt-oss:20b" and
    .models[0].context_window == 16384 and
    .models[0].apply_patch_tool_type == "freeform" and
    .models[0].custom == "keep" and
    .models[0].input_modalities == ["text"] and
    .models[0].supports_reasoning_summaries == false and
    (.models[0] | has("reasoning_summary_format") | not) and
    (.models[0] | has("default_reasoning_summary") | not) and
    (.models[0] | has("default_reasoning_level") | not)
  ' "$temp_home/home/.codex/local_models.json" >/dev/null || fail "Expected stale catalog entry to be updated without dropping unknown fields"
}

test_agent_sh_codex_local_run_reports_unchanged_catalog_entry() {
  begin_test "agent.sh codex local run reports unchanged catalog metadata"

  local temp_home
  local fake_bin
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  fake_bin="$temp_home/bin"
  mkdir -p "$fake_bin" "$temp_home/home/.codex"

  cat >"$fake_bin/codex" <<'EOF'
#!/bin/sh
exit 0
EOF
  chmod +x "$fake_bin/codex"
  cat >"$fake_bin/curl" <<'EOF'
#!/bin/sh
case "$*" in
  *'/api/version'*) printf '{"version":"0.0.0"}\n'; exit 0 ;;
  *'/api/show'*)
    cat >/dev/null
    cat <<'JSON'
{"system":"","capabilities":[],"details":{"format":"safetensors"},"model_info":{"llama.context_length":4096},"parameters":""}
JSON
    exit 0
    ;;
esac
exit 1
EOF
  chmod +x "$fake_bin/curl"
  cat >"$temp_home/proc-net-route" <<'EOF'
Iface   Destination Gateway     Flags RefCnt Use Metric Mask        MTU Window IRTT
eth0    00000000    0100A8C0    0003  0      0   0      00000000    0   0      0
EOF
  cat >"$temp_home/home/.codex/config.toml" <<'EOF'
[model_providers.myollama]
name = "Ollama"
base_url = "http://192.168.0.1:11434/v1"

[profiles.gpt-oss]
model_provider = "myollama"
model = "gpt-oss:20b"
EOF

  jq -n '{
    models: [
      {
        slug: "gpt-oss:20b",
        display_name: "gpt-oss:20b",
        context_window: 4096,
        apply_patch_tool_type: "freeform",
        shell_type: "unified_exec",
        visibility: "list",
        supported_in_api: true,
        priority: 0,
        truncation_policy: {mode: "bytes", limit: 10000},
        input_modalities: ["text"],
        base_instructions: "",
        support_verbosity: true,
        default_verbosity: "low",
        supports_parallel_tool_calls: false,
        supports_reasoning_summaries: false,
        supported_reasoning_levels: [],
        experimental_supported_tools: []
      }
    ]
	  }' >"$temp_home/home/.codex/local_models.json"
  config_mtime_before="$(file_mtime "$temp_home/home/.codex/config.toml")"
  catalog_mtime_before="$(file_mtime "$temp_home/home/.codex/local_models.json")"
  sleep 1

  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" \
    AGENTCTL_OLLAMA_ROUTE_FILE="$temp_home/proc-net-route" \
    -- run
  assert_status 0
  assert_contains "model metadata unchanged: gpt-oss:20b"
  config_mtime_after="$(file_mtime "$temp_home/home/.codex/config.toml")"
  catalog_mtime_after="$(file_mtime "$temp_home/home/.codex/local_models.json")"
  [ "$config_mtime_after" = "$config_mtime_before" ] || fail "Expected unchanged Codex config timestamp to be preserved"
  [ "$catalog_mtime_after" = "$catalog_mtime_before" ] || fail "Expected unchanged Codex model catalog timestamp to be preserved"
}

test_agent_sh_codex_local_run_migrates_inactive_catalog_entries() {
  begin_test "agent.sh codex local run migrates inactive model catalog entries"

  local temp_home
  local fake_bin
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  fake_bin="$temp_home/bin"
  mkdir -p "$fake_bin" "$temp_home/home/.codex"

  cat >"$fake_bin/codex" <<'EOF'
#!/bin/sh
exit 0
EOF
  chmod +x "$fake_bin/codex"
  cat >"$fake_bin/curl" <<'EOF'
#!/bin/sh
case "$*" in
  *'/api/version'*) printf '{"version":"0.0.0"}\n'; exit 0 ;;
  *'/api/show'*)
    cat >/dev/null
    printf '{"system":"","capabilities":[],"details":{"format":"safetensors"},"model_info":{"llama.context_length":4096},"parameters":""}\n'
    exit 0
    ;;
esac
exit 1
EOF
  chmod +x "$fake_bin/curl"
  cat >"$temp_home/proc-net-route" <<'EOF'
Iface   Destination Gateway     Flags RefCnt Use Metric Mask        MTU Window IRTT
eth0    00000000    0100A8C0    0003  0      0   0      00000000    0   0      0
EOF
  cat >"$temp_home/home/.codex/config.toml" <<'EOF'
[model_providers.myollama]
name = "Ollama"

[profiles.gpt-oss]
model_provider = "myollama"
model = "active:model"
EOF
  cat >"$temp_home/home/.codex/local_models.json" <<'EOF'
{
  "models": [
    {
      "slug": "active:model",
      "display_name": "active:model",
      "context_window": 4096,
      "apply_patch_tool_type": "freeform"
    },
    {
      "slug": "inactive:model",
      "display_name": "inactive:model",
      "context_window": 8192,
      "apply_patch_tool_type": "function"
    }
  ]
}
EOF

  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" \
    AGENTCTL_OLLAMA_ROUTE_FILE="$temp_home/proc-net-route" \
    -- run
  assert_status 0
  jq -er '
    (.models[] | select(.slug == "active:model").apply_patch_tool_type) == "freeform" and
    (.models[] | select(.slug == "inactive:model").apply_patch_tool_type) == "freeform"
  ' "$temp_home/home/.codex/local_models.json" >/dev/null || fail "Expected all catalog entries to use freeform patch type"
}

test_agent_sh_codex_local_run_uses_model_override_for_catalog() {
  begin_test "agent.sh codex local run uses model override for catalog metadata"

  local temp_home
  local fake_bin
  local request_log
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  fake_bin="$temp_home/bin"
  request_log="$temp_home/request.json"
  mkdir -p "$fake_bin" "$temp_home/home/.codex"

  cat >"$fake_bin/codex" <<'EOF'
#!/bin/sh
exit 0
EOF
  chmod +x "$fake_bin/codex"
  cat >"$fake_bin/curl" <<EOF
#!/bin/sh
case "\$*" in
  *'/api/version'*) printf '{"version":"0.0.0"}\n'; exit 0 ;;
  *'/api/show'*)
    cat >"$request_log"
    cat <<'JSON'
{"system":"","capabilities":[],"details":{"format":"safetensors"},"model_info":{"llama.context_length":4096},"parameters":""}
JSON
    exit 0
    ;;
esac
exit 1
EOF
  chmod +x "$fake_bin/curl"
  cat >"$temp_home/proc-net-route" <<'EOF'
Iface   Destination Gateway     Flags RefCnt Use Metric Mask        MTU Window IRTT
eth0    00000000    0100A8C0    0003  0      0   0      00000000    0   0      0
EOF
  cat >"$temp_home/home/.codex/config.toml" <<'EOF'
[model_providers.myollama]
name = "Ollama"

[profiles.gpt-oss]
model_provider = "myollama"
model = "profile:model"
EOF

  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" \
    AGENTCTL_OLLAMA_ROUTE_FILE="$temp_home/proc-net-route" \
    AGENTCTL_MODEL_OVERRIDE="override:model" \
    -- run
  assert_status 0
  jq -er '.model == "override:model"' "$request_log" >/dev/null || fail "Expected /api/show to use model override"
  jq -er '.models[0].slug == "override:model"' "$temp_home/home/.codex/local_models.json" >/dev/null || fail "Expected catalog slug to use model override"
}

test_agent_sh_codex_local_run_uses_explicit_model_arg_for_catalog() {
  begin_test "agent.sh codex local run uses explicit model arg for catalog metadata"

  local temp_home
  local fake_bin
  local request_log
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  fake_bin="$temp_home/bin"
  request_log="$temp_home/request.json"
  mkdir -p "$fake_bin" "$temp_home/home/.codex"

  cat >"$fake_bin/codex" <<'EOF'
#!/bin/sh
exit 0
EOF
  chmod +x "$fake_bin/codex"
  cat >"$fake_bin/curl" <<EOF
#!/bin/sh
case "\$*" in
  *'/api/version'*) printf '{"version":"0.0.0"}\n'; exit 0 ;;
  *'/api/show'*)
    cat >"$request_log"
    cat <<'JSON'
{"system":"","capabilities":[],"details":{"format":"safetensors"},"model_info":{"llama.context_length":4096},"parameters":""}
JSON
    exit 0
    ;;
esac
exit 1
EOF
  chmod +x "$fake_bin/curl"
  cat >"$temp_home/proc-net-route" <<'EOF'
Iface   Destination Gateway     Flags RefCnt Use Metric Mask        MTU Window IRTT
eth0    00000000    0100A8C0    0003  0      0   0      00000000    0   0      0
EOF
  cat >"$temp_home/home/.codex/config.toml" <<'EOF'
[model_providers.myollama]
name = "Ollama"

[profiles.gpt-oss]
model_provider = "myollama"
model = "profile:model"
EOF

  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" \
    AGENTCTL_OLLAMA_ROUTE_FILE="$temp_home/proc-net-route" \
    AGENTCTL_MODEL_OVERRIDE="override:model" \
    -- run -m=explicit:model
  assert_status 0
  jq -er '.model == "explicit:model"' "$request_log" >/dev/null || fail "Expected /api/show to use explicit model argument"
  jq -er '.models[0].slug == "explicit:model"' "$temp_home/home/.codex/local_models.json" >/dev/null || fail "Expected catalog slug to use explicit model argument"
}

test_agent_sh_codex_local_run_creates_missing_catalog() {
  begin_test "agent.sh codex local run creates missing model catalog"

  local temp_home
  local fake_bin
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  fake_bin="$temp_home/bin"
  mkdir -p "$fake_bin" "$temp_home/home/.codex"

  cat >"$fake_bin/codex" <<'EOF'
#!/bin/sh
exit 0
EOF
  chmod +x "$fake_bin/codex"
  cat >"$fake_bin/curl" <<'EOF'
#!/bin/sh
case "$*" in
  *'/api/version'*) printf '{"version":"0.0.0"}\n'; exit 0 ;;
  *'/api/show'*)
    cat >/dev/null
    printf '{"system":"","capabilities":[],"details":{"format":"safetensors"},"model_info":{"llama.context_length":4096}}\n'
    exit 0
    ;;
esac
exit 1
EOF
  chmod +x "$fake_bin/curl"
  cat >"$temp_home/proc-net-route" <<'EOF'
Iface   Destination Gateway     Flags RefCnt Use Metric Mask        MTU Window IRTT
eth0    00000000    0100A8C0    0003  0      0   0      00000000    0   0      0
EOF
  cat >"$temp_home/home/.codex/config.toml" <<'EOF'
[model_providers.myollama]
name = "Ollama"

[profiles.gpt-oss]
model_provider = "myollama"
model = "gpt-oss:20b"
EOF

  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" \
    AGENTCTL_OLLAMA_ROUTE_FILE="$temp_home/proc-net-route" \
    -- run
  assert_status 0
  assert_contains "added model metadata: gpt-oss:20b"
  jq -er '.models | length == 1 and .[0].slug == "gpt-oss:20b"' "$temp_home/home/.codex/local_models.json" >/dev/null || fail "Expected missing catalog to be created with model metadata"
}

test_agent_sh_codex_local_run_rejects_invalid_catalog_without_overwrite() {
  begin_test "agent.sh codex local run rejects invalid catalog without overwrite"

  local temp_home
  local fake_bin
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  fake_bin="$temp_home/bin"
  mkdir -p "$fake_bin" "$temp_home/home/.codex"

  cat >"$fake_bin/codex" <<'EOF'
#!/bin/sh
exit 0
EOF
  chmod +x "$fake_bin/codex"
  cat >"$fake_bin/curl" <<'EOF'
#!/bin/sh
case "$*" in
  *'/api/version'*) printf '{"version":"0.0.0"}\n'; exit 0 ;;
  *'/api/show'*)
    cat >/dev/null
    printf '{"system":"","capabilities":[],"details":{"format":"safetensors"},"model_info":{"llama.context_length":4096}}\n'
    exit 0
    ;;
esac
exit 1
EOF
  chmod +x "$fake_bin/curl"
  cat >"$temp_home/proc-net-route" <<'EOF'
Iface   Destination Gateway     Flags RefCnt Use Metric Mask        MTU Window IRTT
eth0    00000000    0100A8C0    0003  0      0   0      00000000    0   0      0
EOF
  cat >"$temp_home/home/.codex/config.toml" <<'EOF'
[model_providers.myollama]
name = "Ollama"

[profiles.gpt-oss]
model_provider = "myollama"
model = "gpt-oss:20b"
EOF
  printf '{ invalid json\n' >"$temp_home/home/.codex/local_models.json"

  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" \
    AGENTCTL_OLLAMA_ROUTE_FILE="$temp_home/proc-net-route" \
    -- run
  assert_status 1
  assert_contains "invalid Codex model catalog"
  grep -Fxq '{ invalid json' "$temp_home/home/.codex/local_models.json" || fail "Expected invalid catalog to remain untouched"
}

test_agent_sh_codex_local_run_rejects_missing_myollama_provider() {
  begin_test "agent.sh codex local run rejects missing myollama provider"

  local temp_home
  local fake_bin
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  fake_bin="$temp_home/bin"
  mkdir -p "$fake_bin" "$temp_home/home/.codex"

  cat >"$fake_bin/codex" <<'EOF'
#!/bin/sh
exit 0
EOF
  chmod +x "$fake_bin/codex"
  cat >"$fake_bin/curl" <<'EOF'
#!/bin/sh
printf '{"version":"0.0.0"}\n'
exit 0
EOF
  chmod +x "$fake_bin/curl"
  cat >"$temp_home/proc-net-route" <<'EOF'
Iface   Destination Gateway     Flags RefCnt Use Metric Mask        MTU Window IRTT
eth0    00000000    0100A8C0    0003  0      0   0      00000000    0   0      0
EOF
  cat >"$temp_home/home/.codex/config.toml" <<'EOF'
[profiles.gpt-oss]
model_provider = "myollama"
model = "gpt-oss:20b"
EOF

  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" \
    AGENTCTL_OLLAMA_ROUTE_FILE="$temp_home/proc-net-route" \
    -- run
  assert_status 1
  assert_contains "missing Codex model provider in config: myollama"
  if grep -Fq '[model_providers.myollama]' "$temp_home/home/.codex/config.toml"; then
    fail "Did not expect missing provider to be created"
  fi
}

test_agent_sh_codex_local_run_api_show_failure_preserves_catalog() {
  begin_test "agent.sh codex local run preserves catalog when api show fails"

  local temp_home
  local fake_bin
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  fake_bin="$temp_home/bin"
  mkdir -p "$fake_bin" "$temp_home/home/.codex"

  cat >"$fake_bin/codex" <<'EOF'
#!/bin/sh
exit 0
EOF
  chmod +x "$fake_bin/codex"
  cat >"$fake_bin/curl" <<'EOF'
#!/bin/sh
case "$*" in
  *'/api/version'*) printf '{"version":"0.0.0"}\n'; exit 0 ;;
  *'/api/show'*) cat >/dev/null; exit 22 ;;
esac
exit 1
EOF
  chmod +x "$fake_bin/curl"
  cat >"$temp_home/proc-net-route" <<'EOF'
Iface   Destination Gateway     Flags RefCnt Use Metric Mask        MTU Window IRTT
eth0    00000000    0100A8C0    0003  0      0   0      00000000    0   0      0
EOF
  cat >"$temp_home/home/.codex/config.toml" <<'EOF'
[model_providers.myollama]
name = "Ollama"

[profiles.gpt-oss]
model_provider = "myollama"
model = "gpt-oss:20b"
EOF
  printf '{"models":[{"slug":"keep"}]}\n' >"$temp_home/home/.codex/local_models.json"

  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" \
    AGENTCTL_OLLAMA_ROUTE_FILE="$temp_home/proc-net-route" \
    -- run
  assert_status 1
  assert_contains "Local Ollama model is not available: gpt-oss:20b"
  assert_contains "ollama pull gpt-oss:20b"
  jq -er '.models == [{"slug":"keep"}]' "$temp_home/home/.codex/local_models.json" >/dev/null || fail "Expected catalog to remain untouched after /api/show failure"
}

test_agent_sh_claude_run_uses_local_ollama_defaults() {
  begin_test "agent.sh claude run uses Anthropic-compatible Ollama defaults"

  local temp_home
  local fake_bin
  local run_log
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  fake_bin="$temp_home/bin"
  run_log="$temp_home/claude-run.log"
  mkdir -p "$fake_bin" "$temp_home/config/agentctl"
  printf '%s\n' claude >"$temp_home/config/agentctl/preferred-runtime"

  cat >"$fake_bin/claude" <<EOF
#!/bin/sh
printf 'AUTH=%s\n' "\${ANTHROPIC_AUTH_TOKEN:-}" >"$run_log"
printf 'API=%s\n' "\${ANTHROPIC_API_KEY:-}" >>"$run_log"
printf 'BASE=%s\n' "\${ANTHROPIC_BASE_URL:-}" >>"$run_log"
printf 'ARGS=%s\n' "\$*" >>"$run_log"
exit 0
EOF
  chmod +x "$fake_bin/claude"
  cat >"$fake_bin/curl" <<'EOF'
#!/bin/sh
case "$*" in
  *'/api/show'*) cat >/dev/null; printf '{}\n'; exit 0 ;;
  *) exit 0 ;;
esac
EOF
  chmod +x "$fake_bin/curl"

  cat >"$temp_home/proc-net-route" <<'EOF'
Iface   Destination Gateway     Flags RefCnt Use Metric Mask        MTU Window IRTT
eth0    00000000    0100A8C0    0003  0      0   0      00000000    0   0      0
EOF

  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" \
    AGENTCTL_OLLAMA_ROUTE_FILE="$temp_home/proc-net-route" \
    -- run
  assert_status 0
  grep -Fq 'AUTH=ollama' "$run_log" || fail "Expected Claude local run to set ANTHROPIC_AUTH_TOKEN=ollama"
  grep -Fq 'API=' "$run_log" || fail "Expected Claude local run to clear ANTHROPIC_API_KEY"
  grep -Fq 'BASE=http://192.168.0.1:11434' "$run_log" || fail "Expected Claude local run to set the host gateway base URL"
  grep -Fq 'ARGS=--model gpt-oss:20b' "$run_log" || fail "Expected Claude local run to inject the default local model"
}

test_agent_sh_claude_run_respects_explicit_model() {
  begin_test "agent.sh claude run keeps an explicit model argument"

  local temp_home
  local fake_bin
  local run_log
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  fake_bin="$temp_home/bin"
  run_log="$temp_home/claude-run.log"
  mkdir -p "$fake_bin" "$temp_home/config/agentctl"
  printf '%s\n' claude >"$temp_home/config/agentctl/preferred-runtime"

  cat >"$fake_bin/claude" <<EOF
#!/bin/sh
printf 'ARGS=%s\n' "\$*" >"$run_log"
exit 0
EOF
  chmod +x "$fake_bin/claude"
  cat >"$fake_bin/curl" <<'EOF'
#!/bin/sh
case "$*" in
  *'/api/show'*) cat >/dev/null; printf '{}\n'; exit 0 ;;
  *) exit 0 ;;
esac
EOF
  chmod +x "$fake_bin/curl"

  cat >"$temp_home/proc-net-route" <<'EOF'
Iface   Destination Gateway     Flags RefCnt Use Metric Mask        MTU Window IRTT
eth0    00000000    0100A8C0    0003  0      0   0      00000000    0   0      0
EOF

  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" \
    AGENTCTL_OLLAMA_ROUTE_FILE="$temp_home/proc-net-route" \
    -- run --model llama3
  assert_status 0
  grep -Fq 'ARGS=--model llama3' "$run_log" || fail "Expected explicit Claude model to be preserved"
}

test_agent_sh_claude_run_uses_model_override() {
  begin_test "agent.sh claude run uses the generic model override"

  local temp_home
  local fake_bin
  local run_log
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  fake_bin="$temp_home/bin"
  run_log="$temp_home/claude-run.log"
  mkdir -p "$fake_bin" "$temp_home/config/agentctl"
  printf '%s\n' claude >"$temp_home/config/agentctl/preferred-runtime"

  cat >"$fake_bin/claude" <<EOF
#!/bin/sh
printf 'ARGS=%s\n' "\$*" >"$run_log"
exit 0
EOF
  chmod +x "$fake_bin/claude"
  cat >"$fake_bin/curl" <<'EOF'
#!/bin/sh
case "$*" in
  *'/api/show'*) cat >/dev/null; printf '{}\n'; exit 0 ;;
  *) exit 0 ;;
esac
EOF
  chmod +x "$fake_bin/curl"

  cat >"$temp_home/proc-net-route" <<'EOF'
Iface   Destination Gateway     Flags RefCnt Use Metric Mask        MTU Window IRTT
eth0    00000000    0100A8C0    0003  0      0   0      00000000    0   0      0
EOF

  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" \
    AGENTCTL_MODEL_OVERRIDE="qwen3:14b" \
    AGENTCTL_OLLAMA_ROUTE_FILE="$temp_home/proc-net-route" \
    -- run
  assert_status 0
  grep -Fq 'ARGS=--model qwen3:14b' "$run_log" || fail "Expected Claude model override to replace the default local model"
}

test_agent_sh_claude_run_uses_runtime_flag_config() {
  begin_test "agent.sh claude run maps runtime config booleans to CLI flags"

  local temp_home
  local fake_bin
  local run_log
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  fake_bin="$temp_home/bin"
  run_log="$temp_home/claude-run.log"
  mkdir -p "$fake_bin" "$temp_home/config/agentctl"
  printf '%s\n' claude >"$temp_home/config/agentctl/preferred-runtime"

  cat >"$fake_bin/claude" <<EOF
#!/bin/sh
printf 'ARGS=%s\n' "\$*" >"$run_log"
exit 0
EOF
  chmod +x "$fake_bin/claude"
  cat >"$fake_bin/curl" <<'EOF'
#!/bin/sh
case "$*" in
  *'/api/show'*) cat >/dev/null; printf '{}\n'; exit 0 ;;
  *) exit 0 ;;
esac
EOF
  chmod +x "$fake_bin/curl"

  cat >"$temp_home/proc-net-route" <<'EOF'
Iface   Destination Gateway     Flags RefCnt Use Metric Mask        MTU Window IRTT
eth0    00000000    0100A8C0    0003  0      0   0      00000000    0   0      0
EOF

  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" \
    AGENTCTL_RUNTIME_CONFIG_JSON='{"dangerously-skip-permissions":"true"}' \
    AGENTCTL_OLLAMA_ROUTE_FILE="$temp_home/proc-net-route" \
    -- run
  assert_status 0
  grep -Fq 'ARGS=--model gpt-oss:20b --dangerously-skip-permissions' "$run_log" || fail "Expected Claude runtime config flag to be passed through"
}

test_agent_sh_opencode_run_uses_local_ollama_defaults() {
  begin_test "agent.sh opencode run writes default Ollama config and model"

  local temp_home
  local fake_bin
  local run_log
  local config_file
  local registry_dir
  local default_dir
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  fake_bin="$temp_home/bin"
  run_log="$temp_home/opencode-run.log"
  config_file="$temp_home/home/.config/opencode/opencode.json"
  registry_dir="$temp_home/runtimes.d"
  default_dir="$temp_home/default-opencode"
  mkdir -p "$fake_bin" "$temp_home/config/agentctl" "$registry_dir" "$default_dir"
  printf '%s\n' opencode >"$temp_home/config/agentctl/preferred-runtime"
  jq --arg config_dir "$default_dir" '.default_config_dir = $config_dir' \
    "$TEST_ROOT/runtimes.d/opencode.json" >"$registry_dir/opencode.json"
  printf '%s\n' '{"seeded":true,"model":"ollama/gpt-oss:20b","provider":{"ollama":{}}}' >"$default_dir/opencode.json"

  cat >"$fake_bin/opencode" <<EOF
#!/bin/sh
printf 'ARGS=%s\n' "\$*" >"$run_log"
exit 0
EOF
  chmod +x "$fake_bin/opencode"
  cat >"$fake_bin/curl" <<'EOF'
#!/bin/sh
case "$*" in
  *'/api/show'*) cat >/dev/null; printf '{}\n'; exit 0 ;;
  *) exit 0 ;;
esac
EOF
  chmod +x "$fake_bin/curl"
  cat >"$temp_home/proc-net-route" <<'EOF'
Iface   Destination Gateway     Flags RefCnt Use Metric Mask        MTU Window IRTT
eth0    00000000    0100A8C0    0003  0      0   0      00000000    0   0      0
EOF

  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" \
    AGENTCTL_RUNTIME_REGISTRY_DIR="$registry_dir" \
    AGENTCTL_OLLAMA_ROUTE_FILE="$temp_home/proc-net-route" \
    -- run
  assert_status 0
  grep -Fq 'ARGS=--model ollama/gpt-oss:20b' "$run_log" || fail "Expected OpenCode run to inject the default local model"
  jq -er '.seeded == true' "$config_file" >/dev/null || fail "Expected OpenCode run to seed image-owned defaults"
}

test_agent_sh_opencode_run_uses_model_override() {
  begin_test "agent.sh opencode run maps the generic model override to provider/model"

  local temp_home
  local fake_bin
  local run_log
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  fake_bin="$temp_home/bin"
  run_log="$temp_home/opencode-run.log"
  mkdir -p "$fake_bin" "$temp_home/config/agentctl"
  printf '%s\n' opencode >"$temp_home/config/agentctl/preferred-runtime"

  cat >"$fake_bin/opencode" <<EOF
#!/bin/sh
printf 'ARGS=%s\n' "\$*" >"$run_log"
exit 0
EOF
  chmod +x "$fake_bin/opencode"
  cat >"$fake_bin/curl" <<'EOF'
#!/bin/sh
case "$*" in
  *'/api/show'*) cat >/dev/null; printf '{}\n'; exit 0 ;;
  *) exit 0 ;;
esac
EOF
  chmod +x "$fake_bin/curl"
  cat >"$temp_home/proc-net-route" <<'EOF'
Iface   Destination Gateway     Flags RefCnt Use Metric Mask        MTU Window IRTT
eth0    00000000    0100A8C0    0003  0      0   0      00000000    0   0      0
EOF

  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" \
    AGENTCTL_MODEL_OVERRIDE="qwen3:14b" \
    AGENTCTL_OLLAMA_ROUTE_FILE="$temp_home/proc-net-route" \
    -- run
  assert_status 0
  grep -Fq 'ARGS=--model ollama/qwen3:14b' "$run_log" || fail "Expected OpenCode model override to use provider/model format"
}

test_agent_sh_opencode_run_respects_explicit_model() {
  begin_test "agent.sh opencode run keeps an explicit model argument"

  local temp_home
  local fake_bin
  local run_log
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  fake_bin="$temp_home/bin"
  run_log="$temp_home/opencode-run.log"
  mkdir -p "$fake_bin" "$temp_home/config/agentctl"
  printf '%s\n' opencode >"$temp_home/config/agentctl/preferred-runtime"

  cat >"$fake_bin/opencode" <<EOF
#!/bin/sh
printf 'ARGS=%s\n' "\$*" >"$run_log"
exit 0
EOF
  chmod +x "$fake_bin/opencode"
  cat >"$fake_bin/curl" <<'EOF'
#!/bin/sh
case "$*" in
  *'/api/show'*) cat >/dev/null; printf '{}\n'; exit 0 ;;
  *) exit 0 ;;
esac
EOF
  chmod +x "$fake_bin/curl"
  cat >"$temp_home/proc-net-route" <<'EOF'
Iface   Destination Gateway     Flags RefCnt Use Metric Mask        MTU Window IRTT
eth0    00000000    0100A8C0    0003  0      0   0   0  00000000    0   0      0
EOF

  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" \
    AGENTCTL_MODEL_OVERRIDE="qwen3:14b" \
    AGENTCTL_OLLAMA_ROUTE_FILE="$temp_home/proc-net-route" \
    -- run --model custom/model run hello
  assert_status 0
  grep -Fq 'ARGS=--model custom/model run hello' "$run_log" || fail "Expected explicit OpenCode model to be preserved"
}

test_agent_sh_qwen_run_uses_local_ollama_defaults() {
  begin_test "agent.sh qwen run writes default Ollama config and model"

  local temp_home
  local fake_bin
  local run_log
  local settings_file
  local registry_dir
  local default_dir
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  fake_bin="$temp_home/bin"
  run_log="$temp_home/qwen-run.log"
  settings_file="$temp_home/home/.qwen/settings.json"
  registry_dir="$temp_home/runtimes.d"
  default_dir="$temp_home/default-qwen"
  mkdir -p "$fake_bin" "$temp_home/config/agentctl" "$registry_dir" "$default_dir"
  printf '%s\n' qwen >"$temp_home/config/agentctl/preferred-runtime"
  jq --arg config_dir "$default_dir" '.default_config_dir = $config_dir' \
    "$TEST_ROOT/runtimes.d/qwen.json" >"$registry_dir/qwen.json"
  printf '%s\n' '{"seeded":true}' >"$default_dir/settings.json"

  cat >"$fake_bin/qwen" <<EOF
#!/bin/sh
printf 'ARGS=%s\nOLLAMA_API_KEY=%s\nOPENAI_BASE_URL=%s\nOPENAI_MODEL=%s\n' "\$*" "\$OLLAMA_API_KEY" "\$OPENAI_BASE_URL" "\$OPENAI_MODEL" >"$run_log"
exit 0
EOF
  chmod +x "$fake_bin/qwen"
  cat >"$fake_bin/curl" <<'EOF'
#!/bin/sh
case "$*" in
  *'/api/show'*) cat >/dev/null; printf '{}\n'; exit 0 ;;
  *) exit 0 ;;
esac
EOF
  chmod +x "$fake_bin/curl"
  cat >"$temp_home/proc-net-route" <<'EOF'
Iface   Destination Gateway     Flags RefCnt Use Metric Mask        MTU Window IRTT
eth0    00000000    0100A8C0    0003  0      0   0      00000000    0   0      0
EOF

  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" \
    AGENTCTL_RUNTIME_REGISTRY_DIR="$registry_dir" \
    AGENTCTL_OLLAMA_ROUTE_FILE="$temp_home/proc-net-route" \
    -- run
  assert_status 0
  grep -Fq 'ARGS=--auth-type openai --model gpt-oss:20b' "$run_log" || fail "Expected Qwen run to inject OpenAI auth type and default local model"
  grep -Fq 'OLLAMA_API_KEY=ollama' "$run_log" || fail "Expected Qwen run to provide dummy Ollama API key"
  grep -Fq 'OPENAI_BASE_URL=http://192.168.0.1:11434/v1' "$run_log" || fail "Expected Qwen run to provide OpenAI-compatible Ollama base URL"
  grep -Fq 'OPENAI_MODEL=gpt-oss:20b' "$run_log" || fail "Expected Qwen run to provide OpenAI model env"
  jq -er '.seeded == true and .model.name == "gpt-oss:20b" and .modelProviders.openai.models[0].baseUrl == "http://192.168.0.1:11434/v1" and .privacy.usageStatisticsEnabled == false' "$settings_file" >/dev/null || fail "Expected Qwen run to seed defaults and merge Ollama config"
}

test_agent_sh_qwen_run_uses_model_override() {
  begin_test "agent.sh qwen run maps the generic model override"

  local temp_home
  local fake_bin
  local run_log
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  fake_bin="$temp_home/bin"
  run_log="$temp_home/qwen-run.log"
  mkdir -p "$fake_bin" "$temp_home/config/agentctl"
  printf '%s\n' qwen >"$temp_home/config/agentctl/preferred-runtime"

  cat >"$fake_bin/qwen" <<EOF
#!/bin/sh
printf 'ARGS=%s\n' "\$*" >"$run_log"
exit 0
EOF
  chmod +x "$fake_bin/qwen"
  cat >"$fake_bin/curl" <<'EOF'
#!/bin/sh
case "$*" in
  *'/api/show'*) cat >/dev/null; printf '{}\n'; exit 0 ;;
  *) exit 0 ;;
esac
EOF
  chmod +x "$fake_bin/curl"
  cat >"$temp_home/proc-net-route" <<'EOF'
Iface   Destination Gateway     Flags RefCnt Use Metric Mask        MTU Window IRTT
eth0    00000000    0100A8C0    0003  0      0   0      00000000    0   0      0
EOF

  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" \
    AGENTCTL_MODEL_OVERRIDE="qwen3:14b" \
    AGENTCTL_OLLAMA_ROUTE_FILE="$temp_home/proc-net-route" \
    -- run
  assert_status 0
  grep -Fq 'ARGS=--auth-type openai --model qwen3:14b' "$run_log" || fail "Expected Qwen model override to be passed through with OpenAI auth type"
}

test_agent_sh_qwen_run_respects_explicit_model() {
  begin_test "agent.sh qwen run keeps an explicit model argument"

  local temp_home
  local fake_bin
  local run_log
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  fake_bin="$temp_home/bin"
  run_log="$temp_home/qwen-run.log"
  mkdir -p "$fake_bin" "$temp_home/config/agentctl"
  printf '%s\n' qwen >"$temp_home/config/agentctl/preferred-runtime"

  cat >"$fake_bin/qwen" <<EOF
#!/bin/sh
printf 'ARGS=%s\n' "\$*" >"$run_log"
exit 0
EOF
  chmod +x "$fake_bin/qwen"
  cat >"$fake_bin/curl" <<'EOF'
#!/bin/sh
case "$*" in
  *'/api/show'*) cat >/dev/null; printf '{}\n'; exit 0 ;;
  *) exit 0 ;;
esac
EOF
  chmod +x "$fake_bin/curl"
  cat >"$temp_home/proc-net-route" <<'EOF'
Iface   Destination Gateway     Flags RefCnt Use Metric Mask        MTU Window IRTT
eth0    00000000    0100A8C0    0003  0      0   0      00000000    0   0      0
EOF

  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" \
    AGENTCTL_MODEL_OVERRIDE="qwen3:14b" \
    AGENTCTL_OLLAMA_ROUTE_FILE="$temp_home/proc-net-route" \
    -- run --model custom-model hello
  assert_status 0
  grep -Fq 'ARGS=--auth-type openai --model custom-model hello' "$run_log" || fail "Expected explicit Qwen model to be preserved with OpenAI auth type"
}

test_agent_sh_qwen_run_merges_existing_settings() {
  begin_test "agent.sh qwen run merges Ollama config into existing settings"

  local temp_home
  local fake_bin
  local run_log
  local settings_file
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  fake_bin="$temp_home/bin"
  run_log="$temp_home/qwen-run.log"
  settings_file="$temp_home/home/.qwen/settings.json"
  mkdir -p "$fake_bin" "$temp_home/config/agentctl" "$(dirname "$settings_file")"
  printf '%s\n' qwen >"$temp_home/config/agentctl/preferred-runtime"
  cat >"$settings_file" <<'EOF'
{
  "modelProviders": {
    "anthropic": {
      "protocol": "anthropic",
      "models": [
        {
          "id": "claude",
          "envKey": "ANTHROPIC_API_KEY"
        }
      ]
    }
  },
  "security": {
    "auth": {
      "selectedType": "anthropic"
    }
  },
  "telemetry": {
    "enabled": true
  },
  "privacy": {
    "usageStatisticsEnabled": true
  }
}
EOF

  cat >"$fake_bin/qwen" <<EOF
#!/bin/sh
printf 'ARGS=%s\n' "\$*" >"$run_log"
exit 0
EOF
  chmod +x "$fake_bin/qwen"
  cat >"$fake_bin/curl" <<'EOF'
#!/bin/sh
case "$*" in
  *'/api/show'*) cat >/dev/null; printf '{}\n'; exit 0 ;;
  *) exit 0 ;;
esac
EOF
  chmod +x "$fake_bin/curl"
  cat >"$temp_home/proc-net-route" <<'EOF'
Iface   Destination Gateway     Flags RefCnt Use Metric Mask        MTU Window IRTT
eth0    00000000    0100A8C0    0003  0      0   0      00000000    0   0      0
EOF

  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" \
    AGENTCTL_MODEL_OVERRIDE="qwen2.5-coder:7b" \
    AGENTCTL_OLLAMA_ROUTE_FILE="$temp_home/proc-net-route" \
    -- run
  assert_status 0
  grep -Fq 'ARGS=--auth-type openai --model qwen2.5-coder:7b' "$run_log" || fail "Expected Qwen run to force OpenAI auth for local Ollama"
  jq -er '.modelProviders.anthropic.models[0].id == "claude" and any(.modelProviders.openai.models[]; .id == "qwen2.5-coder:7b" and .baseUrl == "http://192.168.0.1:11434/v1")' "$settings_file" >/dev/null || fail "Expected Qwen run to preserve existing providers and add Ollama model"
  jq -er '.security.auth.selectedType == "openai" and .model.name == "qwen2.5-coder:7b" and .telemetry.enabled == false and .privacy.usageStatisticsEnabled == false' "$settings_file" >/dev/null || fail "Expected Qwen run to force local OpenAI auth and privacy settings"
}

test_agent_sh_qwen_run_rejects_missing_ollama_model() {
  begin_test "agent.sh qwen run rejects a missing Ollama model before launch"

  local temp_home
  local fake_bin
  local run_log
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  fake_bin="$temp_home/bin"
  run_log="$temp_home/qwen-run.log"
  mkdir -p "$fake_bin" "$temp_home/config/agentctl"
  printf '%s\n' qwen >"$temp_home/config/agentctl/preferred-runtime"

  cat >"$fake_bin/qwen" <<EOF
#!/bin/sh
printf 'SHOULD_NOT_RUN\n' >"$run_log"
exit 0
EOF
  chmod +x "$fake_bin/qwen"
  cat >"$fake_bin/curl" <<'EOF'
#!/bin/sh
case "$*" in
  *'/api/version'*) printf '{"version":"0.0.0"}\n'; exit 0 ;;
  *'/api/show'*) cat >/dev/null; exit 22 ;;
esac
exit 1
EOF
  chmod +x "$fake_bin/curl"
  cat >"$temp_home/proc-net-route" <<'EOF'
Iface   Destination Gateway     Flags RefCnt Use Metric Mask        MTU Window IRTT
eth0    00000000    0100A8C0    0003  0      0   0      00000000    0   0      0
EOF

  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" \
    AGENTCTL_MODEL_OVERRIDE="qwen2.5-coder:7b" \
    AGENTCTL_OLLAMA_ROUTE_FILE="$temp_home/proc-net-route" \
    -- run
  assert_status 1
  assert_contains "Local Ollama model is not available: qwen2.5-coder:7b"
  assert_contains "ollama pull qwen2.5-coder:7b"
  [ ! -e "$run_log" ] || fail "Did not expect Qwen to launch when Ollama model is missing"
}

test_agent_sh_pi_run_uses_local_ollama_defaults() {
  begin_test "agent.sh pi run writes default Ollama config and model"

  local temp_home
  local fake_bin
  local run_log
  local models_file
  local registry_dir
  local default_dir
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  fake_bin="$temp_home/bin"
  run_log="$temp_home/pi-run.log"
  models_file="$temp_home/home/.pi/agent/models.json"
  registry_dir="$temp_home/runtimes.d"
  default_dir="$temp_home/default-pi"
  mkdir -p "$fake_bin" "$temp_home/config/agentctl" "$registry_dir" "$default_dir"
  printf '%s\n' pi >"$temp_home/config/agentctl/preferred-runtime"
  jq --arg config_dir "$default_dir" '.default_config_dir = $config_dir' \
    "$TEST_ROOT/runtimes.d/pi.json" >"$registry_dir/pi.json"
  printf '%s\n' '{"seeded":true}' >"$default_dir/models.json"

  cat >"$fake_bin/pi" <<EOF
#!/bin/sh
printf 'ARGS=%s\nPI_TELEMETRY=%s\nPI_OFFLINE=%s\nPI_SKIP_VERSION_CHECK=%s\n' "\$*" "\$PI_TELEMETRY" "\$PI_OFFLINE" "\$PI_SKIP_VERSION_CHECK" >"$run_log"
exit 0
EOF
  chmod +x "$fake_bin/pi"
  cat >"$fake_bin/curl" <<'EOF'
#!/bin/sh
case "$*" in
  *'/api/show'*) cat >/dev/null; printf '{}\n'; exit 0 ;;
  *) exit 0 ;;
esac
EOF
  chmod +x "$fake_bin/curl"
  cat >"$temp_home/proc-net-route" <<'EOF'
Iface   Destination Gateway     Flags RefCnt Use Metric Mask        MTU Window IRTT
eth0    00000000    0100A8C0    0003  0      0   0      00000000    0   0      0
EOF

  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" \
    AGENTCTL_RUNTIME_REGISTRY_DIR="$registry_dir" \
    AGENTCTL_OLLAMA_ROUTE_FILE="$temp_home/proc-net-route" \
    -- run
  assert_status 0
  grep -Fq 'ARGS=--model ollama/gpt-oss:20b' "$run_log" || fail "Expected Pi run to inject the default local model"
  grep -Fq 'PI_TELEMETRY=0' "$run_log" || fail "Expected Pi telemetry to be disabled"
  grep -Fq 'PI_OFFLINE=1' "$run_log" || fail "Expected Pi offline mode to disable startup network operations"
  grep -Fq 'PI_SKIP_VERSION_CHECK=1' "$run_log" || fail "Expected Pi version checks to be disabled"
  jq -er '.seeded == true and .providers.ollama.baseUrl == "http://192.168.0.1:11434/v1" and .providers.ollama.models[0].id == "gpt-oss:20b"' "$models_file" >/dev/null || fail "Expected Pi run to seed defaults and merge Ollama config"
}

test_agent_sh_pi_run_uses_model_override() {
  begin_test "agent.sh pi run maps the generic model override to provider/model"

  local temp_home
  local fake_bin
  local run_log
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  fake_bin="$temp_home/bin"
  run_log="$temp_home/pi-run.log"
  mkdir -p "$fake_bin" "$temp_home/config/agentctl"
  printf '%s\n' pi >"$temp_home/config/agentctl/preferred-runtime"

  cat >"$fake_bin/pi" <<EOF
#!/bin/sh
printf 'ARGS=%s\n' "\$*" >"$run_log"
exit 0
EOF
  chmod +x "$fake_bin/pi"
  cat >"$fake_bin/curl" <<'EOF'
#!/bin/sh
case "$*" in
  *'/api/show'*) cat >/dev/null; printf '{}\n'; exit 0 ;;
  *) exit 0 ;;
esac
EOF
  chmod +x "$fake_bin/curl"
  cat >"$temp_home/proc-net-route" <<'EOF'
Iface   Destination Gateway     Flags RefCnt Use Metric Mask        MTU Window IRTT
eth0    00000000    0100A8C0    0003  0      0   0      00000000    0   0      0
EOF

  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" \
    AGENTCTL_MODEL_OVERRIDE="qwen3:14b" \
    AGENTCTL_OLLAMA_ROUTE_FILE="$temp_home/proc-net-route" \
    -- run
  assert_status 0
  grep -Fq 'ARGS=--model ollama/qwen3:14b' "$run_log" || fail "Expected Pi model override to use provider/model format"
}

test_agent_sh_pi_run_respects_explicit_model() {
  begin_test "agent.sh pi run keeps an explicit model argument"

  local temp_home
  local fake_bin
  local run_log
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  fake_bin="$temp_home/bin"
  run_log="$temp_home/pi-run.log"
  mkdir -p "$fake_bin" "$temp_home/config/agentctl"
  printf '%s\n' pi >"$temp_home/config/agentctl/preferred-runtime"

  cat >"$fake_bin/pi" <<EOF
#!/bin/sh
printf 'ARGS=%s\n' "\$*" >"$run_log"
exit 0
EOF
  chmod +x "$fake_bin/pi"
  cat >"$fake_bin/curl" <<'EOF'
#!/bin/sh
case "$*" in
  *'/api/show'*) cat >/dev/null; printf '{}\n'; exit 0 ;;
  *) exit 0 ;;
esac
EOF
  chmod +x "$fake_bin/curl"
  cat >"$temp_home/proc-net-route" <<'EOF'
Iface   Destination Gateway     Flags RefCnt Use Metric Mask        MTU Window IRTT
eth0    00000000    0100A8C0    0003  0      0   0      00000000    0   0      0
EOF

  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" \
    AGENTCTL_MODEL_OVERRIDE="qwen3:14b" \
    AGENTCTL_OLLAMA_ROUTE_FILE="$temp_home/proc-net-route" \
    -- run --model custom/model hello
  assert_status 0
  grep -Fq 'ARGS=--model custom/model hello' "$run_log" || fail "Expected explicit Pi model to be preserved"
}

test_agent_sh_pi_run_merges_existing_models_config() {
  begin_test "agent.sh pi run merges Ollama provider into existing models config"

  local temp_home
  local fake_bin
  local run_log
  local models_file
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  fake_bin="$temp_home/bin"
  run_log="$temp_home/pi-run.log"
  models_file="$temp_home/home/.pi/agent/models.json"
  mkdir -p "$fake_bin" "$temp_home/config/agentctl" "$(dirname "$models_file")"
  printf '%s\n' pi >"$temp_home/config/agentctl/preferred-runtime"
  cat >"$models_file" <<'EOF'
{
  "providers": {
    "custom": {
      "baseUrl": "https://example.test/v1",
      "api": "openai-completions",
      "apiKey": "custom",
      "models": [
        {
          "id": "custom-model"
        }
      ]
    }
  }
}
EOF

  cat >"$fake_bin/pi" <<EOF
#!/bin/sh
printf 'ARGS=%s\n' "\$*" >"$run_log"
exit 0
EOF
  chmod +x "$fake_bin/pi"
  cat >"$fake_bin/curl" <<'EOF'
#!/bin/sh
case "$*" in
  *'/api/show'*) cat >/dev/null; printf '{}\n'; exit 0 ;;
  *) exit 0 ;;
esac
EOF
  chmod +x "$fake_bin/curl"
  cat >"$temp_home/proc-net-route" <<'EOF'
Iface   Destination Gateway     Flags RefCnt Use Metric Mask        MTU Window IRTT
eth0    00000000    0100A8C0    0003  0      0   0      00000000    0   0      0
EOF

  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" \
    AGENTCTL_MODEL_OVERRIDE="qwen2.5-coder:7b" \
    AGENTCTL_OLLAMA_ROUTE_FILE="$temp_home/proc-net-route" \
    -- run
  assert_status 0
  grep -Fq 'ARGS=--model ollama/qwen2.5-coder:7b' "$run_log" || fail "Expected Pi run to use Ollama provider model"
  jq -er '.providers.custom.models[0].id == "custom-model" and .providers.ollama.baseUrl == "http://192.168.0.1:11434/v1" and any(.providers.ollama.models[]; .id == "qwen2.5-coder:7b")' "$models_file" >/dev/null || fail "Expected Pi run to preserve existing providers and add Ollama model"
}

test_agent_sh_pi_run_rejects_missing_ollama_model() {
  begin_test "agent.sh pi run rejects a missing Ollama model before launch"

  local temp_home
  local fake_bin
  local run_log
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  fake_bin="$temp_home/bin"
  run_log="$temp_home/pi-run.log"
  mkdir -p "$fake_bin" "$temp_home/config/agentctl"
  printf '%s\n' pi >"$temp_home/config/agentctl/preferred-runtime"

  cat >"$fake_bin/pi" <<EOF
#!/bin/sh
printf 'SHOULD_NOT_RUN\n' >"$run_log"
exit 0
EOF
  chmod +x "$fake_bin/pi"
  cat >"$fake_bin/curl" <<'EOF'
#!/bin/sh
case "$*" in
  *'/api/version'*) printf '{"version":"0.0.0"}\n'; exit 0 ;;
  *'/api/show'*) cat >/dev/null; exit 22 ;;
esac
exit 1
EOF
  chmod +x "$fake_bin/curl"
  cat >"$temp_home/proc-net-route" <<'EOF'
Iface   Destination Gateway     Flags RefCnt Use Metric Mask        MTU Window IRTT
eth0    00000000    0100A8C0    0003  0      0   0      00000000    0   0      0
EOF

  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" \
    AGENTCTL_MODEL_OVERRIDE="qwen2.5-coder:7b" \
    AGENTCTL_OLLAMA_ROUTE_FILE="$temp_home/proc-net-route" \
    -- run
  assert_status 1
  assert_contains "Local Ollama model is not available: qwen2.5-coder:7b"
  assert_contains "ollama pull qwen2.5-coder:7b"
  [ ! -e "$run_log" ] || fail "Did not expect Pi to launch when Ollama model is missing"
}

test_agent_sh_rejects_unknown_runtime() {
  begin_test "agent.sh rejects unknown runtimes predictably"

  local temp_home
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"

  run_agent_sh_capture "$temp_home" runtime info does-not-exist
  assert_status 1
  assert_contains "unsupported runtime: does-not-exist"
}

test_agent_sh_preferred_round_trip() {
  begin_test "agent.sh preferred set/get persists runtime selection"

  local temp_home
  local fake_bin
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  fake_bin="$(make_fake_runtime_bin "$temp_home" codex)"

  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" \
    -- preferred set codex
  assert_status 0

  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" \
    -- preferred get
  assert_status 0
  assert_contains "codex"
}

test_agent_sh_preferred_set_as_root_repairs_ownership() {
  begin_test "agent.sh preferred set as root hands config ownership back to the container user"

  local temp_home
  local fake_bin
  local ownership_log
  local expected_owner
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  fake_bin="$temp_home/bin"
  ownership_log="$temp_home/ownership.log"
  mkdir -p "$fake_bin" "$temp_home/home"
  expected_owner="$(stat -c '%u:%g' "$temp_home/home" 2>/dev/null || stat -f '%u:%g' "$temp_home/home")"
  make_fake_runtime_bin "$temp_home" codex >/dev/null

  cat >"$fake_bin/id" <<'EOF'
#!/bin/sh
if [ "$1" = "-u" ]; then
  printf '%s\n' 0
  exit 0
fi
exec /usr/bin/id "$@"
EOF
  chmod +x "$fake_bin/id"

  cat >"$fake_bin/chown" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >>"$ownership_log"
exit 0
EOF
  chmod +x "$fake_bin/chown"

  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" \
    -- preferred set codex
  assert_status 0
  grep -Fq "$expected_owner $temp_home/config/agentctl" "$ownership_log" || fail "Expected preferred set to repair config directory ownership"
  grep -Fq "$expected_owner $temp_home/config/agentctl/preferred-runtime" "$ownership_log" || fail "Expected preferred set to repair preferred-runtime ownership"
}

test_agent_sh_preferred_set_rejects_uninstalled_runtime() {
  begin_test "agent.sh preferred set rejects uninstalled runtimes"

  local temp_home
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"

  run_agent_sh_capture "$temp_home" preferred set claude
  assert_status 1
  assert_contains "runtime not installed: claude"
}

test_agent_sh_auth_read_rejects_invalid_codex_auth() {
  begin_test "agent.sh auth read rejects invalid codex auth data"

  local temp_home
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  mkdir -p "$temp_home/home/.codex"
  printf '%s' '{"tokens":{"refresh_token":""}}' >"$temp_home/home/.codex/auth.json"

  run_agent_sh_capture "$temp_home" auth read codex json_refresh_token
  assert_status 1
  assert_contains "invalid auth state:"
}

test_agent_sh_auth_write_rejects_invalid_codex_auth() {
  begin_test "agent.sh auth write rejects invalid codex auth data"

  local temp_home
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"

  run_agent_sh_capture_env "$temp_home" \
    PATH="/usr/bin:/bin" \
    -- auth write codex json_refresh_token '{}'
  assert_status 1
  assert_contains "invalid auth payload for codex"
}

test_agent_sh_auth_write_codex_does_not_require_user_config_dir() {
  begin_test "agent.sh auth write for codex does not require ~/.config/agentctl"

  local temp_home
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  mkdir -p "$temp_home/home/.config"
  chmod 500 "$temp_home/home/.config"

  run_agent_sh_capture_env "$temp_home" \
    PATH="/usr/bin:/bin" \
    -- auth write codex json_refresh_token '{"refresh_token":"token"}'
  assert_status 0
  jq -er '.refresh_token == "token"' "$temp_home/home/.codex/auth.json" >/dev/null || fail "Expected Codex auth to be written without ~/.config/agentctl"
}

test_agent_sh_claude_auth_read_includes_optional_home_state() {
  begin_test "agent.sh auth read returns claude credentials and minimal home state"

  local temp_home
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  mkdir -p "$temp_home/home/.claude"
  printf '%s' '{"claudeAiOauth":{"accessToken":"access-token","refreshToken":"refresh-token","expiresAt":1776462236852}}' >"$temp_home/home/.claude/.credentials.json"
  printf '%s' '{"installMethod":"native","userID":"abc123","oauthAccount":{"emailAddress":"user@example.com"},"hasCompletedOnboarding":true}' >"$temp_home/home/.claude.json"

  run_agent_sh_capture "$temp_home" auth read claude claude_ai_oauth_json
  assert_status 0
  printf '%s' "$RUN_OUTPUT" | jq -er '.claudeAiOauth.refreshToken == "refresh-token" and .claudeCodeState.oauthAccount.emailAddress == "user@example.com" and .claudeCodeState.hasCompletedOnboarding == true and (.claudeCodeState | has("installMethod") | not) and (.claudeCodeState | has("userID") | not)' >/dev/null || fail "Expected Claude auth payload with minimal home state, got: $RUN_OUTPUT"
}

test_agent_sh_claude_auth_read_rejects_invalid_credentials() {
  begin_test "agent.sh auth read rejects invalid claude auth data"

  local temp_home
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  mkdir -p "$temp_home/home/.claude"
  printf '%s' '{"claudeAiOauth":{"accessToken":"","refreshToken":"","expiresAt":0}}' >"$temp_home/home/.claude/.credentials.json"

  run_agent_sh_capture "$temp_home" auth read claude claude_ai_oauth_json
  assert_status 1
  assert_contains "invalid auth state:"
}

test_agent_sh_claude_auth_write_restores_credentials_and_home_state() {
  begin_test "agent.sh auth write restores claude credentials and minimal home state"

  local temp_home
  local fake_bin
  local auth_log
  local expected_owner
  local payload
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  fake_bin="$temp_home/bin"
  auth_log="$temp_home/auth.log"
  expected_owner="$(id -u):$(id -g)"
  mkdir -p "$fake_bin"
  payload='{"claudeAiOauth":{"accessToken":"access-token","refreshToken":"refresh-token","expiresAt":1776462236852},"claudeCodeState":{"oauthAccount":{"emailAddress":"user@example.com"},"hasCompletedOnboarding":true}}'

  cat >"$fake_bin/id" <<'EOF'
#!/bin/sh
if [ "$1" = "-u" ]; then
  printf '%s\n' 0
  exit 0
fi
exec /usr/bin/id "$@"
EOF
  chmod +x "$fake_bin/id"

  cat >"$fake_bin/chown" <<EOF
#!/bin/sh
printf 'chown %s\n' "\$*" >>"$auth_log"
exit 0
EOF
  chmod +x "$fake_bin/chown"

  run_agent_sh_capture_env "$temp_home" \
    PATH="$fake_bin:/usr/bin:/bin" \
    -- auth write claude claude_ai_oauth_json "$payload"
  assert_status 0
  grep -Fq "chown -R $expected_owner $temp_home/home/.claude" "$auth_log" || fail "Expected auth write to hand .claude ownership back to the container user"
  grep -Fq "chown $expected_owner $temp_home/home/.claude.json" "$auth_log" || fail "Expected auth write to hand .claude.json ownership back to the container user"
  jq -er '(.claudeAiOauth.refreshToken == "refresh-token") and (has("claudeCodeState") | not)' "$temp_home/home/.claude/.credentials.json" >/dev/null || fail "Expected Claude credentials file to contain only auth payload"
  jq -er '.oauthAccount.emailAddress == "user@example.com" and .hasCompletedOnboarding == true and (has("installMethod") | not) and (has("userID") | not)' "$temp_home/home/.claude.json" >/dev/null || fail "Expected Claude home state file to be restored minimally"
}

test_agent_sh_claude_auth_write_rejects_invalid_payload() {
  begin_test "agent.sh auth write rejects invalid claude auth data"

  local temp_home
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"

  run_agent_sh_capture_env "$temp_home" \
    PATH="/usr/bin:/bin" \
    -- auth write claude claude_ai_oauth_json '{}'
  assert_status 1
  assert_contains "invalid auth payload for claude"
}

test_agent_sh_state_export_includes_known_user_state() {
  begin_test "agent.sh state export includes codex, agentctl, and claude state"

  local temp_home
  local tar_file
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  tar_file="$temp_home/state.tar"

  mkdir -p \
    "$temp_home/home/.codex" \
    "$temp_home/home/.codex/packages/standalone/current/bin" \
    "$temp_home/home/.config/agentctl" \
    "$temp_home/home/.claude"
  printf '%s' 'codex-auth' >"$temp_home/home/.codex/auth.json"
  printf '%s' 'codex-binary' >"$temp_home/home/.codex/packages/standalone/current/bin/codex"
  printf '%s' 'claude' >"$temp_home/home/.config/agentctl/preferred-runtime"
  printf '%s' '{"claudeAiOauth":{"accessToken":"a","refreshToken":"b","expiresAt":1}}' >"$temp_home/home/.claude/.credentials.json"
  printf '%s' '{"hasCompletedOnboarding":true}' >"$temp_home/home/.claude.json"
  printf '%s' 'export PATH="$HOME/go/bin:$PATH"' >"$temp_home/home/.profile"
  printf '%s' 'alias ll="ls -la"' >"$temp_home/home/.bashrc"
  printf '%s' 'apk add --no-cache go' >"$temp_home/home/.bash_history"

  env -i \
    "HOME=$temp_home/home" \
    "XDG_CONFIG_HOME=$temp_home/home/.config" \
    "PATH=/usr/bin:/bin" \
    "AGENTCTL_TOOLS_HOME=$temp_home/tools" \
    "AGENTCTL_RUNTIME_REGISTRY_DIR=$TEST_ROOT/runtimes.d" \
    "AGENTCTL_RUNTIME_ADAPTER_DIR=$TEST_ROOT/runtimes" \
    "AGENTCTL_FEATURE_REGISTRY_DIR=$TEST_ROOT/features.d" \
    "AGENTCTL_FEATURE_ADAPTER_DIR=$TEST_ROOT/features" \
    /bin/bash "$TEST_ROOT/agent.sh" state export >"$tar_file"

  tar -tf "$tar_file" | grep -Fx '.codex/auth.json' >/dev/null || fail "Expected .codex/auth.json in exported state"
  if tar -tf "$tar_file" | grep -Fqx '.codex/packages/standalone/current/bin/codex'; then
    fail "Did not expect Codex package artifacts in legacy exported state"
  fi
  tar -tf "$tar_file" | grep -Fx '.config/agentctl/preferred-runtime' >/dev/null || fail "Expected preferred runtime in exported state"
  tar -tf "$tar_file" | grep -Fx '.claude/.credentials.json' >/dev/null || fail "Expected Claude credentials in exported state"
  tar -tf "$tar_file" | grep -Fx '.claude.json' >/dev/null || fail "Expected Claude home state in exported state"
  tar -tf "$tar_file" | grep -Fx '.profile' >/dev/null || fail "Expected .profile in exported state"
  tar -tf "$tar_file" | grep -Fx '.bashrc' >/dev/null || fail "Expected .bashrc in exported state"
  tar -tf "$tar_file" | grep -Fx '.bash_history' >/dev/null || fail "Expected .bash_history in exported state"
}

test_agent_sh_state_export_uses_installed_runtime_hooks() {
  begin_test "agent.sh state export uses installed runtime hooks instead of sweeping legacy runtime state"

  local temp_home
  local fake_bin
  local tar_file
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  tar_file="$temp_home/state.tar"
  fake_bin="$(make_fake_runtime_bin "$temp_home" codex)"

  mkdir -p \
    "$temp_home/home/.codex" \
    "$temp_home/home/.codex/packages/standalone/current/bin" \
    "$temp_home/home/.claude" \
    "$temp_home/home/.config/agentctl"
  printf '%s' 'codex-auth' >"$temp_home/home/.codex/auth.json"
  printf '%s' 'codex-binary' >"$temp_home/home/.codex/packages/standalone/current/bin/codex"
  printf '%s' '{"claudeAiOauth":{"accessToken":"a","refreshToken":"b","expiresAt":1}}' >"$temp_home/home/.claude/.credentials.json"
  printf '%s' '{"hasCompletedOnboarding":true}' >"$temp_home/home/.claude.json"
  printf '%s' 'codex' >"$temp_home/home/.config/agentctl/preferred-runtime"
  printf '%s' 'export PATH="$HOME/go/bin:$PATH"' >"$temp_home/home/.profile"

  env -i \
    "HOME=$temp_home/home" \
    "XDG_CONFIG_HOME=$temp_home/home/.config" \
    "PATH=$fake_bin:/usr/bin:/bin" \
    "AGENTCTL_TOOLS_HOME=$temp_home/tools" \
    "AGENTCTL_RUNTIME_REGISTRY_DIR=$TEST_ROOT/runtimes.d" \
    "AGENTCTL_RUNTIME_ADAPTER_DIR=$TEST_ROOT/runtimes" \
    "AGENTCTL_FEATURE_REGISTRY_DIR=$TEST_ROOT/features.d" \
    "AGENTCTL_FEATURE_ADAPTER_DIR=$TEST_ROOT/features" \
    /bin/bash "$TEST_ROOT/agent.sh" state export >"$tar_file"

  tar -tf "$tar_file" | grep -Fx '.codex/auth.json' >/dev/null || fail "Expected installed Codex runtime state in exported state"
  if tar -tf "$tar_file" | grep -Fqx '.codex/packages/standalone/current/bin/codex'; then
    fail "Did not expect Codex package artifacts in exported state"
  fi
  tar -tf "$tar_file" | grep -Fx '.config/agentctl/preferred-runtime' >/dev/null || fail "Expected generic agentctl state in exported state"
  tar -tf "$tar_file" | grep -Fx '.profile' >/dev/null || fail "Expected shell state in exported state"
  if tar -tf "$tar_file" | grep -Fqx '.claude/.credentials.json'; then
    fail "Did not expect Claude legacy state to be exported when only Codex is installed"
  fi
  if tar -tf "$tar_file" | grep -Fqx '.claude.json'; then
    fail "Did not expect Claude home state to be exported when only Codex is installed"
  fi
}

test_agent_sh_opencode_state_export_uses_runtime_hooks() {
  begin_test "agent.sh state export includes installed OpenCode state"

  local temp_home
  local fake_bin
  local tar_file
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  tar_file="$temp_home/state.tar"
  fake_bin="$(make_fake_runtime_bin "$temp_home" opencode)"

  mkdir -p \
    "$temp_home/home/.config/opencode" \
    "$temp_home/home/.local/share/opencode" \
    "$temp_home/home/.config/agentctl" \
    "$temp_home/home/.codex"
  printf '%s' '{"provider":{}}' >"$temp_home/home/.config/opencode/opencode.json"
  printf '%s' 'session' >"$temp_home/home/.local/share/opencode/session.db"
  printf '%s' 'token' >"$temp_home/home/.codex/auth.json"
  printf '%s' 'opencode' >"$temp_home/home/.config/agentctl/preferred-runtime"

  env -i \
    "HOME=$temp_home/home" \
    "XDG_CONFIG_HOME=$temp_home/home/.config" \
    "PATH=$fake_bin:/usr/bin:/bin" \
    "AGENTCTL_TOOLS_HOME=$temp_home/tools" \
    "AGENTCTL_RUNTIME_REGISTRY_DIR=$TEST_ROOT/runtimes.d" \
    "AGENTCTL_RUNTIME_ADAPTER_DIR=$TEST_ROOT/runtimes" \
    "AGENTCTL_FEATURE_REGISTRY_DIR=$TEST_ROOT/features.d" \
    "AGENTCTL_FEATURE_ADAPTER_DIR=$TEST_ROOT/features" \
    /bin/bash "$TEST_ROOT/agent.sh" state export >"$tar_file"

  tar -tf "$tar_file" | grep -Fx '.config/opencode/opencode.json' >/dev/null || fail "Expected OpenCode config in exported state"
  tar -tf "$tar_file" | grep -Fx '.local/share/opencode/session.db' >/dev/null || fail "Expected OpenCode share state in exported state"
  tar -tf "$tar_file" | grep -Fx '.config/agentctl/preferred-runtime' >/dev/null || fail "Expected agentctl state in exported state"
  if tar -tf "$tar_file" | grep -Fqx '.codex/auth.json'; then
    fail "Did not expect Codex legacy state to be exported when only OpenCode is installed"
  fi
}

test_agent_sh_qwen_state_export_uses_runtime_hooks() {
  begin_test "agent.sh state export includes installed Qwen state"

  local temp_home
  local fake_bin
  local tar_file
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  tar_file="$temp_home/state.tar"
  fake_bin="$(make_fake_runtime_bin "$temp_home" qwen)"

  mkdir -p \
    "$temp_home/home/.qwen" \
    "$temp_home/home/.config/agentctl" \
    "$temp_home/home/.codex"
  printf '%s' '{"model":{"name":"gpt-oss:20b"}}' >"$temp_home/home/.qwen/settings.json"
  printf '%s' 'session' >"$temp_home/home/.qwen/session.json"
  printf '%s' 'token' >"$temp_home/home/.codex/auth.json"
  printf '%s' 'qwen' >"$temp_home/home/.config/agentctl/preferred-runtime"

  env -i \
    "HOME=$temp_home/home" \
    "XDG_CONFIG_HOME=$temp_home/home/.config" \
    "PATH=$fake_bin:/usr/bin:/bin" \
    "AGENTCTL_TOOLS_HOME=$temp_home/tools" \
    "AGENTCTL_RUNTIME_REGISTRY_DIR=$TEST_ROOT/runtimes.d" \
    "AGENTCTL_RUNTIME_ADAPTER_DIR=$TEST_ROOT/runtimes" \
    "AGENTCTL_FEATURE_REGISTRY_DIR=$TEST_ROOT/features.d" \
    "AGENTCTL_FEATURE_ADAPTER_DIR=$TEST_ROOT/features" \
    /bin/bash "$TEST_ROOT/agent.sh" state export >"$tar_file"

  tar -tf "$tar_file" | grep -Fx '.qwen/settings.json' >/dev/null || fail "Expected Qwen settings in exported state"
  tar -tf "$tar_file" | grep -Fx '.qwen/session.json' >/dev/null || fail "Expected Qwen runtime state in exported state"
  tar -tf "$tar_file" | grep -Fx '.config/agentctl/preferred-runtime' >/dev/null || fail "Expected agentctl state in exported state"
  if tar -tf "$tar_file" | grep -Fqx '.codex/auth.json'; then
    fail "Did not expect Codex legacy state to be exported when only Qwen is installed"
  fi
}

test_agent_sh_pi_state_export_uses_runtime_hooks() {
  begin_test "agent.sh state export includes installed Pi state"

  local temp_home
  local fake_bin
  local tar_file
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  tar_file="$temp_home/state.tar"
  fake_bin="$(make_fake_runtime_bin "$temp_home" pi)"

  mkdir -p \
    "$temp_home/home/.pi/agent/sessions" \
    "$temp_home/home/.config/agentctl" \
    "$temp_home/home/.codex"
  printf '%s' '{"providers":{"ollama":{}}}' >"$temp_home/home/.pi/agent/models.json"
  printf '%s' 'session' >"$temp_home/home/.pi/agent/sessions/session.jsonl"
  printf '%s' 'token' >"$temp_home/home/.codex/auth.json"
  printf '%s' 'pi' >"$temp_home/home/.config/agentctl/preferred-runtime"

  env -i \
    "HOME=$temp_home/home" \
    "XDG_CONFIG_HOME=$temp_home/home/.config" \
    "PATH=$fake_bin:/usr/bin:/bin" \
    "AGENTCTL_TOOLS_HOME=$temp_home/tools" \
    "AGENTCTL_RUNTIME_REGISTRY_DIR=$TEST_ROOT/runtimes.d" \
    "AGENTCTL_RUNTIME_ADAPTER_DIR=$TEST_ROOT/runtimes" \
    "AGENTCTL_FEATURE_REGISTRY_DIR=$TEST_ROOT/features.d" \
    "AGENTCTL_FEATURE_ADAPTER_DIR=$TEST_ROOT/features" \
    /bin/bash "$TEST_ROOT/agent.sh" state export >"$tar_file"

  tar -tf "$tar_file" | grep -Fx '.pi/agent/models.json' >/dev/null || fail "Expected Pi models config in exported state"
  tar -tf "$tar_file" | grep -Fx '.pi/agent/sessions/session.jsonl' >/dev/null || fail "Expected Pi session state in exported state"
  tar -tf "$tar_file" | grep -Fx '.config/agentctl/preferred-runtime' >/dev/null || fail "Expected agentctl state in exported state"
  if tar -tf "$tar_file" | grep -Fqx '.codex/auth.json'; then
    fail "Did not expect Codex legacy state to be exported when only Pi is installed"
  fi
}

test_agent_sh_state_export_continues_after_missing_optional_runtime_paths() {
  begin_test "agent.sh state export checks every installed runtime when optional paths are absent"

  local temp_home
  local fake_bin
  local runtime
  local tar_file
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  tar_file="$temp_home/state.tar"
  for runtime in claude codex opencode pi qwen; do
    make_fake_runtime_bin "$temp_home" "$runtime" >/dev/null
  done
  fake_bin="$temp_home/bin"

  mkdir -p \
    "$temp_home/home/.claude" \
    "$temp_home/home/.codex" \
    "$temp_home/home/.config/opencode" \
    "$temp_home/home/.qwen"
  printf '%s' 'claude-state' >"$temp_home/home/.claude/settings.json"
  printf '%s' 'codex-state' >"$temp_home/home/.codex/history.jsonl"
  printf '%s' 'opencode-state' >"$temp_home/home/.config/opencode/opencode.json"
  printf '%s' 'qwen-state' >"$temp_home/home/.qwen/settings.json"

  env -i \
    "HOME=$temp_home/home" \
    "XDG_CONFIG_HOME=$temp_home/home/.config" \
    "PATH=$fake_bin:/usr/bin:/bin" \
    "AGENTCTL_TOOLS_HOME=$temp_home/tools" \
    "AGENTCTL_RUNTIME_REGISTRY_DIR=$TEST_ROOT/runtimes.d" \
    "AGENTCTL_RUNTIME_ADAPTER_DIR=$TEST_ROOT/runtimes" \
    "AGENTCTL_FEATURE_REGISTRY_DIR=$TEST_ROOT/features.d" \
    "AGENTCTL_FEATURE_ADAPTER_DIR=$TEST_ROOT/features" \
    /bin/bash "$TEST_ROOT/agent.sh" state export >"$tar_file"

  tar -tf "$tar_file" | grep -Fx '.claude/settings.json' >/dev/null || fail "Expected Claude state in multi-runtime export"
  tar -tf "$tar_file" | grep -Fx '.codex/history.jsonl' >/dev/null || fail "Expected Codex state after missing optional Claude state"
  tar -tf "$tar_file" | grep -Fx '.config/opencode/opencode.json' >/dev/null || fail "Expected partial OpenCode state in multi-runtime export"
  tar -tf "$tar_file" | grep -Fx '.qwen/settings.json' >/dev/null || fail "Expected Qwen state after missing Pi state"
}

test_agent_sh_state_import_continues_after_missing_optional_runtime_paths() {
  begin_test "agent.sh state import cleans every installed runtime when optional paths are absent"

  local temp_home
  local fake_bin
  local runtime
  local tar_file
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  tar_file="$temp_home/state.tar"
  for runtime in claude codex opencode pi qwen; do
    make_fake_runtime_bin "$temp_home" "$runtime" >/dev/null
  done
  fake_bin="$temp_home/bin"

  mkdir -p \
    "$temp_home/archive/.config/agentctl" \
    "$temp_home/home/.claude" \
    "$temp_home/home/.codex" \
    "$temp_home/home/.config/opencode" \
    "$temp_home/home/.qwen"
  printf '%s' 'restored' >"$temp_home/archive/.config/agentctl/preferred-runtime"
  printf '%s' 'stale-claude' >"$temp_home/home/.claude/settings.json"
  printf '%s' 'stale-codex' >"$temp_home/home/.codex/history.jsonl"
  printf '%s' 'stale-opencode' >"$temp_home/home/.config/opencode/opencode.json"
  printf '%s' 'stale-qwen' >"$temp_home/home/.qwen/settings.json"
  tar -C "$temp_home/archive" -cf "$tar_file" .config/agentctl

  env -i \
    "HOME=$temp_home/home" \
    "XDG_CONFIG_HOME=$temp_home/home/.config" \
    "PATH=$fake_bin:/usr/bin:/bin" \
    "AGENTCTL_TOOLS_HOME=$temp_home/tools" \
    "AGENTCTL_RUNTIME_REGISTRY_DIR=$TEST_ROOT/runtimes.d" \
    "AGENTCTL_RUNTIME_ADAPTER_DIR=$TEST_ROOT/runtimes" \
    "AGENTCTL_FEATURE_REGISTRY_DIR=$TEST_ROOT/features.d" \
    "AGENTCTL_FEATURE_ADAPTER_DIR=$TEST_ROOT/features" \
    /bin/bash "$TEST_ROOT/agent.sh" state import <"$tar_file"

  [ ! -e "$temp_home/home/.claude/settings.json" ] || fail "Expected stale Claude state to be cleared"
  [ ! -e "$temp_home/home/.codex/history.jsonl" ] || fail "Expected stale Codex state after Claude to be cleared"
  [ ! -e "$temp_home/home/.config/opencode/opencode.json" ] || fail "Expected stale OpenCode state to be cleared"
  [ ! -e "$temp_home/home/.qwen/settings.json" ] || fail "Expected stale Qwen state after missing Pi state to be cleared"
  [ "$(cat "$temp_home/home/.config/agentctl/preferred-runtime")" = "restored" ] || fail "Expected imported agentctl state"
}

test_agent_sh_state_paths_fail_before_export_or_import_mutation() {
  begin_test "agent.sh propagates runtime state hook failures before exporting or importing"

  local temp_home
  local fake_bin
  local adapter_dir
  local tar_file
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  fake_bin="$(make_fake_runtime_bin "$temp_home" claude)"
  adapter_dir="$temp_home/runtimes"
  tar_file="$temp_home/state.tar"
  mkdir -p "$adapter_dir" "$temp_home/archive/.config/agentctl" "$temp_home/home/.config/agentctl"
  printf '%s' 'archive-state' >"$temp_home/archive/.config/agentctl/preferred-runtime"
  printf '%s' 'original-state' >"$temp_home/home/.config/agentctl/preferred-runtime"
  tar -C "$temp_home/archive" -cf "$tar_file" .config/agentctl
  cat >"$adapter_dir/claude.sh" <<'EOF'
agent_runtime_state_paths() {
  return 42
}
EOF

  run_capture env -i \
    "HOME=$temp_home/home" \
    "XDG_CONFIG_HOME=$temp_home/home/.config" \
    "PATH=$fake_bin:/usr/bin:/bin" \
    "AGENTCTL_TOOLS_HOME=$temp_home/tools" \
    "AGENTCTL_RUNTIME_REGISTRY_DIR=$TEST_ROOT/runtimes.d" \
    "AGENTCTL_RUNTIME_ADAPTER_DIR=$adapter_dir" \
    "AGENTCTL_FEATURE_REGISTRY_DIR=$TEST_ROOT/features.d" \
    "AGENTCTL_FEATURE_ADAPTER_DIR=$TEST_ROOT/features" \
    /bin/bash "$TEST_ROOT/agent.sh" state export
  assert_status 1
  assert_contains "failed to enumerate state export paths"

  if env -i \
    "HOME=$temp_home/home" \
    "XDG_CONFIG_HOME=$temp_home/home/.config" \
    "PATH=$fake_bin:/usr/bin:/bin" \
    "AGENTCTL_TOOLS_HOME=$temp_home/tools" \
    "AGENTCTL_RUNTIME_REGISTRY_DIR=$TEST_ROOT/runtimes.d" \
    "AGENTCTL_RUNTIME_ADAPTER_DIR=$adapter_dir" \
    "AGENTCTL_FEATURE_REGISTRY_DIR=$TEST_ROOT/features.d" \
    "AGENTCTL_FEATURE_ADAPTER_DIR=$TEST_ROOT/features" \
    /bin/bash "$TEST_ROOT/agent.sh" state import <"$tar_file" >"$temp_home/import.log" 2>&1; then
    fail "Expected state import to reject a failed runtime path hook"
  fi
  grep -Fq "failed to enumerate state import paths" "$temp_home/import.log" || fail "Expected state import path failure diagnostic"
  [ "$(cat "$temp_home/home/.config/agentctl/preferred-runtime")" = "original-state" ] || fail "Expected failed import enumeration to preserve existing state"
}

test_backup_codex_config_from_export_excludes_codex_packages() {
  begin_test "export fallback backup excludes Codex package cache"

  load_agentctl_functions

  local temp_dir
  local export_file
  local backup_file
  local extract_root
  temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-fallback-export.XXXXXX")"
  register_dir_cleanup "$temp_dir"
  export_file="$temp_dir/rootfs.tar"
  backup_file="$temp_dir/state.tar"
  extract_root="$temp_dir/extracted"
  : >"$export_file"

  extract_export_root() {
    local extract_root="$2"
    mkdir -p \
      "$extract_root/home/coder/.codex/packages/standalone/current/bin" \
      "$extract_root/home/coder/.codex/sessions" \
      "$extract_root/home/coder/.config/agentctl" \
      "$extract_root/home/coder/.config/opencode" \
      "$extract_root/home/coder/.local/share/opencode" \
      "$extract_root/home/coder/.pi/agent/sessions" \
      "$extract_root/home/coder/.qwen" \
      "$extract_root/opt/agentctl/codex"
    printf '%s' 'token' >"$extract_root/home/coder/.codex/auth.json"
    printf '%s' 'session' >"$extract_root/home/coder/.codex/sessions/session.jsonl"
    printf '%s' 'binary-cache' >"$extract_root/home/coder/.codex/packages/standalone/current/bin/codex"
    printf '%s' 'codex' >"$extract_root/home/coder/.config/agentctl/preferred-runtime"
    printf '%s' 'opencode-config' >"$extract_root/home/coder/.config/opencode/opencode.json"
    printf '%s' 'opencode-session' >"$extract_root/home/coder/.local/share/opencode/session.db"
    printf '%s' 'pi-session' >"$extract_root/home/coder/.pi/agent/sessions/session.jsonl"
    printf '%s' 'qwen-config' >"$extract_root/home/coder/.qwen/settings.json"
    printf '%s' 'tool-cache' >"$extract_root/opt/agentctl/codex/package"
  }

  run_capture backup_codex_config_from_export "$export_file" "$backup_file" "$extract_root"
  assert_status 0

  tar -tf "$backup_file" | grep -Fx '.codex/auth.json' >/dev/null || fail "Expected Codex auth in export fallback backup"
  tar -tf "$backup_file" | grep -Fx '.codex/sessions/session.jsonl' >/dev/null || fail "Expected Codex sessions in export fallback backup"
  tar -tf "$backup_file" | grep -Fx '.config/agentctl/preferred-runtime' >/dev/null || fail "Expected agentctl state in export fallback backup"
  tar -tf "$backup_file" | grep -Fx '.config/opencode/opencode.json' >/dev/null || fail "Expected OpenCode config in export fallback backup"
  tar -tf "$backup_file" | grep -Fx '.local/share/opencode/session.db' >/dev/null || fail "Expected OpenCode data in export fallback backup"
  tar -tf "$backup_file" | grep -Fx '.pi/agent/sessions/session.jsonl' >/dev/null || fail "Expected Pi state in export fallback backup"
  tar -tf "$backup_file" | grep -Fx '.qwen/settings.json' >/dev/null || fail "Expected Qwen state in export fallback backup"
  if tar -tf "$backup_file" | grep -Eq '^\.codex/packages(/|$)|^opt/agentctl(/|$)'; then
    tar -tf "$backup_file" >&2
    fail "Did not expect Codex packages or tool home in export fallback backup"
  fi
}

test_verify_state_backup_inventory_rejects_omitted_runtime_state() {
  begin_test "upgrade backup inventory rejects omitted source runtime state"

  load_agentctl_functions

  local temp_dir
  local backup_file
  local expected_inventory
  temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-state-inventory.XXXXXX")"
  register_dir_cleanup "$temp_dir"
  backup_file="$temp_dir/state.tar"
  mkdir -p "$temp_dir/home/.claude"
  printf '%s' 'claude-state' >"$temp_dir/home/.claude/settings.json"
  tar -C "$temp_dir/home" -cf "$backup_file" .claude
  expected_inventory=$'codex\t3\nclaude\t1\nopencode\t0\npi\t0\nqwen\t0'

  run_capture verify_state_backup_inventory "$expected_inventory" "$backup_file"
  assert_status 1
  assert_contains "Runtime state backup verification failed for codex: source has 3 preservable item(s), archive has 0"
}

test_verify_state_backup_inventory_accepts_complete_state_and_ignores_codex_packages() {
  begin_test "upgrade backup inventory accepts complete runtime state without Codex packages or sockets"

  load_agentctl_functions

  local temp_dir
  local backup_file
  local expected_inventory root_inventory container_inventory
  temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-state-inventory.XXXXXX")"
  register_dir_cleanup "$temp_dir"
  backup_file="$temp_dir/state.tar"
  mkdir -p \
    "$temp_dir/home/.codex/packages/standalone/current/bin" \
    "$temp_dir/home/.codex/sessions" \
    "$temp_dir/home/.codex/app-server-daemon" \
    "$temp_dir/home/.config/opencode"
  printf '%s' 'auth' >"$temp_dir/home/.codex/auth.json"
  printf '%s' 'session' >"$temp_dir/home/.codex/sessions/session.jsonl"
  printf '%s' 'package' >"$temp_dir/home/.codex/packages/standalone/current/bin/codex"
  printf '%s' 'config' >"$temp_dir/home/.config/opencode/opencode.json"
  ln -s missing.jsonl "$temp_dir/home/.codex/sessions/link.jsonl"
  (
    cd "$temp_dir/home"
    # Use relative socket paths to fit Darwin's sockaddr_un limit.
    python3 - .codex/app-server-daemon/daemon-updater.sock .config/opencode/server.sock <<'PYTHON'
import socket
import sys

for path in sys.argv[1:]:
    with socket.socket(socket.AF_UNIX) as sock:
        sock.bind(path)
PYTHON
  )
  tar -C "$temp_dir/home" -cf "$backup_file" .codex/auth.json .codex/sessions .config/opencode/opencode.json
  expected_inventory=$'codex\t3\nclaude\t0\nopencode\t1\npi\t0\nqwen\t0'

  root_inventory="$(runtime_state_inventory_from_root "$temp_dir/home")"
  [ "$root_inventory" = "$expected_inventory" ] || fail "Unexpected exported filesystem inventory: $root_inventory"

  local CONTAINER_CMD=inventory_container
  inventory_container() {
    while [ "$1" != -lc ]; do shift; done
    local script="${2/\/home\/coder/\"\$FIXTURE_HOME\"}"
    FIXTURE_HOME="$temp_dir/home" sh -c "$script" "$3" "$4"
  }
  container_inventory="$(runtime_state_inventory_from_container unit-test-container 0)"
  [ "$container_inventory" = "$expected_inventory" ] || fail "Unexpected live container inventory: $container_inventory"

  run_capture verify_state_backup_inventory "$expected_inventory" "$backup_file"
  assert_status 0
}

test_backup_codex_config_aborts_on_partial_state_export() {
  begin_test "live state backup aborts when contract export omits source runtime state"

  load_agentctl_functions

  local temp_dir
  local partial_archive
  local backup_file
  temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-state-inventory.XXXXXX")"
  register_dir_cleanup "$temp_dir"
  partial_archive="$temp_dir/partial.tar"
  backup_file="$temp_dir/backup.tar"
  mkdir -p "$temp_dir/home/.claude"
  printf '%s' 'claude-state' >"$temp_dir/home/.claude/settings.json"
  tar -C "$temp_dir/home" -cf "$partial_archive" .claude

  container_supports_state_contract() { return 0; }
  runtime_state_inventory_from_container() {
    printf 'codex\t1\nclaude\t1\nopencode\t0\npi\t0\nqwen\t0\n'
  }
  CONTAINER_CMD=container
  container() {
    cat "$partial_archive"
  }
  backup_wrapper() {
    ( backup_codex_config unit-test-container "$backup_file" )
  }

  run_capture backup_wrapper
  assert_status 1
  assert_contains "Runtime state backup verification failed for codex"
  assert_contains "The source container has not been removed"
}

test_backup_known_state_from_container_excludes_codex_packages() {
  begin_test "legacy container backup excludes Codex package cache"

  load_agentctl_functions

  local temp_dir
  local fake_home
  local fake_bin
  local backup_file
  local old_container_cmd
  temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-known-state.XXXXXX")"
  register_dir_cleanup "$temp_dir"
  fake_home="$temp_dir/home/coder"
  fake_bin="$temp_dir/bin"
  backup_file="$temp_dir/state.tar"
  mkdir -p \
    "$fake_home/.codex/packages/standalone/current/bin" \
    "$fake_home/.codex/sessions" \
    "$fake_home/.config/agentctl" \
    "$temp_dir/opt/agentctl/codex" \
    "$fake_bin"
  printf '%s' 'token' >"$fake_home/.codex/auth.json"
  printf '%s' 'session' >"$fake_home/.codex/sessions/session.jsonl"
  printf '%s' 'binary-cache' >"$fake_home/.codex/packages/standalone/current/bin/codex"
  printf '%s' 'codex' >"$fake_home/.config/agentctl/preferred-runtime"
  printf '%s' 'tool-cache' >"$temp_dir/opt/agentctl/codex/package"

  cat >"$fake_bin/container" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [ "$1" != "exec" ]; then
  printf 'unexpected container command: %s\n' "$*" >&2
  exit 2
fi
shift
while [ $# -gt 0 ]; do
  case "$1" in
    -i)
      shift
      ;;
    unit-test-container)
      shift
      ;;
    --inh-caps=*|--ambient-caps=*|--no-new-privs)
      shift
      ;;
    sh)
      shift
      [ "${1:-}" = "-lc" ] || exit 2
      shift
      script="${1:-}"
      script="${script//\/home\/coder/$FAKE_CONTAINER_HOME}"
      exec sh -lc "$script"
      ;;
    *)
      shift
      ;;
  esac
done
EOF
  chmod +x "$fake_bin/container"

  old_container_cmd="$CONTAINER_CMD"
  CONTAINER_CMD="$fake_bin/container"
  FAKE_CONTAINER_HOME="$fake_home"
  export FAKE_CONTAINER_HOME

  run_capture backup_known_state_from_container unit-test-container "$backup_file"
  assert_status 0
  CONTAINER_CMD="$old_container_cmd"

  tar -tf "$backup_file" | grep -Fx '.codex/auth.json' >/dev/null || fail "Expected Codex auth in legacy backup"
  tar -tf "$backup_file" | grep -Fx '.codex/sessions/session.jsonl' >/dev/null || fail "Expected Codex sessions in legacy backup"
  tar -tf "$backup_file" | grep -Fx '.config/agentctl/preferred-runtime' >/dev/null || fail "Expected agentctl state in legacy backup"
  if tar -tf "$backup_file" | grep -Eq '^\.codex/packages(/|$)|^opt/agentctl(/|$)'; then
    tar -tf "$backup_file" >&2
    fail "Did not expect Codex packages or tool home in legacy backup"
  fi
}

test_agent_sh_state_import_restores_known_user_state() {
  begin_test "agent.sh state import restores codex, agentctl, and claude state"

  local source_home
  local target_home
  local tar_file
  source_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  target_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$source_home"
  register_dir_cleanup "$target_home"
  tar_file="$source_home/state.tar"

  mkdir -p \
    "$source_home/home/.codex" \
    "$source_home/home/.config/agentctl" \
    "$source_home/home/.claude"
  printf '%s' 'codex-auth' >"$source_home/home/.codex/auth.json"
  printf '%s' 'claude' >"$source_home/home/.config/agentctl/preferred-runtime"
  printf '%s' '{"claudeAiOauth":{"accessToken":"a","refreshToken":"b","expiresAt":1}}' >"$source_home/home/.claude/.credentials.json"
  printf '%s' '{"hasCompletedOnboarding":true}' >"$source_home/home/.claude.json"
  printf '%s' 'export PATH="$HOME/go/bin:$PATH"' >"$source_home/home/.profile"
  printf '%s' 'alias ll="ls -la"' >"$source_home/home/.bashrc"
  printf '%s' 'apk add --no-cache go' >"$source_home/home/.bash_history"

  env -i \
    "HOME=$source_home/home" \
    "XDG_CONFIG_HOME=$source_home/home/.config" \
    "PATH=/usr/bin:/bin" \
    "AGENTCTL_TOOLS_HOME=$source_home/tools" \
    "AGENTCTL_RUNTIME_REGISTRY_DIR=$TEST_ROOT/runtimes.d" \
    "AGENTCTL_RUNTIME_ADAPTER_DIR=$TEST_ROOT/runtimes" \
    "AGENTCTL_FEATURE_REGISTRY_DIR=$TEST_ROOT/features.d" \
    "AGENTCTL_FEATURE_ADAPTER_DIR=$TEST_ROOT/features" \
    /bin/bash "$TEST_ROOT/agent.sh" state export >"$tar_file"

  env -i \
    "HOME=$target_home/home" \
    "XDG_CONFIG_HOME=$target_home/home/.config" \
    "PATH=/usr/bin:/bin" \
    "AGENTCTL_TOOLS_HOME=$target_home/tools" \
    "AGENTCTL_RUNTIME_REGISTRY_DIR=$TEST_ROOT/runtimes.d" \
    "AGENTCTL_RUNTIME_ADAPTER_DIR=$TEST_ROOT/runtimes" \
    "AGENTCTL_FEATURE_REGISTRY_DIR=$TEST_ROOT/features.d" \
    "AGENTCTL_FEATURE_ADAPTER_DIR=$TEST_ROOT/features" \
    /bin/bash "$TEST_ROOT/agent.sh" state import <"$tar_file"

  [ "$(cat "$target_home/home/.codex/auth.json")" = "codex-auth" ] || fail "Expected Codex auth to be restored"
  [ "$(cat "$target_home/home/.config/agentctl/preferred-runtime")" = "claude" ] || fail "Expected preferred runtime to be restored"
  jq -er '.claudeAiOauth.refreshToken == "b"' "$target_home/home/.claude/.credentials.json" >/dev/null || fail "Expected Claude credentials to be restored"
  jq -er '.hasCompletedOnboarding == true' "$target_home/home/.claude.json" >/dev/null || fail "Expected Claude home state to be restored"
  grep -Fq 'go/bin' "$target_home/home/.profile" || fail "Expected .profile to be restored"
  grep -Fq 'alias ll=' "$target_home/home/.bashrc" || fail "Expected .bashrc to be restored"
  grep -Fq 'apk add --no-cache go' "$target_home/home/.bash_history" || fail "Expected .bash_history to be restored"
}

test_agent_sh_state_import_uses_installed_runtime_hooks() {
  begin_test "agent.sh state import clears only installed runtime state plus generic agentctl state"

  local source_home
  local target_home
  local fake_bin
  local tar_file
  source_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  target_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$source_home"
  register_dir_cleanup "$target_home"
  tar_file="$source_home/state.tar"
  fake_bin="$(make_fake_runtime_bin "$target_home" codex)"

  mkdir -p \
    "$source_home/home/.codex" \
    "$source_home/home/.config/agentctl"
  printf '%s' 'codex-auth' >"$source_home/home/.codex/auth.json"
  printf '%s' 'codex' >"$source_home/home/.config/agentctl/preferred-runtime"
  printf '%s' 'export PATH="$HOME/go/bin:$PATH"' >"$source_home/home/.profile"

  env -i \
    "HOME=$source_home/home" \
    "XDG_CONFIG_HOME=$source_home/home/.config" \
    "PATH=/usr/bin:/bin" \
    "AGENTCTL_TOOLS_HOME=$source_home/tools" \
    "AGENTCTL_RUNTIME_REGISTRY_DIR=$TEST_ROOT/runtimes.d" \
    "AGENTCTL_RUNTIME_ADAPTER_DIR=$TEST_ROOT/runtimes" \
    "AGENTCTL_FEATURE_REGISTRY_DIR=$TEST_ROOT/features.d" \
    "AGENTCTL_FEATURE_ADAPTER_DIR=$TEST_ROOT/features" \
    /bin/bash "$TEST_ROOT/agent.sh" state export >"$tar_file"

  mkdir -p "$target_home/home/.codex/packages/standalone/current/bin" "$target_home/home/.claude"
  printf '%s' 'stale-codex' >"$target_home/home/.codex/auth.json"
  printf '%s' 'image-codex-binary' >"$target_home/home/.codex/packages/standalone/current/bin/codex"
  printf '%s' '{"claudeAiOauth":{"accessToken":"stale","refreshToken":"keep","expiresAt":1}}' >"$target_home/home/.claude/.credentials.json"

  env -i \
    "HOME=$target_home/home" \
    "XDG_CONFIG_HOME=$target_home/home/.config" \
    "PATH=$fake_bin:/usr/bin:/bin" \
    "AGENTCTL_TOOLS_HOME=$target_home/tools" \
    "AGENTCTL_RUNTIME_REGISTRY_DIR=$TEST_ROOT/runtimes.d" \
    "AGENTCTL_RUNTIME_ADAPTER_DIR=$TEST_ROOT/runtimes" \
    "AGENTCTL_FEATURE_REGISTRY_DIR=$TEST_ROOT/features.d" \
    "AGENTCTL_FEATURE_ADAPTER_DIR=$TEST_ROOT/features" \
    /bin/bash "$TEST_ROOT/agent.sh" state import <"$tar_file"

  [ "$(cat "$target_home/home/.codex/auth.json")" = "codex-auth" ] || fail "Expected installed Codex runtime state to be restored"
  [ "$(cat "$target_home/home/.codex/packages/standalone/current/bin/codex")" = "image-codex-binary" ] || fail "Expected image-owned Codex package artifacts to survive state import"
  [ "$(cat "$target_home/home/.config/agentctl/preferred-runtime")" = "codex" ] || fail "Expected generic agentctl state to be restored"
  grep -Fq 'go/bin' "$target_home/home/.profile" || fail "Expected shell state to be restored"
  jq -er '.claudeAiOauth.refreshToken == "keep"' "$target_home/home/.claude/.credentials.json" >/dev/null || fail "Expected unrelated Claude legacy state to remain untouched when Claude is not installed"
}

test_agent_sh_state_import_preserves_image_owned_codex_packages() {
  begin_test "agent.sh state import preserves image-owned codex packages"

  local source_home
  local target_home
  local fake_bin
  local tar_file
  source_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  target_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$source_home"
  register_dir_cleanup "$target_home"
  tar_file="$source_home/state.tar"
  fake_bin="$(make_fake_runtime_bin "$target_home" codex)"

  mkdir -p \
    "$source_home/home/.codex/packages/standalone/current/bin" \
    "$target_home/home/.codex/packages/standalone/current/bin"
  printf '%s' 'restored-auth' >"$source_home/home/.codex/auth.json"
  printf '%s' 'stale-codex-binary' >"$source_home/home/.codex/packages/standalone/current/bin/codex"
  printf '%s' 'image-codex-binary' >"$target_home/home/.codex/packages/standalone/current/bin/codex"
  tar -C "$source_home/home" -cf "$tar_file" .codex

  env -i \
    "HOME=$target_home/home" \
    "XDG_CONFIG_HOME=$target_home/home/.config" \
    "PATH=$fake_bin:/usr/bin:/bin" \
    "AGENTCTL_TOOLS_HOME=$target_home/tools" \
    "AGENTCTL_RUNTIME_REGISTRY_DIR=$TEST_ROOT/runtimes.d" \
    "AGENTCTL_RUNTIME_ADAPTER_DIR=$TEST_ROOT/runtimes" \
    "AGENTCTL_FEATURE_REGISTRY_DIR=$TEST_ROOT/features.d" \
    "AGENTCTL_FEATURE_ADAPTER_DIR=$TEST_ROOT/features" \
    /bin/bash "$TEST_ROOT/agent.sh" state import <"$tar_file"

  [ "$(cat "$target_home/home/.codex/auth.json")" = "restored-auth" ] || fail "Expected Codex auth state to be restored"
  [ "$(cat "$target_home/home/.codex/packages/standalone/current/bin/codex")" = "image-codex-binary" ] || fail "Expected image-owned Codex packages to survive stale package state import"
}

test_agent_sh_state_import_with_empty_stdin_preserves_existing_state() {
  begin_test "agent.sh state import with empty stdin preserves existing state"

  local temp_home
  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agent-sh-unit.XXXXXX")"
  register_dir_cleanup "$temp_home"
  mkdir -p "$temp_home/home/.codex"
  printf '%s' 'keep-me' >"$temp_home/home/.codex/auth.json"

  env -i \
    "HOME=$temp_home/home" \
    "XDG_CONFIG_HOME=$temp_home/home/.config" \
    "PATH=/usr/bin:/bin" \
    "AGENTCTL_TOOLS_HOME=$temp_home/tools" \
    "AGENTCTL_RUNTIME_REGISTRY_DIR=$TEST_ROOT/runtimes.d" \
    "AGENTCTL_RUNTIME_ADAPTER_DIR=$TEST_ROOT/runtimes" \
    "AGENTCTL_FEATURE_REGISTRY_DIR=$TEST_ROOT/features.d" \
    "AGENTCTL_FEATURE_ADAPTER_DIR=$TEST_ROOT/features" \
    /bin/bash "$TEST_ROOT/agent.sh" state import </dev/null

  [ "$(cat "$temp_home/home/.codex/auth.json")" = "keep-me" ] || fail "Expected existing state to survive empty state import"
}

test_state_backup_keeps_mounted_home_boundary() {
  begin_test "state backup passes mounted home boundaries to the portability worker"

  load_agentctl_functions
  local capture_dir
  capture_dir="$(mktemp -d)"
  register_dir_cleanup "$capture_dir"
  mkdir "$capture_dir/home" "$capture_dir/other"
  ln -s "$capture_dir/other" "$capture_dir/home/.codex"
  require_container() { :; }
  container_exists() { [ "$1" = source ]; }
  container_running() { return 1; }
  remote_control_lock_acquire() { :; }
  remote_control_lock_release() { :; }
  CONTAINER_CMD=container
  container() {
    [ "$1" = inspect ] && [ "$2" = source ] || return 1
    jq -nc --arg home "$capture_dir/home" '{configuration:{mounts:[{source:$home,destination:"/home/coder"}]}}'
  }
  python3() {
    [ "$3" = backup ] && [ "$4" = --mounted-home ] && [ "$5" = "$capture_dir/home" ] || return 1
    printf '%s\n' 'mounted source boundary forwarded'
  }
  run_capture state_cmd backup --name source --out "$capture_dir/bundle.tar"
  assert_status 0
  assert_contains "mounted source boundary forwarded"
  unset -f python3 container
}

test_state_restore_attaches_stdin_and_leaves_target_stopped() {
  begin_test "state restore verifies before lifecycle changes and streams the scoped archive"

  load_agentctl_functions
  local restore_dir
  restore_dir="$(mktemp -d)"
  register_dir_cleanup "$restore_dir"
  python3() {
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --out) printf '%s\n' 'history tar' >"$2"; shift 2 ;;
        *) shift ;;
      esac
    done
    printf '%s\n' '{"verified":true,"verification":"structural"}'
  }
  require_container() { :; }
  container_exists() { [ "$1" = target ]; }
  mcp_lock_acquire() { :; }
  mcp_lock_release() { :; }
  mcp_require_no_active_leases() { :; }
  remote_control_lock_acquire() { :; }
  remote_control_lock_release() { :; }
  remote_control_registry_available() { return 1; }
  start_existing_container_safely() { printf '%s\n' "start $1" >>"$restore_dir/ops"; }
  stop_existing_container_safely() { printf '%s\n' "stop $1" >>"$restore_dir/ops"; }
  refresh_container_file() { :; }
  CONTAINER_CMD=container
  container() {
    if [ "$1" = inspect ] && [ "$2" = target ]; then
      if [ -e "$restore_dir/running" ]; then
        printf '%s\n' '[{"status":"running"}]'
      else
        printf '%s\n' '[{"status":"stopped"}]'
      fi
      return 0
    fi
    [ "$1" = exec ] && [ "$2" = -i ] && [ "$3" = target ] || return 1
    [ "${*: -3}" = "state import --codex-history" ] || return 1
    [ "$(cat)" = "history tar" ] || return 1
    printf '%s\n' 'import target' >>"$restore_dir/ops"
  }
  run_capture state_restore_cmd --name target --plan fixture.json --json
  assert_status 0
  printf '%s\n' "$RUN_OUTPUT" | jq -e '.restored and .verification == "structural" and .destination_preflight == "host_and_guest"' >/dev/null \
    || fail "Expected a structural restore report with completed guest checks"
  [ "$(cat "$restore_dir/ops")" = $'start target\nimport target\nstop target' ] \
    || fail "Unexpected restore lifecycle"
  rm "$restore_dir/ops"
  mcp_lock_acquire() { : >"$restore_dir/running"; }
  run_capture state_restore_cmd --name target --plan fixture.json
  assert_status 1
  assert_contains "Restore requires a stopped target container"
  [ ! -e "$restore_dir/ops" ] || fail "Restore changed the lifecycle after the target was started"
  unset -f python3 container
}

test_state_restore_managed_mcp() {
  begin_test "state restore temporarily supplies the managed MCP mount without starting guest services"

  load_agentctl_functions
  local root registry socket metadata failure mounted_socket
  # Earlier tests can nest TMPDIR beyond the Unix socket path limit.
  root="$(mktemp -d /tmp/agentctl-state-mcp.XXXXXX)"
  register_dir_cleanup "$root"
  mcp_runtime_dir() { printf '%s\n' "$root"; }
  mcp_registry_path() { printf '%s\n' "$root/registry.json"; }
  remote_control_registry_path() { printf '%s\n' "$root/remote.json"; }
  registry="$(mcp_registry_path target)"
  socket="$(mcp_socket_path target)"
  mounted_socket="$socket"
  metadata="${socket%.sock}.process.json"
  jq -n --arg node "$(command -v node)" --arg fixture "$TEST_ROOT/tests/fixtures/fake-mcp-server.mjs" \
    '{schema_version:3,container:"target",port:47123,servers:[{name:"fake",command:$node,args:[$fixture]}]}' >"$registry"
  chmod 600 "$registry"
  require_container() { :; }
  container_exists() { [ "$1" = target ]; }
  container_running() { [ -f "$root/running" ]; }
  container_published_sockets() { :; }
  remote_control_registry_available() { [ -e "$root/remote.json" ]; }
  mcp_configure_guest() { fail "Unexpected guest proxy startup"; }
  sync_codex_managed_mcp_from_registry() { fail "Unexpected Codex configuration change"; }
  remote_control_restore_if_desired() { fail "Unexpected Remote Control startup"; }
  refresh_container_file() { [ "$3" = /usr/local/bin/agent.sh ]; }
  python3() {
    if [ "$3" = backup ]; then
      [ "$4" = --source ] && [ -f "$5" ] || return 1
      printf 'stopped export\n'
      return 0
    fi
    [ "$3" = migrate ] && [ "$4" = prepare-restore ] || return 1
    printf 'synthetic history' >"$8"
    printf '%s\n' '{"verified":true,"verification":"structural"}'
  }
  CONTAINER_CMD=container
  container() {
    case "$1" in
      inspect)
        jq -nc --arg source "$mounted_socket" --arg destination "$MCP_GUEST_SOCKET" \
          '{status:"stopped",configuration:{mounts:[{source:$source,destination:$destination}]}}'
        ;;
      export)
        [ "$2" = target ] && [ "$3" = --output ] && [ ! -e "$socket" ] && [ ! -e "$root/running" ] || return 1
        tar -cf "$4" -C "$root" registry.json
        ;;
      start)
        [ -S "$socket" ] && [ -f "$metadata" ] || { echo "Missing managed mount" >&2; return 1; }
        [ -d "$(remote_control_lock_path target)" ] && [ -f "${socket%.sock}.lock" ] || return 1
        : >"$root/running"
        [ "$failure" != start ]
        ;;
      exec)
        [ "$2" = -i ] && [ "$3" = target ] && [ -f "$root/running" ] && [ -S "$socket" ] || return 1
        [ "$(cat)" = "synthetic history" ] || return 1
        : >"$root/imported"
        [ "$failure" != import ]
        ;;
      stop)
        [ -S "$socket" ] && [ -f "$root/running" ] || return 1
        if [ "$failure" = stop ] && [ ! -e "$root/stop-failed" ]; then
          : >"$root/stop-failed"
          echo "Simulated stop failure" >&2
          return 1
        fi
        rm "$root/running"
        ;;
      *) return 1 ;;
    esac
  }
  run_capture state_cmd backup --name target --out "$root/backup.tar"
  assert_status 0
  assert_contains "stopped export"
  [ ! -e "$socket" ] && [ ! -e "$metadata" ] || fail "Stopped backup started an MCP relay"
  mounted_socket="$root/unrelated.sock"
  run_capture state_restore_cmd --name target --plan fixture.json --dry-run
  assert_status 1
  assert_contains "Unexpected managed MCP socket source"
  mounted_socket="$socket"
  printf 'existing\n' >"$metadata"
  run_capture state_restore_cmd --name target --plan fixture.json
  assert_status 1
  assert_contains "Managed MCP relay state already exists"
  [ "$(cat "$metadata")" = existing ] || fail "Restore changed existing relay metadata"
  rm "$metadata"
  mv "$registry" "$root/missing.json"
  run_capture state_restore_cmd --name target --plan fixture.json --dry-run
  assert_status 1
  assert_contains "Managed MCP registry"
  mv "$root/missing.json" "$registry"
  : >"$root/remote.json"
  run_capture state_restore_cmd --name target --plan fixture.json
  assert_status 1
  assert_contains "without a Remote Control registration"
  rm "$root/remote.json"
  printf '{"owner_pid":%s}\n' "$$" >"${socket%.sock}.lease.active.json"
  run_capture state_restore_cmd --name target --plan fixture.json
  assert_status 1
  assert_contains "managed MCP lease(s) are active"
  rm "${socket%.sock}.lease.active.json"
  [ ! -e "$socket" ] && [ ! -e "$metadata" ] && [ ! -e "$root/running" ] || fail "Rejected restore started services"
  for failure in none start import stop; do
    run_capture state_restore_cmd --name target --plan fixture.json --dry-run
    assert_status 0
    [ ! -e "$socket" ] && [ ! -e "$metadata" ] && [ ! -e "$root/running" ] || fail "Preview changed lifecycle"
    run_capture state_restore_cmd --name target --plan fixture.json
    if [ "$failure" = none ]; then
      assert_status 0
    else
      assert_status 1
      assert_not_contains "Restored Codex history"
    fi
    [ ! -e "$socket" ] && [ ! -e "$metadata" ] && [ ! -e "$root/running" ] || fail "Restore leaked lifecycle state"
    [ ! -e "${socket%.sock}.lock" ] && [ ! -e "$(remote_control_lock_path target)" ] || fail "Restore leaked locks"
    if [ "$failure" = start ]; then
      [ ! -e "$root/imported" ] || fail "Failed start ran import"
    else
      [ -e "$root/imported" ] || fail "Missing import: $RUN_OUTPUT"
      rm "$root/imported"
    fi
  done
  unset -f python3 container
}

test_state_restore_dry_run_preflights_destination() {
  begin_test "state restore dry-run preflights destination without starting it or changing lease state"

  load_agentctl_functions
  local restore_dir lease_prefix
  restore_dir="$(mktemp -d)"
  restore_dir="$(CDPATH= cd -- "$restore_dir" && pwd -P)"
  register_dir_cleanup "$restore_dir"
  lease_prefix="$restore_dir/mcp-$(mcp_identity_hash target).lease."
  printf '%s\n' '{"owner_pid":"stale"}' >"${lease_prefix}stale.json"
  require_container() { [ ! -e "$restore_dir/unavailable" ] || die "Container service unavailable"; }
  container_exists() { [ "$1" = target ]; }
  CONTAINER_CMD=container
  container() {
    [ "$1" = inspect ] && [ "$2" = target ] || return 1
    [ ! -e "$restore_dir/inspect-failed" ] || return 72
    if [ -e "$restore_dir/running" ]; then
      printf '%s\n' '{"status":{"state":"running"}}'
    elif [ -e "$restore_dir/state-unavailable" ]; then
      printf '%s\n' '{}'
    else
      printf '%s\n' '{"status":{"state":"stopped"}}'
    fi
  }
  mcp_runtime_dir() { printf '%s\n' "$restore_dir"; }
  remote_control_registry_path() { printf '%s\n' "$restore_dir/registry"; }
  container_published_sockets() { printf '%s\t%s\n' "$restore_dir/published.sock" /tmp/guest.sock; }
  mcp_lock_acquire() { die "Unexpected managed MCP lock in preview"; }
  remote_control_lock_acquire() { die "Unexpected Remote Control lock in preview"; }
  start_existing_container_safely() { die "Unexpected container start in preview"; }
  python3() {
    printf '%s\n' '{"verified":true,"verification":"structural"}'
    : >"$restore_dir/prepared"
  }

  : >"$restore_dir/unavailable"
  run_capture state_restore_cmd --name target --plan fixture.json --dry-run
  assert_status 1
  assert_contains "Container service unavailable"
  rm "$restore_dir/unavailable"
  run_capture state_restore_cmd --name missing --plan fixture.json --dry-run
  assert_status 1
  assert_contains "Container not found: missing"
  : >"$restore_dir/inspect-failed"
  run_capture state_restore_cmd --name target --plan fixture.json --dry-run
  assert_status 1
  assert_contains "Unable to determine restore target state: target"
  rm "$restore_dir/inspect-failed"
  : >"$restore_dir/state-unavailable"
  run_capture state_restore_cmd --name target --plan fixture.json --dry-run
  assert_status 1
  assert_contains "Unable to determine restore target state: target"
  rm "$restore_dir/state-unavailable"
  : >"$restore_dir/running"
  run_capture state_restore_cmd --name target --plan fixture.json --dry-run
  assert_status 1
  assert_contains "Restore requires a stopped target container"
  rm "$restore_dir/running"
  : >"$restore_dir/registry"
  run_capture state_restore_cmd --name target --plan fixture.json --dry-run
  assert_status 1
  assert_contains "Restore requires a target without a Remote Control registration"
  rm "$restore_dir/registry"
  printf '{"owner_pid":%s}\n' "$$" >"${lease_prefix}active.json"
  run_capture state_restore_cmd --name target --plan fixture.json --dry-run
  assert_status 1
  assert_contains "while 1 managed MCP lease(s) are active"
  rm "${lease_prefix}active.json"
  : >"$restore_dir/published.sock"
  run_capture state_restore_cmd --name target --plan fixture.json --dry-run
  assert_status 1
  assert_contains "Published socket host destination already exists"
  rm "$restore_dir/published.sock"
  [ ! -e "$restore_dir/prepared" ] || fail "Destination preflight should run before building the archive"

  run_capture state_restore_cmd --name target --plan fixture.json --dry-run --json
  assert_status 0
  printf '%s\n' "$RUN_OUTPUT" | jq -e '
    .dry_run and .container == "target" and .verification == "structural" and .destination_preflight == "host"
    and .guest_checks_pending == ["codex_version", "codex_and_sqlite_home", "existing_history", "running_codex_processes"]
  ' >/dev/null || fail "Expected a host preflight report with pending guest checks"
  [ -e "${lease_prefix}stale.json" ] || fail "Dry-run removed a stale lease"
  unset -f python3 container
}

test_verify_restored_codex_state_passes_when_counts_match() {
  begin_test "verify_restored_codex_state accepts restored Codex history and sessions"

  load_agentctl_functions

  local temp_dir
  local backup_file
  temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-state-verify.XXXXXX")"
  register_dir_cleanup "$temp_dir"
  backup_file="$temp_dir/state.tar"

  mkdir -p "$temp_dir/home/.codex/sessions/2026" "$temp_dir/home/.codex/archived_sessions"
  printf 'one\nsecond\n' >"$temp_dir/home/.codex/history.jsonl"
  printf 'idx\n' >"$temp_dir/home/.codex/session_index.jsonl"
  printf 'session\n' >"$temp_dir/home/.codex/sessions/2026/session.jsonl"
  printf 'archived\n' >"$temp_dir/home/.codex/archived_sessions/old.jsonl"
  tar -C "$temp_dir/home" -cf "$backup_file" .codex

  codex_state_summary_from_container() {
    printf '2\t2\t1\n'
  }

  run_capture verify_restored_codex_state unit-test-container "$backup_file"
  assert_status 0
  assert_contains "Restored Codex state in unit-test-container: history lines 2/2, session files 2/2, session index lines 1/1"
}

test_verify_restored_codex_state_fails_when_counts_drop() {
  begin_test "verify_restored_codex_state rejects missing restored Codex sessions"

  load_agentctl_functions

  local temp_dir
  local backup_file
  temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-state-verify.XXXXXX")"
  register_dir_cleanup "$temp_dir"
  backup_file="$temp_dir/state.tar"

  mkdir -p "$temp_dir/home/.codex/sessions/2026"
  printf 'one\nsecond\n' >"$temp_dir/home/.codex/history.jsonl"
  printf 'session\n' >"$temp_dir/home/.codex/sessions/2026/session.jsonl"
  tar -C "$temp_dir/home" -cf "$backup_file" .codex

  codex_state_summary_from_container() {
    printf '0\t0\t0\n'
  }

  run_capture verify_restored_codex_state unit-test-container "$backup_file"
  assert_status 1
  assert_contains "Codex history restore verification failed"
  assert_contains "Codex session restore verification failed"
  assert_contains "Restored Codex state verification failed"
}

test_verify_restored_claude_state_passes_when_counts_match() {
  begin_test "verify_restored_claude_state accepts restored Claude state"

  load_agentctl_functions

  local temp_dir
  local backup_file
  temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-state-verify.XXXXXX")"
  register_dir_cleanup "$temp_dir"
  backup_file="$temp_dir/state.tar"

  mkdir -p "$temp_dir/home/.claude/projects/project-a"
  printf '{}\n' >"$temp_dir/home/.claude/.credentials.json"
  printf '{}\n' >"$temp_dir/home/.claude/settings.json"
  printf '{}\n' >"$temp_dir/home/.claude.json"
  printf 'session\n' >"$temp_dir/home/.claude/projects/project-a/session.jsonl"
  tar -C "$temp_dir/home" -cf "$backup_file" .claude .claude.json

  claude_state_summary_from_container() {
    printf '1\t1\t1\t1\n'
  }

  run_capture verify_restored_claude_state unit-test-container "$backup_file"
  assert_status 0
  assert_contains "Restored Claude state in unit-test-container: credentials files 1/1, settings files 1/1, home state files 1/1, project files 1/1"
}

test_verify_restored_claude_state_fails_when_counts_drop() {
  begin_test "verify_restored_claude_state rejects missing restored Claude state"

  load_agentctl_functions

  local temp_dir
  local backup_file
  temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-state-verify.XXXXXX")"
  register_dir_cleanup "$temp_dir"
  backup_file="$temp_dir/state.tar"

  mkdir -p "$temp_dir/home/.claude/projects/project-a"
  printf '{}\n' >"$temp_dir/home/.claude/.credentials.json"
  printf '{}\n' >"$temp_dir/home/.claude/settings.json"
  printf '{}\n' >"$temp_dir/home/.claude.json"
  printf 'session\n' >"$temp_dir/home/.claude/projects/project-a/session.jsonl"
  tar -C "$temp_dir/home" -cf "$backup_file" .claude .claude.json

  claude_state_summary_from_container() {
    printf '0\t0\t0\t0\n'
  }

  run_capture verify_restored_claude_state unit-test-container "$backup_file"
  assert_status 1
  assert_contains "Claude credentials restore verification failed"
  assert_contains "Claude settings restore verification failed"
  assert_contains "Claude home state restore verification failed"
  assert_contains "Claude project restore verification failed"
  assert_contains "Restored Claude state verification failed"
}

test_container_auth_info_uses_agent_sh_auth_read() {
  begin_test "container_auth_info reads auth via agent.sh auth read"

  load_agentctl_functions

  local temp_dir
  local exec_log_file

  temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-auth-read.XXXXXX")"
  register_dir_cleanup "$temp_dir"
  exec_log_file="$temp_dir/exec.log"

  auth_info_from_json() { cat; }
  container_exists() { [ "$1" = "unit-test-container" ]; }
  container_running() { return 0; }
  CONTAINER_CMD=container
  container() {
    case "$1" in
      start|stop)
        ;;
      exec)
        shift
        if [ "$1" = "unit-test-container" ]; then
          shift
        fi
        if [ "${1:-}" = "setpriv" ]; then
          shift 5
        fi
        printf '%s\n' "$*" >>"$exec_log_file"
        printf 'unit-token\t2026-04-17T00:00:00Z'
        ;;
      *)
        fail "Unexpected container invocation: $*"
        ;;
    esac
  }

  run_capture container_auth_info unit-test-container codex json_refresh_token
  assert_status 0
  assert_contains $'unit-token\t2026-04-17T00:00:00Z'
  grep -Fq '/usr/local/bin/agent.sh auth read codex json_refresh_token' "$exec_log_file" || fail "Expected auth read via agent.sh"
}

test_write_auth_blob_to_container_uses_agent_sh_auth_write() {
  begin_test "write_auth_blob_to_container writes auth via agent.sh auth write"

  load_agentctl_functions

  local temp_dir
  local exec_log_file
  local payload_file

  temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-auth-write.XXXXXX")"
  register_dir_cleanup "$temp_dir"
  exec_log_file="$temp_dir/exec.log"
  payload_file="$temp_dir/payload.json"

  container_exists() { [ "$1" = "unit-test-container" ]; }
  container_running() { return 0; }
  CONTAINER_CMD=container
  container() {
    case "$1" in
      start|stop)
        ;;
      exec)
        shift
        if [ "$1" = "-i" ]; then
          shift
        fi
        if [ "$1" = "unit-test-container" ]; then
          shift
        fi
        if [ "${1:-}" = "setpriv" ]; then
          shift 5
        fi
        printf '%s\n' "$*" >>"$exec_log_file"
        cat >"$payload_file"
        ;;
      *)
        fail "Unexpected container invocation: $*"
        ;;
    esac
  }

  run_capture write_auth_blob_to_container unit-test-container '{"refresh_token":"write-token"}' codex json_refresh_token
  assert_status 0
  grep -Fxq '{"refresh_token":"write-token"}' "$payload_file" || fail "Expected auth payload to be piped through agent.sh auth write"
  grep -Fq '/usr/local/bin/agent.sh auth write codex json_refresh_token' "$exec_log_file" || fail "Expected auth write via agent.sh"
}

test_write_auth_blob_to_container_falls_back_for_legacy_codex() {
  begin_test "write_auth_blob_to_container falls back for legacy codex auth writes"

  load_agentctl_functions

  local temp_dir
  local exec_log_file
  local fallback_payload_file

  temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-auth-write.XXXXXX")"
  register_dir_cleanup "$temp_dir"
  exec_log_file="$temp_dir/exec.log"
  fallback_payload_file="$temp_dir/fallback.json"

  container_exists() { [ "$1" = "unit-test-container" ]; }
  container_running() { return 0; }
  CONTAINER_CMD=container
  container() {
    case "$1" in
      start|stop)
        ;;
      exec)
        shift
        local capture_stdin=0
        if [ "$1" = "-i" ]; then
          shift
          capture_stdin=1
        fi
        if [ "$1" = "-u" ]; then
          shift 2
        fi
        if [ "$1" = "unit-test-container" ]; then
          shift
        fi
        if [ "${1:-}" = "setpriv" ]; then
          shift 5
        fi
        printf '%s\n' "$*" >>"$exec_log_file"
        if [[ "$*" == "bash /usr/local/bin/agent.sh auth write codex json_refresh_token" ]]; then
          printf '%s\n' "mkdir: can't create directory '/home/coder/.config/agentctl': Permission denied" >&2
          cat >/dev/null
          return 1
        fi
        if [[ "$*" == "sh -lc mkdir -p /home/coder/.codex && cat > /home/coder/.codex/auth.json && chown -R coder:coder /home/coder/.codex" ]]; then
          cat >"$fallback_payload_file"
          return 0
        fi
        if [ "$capture_stdin" -eq 1 ]; then
          cat >/dev/null
        fi
        ;;
      *)
        fail "Unexpected container invocation: $*"
        ;;
    esac
  }

  run_capture write_auth_blob_to_container unit-test-container '{"refresh_token":"write-token"}' codex json_refresh_token
  assert_status 0
  assert_contains "Warning: Using legacy Codex auth refresh fallback for unit-test-container. Run: "
  assert_not_contains "Permission denied"
  grep -Fq '/usr/local/bin/agent.sh auth write codex json_refresh_token' "$exec_log_file" || fail "Expected initial auth write attempt via agent.sh"
  grep -Fq 'mkdir -p /home/coder/.codex && cat > /home/coder/.codex/auth.json' "$exec_log_file" || fail "Expected legacy codex auth fallback write"
  grep -Fxq '{"refresh_token":"write-token"}' "$fallback_payload_file" || fail "Expected fallback payload to be written"
}

test_write_auth_blob_to_container_does_not_fallback_on_non_legacy_error() {
  begin_test "write_auth_blob_to_container does not fall back on non-legacy auth write errors"

  load_agentctl_functions

  local temp_dir
  local exec_log_file

  temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-auth-write.XXXXXX")"
  register_dir_cleanup "$temp_dir"
  exec_log_file="$temp_dir/exec.log"

  container_exists() { [ "$1" = "unit-test-container" ]; }
  container_running() { return 0; }
  CONTAINER_CMD=container
  container() {
    case "$1" in
      start|stop)
        ;;
      exec)
        shift
        if [ "$1" = "-i" ]; then
          shift
        fi
        if [ "$1" = "-u" ]; then
          shift 2
        fi
        if [ "$1" = "unit-test-container" ]; then
          shift
        fi
        if [ "${1:-}" = "setpriv" ]; then
          shift 5
        fi
        printf '%s\n' "$*" >>"$exec_log_file"
        if [[ "$*" == "bash /usr/local/bin/agent.sh auth write codex json_refresh_token" ]]; then
          printf '%s\n' "invalid auth payload for codex" >&2
          cat >/dev/null
          return 1
        fi
        if [[ "$*" == "sh -lc mkdir -p /home/coder/.codex && cat > /home/coder/.codex/auth.json && chown -R coder:coder /home/coder/.codex" ]]; then
          fail "Legacy fallback should not run for non-legacy auth write errors"
        fi
        ;;
      *)
        fail "Unexpected container invocation: $*"
        ;;
    esac
  }

  run_capture write_auth_blob_to_container unit-test-container '{"refresh_token":"write-token"}' codex json_refresh_token
  assert_status 1
  assert_contains "invalid auth payload for codex"
  assert_not_contains "Using legacy Codex auth refresh fallback"
}

test_sync_runtime_auth_to_container_uses_runtime_parameters() {
  begin_test "sync_runtime_auth_to_container uses runtime-specific auth parameters"

  load_agentctl_functions

  local observed_runtime=""
  local observed_format=""
  local observed_missing_message=""
  local written_payload=""

  ensure_keychain() {
    observed_runtime="$1"
    observed_format="$2"
    return 0
  }
  keychain_auth_info() {
    printf 'unit-token\t2026-04-17T00:00:00Z\n'
  }
  keychain_auth_blob() {
    printf '{"refresh_token":"unit-token","last_refresh":"2026-04-17T00:00:00Z"}'
  }
  container_auth_info() {
    printf '\t\n'
  }
  write_auth_blob_to_container() {
    local name="$1" payload="$2" runtime="$3" auth_format="$4"
    observed_runtime="$runtime"
    observed_format="$auth_format"
    written_payload="$payload"
    [ "$name" = "unit-test-container" ] || fail "Unexpected container name: $name"
  }

  run_capture sync_runtime_auth_to_container unit-test-container codex json_refresh_token "missing auth"
  assert_status 0
  [ "$observed_runtime" = "codex" ] || fail "Expected runtime codex, got: $observed_runtime"
  [ "$observed_format" = "json_refresh_token" ] || fail "Expected auth format json_refresh_token, got: $observed_format"
  printf '%s' "$written_payload" | jq -er '.refresh_token == "unit-token"' >/dev/null || fail "Expected runtime auth payload to be written"
}

test_sync_runtime_auth_to_container_skips_matching_auth() {
  begin_test "sync_runtime_auth_to_container skips matching auth"

  load_agentctl_functions

  local writes=0

  ensure_keychain() { return 0; }
  keychain_auth_info() {
    printf 'unit-token\t2026-04-17T00:00:00Z\n'
  }
  container_auth_info() {
    printf 'unit-token\t2026-04-17T00:00:00Z\n'
  }
  write_auth_blob_to_container() {
    writes=$((writes + 1))
  }
  write_keychain_auth_blob() {
    writes=$((writes + 1))
  }

  run_capture sync_runtime_auth_to_container unit-test-container codex json_refresh_token "missing auth"
  assert_status 0
  [ "$writes" -eq 0 ] || fail "Did not expect matching auth to be written"
}

test_sync_runtime_auth_to_container_uses_newer_keychain_auth() {
  begin_test "sync_runtime_auth_to_container refreshes container from newer Keychain auth"

  load_agentctl_functions

  local written_payload=""
  local keychain_writes=0

  ensure_keychain() { return 0; }
  keychain_auth_info() {
    printf 'keychain-token\t2026-04-17T02:00:00Z\n'
  }
  keychain_auth_blob() {
    printf '{"refresh_token":"keychain-token","last_refresh":"2026-04-17T02:00:00Z"}'
  }
  container_auth_info() {
    printf 'container-token\t2026-04-17T01:00:00Z\n'
  }
  write_auth_blob_to_container() {
    local name="$1" payload="$2" runtime="$3" auth_format="$4"
    [ "$name" = "unit-test-container" ] || fail "Unexpected container name: $name"
    [ "$runtime" = "codex" ] || fail "Unexpected runtime: $runtime"
    [ "$auth_format" = "json_refresh_token" ] || fail "Unexpected auth format: $auth_format"
    written_payload="$payload"
  }
  write_keychain_auth_blob() {
    keychain_writes=$((keychain_writes + 1))
  }

  run_capture sync_runtime_auth_to_container unit-test-container codex json_refresh_token "missing auth"
  assert_status 0
  printf '%s' "$written_payload" | jq -er '.refresh_token == "keychain-token"' >/dev/null || fail "Expected newer Keychain auth to be written to container"
  [ "$keychain_writes" -eq 0 ] || fail "Did not expect Keychain to be written"
}

test_sync_runtime_auth_to_container_promotes_newer_container_auth() {
  begin_test "sync_runtime_auth_to_container promotes newer container auth to Keychain"

  load_agentctl_functions

  local container_writes=0
  local written_blob_file
  local temp_dir

  temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-auth-promote.XXXXXX")"
  register_dir_cleanup "$temp_dir"
  written_blob_file="$temp_dir/written-auth.json"

  ensure_keychain() { return 0; }
  keychain_auth_info() {
    printf 'keychain-token\t2026-04-17T01:00:00Z\n'
  }
  container_auth_info() {
    printf 'container-token\t2026-04-17T02:00:00Z\n'
  }
  container_auth_blob() {
    local name="$1" runtime="$2" auth_format="$3"
    [ "$name" = "unit-test-container" ] || fail "Unexpected container name: $name"
    [ "$runtime" = "codex" ] || fail "Unexpected runtime: $runtime"
    [ "$auth_format" = "json_refresh_token" ] || fail "Unexpected auth format: $auth_format"
    printf '{"refresh_token":"container-token","last_refresh":"2026-04-17T02:00:00Z"}'
  }
  write_auth_blob_to_container() {
    container_writes=$((container_writes + 1))
  }
  write_keychain_auth_blob() {
    local runtime="$1" auth_format="$2"
    [ "$runtime" = "codex" ] || fail "Unexpected runtime: $runtime"
    [ "$auth_format" = "json_refresh_token" ] || fail "Unexpected auth format: $auth_format"
    cat >"$written_blob_file"
  }

  run_capture sync_runtime_auth_to_container unit-test-container codex json_refresh_token "missing auth"
  assert_status 0
  assert_contains "Updating Keychain auth from unit-test-container"
  [ "$container_writes" -eq 0 ] || fail "Did not expect container auth to be overwritten"
  jq -er '.refresh_token == "container-token"' "$written_blob_file" >/dev/null || fail "Expected newer container auth to be written to Keychain"
}

test_sync_runtime_auth_to_container_rejects_inconclusive_conflict() {
  begin_test "sync_runtime_auth_to_container rejects conflicting auth without freshness"

  load_agentctl_functions

  ensure_keychain() { return 0; }
  keychain_auth_info() {
    printf 'keychain-token\t\n'
  }
  container_auth_info() {
    printf 'container-token\t\n'
  }
  write_auth_blob_to_container() {
    fail "Did not expect conflicting auth to be written to container"
  }
  write_keychain_auth_blob() {
    fail "Did not expect conflicting auth to be written to Keychain"
  }
  run_conflicting_auth_sync() {
    ( sync_runtime_auth_to_container unit-test-container codex json_refresh_token "missing auth" )
  }

  run_capture run_conflicting_auth_sync
  assert_status 1
  assert_contains "Refusing to overwrite conflicting codex auth for unit-test-container"
}

test_sync_runtime_auth_from_container_uses_runtime_parameters() {
  begin_test "sync_runtime_auth_from_container uses runtime-specific auth parameters"

  load_agentctl_functions

  local temp_dir
  local observed_runtime=""
  local observed_format=""
  local written_blob_file=""

  temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-auth-sync-from.XXXXXX")"
  register_dir_cleanup "$temp_dir"
  written_blob_file="$temp_dir/written-auth.json"

  container_auth_info() {
    printf 'unit-token\t2026-04-17T02:00:00Z\n'
  }
  ensure_keychain() {
    observed_runtime="$1"
    observed_format="$2"
    return 0
  }
  keychain_auth_info() {
    printf 'unit-token\t2026-04-17T01:00:00Z\n'
  }
  container_auth_blob() {
    local name="$1" runtime="$2" auth_format="$3"
    observed_runtime="$runtime"
    observed_format="$auth_format"
    [ "$name" = "unit-test-container" ] || fail "Unexpected container name: $name"
    printf '{"refresh_token":"unit-token","last_refresh":"2026-04-17T02:00:00Z"}'
  }
  write_keychain_auth_blob() {
    local runtime="$1" auth_format="$2"
    observed_runtime="$runtime"
    observed_format="$auth_format"
    cat >"$written_blob_file"
  }

  run_capture sync_runtime_auth_from_container unit-test-container codex json_refresh_token
  assert_status 0
  [ "$observed_runtime" = "codex" ] || fail "Expected runtime codex, got: $observed_runtime"
  [ "$observed_format" = "json_refresh_token" ] || fail "Expected auth format json_refresh_token, got: $observed_format"
  [ -f "$written_blob_file" ] || fail "Expected container auth blob to be written back to keychain"
  jq -er '.last_refresh == "2026-04-17T02:00:00Z"' "$written_blob_file" >/dev/null || fail "Expected container auth blob to be written back to keychain"
}

test_auth_info_from_json_parses_claude_oauth_payload() {
  begin_test "auth_info_from_json parses claude oauth payloads"

  load_agentctl_functions
  RUN_OUTPUT="$(printf '%s' '{"claudeAiOauth":{"refreshToken":"claude-refresh","expiresAt":1776462236852}}' | auth_info_from_json)"
  RUN_STATUS=0
  [ "$RUN_OUTPUT" = $'claude-refresh\t1776462236852' ] || fail "Expected Claude auth info tuple, got: $RUN_OUTPUT"
}

test_auth_info_from_json_preserves_escaped_tokens_and_normalizes_timestamps() {
  begin_test "auth JSON parsing preserves escaped tokens and normalizes timestamp types"

  load_agentctl_functions
  [ "$(printf '%s' '{"tokens":{"refresh_token":"quote\" slash\\ tab\t"},"last_refresh":"stamp"}' | auth_info_from_json)" = $'quote" slash\\ tab\t\tstamp' ] \
    || fail "Expected escaped token characters to survive jq parsing"
  [ "$(printf '%s' '{"claudeAiOauth":{"refreshToken":"token","expiresAt":"123"}}' | auth_info_from_json)" = $'token\t0000000000123' ] \
    || fail "Expected string expiresAt normalization"
  [ "$(printf '%s' '{"claudeAiOauth":{"refreshToken":"token","expiresAt":123456789012345}}' | auth_info_from_json)" = $'token\t123456789012345' ] \
    || fail "Expected long numeric expiresAt values to remain intact"
  [ "$(printf '%s' '{"claudeAiOauth":{"refreshToken":"token","expiresAt":12345678901234567}}' | auth_info_from_json)" = $'token\t12345678901234567' ] \
    || fail "Expected numeric expiresAt values above jq integer precision to remain intact"
  [ "$(printf '%s' '{"claudeAiOauth":{"refreshToken":"token","expiresAt":"123456789012345"}}' | auth_info_from_json)" = $'token\t123456789012345' ] \
    || fail "Expected long string expiresAt values to remain intact"
  [ "$(printf '%s' '{"refresh_token":"token","last_refresh":123}' | auth_info_from_json)" = $'token\t123' ] \
    || fail "Expected top-level numeric last_refresh to remain unpadded"
  [ "$(printf '%s' '{"last_refresh":0,"claudeAiOauth":{"refreshToken":"token","expiresAt":123}}' | auth_info_from_json)" = $'token\t0000000000123' ] \
    || fail "Expected zero last_refresh to fall back to Claude expiresAt"
  [ "$(printf '%s' '{"last_refresh":false,"claudeAiOauth":{"refreshToken":"token","expiresAt":"456"}}' | auth_info_from_json)" = $'token\t0000000000456' ] \
    || fail "Expected false last_refresh to fall back to Claude expiresAt"
  [ "$(printf '%s' '{"metadata":{"expiresAt":999},"claudeAiOauth":{"refreshToken":"token","expiresAt":12345678901234567}}' | auth_info_from_json)" = $'token\t12345678901234567' ] \
    || fail "Expected unrelated expiresAt fields to be ignored"
  [ "$(printf '%s' '{"note":"misleading \\\"expiresAt\\\": 888","claudeAiOauth":{"refreshToken":"token","expiresAt":12345678901234567}}' | auth_info_from_json)" = $'token\t12345678901234567' ] \
    || fail "Expected expiresAt-like string content to be ignored"
  [ "$(printf '%s' '{"refresh_token":"__agentctl_json_number__:secret","last_refresh":"__agentctl_json_number__:stamp"}' | auth_info_from_json)" = $'__agentctl_json_number__:secret\t__agentctl_json_number__:stamp' ] \
    || fail "Expected number-marker-like strings to remain intact"
  [ "$(printf '%s' '{"claudeAiOauth":{"refreshToken":"token","expiresAt":"__agentctl_json_number__:123"}}' | auth_info_from_json)" = $'token\t__agentctl_json_number__:123' ] \
    || fail "Expected number-marker-like string expiresAt to remain intact"
  [ "$(printf '%s' '{"claudeAiOauth":{"refreshToken":"token","expiresAt":-1}}' | auth_info_from_json)" = $'token\t-000000000001' ] \
    || fail "Expected negative integer expiresAt formatting to match Python"
  [ "$(printf '%s' '{"claudeAiOauth":{"refreshToken":"token","expiresAt":1.5}}' | auth_info_from_json)" = $'token\t' ] \
    || fail "Expected non-integer numeric expiresAt to remain ignored"
  [ "$(printf '%s' '{"refresh_token":"","tokens":{"refresh_token":"fallback-token"}}' | auth_info_from_json)" = $'fallback-token\t' ] \
    || fail "Expected falsey top-level tokens to use the nested fallback"
  [ "$(printf '%s' '{"refresh_token":0,"tokens":{"refresh_token":false},"claudeAiOauth":{"refreshToken":"claude-token","expiresAt":true}}' | auth_info_from_json)" = $'claude-token\t0000000000001' ] \
    || fail "Expected Python-compatible falsey token fallback and boolean expiresAt handling"
  [ "$(printf '%s' '{"refresh_token":"legacy","last_refresh":"2026-01-01"' | auth_info_from_json)" = $'legacy\t2026-01-01' ] \
    || fail "Expected malformed legacy payload fallback"
  [ "$(printf '%s' '' | auth_info_from_json)" = $'\t' ] || fail "Expected empty auth tuple"
}

test_run_auth_flow_uses_agent_sh_auth_contract() {
  begin_test "run_auth_flow uses agent.sh auth login and auth read"

  load_agentctl_functions

  local temp_dir
  local fake_keychain
  local stored_blob_file
  local exec_log_file
  local read_count_file

  temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-auth.XXXXXX")"
  register_dir_cleanup "$temp_dir"
  fake_keychain="$temp_dir/fake-keychain.sh"
  stored_blob_file="$temp_dir/stored-auth.json"
  exec_log_file="$temp_dir/exec.log"
  read_count_file="$temp_dir/read-count"
  printf '0' >"$read_count_file"

  cat >"$fake_keychain" <<EOF
#!/usr/bin/env bash
set -euo pipefail
case "\${1:-}" in
  write)
    cat >"$stored_blob_file"
    ;;
  *)
    exit 1
    ;;
esac
EOF
  chmod +x "$fake_keychain"

  KEYCHAIN_SCRIPT="$fake_keychain"
  local refresh_log_file
  refresh_log_file="$temp_dir/refresh.log"
  container_exists() { return 1; }
  refresh_container_file() { printf 'file %s -> %s\n' "$2" "$3" >>"$refresh_log_file"; }
  refresh_container_tree() { printf 'tree %s -> %s\n' "$2" "$3" >>"$refresh_log_file"; }
  CONTAINER_CMD=container
  container() {
    case "$1" in
      create|start|stop|rm)
        return 0
        ;;
      exec)
        shift
        if [ "$1" = "-it" ]; then
          shift
        fi
        if [ "$1" = "unit-auth-container" ]; then
          shift
        fi
        if [ "${1:-}" = "setpriv" ]; then
          shift 5
        fi
        printf '%s\n' "$*" >>"$exec_log_file"
        if [ "$*" = "bash /usr/local/bin/agent.sh runtime info codex" ]; then
          printf '{"runtime":"codex","installed":true,"auth_formats":["json_refresh_token"],"capabilities":{"auth_login":true,"auth_read":true,"auth_write":true}}'
        fi
        if [ "$*" = "bash /usr/local/bin/agent.sh auth read codex json_refresh_token" ]; then
          local read_count
          read_count="$(cat "$read_count_file")"
          read_count=$((read_count + 1))
          printf '%s' "$read_count" >"$read_count_file"
          if [ "$read_count" -eq 1 ]; then
            return 0
          fi
          printf '{"refresh_token":"auth-flow-token","last_refresh":"2026-04-17T01:02:03Z"}'
        fi
        return 0
        ;;
      *)
        fail "Unexpected container invocation: $*"
        ;;
    esac
  }

  run_capture run_auth_flow agent-plain unit-auth-container
  assert_status 0
  grep -Fq "file $SCRIPT_DIR/agent.sh -> /usr/local/bin/agent.sh" "$refresh_log_file" || fail "Expected auth container refresh of agent.sh"
  grep -Fq "tree $SCRIPT_DIR/runtimes.d -> /etc/agentctl/runtimes.d" "$refresh_log_file" || fail "Expected auth container refresh of runtime manifests"
  grep -Fq "tree $SCRIPT_DIR/features.d -> /etc/agentctl/features.d" "$refresh_log_file" || fail "Expected auth container refresh of feature manifests"
  grep -Fq 'bash /usr/local/bin/agent.sh runtime info codex' "$exec_log_file" || fail "Expected runtime info inspection before auth flow"
  grep -Fq 'bash -lc exec bash /usr/local/bin/agent.sh auth login codex' "$exec_log_file" || fail "Expected auth login via agent.sh"
  grep -Fq 'bash /usr/local/bin/agent.sh auth read codex json_refresh_token' "$exec_log_file" || fail "Expected auth read via agent.sh"
  [ -f "$stored_blob_file" ] || fail "Expected auth blob to be written to fake keychain"
  grep -Fq '"refresh_token":"auth-flow-token"' "$stored_blob_file" || fail "Expected auth blob from agent.sh auth read"
}

test_run_auth_flow_skips_keychain_write_when_auth_unchanged() {
  begin_test "run_auth_flow leaves Keychain untouched when auth state is unchanged"

  local temp_dir
  local unit_script
  local fake_keychain
  local stored_blob_file
  local exec_log_file

  temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-auth-unchanged.XXXXXX")"
  register_dir_cleanup "$temp_dir"
  unit_script="$temp_dir/check.sh"
  fake_keychain="$temp_dir/fake-keychain.sh"
  stored_blob_file="$temp_dir/stored-auth.json"
  exec_log_file="$temp_dir/exec.log"

  cat >"$fake_keychain" <<EOF
#!/usr/bin/env bash
set -euo pipefail
case "\${1:-}" in
  write)
    cat >"$stored_blob_file"
    ;;
  *)
    exit 1
    ;;
esac
EOF
  chmod +x "$fake_keychain"

  cat >"$unit_script" <<EOF
#!/usr/bin/env bash
set -euo pipefail
source "$AGENTCTL_IMPL"
KEYCHAIN_SCRIPT="$fake_keychain"
refresh_container_file() { :; }
refresh_container_tree() { :; }
container_exists() { return 1; }
CONTAINER_CMD=container
container() {
  case "\$1" in
    create|start|stop|rm)
      return 0
      ;;
    exec)
      shift
      if [ "\$1" = "-it" ]; then
        shift
      fi
      if [ "\$1" = "unit-auth-container" ]; then
        shift
      fi
      if [ "\${1:-}" = "setpriv" ]; then
        shift 5
      fi
      printf '%s\n' "\$*" >>"$exec_log_file"
      if [ "\$*" = "bash /usr/local/bin/agent.sh runtime info codex" ]; then
        printf '{"runtime":"codex","installed":true,"auth_formats":["json_refresh_token"],"capabilities":{"auth_login":true,"auth_read":true,"auth_write":true}}'
      fi
      if [ "\$*" = "bash /usr/local/bin/agent.sh auth read codex json_refresh_token" ]; then
        printf '{"refresh_token":"same-token","last_refresh":"2026-04-17T01:02:03Z"}'
      fi
      return 0
      ;;
    *)
      echo "Unexpected container invocation: \$*" >&2
      exit 1
      ;;
  esac
}
run_auth_flow agent-plain unit-auth-container codex
EOF
  chmod +x "$unit_script"

  run_capture bash "$unit_script"
  assert_status 1
  assert_contains "Runtime auth state did not change; leaving Keychain untouched: codex"
  [ ! -f "$stored_blob_file" ] || fail "Did not expect Keychain write when auth is unchanged"
}

test_run_auth_flow_rejects_runtime_without_host_auth_support() {
  begin_test "run_auth_flow rejects runtimes without host auth support"

  local temp_dir
  local unit_script
  local fake_keychain
  local exec_log_file

  temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-auth-unsupported.XXXXXX")"
  register_dir_cleanup "$temp_dir"
  unit_script="$temp_dir/check.sh"
  fake_keychain="$temp_dir/fake-keychain.sh"
  exec_log_file="$temp_dir/exec.log"

  cat >"$fake_keychain" <<EOF
#!/usr/bin/env bash
set -euo pipefail
exit 0
EOF
  chmod +x "$fake_keychain"

  cat >"$unit_script" <<EOF
#!/usr/bin/env bash
set -euo pipefail
source "$AGENTCTL_IMPL"
KEYCHAIN_SCRIPT="$fake_keychain"
refresh_container_file() { :; }
refresh_container_tree() { :; }
container_exists() { return 1; }
CONTAINER_CMD=container
container() {
  case "\$1" in
    create|start|stop|rm)
      return 0
      ;;
    exec)
      shift
      if [ "\$1" = "-it" ]; then
        shift
      fi
      if [ "\$1" = "unit-auth-container" ]; then
        shift
      fi
      if [ "\${1:-}" = "setpriv" ]; then
        shift 5
      fi
      printf '%s\n' "\$*" >>"$exec_log_file"
      if [ "\$*" = "bash /usr/local/bin/agent.sh runtime info claude" ]; then
        printf '{"runtime":"claude","installed":true,"auth_formats":[],"capabilities":{"install":false,"auth_login":false,"auth_read":false,"auth_write":false}}'
      fi
      return 0
      ;;
    *)
      echo "Unexpected container invocation: \$*" >&2
      exit 1
      ;;
  esac
}
run_auth_flow agent-plain unit-auth-container claude
EOF
  chmod +x "$unit_script"

  run_capture bash "$unit_script"
  assert_status 1
  assert_contains "Runtime does not support host-managed auth flow yet: claude"
  grep -Fq 'bash /usr/local/bin/agent.sh runtime info claude' "$exec_log_file" || fail "Expected runtime info inspection for unsupported runtime"
  if grep -Fq 'auth login claude' "$exec_log_file"; then
    fail "Did not expect auth login attempt for unsupported runtime"
  fi
}

test_run_auth_flow_installs_runtime_before_claude_auth() {
  begin_test "run_auth_flow installs claude before interactive auth when needed"

  local temp_dir
  local unit_script
  local fake_keychain
  local stored_blob_file
  local exec_log_file
  local create_log_file
  local runtime_info_count_file
  local auth_read_count_file

  temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-auth-claude.XXXXXX")"
  register_dir_cleanup "$temp_dir"
  unit_script="$temp_dir/check.sh"
  fake_keychain="$temp_dir/fake-keychain.sh"
  stored_blob_file="$temp_dir/stored-auth.json"
  exec_log_file="$temp_dir/exec.log"
  create_log_file="$temp_dir/create.log"
  runtime_info_count_file="$temp_dir/runtime-info-count"
  auth_read_count_file="$temp_dir/auth-read-count"
  printf '0' >"$runtime_info_count_file"
  printf '0' >"$auth_read_count_file"

  cat >"$fake_keychain" <<EOF
#!/usr/bin/env bash
set -euo pipefail
case "\${1:-}" in
  write)
    cat >"$stored_blob_file"
    ;;
  *)
    exit 1
    ;;
esac
EOF
  chmod +x "$fake_keychain"

  cat >"$unit_script" <<EOF
#!/usr/bin/env bash
set -euo pipefail
source "$AGENTCTL_IMPL"
KEYCHAIN_SCRIPT="$fake_keychain"
refresh_container_file() { :; }
refresh_container_tree() { :; }
container_exists() { return 1; }
CONTAINER_CMD=container
container() {
  case "\$1" in
    create|start|stop|rm)
      if [ "\$1" = "create" ]; then
        printf '%s\n' "\$*" >>"$create_log_file"
      fi
      return 0
      ;;
    exec)
      shift
      if [ "\$1" = "-it" ]; then
        shift
      fi
      if [ "\$1" = "unit-auth-container" ]; then
        shift
      fi
      if [ "\${1:-}" = "setpriv" ]; then
        shift 5
      fi
      printf '%s\n' "\$*" >>"$exec_log_file"
      if [ "\$*" = "bash /usr/local/bin/agent.sh runtime info claude" ]; then
        runtime_info_calls="\$(cat "$runtime_info_count_file")"
        runtime_info_calls=\$((runtime_info_calls + 1))
        printf '%s' "\$runtime_info_calls" >"$runtime_info_count_file"
        if [ "\$runtime_info_calls" -eq 1 ]; then
          printf '{"runtime":"claude","installed":false,"auth_formats":["claude_ai_oauth_json"],"capabilities":{"install":true,"auth_login":true,"auth_read":true,"auth_write":true}}'
        else
          printf '{"runtime":"claude","installed":true,"auth_formats":["claude_ai_oauth_json"],"capabilities":{"install":true,"auth_login":true,"auth_read":true,"auth_write":true}}'
        fi
      fi
      if [ "\$*" = "bash /usr/local/bin/agent.sh auth read claude claude_ai_oauth_json" ]; then
        auth_read_calls="\$(cat "$auth_read_count_file")"
        auth_read_calls=\$((auth_read_calls + 1))
        printf '%s' "\$auth_read_calls" >"$auth_read_count_file"
        if [ "\$auth_read_calls" -ge 2 ]; then
          printf '{"claudeAiOauth":{"refreshToken":"claude-refresh","expiresAt":1776462236852}}'
        fi
      fi
      return 0
      ;;
    *)
      echo "Unexpected container invocation: \$*" >&2
      exit 1
      ;;
  esac
}
run_auth_flow agent-plain unit-auth-container claude
EOF
  chmod +x "$unit_script"

  run_capture bash "$unit_script"
  assert_status 0
  grep -Fq -- 'create -t --init -m 4G --name unit-auth-container' "$create_log_file" || fail "Expected Claude auth container to request init and 4G memory"
  grep -Fq 'bash /usr/local/bin/agent.sh runtime install claude' "$exec_log_file" || fail "Expected runtime install before Claude auth flow"
  grep -Fq 'bash -lc exec bash /usr/local/bin/agent.sh auth login claude' "$exec_log_file" || fail "Expected Claude auth login via agent.sh"
  [ -f "$stored_blob_file" ] || fail "Expected Claude auth blob to be written to fake keychain"
  grep -Fq '"refreshToken":"claude-refresh"' "$stored_blob_file" || fail "Expected Claude auth blob in keychain write"
}

test_run_keychain_for_runtime_uses_runtime_specific_codex_slot() {
  begin_test "run_keychain_for_runtime uses the runtime-specific codex slot first"

  load_agentctl_functions

  local temp_dir
  local fake_keychain
  local env_log_file

  temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-keychain-codex.XXXXXX")"
  register_dir_cleanup "$temp_dir"
  fake_keychain="$temp_dir/fake-keychain.sh"
  env_log_file="$temp_dir/env.log"

  cat >"$fake_keychain" <<EOF
#!/usr/bin/env bash
set -euo pipefail
printf 'service=%s\naccount=%s\ncmd=%s\n' "\${KEYCHAIN_SERVICE_NAME:-}" "\${KEYCHAIN_ACCOUNT_NAME:-}" "\${1:-}" >"$env_log_file"
case "\${1:-}" in
  verify) exit 0 ;;
  read) printf '{"refresh_token":"token"}' ;;
  write) cat >/dev/null ;;
  *) exit 1 ;;
esac
EOF
  chmod +x "$fake_keychain"

  KEYCHAIN_SCRIPT="$fake_keychain"
  run_capture run_keychain_for_runtime codex json_refresh_token verify
  assert_status 0
  grep -Fq 'service=agentctl-codex-json_refresh_token-auth' "$env_log_file" || fail "Expected runtime-specific codex keychain service name"
  grep -Fq 'account=runtime-codex-json_refresh_token-auth' "$env_log_file" || fail "Expected runtime-specific codex keychain account name"
}

test_run_keychain_for_runtime_uses_runtime_specific_slot() {
  begin_test "run_keychain_for_runtime uses runtime-specific keychain slots"

  load_agentctl_functions

  local temp_dir
  local fake_keychain
  local env_log_file

  temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-keychain-runtime.XXXXXX")"
  register_dir_cleanup "$temp_dir"
  fake_keychain="$temp_dir/fake-keychain.sh"
  env_log_file="$temp_dir/env.log"

  cat >"$fake_keychain" <<EOF
#!/usr/bin/env bash
set -euo pipefail
printf 'service=%s\naccount=%s\ncmd=%s\n' "\${KEYCHAIN_SERVICE_NAME:-}" "\${KEYCHAIN_ACCOUNT_NAME:-}" "\${1:-}" >"$env_log_file"
case "\${1:-}" in
  verify) exit 0 ;;
  read) printf '{"refresh_token":"token"}' ;;
  write) cat >/dev/null ;;
  *) exit 1 ;;
esac
EOF
  chmod +x "$fake_keychain"

  KEYCHAIN_SCRIPT="$fake_keychain"
  run_capture run_keychain_for_runtime claude opaque_blob verify
  assert_status 0
  grep -Fq 'service=agentctl-claude-opaque_blob-auth' "$env_log_file" || fail "Expected runtime-specific keychain service name"
  grep -Fq 'account=runtime-claude-opaque_blob-auth' "$env_log_file" || fail "Expected runtime-specific keychain account name"
}

test_rm_force_stops_running_container_before_remove() (
  begin_test "rm --force stops a running container before remove"

  load_agentctl_functions

  local stop_calls=0
  local rm_calls=0

  require_container() { return 0; }
  default_name() { printf 'unit-test-container\n'; }
  container_exists() { [ "$1" = "unit-test-container" ]; }
  container_running() { [ "$1" = "unit-test-container" ]; }
  CONTAINER_CMD=container
  container() {
    case "$1" in
      stop)
        stop_calls=$((stop_calls + 1))
        ;;
      rm)
        rm_calls=$((rm_calls + 1))
        ;;
      *)
        fail "Unexpected container invocation: $*"
        ;;
    esac
  }

  run_capture simple_name_cmd rm --name unit-test-container --force
  assert_status 0
  [ "$stop_calls" -eq 1 ] || fail "Expected 1 stop call, got: $stop_calls"
  [ "$rm_calls" -eq 1 ] || fail "Expected 1 rm call, got: $rm_calls"
)

test_rm_missing_container_reports_not_found_before_inspect() (
  begin_test "rm reports a missing container before inspecting published sockets"

  load_agentctl_functions

  require_container() { return 0; }
  default_name() { printf 'unit-test-container\n'; }
  container_exists() { return 1; }
  container_published_sockets() { fail "rm must not inspect a missing container"; }
  attempt_rm() ( simple_name_cmd rm --name unit-test-container )

  run_capture attempt_rm
  assert_status 1
  assert_contains "Container not found: unit-test-container"
)

test_rescue_runs_command_in_temporary_backup_container() {
  begin_test "rescue runs a command in a temporary backup container"

  load_agentctl_functions

  local create_log=""
  local exec_log=""
  local stop_calls=0
  local rm_calls=0

  require_container() { return 0; }
  require_container_shm_size_support() { return 0; }
  image_exists() { [ "$1" = "agent-project-backup-20260516113757" ]; }
  container_exists() { return 1; }
  CONTAINER_CMD=container
  container() {
    case "$1" in
      create)
        create_log="$(printf '%s\n' "$*")"
        ;;
      start)
        [ "$2" = "unit-rescue" ] || fail "Unexpected rescue start target: $*"
        ;;
      exec)
        exec_log="$(printf '%s\n' "$*")"
        ;;
      stop)
        stop_calls=$((stop_calls + 1))
        [ "$2" = "unit-rescue" ] || fail "Unexpected rescue stop target: $*"
        ;;
      rm)
        rm_calls=$((rm_calls + 1))
        [ "$2" = "unit-rescue" ] || fail "Unexpected rescue rm target: $*"
        ;;
      *)
        fail "Unexpected container invocation: $*"
        ;;
    esac
  }

  run_capture rescue_cmd --image agent-project-backup-20260516113757 --name unit-rescue --shm-size 768M --cmd /bin/sh -lc 'cat /etc/agentctl/smoke-marker'
  assert_status 0
  printf '%s\n' "$create_log" | grep -Fq -- "--name unit-rescue" || fail "Expected named rescue container create, got: $create_log"
  printf '%s\n' "$create_log" | grep -Fq -- "agent-project-backup-20260516113757" || fail "Expected backup image in create call, got: $create_log"
  printf '%s\n' "$create_log" | grep -Fq -- "/bin/sh" || fail "Expected sleep wrapper shell in create call, got: $create_log"
  printf '%s\n' "$create_log" | grep -Fq -- "--shm-size 768M" || fail "Expected shared-memory size in rescue create, got: $create_log"
  printf '%s\n' "$exec_log" | grep -Fq -- "exec" || fail "Expected rescue exec call, got: $exec_log"
  if printf '%s\n' "$exec_log" | grep -Fq -- "-it"; then
    fail "Did not expect non-interactive rescue command to force -it: $exec_log"
  fi
  printf '%s\n' "$exec_log" | grep -Fq -- "cat /etc/agentctl/smoke-marker" || fail "Expected command in rescue exec, got: $exec_log"
  [ "$stop_calls" -eq 1 ] || fail "Expected temporary rescue stop, got $stop_calls"
  [ "$rm_calls" -eq 1 ] || fail "Expected temporary rescue rm, got $rm_calls"
  assert_contains "Creating rescue container: unit-rescue"
  assert_contains "Removing rescue container: unit-rescue"
}

test_rescue_keep_leaves_container_running() {
  begin_test "rescue --keep leaves the rescue container running"

  load_agentctl_functions

  local stop_calls=0
  local rm_calls=0

  require_container() { return 0; }
  image_exists() { [ "$1" = "agent-project-backup-20260516113757" ]; }
  container_exists() { return 1; }
  CONTAINER_CMD=container
  container() {
    case "$1" in
      create|start|exec) ;;
      stop) stop_calls=$((stop_calls + 1)) ;;
      rm) rm_calls=$((rm_calls + 1)) ;;
      *)
        fail "Unexpected container invocation: $*"
        ;;
    esac
  }

  run_capture rescue_cmd agent-project-backup-20260516113757 --name unit-rescue --keep --cmd true
  assert_status 0
  [ "$stop_calls" -eq 0 ] || fail "Did not expect kept rescue container to stop, got $stop_calls"
  [ "$rm_calls" -eq 0 ] || fail "Did not expect kept rescue container to be removed, got $rm_calls"
  assert_contains "Rescue container kept: unit-rescue"
}

test_image_ref_for_runtime_falls_back_to_legacy_when_present() {
  begin_test "image_ref_for_runtime prefers canonical names but falls back to legacy refs"

  load_agentctl_functions

  image_exists() {
    [ "$1" = "codex" ]
  }

  [ "$(image_ref_for_runtime codex)" = "codex" ] || fail "Expected fallback to legacy codex image"
}

test_ls_raw_filters_non_codex_containers() {
  begin_test "ls --raw hides non-Codex runtime containers"

  load_agentctl_functions

  require_container() { return 0; }
  require_container_service() { return 0; }
  container_list_all() {
    cat <<'EOF'
ID                               IMAGE                                                OS     ARCH   STATE    ADDR              CPUS  MEMORY   STARTED
converter                        docker.io/library/debian:latest                      linux  amd64  stopped                    4     1024 MB
buildkit                         ghcr.io/apple/container-builder-shim/builder:0.11.0  linux  arm64  running  192.168.64.10/24  2     2048 MB  2026-04-06T10:40:58Z
codex-python                     codex-python:latest                                  linux  arm64  stopped                    4     1024 MB
codex-local-codex-container      codex:latest                                         linux  arm64  running  192.168.64.12/24  4     1024 MB  2026-04-06T10:59:42Z
codex-custom                     my-team/codex-custom:latest                          linux  arm64  stopped                    4     1024 MB
EOF
  }

  run_capture ls_cmd --raw
  assert_status 0
  assert_contains "ID                               IMAGE"
  assert_contains "codex-python                     codex-python:latest"
  assert_contains "codex-local-codex-container      codex:latest"
  assert_contains "codex-custom                     my-team/codex-custom:latest"
  assert_not_contains "buildkit"
  assert_not_contains "converter"
}

test_ls_reports_stopped_container_service() {
  begin_test "ls reports when the Apple container service is stopped"

  local harness script
  harness="$(mktemp "${TMPDIR:-/tmp}/agentctl-unit.XXXXXX")"
  register_dir_cleanup "$harness"
  sed -e "s#^SCRIPT_DIR=.*#SCRIPT_DIR=\"$TEST_ROOT\"#" \
    -e '/^cmd="${1:-}"/,$d' \
    "$AGENTCTL_IMPL" >"$harness"
  script="$(mktemp "${TMPDIR:-/tmp}/agentctl-unit-script.XXXXXX")"
  register_dir_cleanup "$script"
  cat >"$script" <<EOF
#!/usr/bin/env bash
set -euo pipefail
. "$harness"
require_jq() { return 0; }
container() { return 1; }
CONTAINER_CMD=container
ls_cmd
EOF
  chmod +x "$script"

  run_capture bash "$script"
  assert_status 1
  assert_contains "Cannot communicate with the Apple container service"
  assert_contains "container system start"
}

test_container_requirement_reports_stopped_service() {
  begin_test "container commands stop when the Apple container service is unavailable"

  load_agentctl_functions

  require_jq() { return 0; }
  CONTAINER_CMD=container
  container() {
    case "$*" in
      "ls -a") return 1 ;;
      *) fail "Container command continued after the service check: $*" ;;
    esac
  }
  require_container_wrapper() { ( require_container ); }

  run_capture require_container_wrapper
  assert_status 1
  assert_contains "Cannot communicate with the Apple container service"
  assert_contains "container system start"
  unset -f container require_container_wrapper
}

test_ls_reports_matching_snapshot_ref_by_default() {
  begin_test "ls reports matching timestamp snapshot by image digest by default"

  load_agentctl_functions

  require_container() { return 0; }
  require_container_service() { return 0; }
  CONTAINER_CMD=container
  container() {
    case "$*" in
      "ls -a --quiet")
        printf '%s\n' agent-local-agent-container
        ;;
      "image ls --format json")
        cat <<'EOF'
[
  {"configuration":{"descriptor":{"digest":"sha256:4924ec2b2c5a647919c4d8b8c0846b169a5447b3d57722ec9b0094ed79fa7640"},"name":"agent-python:latest"},"variants":[]},
  {"configuration":{"descriptor":{"digest":"sha256:4924ec2b2c5a647919c4d8b8c0846b169a5447b3d57722ec9b0094ed79fa7640"},"name":"docker.io/library/agent-python:20260607-150156"},"variants":[]},
  {"configuration":{"descriptor":{"digest":"sha256:other"},"name":"agent-python:20260607-144649"},"variants":[]}
]
EOF
        ;;
      "inspect agent-local-agent-container")
        cat <<'EOF'
[{"configuration":{"mounts":[{"source":"/Users/philipp/Developer/local-agent-container","options":[],"destination":"/workdir","type":{"virtiofs":{}}}],"resources":{"memoryInBytes":4294967296,"cpus":4},"image":{"descriptor":{"annotations":{"org.opencontainers.image.created":"2026-06-07T15:02:18Z"},"digest":"sha256:4924ec2b2c5a647919c4d8b8c0846b169a5447b3d57722ec9b0094ed79fa7640"},"reference":"agent-python:latest"}},"status":{"state":"running","networks":[]}}]
EOF
        ;;
      *)
        fail "Unexpected container invocation: $*"
        ;;
    esac
  }

  run_capture ls_cmd
  assert_status 0
  assert_contains "NAME"
  assert_contains "SNAPSHOT"
  assert_contains "agent-local-agent-container"
  assert_contains "agent-python:20260607-150156"
  assert_contains "sha256:4924ec2b2c5a"
  assert_contains "/Users/philipp/Developer/local-agent-container"
  assert_contains "4G"
  assert_not_contains "converter"
}

test_ls_sorts_running_containers_first_then_by_state_and_name() {
  begin_test "ls sorts running containers first then by state and name"

  load_agentctl_functions

  require_container() { return 0; }
  require_container_service() { return 0; }
  CONTAINER_CMD=container
  container() {
    case "$*" in
      "ls -a --quiet")
        printf '%s\n' agent-stopped-zeta agent-running-zeta agent-unknown agent-starting \
          agent-running-alpha agent-stopped-alpha
        ;;
      "image ls --format json")
        printf '[]\n'
        ;;
      "inspect agent-running-alpha"|"inspect agent-running-zeta")
        printf '%s\n' '[{"configuration":{"image":{"reference":"agent-plain:latest"}},"status":"running"}]'
        ;;
      "inspect agent-starting")
        printf '%s\n' '[{"configuration":{"image":{"reference":"agent-plain:latest"}},"status":"starting"}]'
        ;;
      "inspect agent-stopped-alpha"|"inspect agent-stopped-zeta")
        printf '%s\n' '[{"configuration":{"image":{"reference":"agent-plain:latest"}},"status":"stopped"}]'
        ;;
      "inspect agent-unknown")
        printf '%s\n' '[{"configuration":{"image":{"reference":"agent-plain:latest"}}}]'
        ;;
      *)
        fail "Unexpected container invocation: $*"
        ;;
    esac
  }

  run_capture ls_cmd
  assert_status 0
  [ "$(printf '%s\n' "$RUN_OUTPUT" | awk 'NR > 1 { print $1 "\t" $2 }')" = \
    $'agent-running-alpha\trunning\nagent-running-zeta\trunning\nagent-starting\tstarting\nagent-stopped-alpha\tstopped\nagent-stopped-zeta\tstopped\nagent-unknown\tunknown' ] \
    || fail "Expected state and name ordering, got: $RUN_OUTPUT"
}

test_ls_reports_unknown_snapshot_when_timestamp_missing() {
  begin_test "ls reports unknown snapshot when only latest matches digest"

  load_agentctl_functions

  require_container() { return 0; }
  require_container_service() { return 0; }
  CONTAINER_CMD=container
  container() {
    case "$*" in
      "ls -a --quiet")
        printf '%s\n' agent-local-agent-container
        ;;
      "image ls --format json")
        cat <<'EOF'
[
  {"descriptor":{"digest":"sha256:4924ec2b2c5a647919c4d8b8c0846b169a5447b3d57722ec9b0094ed79fa7640"},"reference":"agent-python:latest"}
]
EOF
        ;;
      "inspect agent-local-agent-container")
        cat <<'EOF'
[{"configuration":{"mounts":[],"resources":{},"image":{"descriptor":{"annotations":{},"digest":"sha256:4924ec2b2c5a647919c4d8b8c0846b169a5447b3d57722ec9b0094ed79fa7640"},"reference":"agent-python:latest"}},"status":"running"}]
EOF
        ;;
      *)
        fail "Unexpected container invocation: $*"
        ;;
    esac
  }

  run_capture ls_cmd
  assert_status 0
  assert_contains "agent-local-agent-container"
  assert_matches '^agent-local-agent-container[[:space:]]+running[[:space:]]+agent-python:latest[[:space:]]+unknown[[:space:]]+sha256:4924ec2b2c5a'
  assert_contains "unlimited"
}

test_ls_keeps_row_when_inspect_fails() {
  begin_test "ls keeps a managed container row when inspect output is unavailable"

  load_agentctl_functions

  require_container() { return 0; }
  require_container_service() { return 0; }
  CONTAINER_CMD=container
  container() {
    case "$*" in
      "ls -a --quiet")
        printf '%s\n' agent-local-agent-container
        ;;
      "image ls --format json")
        printf '[]\n'
        ;;
      "inspect agent-local-agent-container")
        printf 'not-json\n'
        return 1
        ;;
      *)
        fail "Unexpected container invocation: $*"
        ;;
    esac
  }

  run_capture ls_cmd
  assert_status 0
  assert_matches '^agent-local-agent-container[[:space:]]+unknown[[:space:]]+unknown[[:space:]]+unknown[[:space:]]+unknown[[:space:]]+unknown[[:space:]]+unknown[[:space:]]+unlimited[[:space:]]+unlimited[[:space:]]+unknown$'
}

test_ls_handles_malformed_image_list_json() {
  begin_test "ls handles malformed image-list JSON"

  load_agentctl_functions

  require_container() { return 0; }
  require_container_service() { return 0; }
  CONTAINER_CMD=container
  container() {
    case "$*" in
      "ls -a --quiet") printf '%s\n' agent-local-agent-container ;;
      "image ls --format json") printf '%s\n' not-json ;;
      "inspect agent-local-agent-container")
        printf '%s\n' '[{"configuration":{"mounts":[],"resources":{},"image":{"descriptor":{"digest":"sha256:abc"},"reference":"agent-plain:latest"}},"status":"running"}]'
        ;;
      *) fail "Unexpected container invocation: $*" ;;
    esac
  }

  run_capture ls_cmd
  assert_status 0
  assert_matches '^agent-local-agent-container[[:space:]]+running[[:space:]]+agent-plain:latest[[:space:]]+unknown[[:space:]]+sha256:abc'
  unset -f container
}

test_upgrade_backup_support_check() {
  begin_test "upgrade backup support check requires export support"

  load_agentctl_functions

  local fake_dir
  local fake_container
  local old_path

  fake_dir="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-fake-container.XXXXXX")"
  register_dir_cleanup "$fake_dir"
  fake_container="$fake_dir/container"
  old_path="$PATH"

  cat >"$fake_container" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

if [ "$1" = "export" ] && [ "${2:-}" = "--help" ]; then
  cat <<'OUT'
OVERVIEW: Export a container's filesystem as a tar archive
OPTIONS:
  -o, --output <output>   Pathname for the saved container filesystem
OUT
  exit 0
fi

exit 0
EOF
  chmod +x "$fake_container"

  PATH="$fake_dir:$old_path"
  CONTAINER_CMD=container
  unset -f container 2>/dev/null || true

  run_capture require_container_backup_support
  assert_status 0
}

test_upgrade_requires_init_before_touching_source() {
  begin_test "upgrade requires exact init support before touching the source container"

  load_agentctl_functions
  require_container() { :; }
  container_exists() { [ "$1" = unit-test-container ]; }
  remote_control_lock_acquire() { fail "Upgrade must reject missing init before acquiring locks"; }
  CONTAINER_CMD=container
  container() {
    [ "$*" = 'create --help' ] || fail "Upgrade must reject missing init before running: $*"
    printf '  --init-image <image>  Set the VM init image\n'
  }

  upgrade_without_init() { ( upgrade_cmd --name unit-test-container --no-backup ); }
  run_capture upgrade_without_init
  assert_status 1
  assert_contains "Container recreation requires 'container create --init'"
}

test_run_rejects_resource_flags_for_existing_container() {
  begin_test "run rejects --cpu/--mem for existing containers"

  local fake_dir
  local fake_container
  local old_path

  fake_dir="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-fake-container.XXXXXX")"
  register_dir_cleanup "$fake_dir"
  fake_container="$fake_dir/container"
  old_path="$PATH"

  cat >"$fake_container" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

if [ "$*" = "ls -a --quiet" ]; then
  printf '%s\n' unit-test-container
  exit 0
fi

if [ "${1:-}" = "ls" ] && [ "${2:-}" = "-a" ]; then
  cat <<'OUT'
ID                               IMAGE
unit-test-container              agent-plain:latest
OUT
  exit 0
fi

exit 0
EOF
  chmod +x "$fake_container"

  PATH="$fake_dir:$old_path"

  run_capture "$AGENTCTL" run --name unit-test-container --workdir "$TEST_ROOT" --cpu 4 --mem 8G --cmd true
  assert_status 1
  assert_contains "Error: Persistent container options cannot be changed with run for an existing container."
  assert_contains "agentctl upgrade --name unit-test-container"
}

test_upgrade_rejects_no_backup_for_legacy_source() {
  begin_test "upgrade rejects --no-backup for legacy source containers"

  local harness
  local script

  harness="$(mktemp "${TMPDIR:-/tmp}/agentctl-unit.XXXXXX")"
  register_dir_cleanup "$harness"
  sed -e "s#^SCRIPT_DIR=.*#SCRIPT_DIR=\"$TEST_ROOT\"#" \
    -e '/^cmd="${1:-}"/,$d' \
    "$AGENTCTL_IMPL" >"$harness"

  script="$(mktemp "${TMPDIR:-/tmp}/agentctl-unit-script.XXXXXX")"
  register_dir_cleanup "$script"
  cat >"$script" <<EOF
#!/usr/bin/env bash
set -euo pipefail
. "$harness"
require_container() { return 0; }
require_container_init_support() { return 0; }
default_name() { printf 'unit-test-container\n'; }
container_exists() { [ "\$1" = "unit-test-container" ]; }
container_running() { return 1; }
image_exists() { return 0; }
require_container_backup_support() { return 0; }
warn_upgrade_package_loss() { :; }
upgrade_added_runtimes_json() { printf '[]\n'; }
upgrade_added_features_json() { printf '[]\n'; }
image_system_manifest_json() { return 1; }
collect_upgrade_container_preflight() {
  UPGRADE_PREFLIGHT_CONTAINER_MANIFEST='{"package_manager":"apk","packages":[]}'
  UPGRADE_PREFLIGHT_BASELINE_MANIFEST=''
  UPGRADE_PREFLIGHT_SOURCE_SUPPORTS_STATE_CONTRACT=0
}
CONTAINER_CMD=container
container() {
  case "\$1" in
    inspect)
      printf '{}\n'
      ;;
    *)
      echo "unexpected container invocation: \$*" >&2
      exit 1
      ;;
  esac
}
container_upgrade_info() {
  printf 'agent-plain\t%s\trw\t2\t4G\n' "$TEST_ROOT"
}
container_network_specs() { :; }
upgrade_cmd --name unit-test-container --no-backup
EOF
  chmod +x "$script"

  run_capture bash "$script"
  assert_status 1
  assert_contains "Legacy source containers require a backup image for upgrade safety. Re-run without --no-backup."
}

test_upgrade_uses_explicit_resource_overrides() {
  begin_test "upgrade prefers explicit CPU, memory, and shared-memory overrides"

  load_agentctl_functions
  refresh_managed_container_tooling() { :; }

  # These policy tests do not exercise shared lifecycle locks.
  remote_control_lock_acquire() { :; }
  remote_control_lock_release() { :; }
  mcp_lock_acquire() { :; }
  mcp_lock_release() { :; }
  local create_args=""
  local tooling_events=""
  refresh_managed_container_tooling() { tooling_events="${tooling_events}refresh "; }
  local start_calls=0
  local stop_calls=0
  local rm_calls=0

  require_container() { return 0; }
  default_name() { printf 'unit-test-container\n'; }
  require_container_backup_support() { return 0; }
  require_container_shm_size_support() { return 0; }
  container_shm_size() { printf '1073741824\n'; }
  container_supports_state_contract() { return 0; }
  container_exists() { [ "$1" = "unit-test-container" ]; }
  container_running() { return 1; }
  ensure_started_container_is_running() { return 0; }
  image_exists() { return 0; }
  codex_agents_state() { printf 'missing\n'; }
  backup_codex_config() { :; }
  restore_codex_config() { tooling_events="${tooling_events}restore "; }
  persist_container_system_manifest_baseline() { :; }
  persist_container_system_manifest_baseline_from_image() { tooling_events="${tooling_events}baseline "; }
  collect_upgrade_container_preflight() {
    UPGRADE_PREFLIGHT_CONTAINER_MANIFEST='{"package_manager":"apk","packages":[]}'
    UPGRADE_PREFLIGHT_BASELINE_MANIFEST=''
    UPGRADE_PREFLIGHT_SOURCE_SUPPORTS_STATE_CONTRACT=1
  }
  image_system_manifest_json() { return 1; }
  sanitize_image_name() { printf '%s\n' "$1"; }
  build_backup_image_from_export() { :; }
  date() { printf '20260406120000\n'; }
  trap() { :; }

  CONTAINER_CMD=container
  container() {
    if [ "$*" = 'create --help' ]; then
      printf '  --init                 Reap orphaned processes\n'
      return 0
    fi
    case "$1" in
      inspect)
        printf '{}\n'
        ;;
      create)
        shift
        create_args="$(printf '%s\n' "$*")"
        ;;
      start)
        start_calls=$((start_calls + 1))
        ;;
      stop)
        stop_calls=$((stop_calls + 1))
        ;;
      rm)
        rm_calls=$((rm_calls + 1))
        ;;
      export)
        :
        ;;
      *)
        fail "Unexpected container invocation: $*"
        ;;
    esac
  }
  container_upgrade_info() {
    printf 'codex\t%s\trw\t2\t4G\n' "$TEST_ROOT"
  }
  container_network_specs() { printf 'services,mac=02:00:00:00:00:11,mtu=1400\n'; }
  validate_network_selection() { return 0; }

  run_capture upgrade_cmd --name unit-test-container --cpu 6 --mem 12G --shm-size 2GiB
  assert_status 0
  [ "$tooling_events" = "refresh baseline restore " ] || fail "Expected tooling refresh before target inspection and restore, got: $tooling_events"
  assert_contains "Upgrade complete; recovery incomplete (ledger unavailable): unit-test-container (backup image: unit-test-container-backup-20260406120000)"
  assert_contains $'Starting container for state backup: unit-test-container\n\nBacking up user state from unit-test-container'
  assert_contains $'Stopping container: unit-test-container\n\nExporting container state to image: unit-test-container-backup-20260406120000'
  assert_contains $'Exporting container state to image: unit-test-container-backup-20260406120000\n\nRemoving container: unit-test-container'
  [[ "$create_args" = "-t --init "* ]] || fail "Expected upgrade create to enable init, got: $create_args"
  printf '%s\n' "$create_args" | grep -F -- "-c 6" >/dev/null || fail "Expected create args to include overridden cpu, got: $create_args"
  printf '%s\n' "$create_args" | grep -F -- "-m 12G" >/dev/null || fail "Expected create args to include overridden mem, got: $create_args"
  printf '%s\n' "$create_args" | grep -F -- "--shm-size 2GiB" >/dev/null || fail "Expected create args to include overridden shared-memory size, got: $create_args"
  printf '%s\n' "$create_args" | grep -F -- "--network services,mac=02:00:00:00:00:11,mtu=1400" >/dev/null \
    || fail "Expected destructive upgrade to preserve explicit MAC and MTU, got: $create_args"
  printf '%s\n' "$create_args" | grep -F -- "--name unit-test-container" >/dev/null || fail "Expected create args to include container name, got: $create_args"
  [ "$start_calls" -eq 2 ] || fail "Expected 2 start calls, got: $start_calls"
  [ "$stop_calls" -eq 2 ] || fail "Expected 2 stop calls, got: $stop_calls"
  [ "$rm_calls" -eq 1 ] || fail "Expected 1 rm call, got: $rm_calls"
  # A credential-bearing relay must remain leased during slow guest setup.
  local upgrade_lease=0 relay_started=0
  mcp_start_relay() { relay_started=1; }
  mcp_stop_managed() { :; }
  mcp_create_lease() { [ "$relay_started" -eq 1 ] || fail "Lease must follow relay start"; upgrade_lease=1; }
  mcp_release_lease() { upgrade_lease=0; }
  mcp_configure_guest() { [ "$upgrade_lease" -eq 1 ] || fail "Guest readiness requires an upgrade lease"; }
  mcp_persist_registry() { :; }
  sync_codex_managed_mcp() { :; }
  refresh_managed_container_tooling() {
    [ "$upgrade_lease" -eq 1 ] || fail "Tooling refresh requires an upgrade lease"
  }
  run_capture upgrade_cmd --name unit-test-container --no-backup --enable-mcp
  assert_status 0
  [ "$upgrade_lease" -eq 0 ] || fail "Successful upgrade must release its lease"
  # Stopped-source preflight and backup also need a lease; release the source
  # lease before publishing a replacement lease into the shared lease variable.
  local mcp_fixture lease_events=""
  mcp_fixture="$(mktemp -d)"
  register_dir_cleanup "$mcp_fixture"
  printf '{"schema_version":3,"port":47123,"servers":[]}\n' >"$mcp_fixture/registry.json"
  chmod 600 "$mcp_fixture/registry.json"
  mcp_registry_path() { printf '%s\n' "$mcp_fixture/registry.json"; }
  mcp_load_registry_config() { MCP_CONFIG_JSON='[]'; }
  container_has_mcp_wiring() { return 0; }
  mcp_start_from_registry() { relay_started=1; }
  mcp_create_lease() {
    [ "$upgrade_lease" -eq 0 ] || fail "Must release source lease before acquiring target lease"
    upgrade_lease=1
    lease_events="${lease_events}acquire "
  }
  mcp_release_lease() {
    if [ "$upgrade_lease" -eq 1 ]; then
      upgrade_lease=0
      lease_events="${lease_events}release "
    fi
  }
  collect_upgrade_container_preflight() {
    if ! container_running "$1"; then
      [ "$upgrade_lease" -eq 1 ] || fail "Stopped-source inspection requires a lease"
    fi
    UPGRADE_PREFLIGHT_CONTAINER_MANIFEST='{"package_manager":"apk","packages":[]}'
    UPGRADE_PREFLIGHT_BASELINE_MANIFEST=''
    UPGRADE_PREFLIGHT_SOURCE_SUPPORTS_STATE_CONTRACT=1
  }
  backup_codex_config() { [ "$upgrade_lease" -eq 1 ] || fail "Source backup requires a lease"; }
  run_capture upgrade_cmd --name unit-test-container --no-backup
  assert_status 0
  [ "$lease_events" = "acquire release acquire release " ] || fail "Expected both source and target leases to be released: $lease_events"
  refresh_managed_container_tooling() { return 1; }
  persist_container_system_manifest_baseline_from_image() { fail "Must not inspect target after failed tooling refresh"; }
  restore_codex_config() { fail "Must not restore state after failed tooling refresh"; }
  failed_upgrade() (
    unset -f trap
    container_running() { return 0; }
    remote_control_registry_available() { return 0; }
    remote_control_quiesce_preserving_desired() { :; }
    remote_control_restore_if_desired() { fail "Must not restart Remote Control before state restoration"; }
    # Create a real archive placeholder so EXIT diagnostics can prove it survives.
    backup_codex_config() { printf saved-state >"$2"; }
    refresh_managed_container_tooling() { die "simulated nested refresh failure"; }
    mcp_stop_managed() {
      [ "$upgrade_lease" -eq 0 ] || die "simulated relay cleanup failure"
    }
    recovery_prepare_upgrade() { :; }
    repair_state_permissions_for_upgrade() { :; }
    mcp_release_lease() {
      [ "$upgrade_lease" -eq 1 ] || fail "Failed upgrade must release its acquired lease"
      upgrade_lease=0
      printf '%s\n' upgrade-lease-released
    }
    upgrade_cmd --name unit-test-container --no-backup --enable-mcp
  )
  run_capture failed_upgrade
  assert_status 1
  assert_contains "simulated nested refresh failure"
  assert_contains "upgrade-lease-released"
  assert_not_contains "Must not restart Remote Control before state restoration"
  assert_contains "User-state archive retained at:"
  local retained_archive=""
  retained_archive="$(printf '%s\n' "$RUN_OUTPUT" | sed -n 's/.*User-state archive retained at: //p')"
  [ -s "$retained_archive" ] || fail "Expected retained state after failed tooling refresh"
  register_dir_cleanup "$(dirname "$retained_archive")"
}

test_upgrade_rejects_invalid_shared_memory_before_container_access() {
  begin_test "upgrade rejects invalid shared-memory size before container access"

  load_agentctl_functions

  require_container() { fail "Invalid shared-memory size reached require_container"; }
  upgrade_invalid_wrapper() { ( upgrade_cmd "$@" ); }

  run_capture upgrade_invalid_wrapper --name unit-test-container --no-backup --shm-size garbage
  assert_status 1
  assert_contains "Invalid --shm-size: garbage"
}

test_upgrade_can_rename_container_during_recreation() {
  begin_test "upgrade can recreate the container under a new name"

  load_agentctl_functions
  refresh_managed_container_tooling() { :; }

  local create_args=""
  local start_log=""
  local stop_log=""
  local rm_log=""
  local persisted_baseline_name=""
  local restored_name=""
  local leftover_report_calls=0

  require_container() { return 0; }
  require_container_init_support() { return 0; }
  default_name() { printf 'unit-test-container\n'; }
  require_container_backup_support() { return 0; }
  warn_upgrade_package_loss() { :; }
  container_supports_state_contract() { return 0; }
  container_exists() {
    case "$1" in
      unit-test-container) return 0 ;;
      renamed-container) return 1 ;;
      *) return 1 ;;
    esac
  }
  container_running() { return 1; }
  ensure_started_container_is_running() { return 0; }
  image_exists() { return 0; }
  codex_agents_state() { printf 'missing\n'; }
  backup_codex_config() { :; }
  restore_codex_config() { restored_name="$1"; }
  persist_container_system_manifest_baseline_from_image() { persisted_baseline_name="$1"; }
  report_leftover_published_sockets() { leftover_report_calls=$((leftover_report_calls + 1)); }
  collect_upgrade_container_preflight() {
    UPGRADE_PREFLIGHT_CONTAINER_MANIFEST='{"package_manager":"apk","packages":[]}'
    UPGRADE_PREFLIGHT_BASELINE_MANIFEST=''
    UPGRADE_PREFLIGHT_SOURCE_SUPPORTS_STATE_CONTRACT=1
  }
  image_system_manifest_json() { return 1; }
  sanitize_image_name() { printf '%s\n' "$1"; }
  build_backup_image_from_export() { :; }
  date() { printf '20260406120000\n'; }
  trap() { :; }

  CONTAINER_CMD=container
  container() {
    case "$1" in
      inspect)
        printf '{}\n'
        ;;
      create)
        shift
        create_args="$(printf '%s\n' "$*")"
        ;;
      start)
        start_log="${start_log}${2}"$'\n'
        ;;
      stop)
        stop_log="${stop_log}${2}"$'\n'
        ;;
      rm)
        rm_log="${rm_log}${2}"$'\n'
        ;;
      export)
        fail "export should not be called for --no-backup"
        ;;
      *)
        fail "Unexpected container invocation: $*"
        ;;
    esac
  }
  container_upgrade_info() {
    printf 'codex\t%s\trw\t2\t4G\n' "$TEST_ROOT"
  }
  run_capture upgrade_cmd --name unit-test-container --new-name renamed-container --no-backup
  assert_status 0
  assert_contains "Removing container: unit-test-container"
  assert_contains "Recreating container: renamed-container"
  assert_contains "Starting container: renamed-container"
  assert_contains "Restoring user state into renamed-container"
  assert_contains "Upgrade complete; recovery incomplete (ledger unavailable): renamed-container (backup skipped)"
  assert_contains "run --name renamed-container --reset-config"
  printf '%s\n' "$create_args" | grep -F -- "--name renamed-container" >/dev/null || fail "Expected create args to include renamed container, got: $create_args"
  printf '%s\n' "$rm_log" | grep -Fx -- "unit-test-container" >/dev/null || fail "Expected removal of source container, got: $rm_log"
  printf '%s\n' "$start_log" | grep -Fx -- "unit-test-container" >/dev/null || fail "Expected source container to start for backup, got: $start_log"
  printf '%s\n' "$start_log" | grep -Fx -- "renamed-container" >/dev/null || fail "Expected renamed container to start after recreation, got: $start_log"
  printf '%s\n' "$stop_log" | grep -Fx -- "unit-test-container" >/dev/null || fail "Expected source container to stop after backup, got: $stop_log"
  printf '%s\n' "$stop_log" | grep -Fx -- "renamed-container" >/dev/null || fail "Expected renamed container to stop after recreation, got: $stop_log"
  [ "$persisted_baseline_name" = "renamed-container" ] || fail "Expected baseline persistence on renamed container, got: $persisted_baseline_name"
  [ "$restored_name" = "renamed-container" ] || fail "Expected config restore on renamed container, got: $restored_name"
  [ "$leftover_report_calls" -ge 1 ] || fail "Expected stopped-source upgrade to report leftover published listeners"
}

test_upgrade_export_failure_restarts_running_source() {
  begin_test "upgrade export failure restarts running source"

  load_agentctl_functions
  refresh_managed_container_tooling() { :; }

  local start_log=""
  local stop_log=""
  local rm_log=""
  local create_calls=0

  require_container() { return 0; }
  require_container_init_support() { return 0; }
  default_name() { printf 'unit-test-container\n'; }
  require_container_backup_support() { return 0; }
  warn_upgrade_package_loss() { :; }
  upgrade_added_runtimes_json() { printf '[]\n'; }
  upgrade_added_features_json() { printf '[]\n'; }
  container_exists() { [ "$1" = "unit-test-container" ]; }
  container_running() { [ "$1" = "unit-test-container" ]; }
  image_exists() { return 0; }
  codex_agents_state() { printf 'missing\n'; }
  backup_codex_config() { :; }
  collect_upgrade_container_preflight() {
    UPGRADE_PREFLIGHT_CONTAINER_MANIFEST='{"package_manager":"apk","packages":[]}'
    UPGRADE_PREFLIGHT_BASELINE_MANIFEST=''
    UPGRADE_PREFLIGHT_SOURCE_SUPPORTS_STATE_CONTRACT=1
  }
  image_system_manifest_json() { return 1; }
  sanitize_image_name() { printf '%s\n' "$1"; }
  report_backup_storage_diagnostics() { echo "storage diagnostic marker" >&2; return 1; }
  date() { printf '20260406120000\n'; }
  remote_control_lock_acquire() { :; }
  remote_control_lock_release() { :; }
  mcp_lock_acquire() { :; }
  mcp_lock_release() { :; }
  trap() { :; }

  CONTAINER_CMD=container
  container() {
    case "$1" in
      inspect)
        printf '{}\n'
        ;;
      create)
        create_calls=$((create_calls + 1))
        ;;
      start)
        start_log="${start_log}${2}"$'\n'
        ;;
      stop)
        stop_log="${stop_log}${2}"$'\n'
        ;;
      rm)
        rm_log="${rm_log}${2}"$'\n'
        ;;
      export)
        echo 'unknown: "could not read block 3217034"' >&2
        return 1
        ;;
      *)
        fail "Unexpected container invocation: $*"
        ;;
    esac
  }
  container_upgrade_info() {
    printf 'agent-plain\t%s\trw\t2\t4G\n' "$TEST_ROOT"
  }
  upgrade_cmd_wrapper() {
    ( upgrade_cmd "$@" )
  }

  run_capture upgrade_cmd_wrapper --name unit-test-container
  assert_status 1
  assert_contains "Backing up user state from unit-test-container"
  assert_contains "Stopping container: unit-test-container"
  assert_contains "Exporting container state to image: unit-test-container-backup-20260406120000"
  assert_contains $'Stopping container: unit-test-container\n\nExporting container state to image: unit-test-container-backup-20260406120000'
  assert_contains "Restarting original container after failed export: unit-test-container"
  assert_contains "storage diagnostic marker"
  assert_contains "Failed to export container filesystem for backup image. The original container was not removed."
  assert_not_contains "Removing container: unit-test-container"
  assert_not_contains "Recreating container: unit-test-container"
}

test_upgrade_copy_keeps_running_source_container() {
  begin_test "upgrade copy keeps the source container and creates a new target"

  load_agentctl_functions
  refresh_managed_container_tooling() { :; }

  local create_args=""
  local start_log=""
  local stop_log=""
  local rm_log=""
  local persisted_baseline_name=""
  local restored_name=""
  local source_ledger='{"ledger_schema_version":1,"records":[{"record_id":"original"}],"plans":[{"source_record_id":"original","actions":[]}]}'
  local copy_ledger=""
  local inspect_target=1
  local directory_source
  directory_source="$(CDPATH= cd -- "$TEST_ROOT" && pwd -P)"

  require_container() { return 0; }
  require_container_init_support() { return 0; }
  default_name() { printf 'unit-test-container\n'; }
  warn_upgrade_package_loss() { :; }
  container_supports_state_contract() { return 0; }
  container_exists() {
    case "$1" in
      unit-test-container) return 0 ;;
      copied-container) return 1 ;;
      *) return 1 ;;
    esac
  }
  container_running() {
    [ "$1" = "unit-test-container" ]
  }
  image_exists() { return 0; }
  backup_codex_config() { :; }
  restore_codex_config() { restored_name="$1"; }
  persist_container_system_manifest_baseline_from_image() { persisted_baseline_name="$1"; }
  collect_upgrade_container_preflight() {
    UPGRADE_PREFLIGHT_CONTAINER_MANIFEST='{"package_manager":"apk","packages":[]}'
    UPGRADE_PREFLIGHT_BASELINE_MANIFEST=''
    UPGRADE_PREFLIGHT_SOURCE_SUPPORTS_STATE_CONTRACT=1
  }
  image_system_manifest_json() { return 1; }
  sanitize_image_name() { printf '%s\n' "$1"; }
  build_backup_image_from_export() { fail "copy mode should not build a backup image"; }
  recovery_ledger_json() { printf '%s\n' "$source_ledger"; }
  recovery_write_ledger() {
    [ "$1" = copied-container ] || fail "Copy must preserve the original recovery ledger"
    copy_ledger="$2"
  }
  run_agent_sh_in_container() {
    [ "$2" = recovery ] && [ "$3" = manifest ] || return 1
    if [ "$1" = copied-container ] && [ "$inspect_target" -eq 0 ]; then return 1; fi
    printf '%s\n' '{"manifest_schema_version":1,"system":{"package_manager":"apk","requested_packages":[]}}'
  }
  remote_control_lock_acquire() { :; }
  remote_control_lock_release() { :; }
  mcp_lock_acquire() { :; }
  mcp_lock_release() { :; }
  trap() { :; }

  CONTAINER_CMD=container
  container() {
    case "$1" in
      inspect)
        jq -cn --arg source "$directory_source" \
          '{configuration:{mounts:[{source:$source,destination:"/mnt/sources",options:["ro"]},
                                   {source:$source,destination:"/mnt/target",options:["rw"]}]}}'
        ;;
      create)
        shift
        create_args="$(printf '%s\n' "$*")"
        ;;
      start)
        start_log="${start_log}${2}"$'\n'
        ;;
      stop)
        stop_log="${stop_log}${2}"$'\n'
        ;;
      rm)
        rm_log="${rm_log}${2}"$'\n'
        ;;
      export)
        fail "copy mode should not export a backup image"
        ;;
      *)
        fail "Unexpected container invocation: $*"
        ;;
    esac
  }
  container_upgrade_info() {
    printf 'codex\t%s\trw\t2\t4G\n' "$TEST_ROOT"
  }
  container_network_specs() { printf 'services,mac=02:00:00:00:00:11,mtu=1400\n'; }
  validate_network_selection() { return 0; }

  run_capture upgrade_cmd --name unit-test-container --new-name copied-container --copy
  assert_status 0
  assert_contains "Backing up user state from unit-test-container"
  assert_contains "Creating copy: copied-container"
  assert_contains "Starting container: copied-container"
  assert_contains "Restoring user state into copied-container"
  assert_contains "Copy complete: copied-container (source preserved)"
  printf '%s' "$copy_ledger" | jq -e '
    (.records | length) == 2 and .records[-1].parent_record_id == "original"
    and .plans[-1].source_record_id == .records[-1].record_id
  ' >/dev/null || fail "Copy did not receive a plan for the new inventory"
  printf '%s\n' "$create_args" | grep -F -- "--name copied-container" >/dev/null || fail "Expected create args to include copied container, got: $create_args"
  printf '%s\n' "$create_args" | grep -F -- "--network services,mtu=1400" >/dev/null \
    || fail "Expected copy to preserve network and MTU, got: $create_args"
  printf '%s\n' "$create_args" | grep -F -- "--mount type=bind,src=$directory_source,dst=/mnt/sources,readonly" >/dev/null \
    || fail "Expected copy to preserve read-only directory mount"
  printf '%s\n' "$create_args" | grep -F -- "--mount type=bind,src=$directory_source,dst=/mnt/target " >/dev/null \
    || fail "Expected copy to preserve writable directory mount"
  if printf '%s\n' "$create_args" | grep -F -- "mac=02:00:00:00:00:11" >/dev/null; then
    fail "Expected copy to allocate a fresh MAC, got: $create_args"
  fi
  [ -z "$rm_log" ] || fail "Expected source container to remain present, got rm log: $rm_log"
  if printf '%s\n' "$stop_log" | grep -Fx -- "unit-test-container" >/dev/null; then
    fail "Expected running source container to remain running during copy"
  fi
  printf '%s\n' "$start_log" | grep -Fx -- "copied-container" >/dev/null || fail "Expected copied container to start, got: $start_log"
  [ "$persisted_baseline_name" = "copied-container" ] || fail "Expected baseline persistence on copied container, got: $persisted_baseline_name"
  [ "$restored_name" = "copied-container" ] || fail "Expected restore on copied container, got: $restored_name"

  inspect_target=0
  copy_ledger=""
  run_capture upgrade_cmd --name unit-test-container --new-name copied-container --copy
  assert_status 0
  assert_contains "upgrade restore --name copied-container --replan"
  printf '%s' "$copy_ledger" | jq -e '
    (.records | length) == 2 and .records[-1].parent_record_id == "original"
    and .plans[-1].source_record_id == "original"
  ' >/dev/null || fail "Copy lost its new inventory after target inspection failed"
}

test_upgrade_copy_requires_new_name() {
  begin_test "upgrade copy requires a new target name"

  local harness
  local script

  harness="$(mktemp "${TMPDIR:-/tmp}/agentctl-unit.XXXXXX")"
  register_dir_cleanup "$harness"
  sed -e "s#^SCRIPT_DIR=.*#SCRIPT_DIR=\"$TEST_ROOT\"#" \
    -e '/^cmd="${1:-}"/,$d' \
    "$AGENTCTL_IMPL" >"$harness"

  script="$(mktemp "${TMPDIR:-/tmp}/agentctl-unit-script.XXXXXX")"
  register_dir_cleanup "$script"
  cat >"$script" <<EOF
#!/usr/bin/env bash
set -euo pipefail
. "$harness"
require_container() { return 0; }
default_name() { printf 'unit-test-container\n'; }
upgrade_cmd --name unit-test-container --copy
EOF
  chmod +x "$script"

  run_capture bash "$script"
  assert_status 1
  assert_contains "Copy mode requires --new-name."
}

test_upgrade_dry_run_reports_plan_without_recreating_container() {
  begin_test "upgrade dry-run reports the plan without recreating the container"

  load_agentctl_functions
  refresh_managed_container_tooling() { :; }

  local create_calls=0
  local export_calls=0
  local start_calls=0
  local stop_calls=0
  local rm_calls=0

  require_container() { return 0; }
  default_name() { printf 'unit-test-container\n'; }
  require_container_backup_support() { return 0; }
  require_container_shm_size_support() { return 0; }
  container_shm_size() { printf '1073741824\n'; }
  container_exists() {
    case "$1" in
      unit-test-container) return 0 ;;
      renamed-container) return 1 ;;
      *) return 1 ;;
    esac
  }
  container_running() { return 1; }
  image_exists() { return 0; }
  sanitize_image_name() { printf '%s\n' "$1"; }
  date() { printf '20260406120000\n'; }
  trap() { :; }

  CONTAINER_CMD=container
  container() {
    case "$1" in
      inspect)
        printf '%s\n' '[{"configuration":{"mounts":[{"source":"/missing/socket.sock","destination":"/run/services/old.sock"}]}}]'
        ;;
      create)
        create_calls=$((create_calls + 1))
        ;;
      export)
        export_calls=$((export_calls + 1))
        ;;
      start)
        start_calls=$((start_calls + 1))
        ;;
      stop)
        stop_calls=$((stop_calls + 1))
        ;;
      rm)
        rm_calls=$((rm_calls + 1))
        ;;
      exec)
        fail "dry-run should not exec into the source container when the original workdir is missing"
        ;;
      *)
        fail "Unexpected container invocation: $*"
        ;;
    esac
  }
  container_upgrade_info() {
    printf 'agent-python:latest\t/does/not/exist\tro\t2\t4294967296\n'
  }

  run_capture upgrade_cmd --name unit-test-container --new-name renamed-container --image agent-python --workdir "$TEST_ROOT" --dry-run --unmount-socket /run/services/old.sock
  assert_status 0
  assert_contains "Preparing upgrade preflight: unit-test-container -> renamed-container"
  assert_contains "Installed packages, runtimes, and features were not inspected because the source is stopped"
  assert_contains "Dry run: upgrade plan for unit-test-container -> renamed-container"
  assert_contains "  Source image: agent-python"
  assert_contains "  Target image: agent-python"
  assert_contains "  Source workdir: /does/not/exist"
  assert_contains "  Target workdir: $TEST_ROOT"
  assert_contains "  Mount mode: read-only"
  assert_contains "    /missing/socket.sock -> /run/services/old.sock"
  assert_contains "  Target socket mappings:"
  assert_contains "    none"
  assert_contains "  CPU: 2 -> 2"
  assert_contains "  Memory: 4G -> 4G"
  assert_contains "  Shared memory: 1G -> 1G"
  assert_contains "  Config backup: export existing container filesystem and recover user state from it"
  assert_contains "  Backup image: renamed-container-backup-20260406120000"
  assert_contains "  Actions: remove unit-test-container and recreate it as renamed-container"
  assert_contains "Dry run complete: no container changes applied"
  [ "$create_calls" -eq 0 ] || fail "Expected no create calls during dry-run, got: $create_calls"
  [ "$export_calls" -eq 0 ] || fail "Expected no export calls during dry-run, got: $export_calls"
  [ "$start_calls" -eq 0 ] || fail "Expected no start calls during dry-run, got: $start_calls"
  [ "$stop_calls" -eq 0 ] || fail "Expected no stop calls during dry-run, got: $stop_calls"
  [ "$rm_calls" -eq 0 ] || fail "Expected no rm calls during dry-run, got: $rm_calls"
}

test_upgrade_copy_dry_run_reports_copy_plan() {
  begin_test "upgrade copy dry-run reports copy actions without recreating containers"

  load_agentctl_functions
  refresh_managed_container_tooling() { :; }

  local create_calls=0
  local export_calls=0
  local start_calls=0
  local stop_calls=0
  local rm_calls=0

  require_container() { return 0; }
  default_name() { printf 'unit-test-container\n'; }
  warn_upgrade_package_loss() { :; }
  collect_upgrade_container_preflight() {
    UPGRADE_PREFLIGHT_CONTAINER_MANIFEST='{"package_manager":"apk","packages":[]}'
    UPGRADE_PREFLIGHT_BASELINE_MANIFEST=''
    UPGRADE_PREFLIGHT_SOURCE_SUPPORTS_STATE_CONTRACT=1
  }
  image_system_manifest_json() { return 1; }
  container_exists() {
    case "$1" in
      unit-test-container) return 0 ;;
      copied-container) return 1 ;;
      *) return 1 ;;
    esac
  }
  container_running() { [ "$1" = "unit-test-container" ]; }
  image_exists() { return 0; }
  sanitize_image_name() { printf '%s\n' "$1"; }
  trap() { :; }

  CONTAINER_CMD=container
  container() {
    case "$1" in
      inspect)
        printf '{}\n'
        ;;
      create)
        create_calls=$((create_calls + 1))
        ;;
      export)
        export_calls=$((export_calls + 1))
        ;;
      start)
        start_calls=$((start_calls + 1))
        ;;
      stop)
        stop_calls=$((stop_calls + 1))
        ;;
      rm)
        rm_calls=$((rm_calls + 1))
        ;;
      *)
        fail "Unexpected container invocation: $*"
        ;;
    esac
  }
  container_upgrade_info() {
    printf 'agent-python:latest\t%s\tro\t2\t4294967296\n' "$TEST_ROOT"
  }

  run_capture upgrade_cmd --name unit-test-container --new-name copied-container --copy --image agent-python --dry-run
  assert_status 0
  assert_contains "Preparing upgrade preflight: unit-test-container -> copied-container"
  assert_contains "Dry run: upgrade plan for unit-test-container -> copied-container"
  assert_contains "  Backup image: not needed (source preserved)"
  assert_contains "  Actions: keep unit-test-container and create copied-container as a copy"
  assert_contains "Dry run complete: no container changes applied"
  [ "$create_calls" -eq 0 ] || fail "Expected no create calls during dry-run, got: $create_calls"
  [ "$export_calls" -eq 0 ] || fail "Expected no export calls during dry-run, got: $export_calls"
  [ "$start_calls" -eq 0 ] || fail "Expected no start calls during dry-run, got: $start_calls"
  [ "$stop_calls" -eq 0 ] || fail "Expected no stop calls during dry-run, got: $stop_calls"
  [ "$rm_calls" -eq 0 ] || fail "Expected no rm calls during dry-run, got: $rm_calls"
}

test_upgrade_stopped_dry_run_does_not_start_source() {
  begin_test "stopped upgrade previews skip live and temporary-image inspection, including MCP and SSH"
  load_agentctl_functions
  local dry_dir dry_workdir dry_ssh=false dry_published='' dry_mcp=0 dry_user_socket=0 dry_missing_directory=0
  # Keep socket fixtures below the macOS Unix-socket path limit even when a
  # preceding test has supplied a long TMPDIR.
  dry_dir="$(mktemp -d /tmp/agentctl-dry.XXXXXX)"
  register_dir_cleanup "$dry_dir"
  dry_workdir="$TEST_ROOT"
  : >"$dry_dir/forbidden"
  require_container() { :; }
  require_container_backup_support() { :; }
  require_container_ssh_support() { :; }
  require_host_ssh_socket() { :; }
  host_ssh_socket_available() { return 0; }
  container_exists() { [ "$1" = unit-test-container ]; }
  container_running() { return 1; }
  image_exists() { case "$1" in missing-image*) return 1 ;; *) return 0 ;; esac; }
  container_published_sockets() { printf '%s' "$dry_published"; }
  container_shm_size() { :; }
  container_ssh_enabled() { printf '%s\n' "$dry_ssh"; }
  container_network_specs() { printf 'default\n'; }
  validate_network_selection() { :; }
  remote_control_lock_acquire() { :; }
  remote_control_lock_release() { :; }
  mcp_lock_acquire() { :; }
  mcp_lock_release() { :; }
  mcp_require_no_active_leases() { :; }
  mcp_registry_path() { printf '%s/registry.json\n' "$dry_dir"; }
  mcp_socket_path() { printf '%s/absent-mcp.sock\n' "$dry_dir"; }
  mcp_start_from_registry() { printf 'mcp-start\n' >>"$dry_dir/forbidden"; return 1; }
  mcp_stop_managed() { printf 'mcp-stop\n' >>"$dry_dir/forbidden"; return 1; }
  recovery_write_ledger() { printf 'ledger-write\n' >>"$dry_dir/forbidden"; return 1; }
  CONTAINER_CMD=container
  container() {
    case "$1" in
      image)
        # Image metadata lookup is read-only; live/temporary container probes
        # must still be rejected by the forbidden-operation log below.
        if [ "${2:-}" = inspect ]; then
          jq -cn --arg image "$3" '[{configuration:{name:$image}}]'
        else
          printf '%s\n' "$*" >>"$dry_dir/forbidden"
          return 1
        fi
        ;;
      inspect)
        jq -cn --arg root "$dry_dir" --argjson mcp "$dry_mcp" --argjson user "$dry_user_socket" \
          --argjson missing_directory "$dry_missing_directory" '[{configuration:{mounts:[
            if $mcp == 1 then {source:($root+"/absent-mcp.sock"),destination:"/run/agentctl/mcp-host.sock"} else empty end,
            if $user == 1 then {source:($root+"/absent-user.sock"),destination:"/run/user.sock"} else empty end,
            if $missing_directory == 1 then {source:($root+"/old-project"),destination:"/mnt/project"} else empty end
          ]}}]'
        ;;
      *) printf '%s\n' "$*" >>"$dry_dir/forbidden"; return 1 ;;
    esac
  }
  container_upgrade_info() {
    printf 'agent-python:latest\t%s\trw\t2\t4G\n' "$dry_workdir"
  }
  # Keep the real package/runtime/feature/image helpers. Their swallowed failures
  # must still fail the test through the file-backed forbidden-operation log.
  preview_upgrade() { ( upgrade_cmd --name unit-test-container --dry-run "$@" ); }

  run_capture preview_upgrade --image agent-python
  assert_status 0
  assert_contains 'Installed packages, runtimes, and features were not inspected because the source is stopped'
  assert_contains 'Config backup: start the stopped source container'
  assert_contains 'Dry run complete: no container changes applied'

  dry_mcp=1
  printf '%s\n' '{"schema_version":2,"port":47123,"servers":[]}' >"$dry_dir/registry.json"
  chmod 600 "$dry_dir/registry.json"
  run_capture preview_upgrade --image agent-swift --no-backup
  assert_status 0
  assert_contains 'MCP bridge: current=1 target=1'
  assert_contains 'Backup image: skipped (--no-backup)'
  assert_not_contains 'Unable to inspect'
  assert_not_contains 'not running'
  run_capture preview_upgrade --new-name copied-container --copy --image agent-swift
  assert_status 0
  assert_contains 'Actions: keep unit-test-container and create copied-container as a copy'

  dry_ssh=true
  run_capture preview_upgrade
  assert_status 0
  assert_contains 'SSH client feature: unknown (source stopped)'
  assert_not_contains 'SSH client feature: ensure installed'
  run_capture preview_upgrade --ssh
  assert_status 0
  assert_contains 'SSH client feature: ensure installed'
  assert_not_contains 'SSH client feature: unknown'
  run_capture preview_upgrade --no-ssh
  assert_status 0
  assert_contains 'SSH forwarding: enabled -> disabled'
  assert_not_contains 'SSH client feature:'

  dry_workdir="$dry_dir/missing-workdir"
  run_capture preview_upgrade --workdir "$TEST_ROOT"
  assert_status 0
  assert_contains 'Config backup: export existing container filesystem'
  assert_contains 'SSH client feature: unknown (source stopped)'
  dry_workdir="$TEST_ROOT"
  dry_published="$dry_dir/published.sock"$'\t'"/run/published.sock"
  run_capture preview_upgrade --unpublish-socket "$dry_dir/published.sock"
  assert_status 0
  assert_contains 'Config backup: export existing container filesystem'
  assert_contains 'SSH client feature: unknown (source stopped)'
  dry_published=''

  run_capture preview_upgrade --image missing-image
  assert_status 1
  assert_contains 'Image not found'
  dry_workdir="$dry_dir/missing-workdir"
  run_capture preview_upgrade
  assert_status 1
  assert_contains 'Preserved /workdir source does not exist'
  dry_workdir="$TEST_ROOT"
  dry_user_socket=1
  run_capture preview_upgrade
  assert_status 1
  assert_contains 'Cannot preserve extra mount'
  dry_user_socket=0
  dry_missing_directory=1
  run_capture preview_upgrade --mount "$dry_dir:/mnt/project:ro"
  assert_status 0
  assert_contains "Directory mounts (source, destination, mode):"
  assert_contains "$(CDPATH= cd -- "$dry_dir" && pwd -P)"$'\t/mnt/project\tro'
  assert_contains 'Config backup: export existing container filesystem'
  dry_missing_directory=0
  dry_published="$dry_dir/published.sock"$'\t'"/run/published.sock"
  : >"$dry_dir/published.sock"
  run_capture preview_upgrade
  assert_status 1
  assert_contains 'occupied published socket host path'
  [ ! -s "$dry_dir/forbidden" ] || fail "Dry-run performed forbidden operations: $(cat "$dry_dir/forbidden")"
  [ ! -e "$dry_dir/absent-mcp.sock" ] || fail "Dry-run created the managed MCP socket"
  unset -f preview_upgrade
}

test_upgrade_warns_about_added_packages_missing_from_target_image() {
  begin_test "upgrade warns only for extra packages absent from the target image"

  load_agentctl_functions
  refresh_managed_container_tooling() { :; }

  local create_log=""
  local start_calls=0
  local stop_calls=0
  local rm_calls=0

  require_container() { return 0; }
  require_container_init_support() { return 0; }
  default_name() { printf 'unit-test-container\n'; }
  require_container_backup_support() { return 0; }
  container_supports_state_contract() { return 0; }
  container_exists() { [ "$1" = "unit-test-container" ]; }
  container_running() { return 1; }
  ensure_started_container_is_running() { return 0; }
  image_exists() {
    case "$1" in
      agent-plain|agent-swift) return 0 ;;
      *) return 1 ;;
    esac
  }
  codex_agents_state() { printf 'missing\n'; }
  backup_codex_config() { :; }
  restore_codex_config() { :; }
  persist_container_system_manifest_baseline() { :; }
  persist_container_system_manifest_baseline_from_image() { :; }
  collect_upgrade_container_preflight() {
    UPGRADE_PREFLIGHT_CONTAINER_MANIFEST='{"package_manager":"dpkg","packages":["bash","git","curl","tree"]}'
    UPGRADE_PREFLIGHT_BASELINE_MANIFEST=''
    UPGRADE_PREFLIGHT_SOURCE_SUPPORTS_STATE_CONTRACT=1
  }
  sanitize_image_name() { printf '%s\n' "$1"; }
  build_backup_image_from_export() { :; }
  temporary_system_manifest_container_name() {
    case "$1" in
      target) printf 'target-manifest\n' ;;
      source) printf 'source-manifest\n' ;;
      *) printf 'manifest-%s\n' "$1" ;;
    esac
  }
  trap() { :; }

  CONTAINER_CMD=container
  container() {
    case "$1" in
      inspect)
        printf '{}\n'
        ;;
      create)
        create_log="${create_log}$(printf '%s\n' "$*")"$'\n'
        ;;
      start)
        start_calls=$((start_calls + 1))
        ;;
      stop)
        stop_calls=$((stop_calls + 1))
        ;;
      rm)
        rm_calls=$((rm_calls + 1))
        ;;
      exec)
        case "$2" in
          unit-test-container)
            printf '{"package_manager":"dpkg","packages":["bash","git","curl","tree"]}\n'
            ;;
          source-manifest)
            printf '{"package_manager":"dpkg","packages":["bash","git"]}\n'
            ;;
          target-manifest)
            printf '{"package_manager":"dpkg","packages":["bash","git","curl","python3"]}\n'
            ;;
          *)
            fail "Unexpected manifest exec target: $2"
            ;;
        esac
        ;;
      export)
        fail "export should not be called for --no-backup"
        ;;
      *)
        fail "Unexpected container invocation: $*"
        ;;
    esac
  }
  container_upgrade_info() {
    printf 'agent-plain\t%s\trw\t2\t4G\n' "$TEST_ROOT"
  }

  run_capture upgrade_cmd --name unit-test-container --image agent-swift --no-backup
  assert_status 0
  assert_contains "Upgrade will remove 1 extra dpkg package(s) not present in agent-swift:"
  assert_contains "  - tree"
  assert_contains "To reinstall after upgrade:"
  assert_contains "su-exec --name unit-test-container apt-get update"
  assert_contains "su-exec --name unit-test-container apt-get install -y tree"
  assert_not_contains "  - curl"
  assert_not_contains "  - bash"
  assert_contains "Upgrade complete; recovery incomplete (ledger unavailable): unit-test-container (backup skipped)"
  assert_contains "Manual package recovery remains unresolved:"
  [ "$(printf '%s\n' "$RUN_OUTPUT" | grep -Fc "su-exec --name unit-test-container apt-get update")" -eq 1 ] \
    || fail "Expected one final apt-get update instruction"
  [ "$(printf '%s\n' "$RUN_OUTPUT" | grep -Fc "su-exec --name unit-test-container apt-get install -y tree")" -eq 1 ] \
    || fail "Expected one final apt-get install instruction"
  printf '%s\n' "$create_log" | grep -F -- "--name unit-test-container" >/dev/null || fail "Expected recreate call for unit-test-container, got: $create_log"
  [ "$start_calls" -eq 2 ] || fail "Expected 2 persisted start calls, got: $start_calls"
  [ "$stop_calls" -eq 2 ] || fail "Expected 2 persisted stop calls, got: $stop_calls"
  [ "$rm_calls" -eq 1 ] || fail "Expected 1 persisted rm call, got: $rm_calls"
}

test_upgrade_package_summary_uses_top_level_apk_count() {
  begin_test "upgrade package summary reports top-level APK recovery without dependency details"

  load_agentctl_functions

  CLI_NAME=agentctl

  run_capture warn_upgrade_package_loss \
    unit-test-container \
    agent-plain \
    agent-python \
    '{"package_manager":"apk","packages":["bash","gcc","g++","gmp","musl-dev"],"requested_packages":["bash","g++"]}' \
    '{"package_manager":"apk","packages":["bash"],"requested_packages":["bash"]}' \
    '{"package_manager":"apk","packages":["bash"],"requested_packages":["bash"]}' \
    unit-test-container \
    '[]' \
    summary

  assert_status 0
  assert_contains "Upgrade recovery will offer 1 top-level apk package(s) not present in agent-python"
  assert_not_contains "  - g++"
  assert_not_contains "  - gcc"
  assert_not_contains "apk add --no-cache"
}

test_upgrade_recovery_repository_compatibility() {
  begin_test "upgrade recovery gates fresh and inherited repositories by target package manager"
  load_agentctl_functions
  local ledger target plan pm kind incompatible compatible
  ledger='{"records":[{"record_id":"source","system":{"package_manager":"dpkg","apk_repositories":["https://old.test/main"]},"apt_sources":["deb https://apt.test stable main"]}],"plans":[{"actions":[{"id":"apk-repository:inherited","kind":"apk-repository","name":"inherited","status":"failed","default_selected":true},{"id":"apt-source:inherited","kind":"apt-source","name":"inherited","status":"pending","default_selected":true}]}]}'
  for pm in apk dpkg unknown; do
    target="$(jq -cn --arg pm "$pm" '{system:{package_manager:$pm}}')"
    plan="$(recovery_plan_json "$ledger" "$target" mixed)"
    printf '%s' "$plan" | jq -e --arg pm "$pm" '
      all(.actions[] | select(.kind == "apk-repository" or .kind == "apt-source");
        .default_selected == false and
        .status == (if (.kind == "apk-repository" and $pm == "apk") or
                      (.kind == "apt-source" and $pm == "dpkg")
                   then "requires-confirmation" else "incompatible" end))
    ' >/dev/null || fail "Repository compatibility failed for $pm: $plan"
    run_capture recovery_selected_ids "$plan" default
    assert_status 0
    [ -z "$RUN_OUTPUT" ] || fail "Repositories must require explicit confirmation"
    run_capture recovery_selected_ids "$plan" all
    assert_status 0
    if [ "$pm" = dpkg ]; then
      assert_not_contains "apk-repository:"
    elif [ "$pm" = apk ]; then
      assert_not_contains "apt-source:"
    else
      [ -z "$RUN_OUTPUT" ] || fail "Unknown targets must not select repositories"
    fi
  done
}

test_upgrade_recovery_repository_execution_guards() {
  begin_test "upgrade recovery refuses stale repository actions without the package manager"
  load_agentctl_functions
  local fixture plan
  fixture="$(mktemp -d)"
  register_dir_cleanup "$fixture"
  plan='{"actions":[{"id":"apk","kind":"apk-repository","name":"https://old.test/main"},{"id":"apt","kind":"apt-source","name":"deb https://old.test stable main"}]}'
  CONTAINER_CMD=container
  container() {
    local script="" arg
    for arg in "$@"; do script="$arg"; done
    PATH="$fixture" /bin/sh -c "$script"
  }
  recovery_apply_os_package_batch() { return 0; }
  run_capture recovery_apply_selected fixture "$plan" $'apk\napt' mixed
  assert_status 1
  [ -z "$RUN_OUTPUT" ] || fail "Repository guards must stop before file operations: $RUN_OUTPUT"
  [ "$RECOVERY_FAILED_IDS" = $'apk\napt' ] || fail "Expected stale actions recorded as failed"
}

test_upgrade_recovery_plan_restores_missing_apk_repository_tags() {
  begin_test "upgrade recovery plan restores captured and default APK repository tags"

  load_agentctl_functions

  local ledger='{"ledger_schema_version":1,"records":[{"record_id":"source","system":{"package_manager":"apk","installed_features":[],"requested_packages":["bash","go@customrepo=1.24","golangci-lint@edgecommunity","nano@stable","curl@mismatch~8"],"apk_repositories":["https://dl-cdn.alpinelinux.org/alpine/v3.22/main","@customrepo https://packages.example.test/alpine/community","@stable https://packages.example.test/alpine/stable","@mismatch https://source.example.test/alpine/main"]},"package_details":[{"name":"go","version":"1.25.1-r0"},{"name":"golangci-lint","version":"2.4.0-r1"},{"name":"nano","version":"8.6-r0"},{"name":"curl","version":"8.14.1-r2"}],"python_environment":null}],"plans":[]}'
  local target='{"system":{"package_manager":"apk","installed_features":[],"requested_packages":["bash"],"apk_repositories":["https://dl-cdn.alpinelinux.org/alpine/v3.22/main","@stable https://packages.example.test/alpine/stable","@mismatch https://target.example.test/alpine/main"]},"python_environment":null}'

  run_capture recovery_plan_json "$ledger" "$target" mixed

  assert_status 0
  printf '%s' "$RUN_OUTPUT" | jq -e '
    any(.actions[]; .id == "apk-repository:@customrepo https://packages.example.test/alpine/community" and .status == "requires-confirmation")
    and any(.actions[]; .id == "apk-repository:@edgecommunity https://dl-cdn.alpinelinux.org/alpine/edge/community" and .status == "requires-confirmation")
    and any(.actions[]; .id == "os:apk:go@customrepo=1.24" and .status == "requires-confirmation" and .default_selected == false and .version == "1.25.1-r0")
    and any(.actions[]; .id == "os:apk:golangci-lint@edgecommunity" and .status == "requires-confirmation" and .default_selected == false and .version == "2.4.0-r1")
    and any(.actions[]; .id == "os:apk:nano@stable" and .status == "pending" and .default_selected == true and .version == "8.6-r0")
    and any(.actions[]; .id == "os:apk:curl@mismatch~8" and .status == "requires-confirmation" and .default_selected == false and .version == "8.14.1-r2")
  ' >/dev/null || fail "Expected captured and default APK repository recovery actions, got: $RUN_OUTPUT"
}

test_upgrade_recovery_plan_reports_unknown_apk_repository_tags() {
  begin_test "upgrade recovery plan reports APK tags without known repository URLs"

  load_agentctl_functions

  local ledger='{"ledger_schema_version":1,"records":[{"record_id":"source","system":{"package_manager":"apk","installed_features":[],"requested_packages":["tool@private"],"apk_repositories":[]},"python_environment":null}],"plans":[]}'
  local target='{"system":{"package_manager":"apk","installed_features":[],"requested_packages":[],"apk_repositories":[]},"python_environment":null}'

  run_capture recovery_plan_json "$ledger" "$target" mixed

  assert_status 0
  printf '%s' "$RUN_OUTPUT" | jq -e '
    any(.actions[]; .id == "manual:apk-repository:private"
      and .name == "APK repository @private"
      and .status == "manual-required")
    and any(.actions[]; .id == "os:apk:tool@private"
      and .status == "manual-required"
      and .default_selected == false)
  ' >/dev/null || fail "Expected explicit manual recovery for an unknown APK repository tag, got: $RUN_OUTPUT"
}

test_upgrade_recovery_plan_keeps_inherited_tagged_packages_gated() {
  begin_test "upgrade recovery keeps inherited tagged APK packages gated by their exact repository"

  load_agentctl_functions

  local ledger='{"ledger_schema_version":1,"records":[{"record_id":"source","system":{"package_manager":"apk","installed_features":[],"requested_packages":[],"apk_repositories":["@private https://source.example.test/alpine/main"]},"python_environment":null}],"plans":[{"actions":[{"id":"os:apk:tool@private","kind":"os-package","name":"tool@private","provider":"apk","default_selected":false,"status":"requires-confirmation"},{"id":"os:apk:secret@unknown","kind":"os-package","name":"secret@unknown","provider":"apk","default_selected":false,"status":"manual-required"},{"id":"os:apk:lint@edgecommunity","kind":"os-package","name":"lint@edgecommunity","provider":"apk","default_selected":false,"status":"requires-confirmation"},{"id":"apk-repository:@private https://source.example.test/alpine/main","kind":"apk-repository","name":"@private https://source.example.test/alpine/main","default_selected":false,"status":"requires-confirmation"}]}]}'
  local target='{"system":{"package_manager":"apk","installed_features":[],"requested_packages":[],"apk_repositories":["@private https://different.example.test/alpine/main"]},"python_environment":null}'

  run_capture recovery_plan_json "$ledger" "$target" mixed

  assert_status 0
  printf '%s' "$RUN_OUTPUT" | jq -e '
    any(.actions[]; .id == "os:apk:tool@private"
      and .status == "requires-confirmation"
      and .default_selected == false)
    and any(.actions[]; .id == "os:apk:secret@unknown"
      and .status == "manual-required"
      and .default_selected == false)
    and any(.actions[]; .id == "os:apk:lint@edgecommunity"
      and .status == "requires-confirmation"
      and .default_selected == false)
    and any(.actions[]; .id == "apk-repository:@edgecommunity https://dl-cdn.alpinelinux.org/alpine/edge/community")
  ' >/dev/null || fail "Expected inherited tagged package to remain gated, got: $RUN_OUTPUT"
  run_capture recovery_selected_ids "$RUN_OUTPUT" default
  assert_status 0
  [ -z "$RUN_OUTPUT" ] || fail "Expected inherited tagged package to remain excluded from automatic recovery, got: $RUN_OUTPUT"
}

test_upgrade_warns_about_image_packages_removed_from_target() {
  begin_test "upgrade warns about image-provided packages removed from the target image"

  load_agentctl_functions

  CLI_NAME=agentctl

  warn_with_final_package_reminder() {
    local upgrade_package_reinstall_commands=""

    warn_upgrade_package_loss "$@"
    printf 'Final reminder:\n%s\n' "$upgrade_package_reinstall_commands" >&2
  }

  run_capture warn_with_final_package_reminder \
    unit-test-container \
    agent-python \
    agent-python \
    '{"package_manager":"apk","packages":["bash","git","legacy-lib","legacy-tool"],"requested_packages":["bash","git","legacy-tool@edgecommunity"],"apk_repositories":["@edgecommunity https://dl-cdn.alpinelinux.org/alpine/edge/community"]}' \
    '{"package_manager":"apk","packages":["bash","git","legacy-lib","legacy-tool"],"requested_packages":["bash","git","legacy-tool@edgecommunity"],"apk_repositories":["@edgecommunity https://dl-cdn.alpinelinux.org/alpine/edge/community"]}' \
    '{"package_manager":"apk","packages":["bash","git"],"requested_packages":["bash","git"],"apk_repositories":[]}' \
    unit-test-container

  assert_status 0
  assert_contains "Upgrade will also remove 2 image-provided apk package(s) from agent-python that are no longer present in agent-python:"
  assert_contains "  - legacy-lib"
  assert_contains "  - legacy-tool"
  assert_not_contains "reinstall top-level packages after upgrade"
  assert_not_contains "Restore APK repository tag(s)"
  assert_not_contains "agentctl su-exec"
  assert_not_contains "Upgrade will remove 2 extra apk package(s)"
  assert_not_contains "apk add --no-cache legacy-lib"
}

test_upgrade_package_summary_uses_top_level_dpkg_count() {
  begin_test "upgrade package summary reports top-level DPKG recovery without dependency details"

  load_agentctl_functions

  CLI_NAME=agentctl

  run_capture warn_upgrade_package_loss \
    unit-test-container \
    agent-swift \
    agent-swift \
    '{"package_manager":"dpkg","packages":["bash","libc6","tree"],"requested_packages":["bash","tree"]}' \
    '{"package_manager":"dpkg","packages":["bash","libc6"],"requested_packages":["bash"]}' \
    '{"package_manager":"dpkg","packages":["bash","libc6"],"requested_packages":["bash"]}' \
    unit-test-container \
    '[]' \
    summary

  assert_status 0
  assert_contains "Upgrade recovery will offer 1 top-level dpkg package(s) not present in agent-swift"
  assert_not_contains "  - tree"
  assert_not_contains "apt-get update"
}

test_upgrade_package_warning_excludes_reinstalled_feature_packages() {
  begin_test "upgrade package warning excludes packages owned by reinstalled features"

  load_agentctl_functions

  local feature_registry
  feature_registry="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-feature-registry.XXXXXX")"
  register_dir_cleanup "$feature_registry"
  printf '%s\n' '{
    "id":"office",
    "supported_image_families":["agent-python"],
    "system_packages":{"apk":["build-base","pandoc-cli"]}
  }' >"$feature_registry/office.json"
  AGENTCTL_HOST_FEATURE_REGISTRY_DIR="$feature_registry"
  CLI_NAME=agentctl

  run_capture warn_upgrade_package_loss \
    unit-test-container \
    agent-python \
    agent-python \
    '{"package_manager":"apk","packages":["bash","build-base","pandoc-cli","ripgrep"],"requested_packages":["bash","build-base","pandoc-cli","ripgrep"]}' \
    '{"package_manager":"apk","packages":["bash"],"requested_packages":["bash"]}' \
    '{"package_manager":"apk","packages":["bash"],"requested_packages":["bash"]}' \
    unit-test-container \
    '["office"]' \
    summary

  assert_status 0
  assert_contains "Upgrade recovery will offer 1 top-level apk package(s)"
  assert_not_contains "apk add --no-cache"

  run_capture warn_upgrade_package_loss \
    unit-test-container \
    agent-python \
    agent-python \
    '{"package_manager":"apk","packages":["bash","build-base","pandoc-cli"],"requested_packages":["bash","build-base","pandoc-cli"]}' \
    '{"package_manager":"apk","packages":["bash"],"requested_packages":["bash"]}' \
    '{"package_manager":"apk","packages":["bash"],"requested_packages":["bash"]}' \
    unit-test-container \
    '["office"]' \
    summary

  assert_status 0
  [ -z "$RUN_OUTPUT" ] || fail "Expected feature-owned package warning to be suppressed, got: $RUN_OUTPUT"
}

test_upgrade_reinstalls_added_runtimes_and_features_in_target() {
  begin_test "upgrade defers added runtimes and features to the recovery plan"

  load_agentctl_functions
  refresh_managed_container_tooling() { :; }

  local create_log=""
  local start_log=""
  local stop_log=""
  local rm_log=""
  local root_call_log=""
  local user_call_log=""

  require_container() { return 0; }
  require_container_init_support() { return 0; }
  default_name() { printf 'unit-test-container\n'; }
  warn_upgrade_package_loss() { :; }
  upgrade_added_runtimes_json() { printf '["claude"]\n'; }
  upgrade_added_features_json() { printf '["office"]\n'; }
  container_supports_state_contract() { return 0; }
  container_exists() { [ "$1" = "unit-test-container" ]; }
  container_running() { return 1; }
  ensure_started_container_is_running() { return 0; }
  image_exists() { return 0; }
  codex_agents_state() { printf 'missing\n'; }
  backup_codex_config() { :; }
  restore_codex_config() { :; }
  persist_container_system_manifest_baseline() { :; }
  persist_container_system_manifest_baseline_from_image() { :; }
  recovery_prepare_upgrade() { printf '{"ledger_schema_version":1,"records":[{"record_id":"source","system":{"package_manager":"apk","installed_runtimes":["codex","claude"],"installed_features":["office"],"requested_packages":[]},"python_environment":null}],"plans":[]}' ; }
  recovery_plan_json() { printf '{"plan_schema_version":1,"actions":[{"id":"runtime:claude","kind":"runtime","name":"claude","default_selected":true,"status":"pending"},{"id":"feature:office","kind":"feature","name":"office","default_selected":true,"status":"pending"}]}' ; }
  recovery_append_plan() { jq -cn --argjson ledger "$1" --argjson plan "$2" '$ledger + {plans:[$plan]}'; }
  recovery_write_ledger() { :; }
  collect_upgrade_container_preflight() {
    UPGRADE_PREFLIGHT_CONTAINER_MANIFEST='{"package_manager":"apk","packages":[]}'
    UPGRADE_PREFLIGHT_BASELINE_MANIFEST=''
    UPGRADE_PREFLIGHT_SOURCE_SUPPORTS_STATE_CONTRACT=1
  }
  image_system_manifest_json() { return 1; }
  sanitize_image_name() { printf '%s\n' "$1"; }
  build_backup_image_from_export() { :; }
  run_agent_sh_in_container() {
    if [ "$2" = "recovery" ] && [ "$3" = "manifest" ]; then
      printf '{"system":{"package_manager":"apk","installed_runtimes":["codex"],"installed_features":[],"requested_packages":[]},"python_environment":null}\n'
      return 0
    fi
    if [ "$2" = "runtime" ] && [ "$3" = "info" ] && [ "$4" = "claude" ]; then
      printf '{"runtime":"claude","installed":false,"capabilities":{"install":true}}\n'
      return 0
    fi
    if [ "$2" = "feature" ] && [ "$3" = "info" ] && [ "$4" = "office" ]; then
      printf '{"feature":"office","installed":false,"capabilities":{"install":true}}\n'
      return 0
    fi
    if [ "$2" = "runtime" ] && [ "$3" = "install" ] && [ "$4" = "claude" ]; then
      user_call_log="${user_call_log}$2 $3 $4"$'\n'
      return 0
    fi
    fail "Unexpected run_agent_sh_in_container call: $*"
  }
  run_agent_sh_in_container_env() {
    if [ "$2" = "AGENTCTL_SKIP_PREFERRED_SET=1" ] && [ "$3" = "--" ] && [ "$4" = "runtime" ] && [ "$5" = "install" ] && [ "$6" = "claude" ]; then
      user_call_log="${user_call_log}$4 $5 $6 skip-preferred"$'\n'
      return 0
    fi
    fail "Unexpected run_agent_sh_in_container_env call: $*"
  }
  run_agent_sh_in_container_root() {
    root_call_log="${root_call_log}$2 $3 $4"$'\n'
  }
  trap() { :; }

  CONTAINER_CMD=container
  container() {
    case "$1" in
      inspect)
        printf '{}\n'
        ;;
      create)
        create_log="${create_log}$(printf '%s\n' "$*")"$'\n'
        ;;
      start)
        start_log="${start_log}${2}"$'\n'
        ;;
      stop)
        stop_log="${stop_log}${2}"$'\n'
        ;;
      rm)
        rm_log="${rm_log}${2}"$'\n'
        ;;
      export)
        fail "export should not be called for --no-backup"
        ;;
      *)
        fail "Unexpected container invocation: $*"
        ;;
    esac
  }
  container_upgrade_info() {
    printf 'agent-plain\t%s\trw\t2\t4G\n' "$TEST_ROOT"
  }

  run_capture upgrade_cmd --name unit-test-container --image agent-python --no-backup
  assert_status 0
  assert_contains "Recovery has 2 deferred action(s). Resume with:"
  [ -z "$user_call_log" ] || fail "Expected runtime reinstall to be deferred, got: $user_call_log"
  [ -z "$root_call_log" ] || fail "Expected feature reinstall to be deferred, got: $root_call_log"
  assert_contains "Upgrade complete; recovery incomplete (0 failed, 2 deferred): unit-test-container (backup skipped)"
  printf '%s\n' "$create_log" | grep -F -- "--name unit-test-container" >/dev/null || fail "Expected recreate call for unit-test-container, got: $create_log"
  printf '%s\n' "$rm_log" | grep -Fx -- "unit-test-container" >/dev/null || fail "Expected removal of source container, got: $rm_log"
  printf '%s\n' "$start_log" | grep -Fx -- "unit-test-container" >/dev/null || fail "Expected source container start for backup, got: $start_log"
  printf '%s\n' "$start_log" | grep -Fx -- "unit-test-container" >/dev/null || fail "Expected target container start after recreation, got: $start_log"
  printf '%s\n' "$stop_log" | grep -Fx -- "unit-test-container" >/dev/null || fail "Expected source container stop after backup, got: $stop_log"

  recovery_apply_selected() {
    RECOVERY_RESTORED_IDS=runtime:claude
    RECOVERY_FAILED_IDS=feature:office
    return 1
  }
  run_capture upgrade_cmd --name unit-test-container --image agent-python --no-backup --restore
  assert_status 0
  assert_contains "Recovery summary: 1 restored, 1 failed, 0 deferred."
  assert_contains "Upgrade complete; recovery incomplete (1 failed, 0 deferred): unit-test-container (backup skipped)"
  assert_not_contains "deferred action(s)"

}

test_upgrade_reinstalls_missing_default_runtime_after_restore() {
  begin_test "upgrade defers missing runtime restoration to the recovery plan"

  load_agentctl_functions
  refresh_managed_container_tooling() { :; }

  local create_log=""
  local install_log=""

  require_container() { return 0; }
  require_container_init_support() { return 0; }
  default_name() { printf 'unit-test-container\n'; }
  warn_upgrade_package_loss() { :; }
  upgrade_added_runtimes_json() { printf '[]\n'; }
  upgrade_added_features_json() { printf '[]\n'; }
  container_preferred_runtime() { printf '\n'; }
  target_default_runtime_for_upgrade() { printf 'codex\n'; }
  container_supports_state_contract() { return 0; }
  container_exists() { [ "$1" = "unit-test-container" ]; }
  container_running() { return 1; }
  ensure_started_container_is_running() { return 0; }
  image_exists() { return 0; }
  codex_agents_state() { printf 'missing\n'; }
  backup_codex_config() { :; }
  restore_codex_config() { :; }
  verify_restored_codex_state() { return 0; }
  persist_container_system_manifest_baseline() { :; }
  persist_container_system_manifest_baseline_from_image() { :; }
  recovery_prepare_upgrade() { printf '{"ledger_schema_version":1,"records":[{"record_id":"source","system":{"package_manager":"apk","installed_runtimes":["codex"],"installed_features":[],"requested_packages":[]},"python_environment":null}],"plans":[]}' ; }
  recovery_plan_json() { printf '{"plan_schema_version":1,"actions":[{"id":"runtime:codex","kind":"runtime","name":"codex","default_selected":true,"status":"pending"}]}' ; }
  recovery_append_plan() { printf '%s\n' "$1"; }
  recovery_write_ledger() { :; }
  collect_upgrade_container_preflight() {
    UPGRADE_PREFLIGHT_CONTAINER_MANIFEST='{"package_manager":"apk","packages":[]}'
    UPGRADE_PREFLIGHT_BASELINE_MANIFEST=''
    UPGRADE_PREFLIGHT_SOURCE_SUPPORTS_STATE_CONTRACT=1
  }
  image_system_manifest_json() { return 1; }
  sanitize_image_name() { printf '%s\n' "$1"; }
  build_backup_image_from_export() { :; }
  run_agent_sh_in_container() {
    if [ "$2" = "recovery" ] && [ "$3" = "manifest" ]; then
      printf '{"system":{"package_manager":"apk","installed_runtimes":[],"installed_features":[],"requested_packages":[]},"python_environment":null}\n'
      return 0
    fi
    if [ "$2" = "runtime" ] && [ "$3" = "info" ] && [ "$4" = "codex" ]; then
      printf '{"runtime":"codex","installed":false,"capabilities":{"install":true}}\n'
      return 0
    fi
    fail "Unexpected run_agent_sh_in_container call: $*"
  }
  run_agent_sh_in_container_env() {
    install_log="${install_log}$*"$'\n'
    return 0
  }
  trap() { :; }

  CONTAINER_CMD=container
  container() {
    case "$1" in
      inspect)
        printf '{}\n'
        ;;
      create)
        create_log="${create_log}$(printf '%s\n' "$*")"$'\n'
        ;;
      start|stop|rm)
        ;;
      export)
        fail "export should not be called for --no-backup"
        ;;
      *)
        fail "Unexpected container invocation: $*"
        ;;
    esac
  }
  container_upgrade_info() {
    printf 'agent-python\t%s\trw\t2\t4G\n' "$TEST_ROOT"
  }

  run_capture upgrade_cmd --name unit-test-container --image agent-python --no-backup
  assert_status 0
  assert_contains "Recovery has 1 deferred action(s). Resume with:"
  [ -z "$install_log" ] || fail "Expected runtime reinstall to be deferred, got: $install_log"
  printf '%s\n' "$create_log" | grep -F -- "--name unit-test-container" >/dev/null || fail "Expected recreate call for unit-test-container, got: $create_log"
}

test_upgrade_warns_and_clears_missing_preferred_runtime() {
  begin_test "upgrade warns and clears a preferred runtime that is unavailable in the target"

  load_agentctl_functions
  refresh_managed_container_tooling() { :; }

  local cleared_name=""

  require_container() { return 0; }
  require_container_init_support() { return 0; }
  default_name() { printf 'unit-test-container\n'; }
  warn_upgrade_package_loss() { :; }
  upgrade_added_runtimes_json() { printf '[]\n'; }
  upgrade_added_features_json() { printf '[]\n'; }
  container_preferred_runtime() { printf 'claude\n'; }
  target_default_runtime_for_upgrade() { printf 'codex\n'; }
  container_supports_state_contract() { return 0; }
  container_exists() { [ "$1" = "unit-test-container" ]; }
  container_running() { return 1; }
  ensure_started_container_is_running() { return 0; }
  image_exists() { return 0; }
  codex_agents_state() { printf 'missing\n'; }
  backup_codex_config() { :; }
  restore_codex_config() { :; }
  clear_preferred_runtime_override_in_container() { cleared_name="$1"; }
  persist_container_system_manifest_baseline_from_image() { :; }
  collect_upgrade_container_preflight() {
    UPGRADE_PREFLIGHT_CONTAINER_MANIFEST='{"package_manager":"apk","packages":[]}'
    UPGRADE_PREFLIGHT_BASELINE_MANIFEST=''
    UPGRADE_PREFLIGHT_SOURCE_SUPPORTS_STATE_CONTRACT=1
  }
  image_system_manifest_json() { return 1; }
  sanitize_image_name() { printf '%s\n' "$1"; }
  build_backup_image_from_export() { :; }
  run_agent_sh_in_container() {
    if [ "$2" = "runtime" ] && [ "$3" = "info" ] && [ "$4" = "codex" ]; then
      printf '{"runtime":"codex","installed":true,"capabilities":{"install":true}}\n'
      return 0
    fi
    if [ "$2" = "runtime" ] && [ "$3" = "info" ] && [ "$4" = "claude" ]; then
      printf '{"runtime":"claude","installed":false,"capabilities":{"install":false}}\n'
      return 0
    fi
    fail "Unexpected run_agent_sh_in_container call: $*"
  }
  trap() { :; }

  CONTAINER_CMD=container
  container() {
    case "$1" in
      inspect)
        printf '{}\n'
        ;;
      create|start|stop|rm)
        ;;
      export)
        fail "export should not be called for --no-backup"
        ;;
      *)
        fail "Unexpected container invocation: $*"
        ;;
    esac
  }
  container_upgrade_info() {
    printf 'agent-plain\t%s\trw\t2\t4G\n' "$TEST_ROOT"
  }

  run_capture upgrade_cmd --name unit-test-container --image agent-python --no-backup
  assert_status 0
  assert_contains "Warning: Preferred runtime claude is not available after upgrade; cleared the user override so unit-test-container will use codex"
  [ "$cleared_name" = "unit-test-container" ] || fail "Expected preferred runtime override clear on target container, got: $cleared_name"
}

test_upgrade_uses_stored_baseline_when_current_image_is_missing() {
  begin_test "upgrade uses the stored baseline manifest when the current image is unavailable"

  load_agentctl_functions
  refresh_managed_container_tooling() { :; }

  local create_log=""
  local start_calls=0
  local stop_calls=0
  local rm_calls=0

  require_container() { return 0; }
  require_container_init_support() { return 0; }
  default_name() { printf 'unit-test-container\n'; }
  require_container_backup_support() { return 0; }
  container_supports_state_contract() { return 0; }
  container_exists() { [ "$1" = "unit-test-container" ]; }
  container_running() { return 1; }
  ensure_started_container_is_running() { return 0; }
  image_exists() {
    case "$1" in
      agent-python) return 0 ;;
      *) return 1 ;;
    esac
  }
  codex_agents_state() { printf 'missing\n'; }
  backup_codex_config() { :; }
  restore_codex_config() { :; }
  persist_container_system_manifest_baseline() { :; }
  persist_container_system_manifest_baseline_from_image() { :; }
  collect_upgrade_container_preflight() {
    UPGRADE_PREFLIGHT_CONTAINER_MANIFEST='{"package_manager":"apk","packages":["bash","git","curl","ripgrep"]}'
    UPGRADE_PREFLIGHT_BASELINE_MANIFEST='{"schema_version":2,"baseline_source":"image","image_ref":"agent-plain","package_manager":"apk","packages":["bash","git"],"installed_runtimes":["codex"],"installed_features":[],"default_runtime":"codex","preferred_runtime":"codex"}'
    UPGRADE_PREFLIGHT_SOURCE_SUPPORTS_STATE_CONTRACT=1
  }
  container_baseline_manifest_json() {
    printf '{"schema_version":2,"baseline_source":"image","image_ref":"agent-plain","package_manager":"apk","packages":["bash","git"],"installed_runtimes":["codex"],"installed_features":[],"default_runtime":"codex","preferred_runtime":"codex"}\n'
  }
  sanitize_image_name() { printf '%s\n' "$1"; }
  build_backup_image_from_export() { :; }
  temporary_system_manifest_container_name() {
    case "$1" in
      target) printf 'target-manifest\n' ;;
      source) printf 'source-manifest\n' ;;
      *) printf 'manifest-%s\n' "$1" ;;
    esac
  }
  trap() { :; }

  CONTAINER_CMD=container
  container() {
    case "$1" in
      inspect)
        printf '{}\n'
        ;;
      create)
        create_log="${create_log}$(printf '%s\n' "$*")"$'\n'
        ;;
      start)
        start_calls=$((start_calls + 1))
        ;;
      stop)
        stop_calls=$((stop_calls + 1))
        ;;
      rm)
        rm_calls=$((rm_calls + 1))
        ;;
      exec)
        case "$2" in
          unit-test-container)
            printf '{"package_manager":"apk","packages":["bash","git","curl","ripgrep"]}\n'
            ;;
          target-manifest)
            printf '{"package_manager":"apk","packages":["bash","git","curl","python3"]}\n'
            ;;
          source-manifest)
            fail "Stored baseline should avoid source image inspection"
            ;;
          *)
            fail "Unexpected manifest exec target: $2"
            ;;
        esac
        ;;
      export)
        fail "export should not be called for --no-backup"
        ;;
      *)
        fail "Unexpected container invocation: $*"
        ;;
    esac
  }
  container_upgrade_info() {
    printf 'agent-plain\t%s\trw\t2\t4G\n' "$TEST_ROOT"
  }

  run_capture upgrade_cmd --name unit-test-container --image agent-python --no-backup
  assert_status 0
  assert_contains "Upgrade will remove 1 extra apk package(s) not present in agent-python:"
  assert_contains "  - ripgrep"
  assert_contains "su-exec --name unit-test-container apk add --no-cache ripgrep"
  assert_not_contains "Current image agent-plain is not available locally"
  assert_contains "Upgrade complete; recovery incomplete (ledger unavailable): unit-test-container (backup skipped)"
  printf '%s\n' "$create_log" | grep -F -- "--name unit-test-container" >/dev/null || fail "Expected recreate call for unit-test-container, got: $create_log"
  [ "$start_calls" -eq 2 ] || fail "Expected 2 start calls, got: $start_calls"
  [ "$stop_calls" -eq 2 ] || fail "Expected 2 stop calls, got: $stop_calls"
  [ "$rm_calls" -eq 1 ] || fail "Expected 1 rm call, got: $rm_calls"
}

test_upgrade_accepts_workdir_override_when_original_mount_is_missing() {
  begin_test "upgrade can replace a missing workdir mount source"

  load_agentctl_functions
  refresh_managed_container_tooling() { :; }
  recovery_write_ledger() { :; }

  local create_args=""
  local export_calls=0
  local start_calls=0
  local stop_calls=0
  local rm_calls=0

  require_container() { return 0; }
  require_container_init_support() { return 0; }
  default_name() { printf 'unit-test-container\n'; }
  require_container_backup_support() { return 0; }
  export_root_supports_state_contract() { return 0; }
  container_exists() { [ "$1" = "unit-test-container" ]; }
  container_running() { return 1; }
  image_exists() { return 0; }
  backup_codex_config() { fail "backup_codex_config should not be used when the original workdir is missing"; }
  backup_codex_config_from_export() {
    local extract_root="$3"
    mkdir -p "$extract_root/home/coder/.codex"
    ln -sf /etc/agentctl/image.md "$extract_root/home/coder/.codex/AGENTS.md"
  }
  extract_export_root() {
    local extract_root="$2"
    mkdir -p "$extract_root/home/coder/.codex"
  }
  restore_codex_config() { :; }
  persist_container_system_manifest_baseline_from_image() { :; }
  sanitize_image_name() { printf '%s\n' "$1"; }
  build_backup_image_from_export() { :; }
  trap() { :; }

  CONTAINER_CMD=container
  container() {
    case "$1" in
      inspect)
        printf '{}\n'
        ;;
      create)
        shift
        create_args="$(printf '%s\n' "$*")"
        ;;
      export)
        export_calls=$((export_calls + 1))
        ;;
      start)
        start_calls=$((start_calls + 1))
        ;;
      stop)
        stop_calls=$((stop_calls + 1))
        ;;
      rm)
        rm_calls=$((rm_calls + 1))
        ;;
      exec)
        fail "upgrade should not exec into the stopped source container during export-backed recovery"
        ;;
      *)
        fail "Unexpected container invocation: $*"
        ;;
    esac
  }
  container_upgrade_info() {
    printf 'agent-plain\t/does/not/exist\trw\t2\t4G\n'
  }

  run_capture upgrade_cmd --name unit-test-container --workdir "$TEST_ROOT" --no-backup
  assert_status 0
  assert_contains "Warning: Skipping package-loss warning because original /workdir source does not exist and unit-test-container is stopped"
  assert_contains "Exporting container filesystem for state backup: unit-test-container"
  assert_contains "Upgrade complete; recovery incomplete (target inspection failed): unit-test-container (backup skipped)"
  printf '%s\n' "$create_args" | grep -F -- "src=$TEST_ROOT,dst=/workdir" >/dev/null || fail "Expected recreated mount to use override workdir, got: $create_args"
  [ "$export_calls" -eq 1 ] || fail "Expected 1 export call, got: $export_calls"
  [ "$start_calls" -eq 1 ] || fail "Expected 1 start call for recreated container, got: $start_calls"
  [ "$stop_calls" -eq 1 ] || fail "Expected 1 stop call for recreated container, got: $stop_calls"
  [ "$rm_calls" -eq 1 ] || fail "Expected 1 rm call, got: $rm_calls"
}

test_upgrade_unpublishes_stale_mapping_without_starting_stopped_source() {
  begin_test "upgrade removes stale published mapping from stopped source without starting it"

  load_agentctl_functions
  refresh_managed_container_tooling() { :; }
  recovery_write_ledger() { :; }

  local stale_host="/missing/private/agentctl-stale.sock"
  local create_args=""
  local export_calls=0
  local start_calls=0

  require_container() { return 0; }
  require_container_init_support() { return 0; }
  default_name() { printf 'unit-test-container\n'; }
  require_container_backup_support() { return 0; }
  export_root_supports_state_contract() { return 0; }
  container_exists() { [ "$1" = "unit-test-container" ]; }
  container_running() { return 1; }
  container_published_sockets() { printf '%s\t/run/stale.sock\n' "$stale_host"; }
  image_exists() { return 0; }
  backup_codex_config() { fail "stale unpublish must use export backup without starting the source"; }
  backup_codex_config_from_export() {
    local extract_root="$3"
    mkdir -p "$extract_root/home/coder/.codex"
    ln -sf /etc/agentctl/image.md "$extract_root/home/coder/.codex/AGENTS.md"
  }
  extract_export_root() { mkdir -p "$2/home/coder/.codex"; }
  restore_codex_config() { :; }
  persist_container_system_manifest_baseline_from_image() { :; }
  sanitize_image_name() { printf '%s\n' "$1"; }
  build_backup_image_from_export() { :; }
  trap() { :; }

  CONTAINER_CMD=container
  container() {
    case "$1" in
      inspect) printf '{}\n' ;;
      create) shift; create_args="$(printf '%s\n' "$*")" ;;
      export) export_calls=$((export_calls + 1)) ;;
      start) start_calls=$((start_calls + 1)) ;;
      stop|rm) ;;
      exec) fail "stale unpublish must not exec into the stopped source" ;;
      *) fail "Unexpected container invocation: $*" ;;
    esac
  }
  container_upgrade_info() {
    printf 'agent-plain\t%s\trw\t2\t4G\n' "$TEST_ROOT"
  }

  run_capture upgrade_cmd --name unit-test-container --unpublish-socket "$stale_host" --no-backup
  assert_status 0
  assert_contains "Warning: Skipping live package-loss preflight because removed published socket mappings make stopped source startup unsafe"
  assert_contains "Exporting container filesystem for state backup: unit-test-container"
  assert_contains "Upgrade complete; recovery incomplete (target inspection failed): unit-test-container (backup skipped)"
  [ "$start_calls" -eq 1 ] || fail "Expected only the recreated target to start, got: $start_calls starts"
  if printf '%s\n' "$create_args" | grep -F -- '--publish-socket' >/dev/null; then
    fail "Recreated container must not retain stale published mapping"
  fi
  [ "$export_calls" -eq 1 ] || fail "Expected one stopped-source filesystem export, got: $export_calls"
}

test_upgrade_allows_no_backup_for_modern_export_source() {
  begin_test "upgrade allows --no-backup for a modern export-backed source"

  load_agentctl_functions
  refresh_managed_container_tooling() { :; }

  local create_args=""
  local export_calls=0
  local start_calls=0
  local stop_calls=0
  local rm_calls=0
  local saved_ledger=""
  local export_root
  export_root="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-export-root.XXXXXX")"
  register_dir_cleanup "$export_root"
  mkdir -p "$export_root/usr/local/bin"
  cat >"$export_root/usr/local/bin/agent.sh" <<'EOF'
#!/usr/bin/env bash
cat <<'HELP'
Usage:
  agent.sh help
  agent.sh state export
  agent.sh state import
HELP
EOF
  chmod +x "$export_root/usr/local/bin/agent.sh"
  local distribution="$export_root/opt/venv/lib/python3.14/site-packages/example-1.0.dist-info"
  mkdir -p "$distribution"
  printf 'Name: example\nVersion: 1.0\n' >"$distribution/METADATA"
  : >"$distribution/REQUESTED"

  require_container() { return 0; }
  require_container_init_support() { return 0; }
  default_name() { printf 'unit-test-container\n'; }
  require_container_backup_support() { return 0; }
  container_exists() { [ "$1" = "unit-test-container" ]; }
  container_running() { return 1; }
  image_exists() { return 0; }
  backup_codex_config() { fail "backup_codex_config should not be used when the original workdir is missing"; }
  restore_codex_config() { :; }
  persist_container_system_manifest_baseline_from_image() { :; }
  sanitize_image_name() { printf '%s\n' "$1"; }
  build_backup_image_from_export() { :; }
  recovery_write_ledger() {
    [ "$1" = unit-test-container ] || fail "Unexpected recovery target: $1"
    saved_ledger="$2"
  }
  trap() { :; }

  CONTAINER_CMD=container
  container() {
    case "$1" in
      inspect)
        printf '{}\n'
        ;;
      create)
        shift
        create_args="$(printf '%s\n' "$*")"
        ;;
      export)
        export_calls=$((export_calls + 1))
        tar -C "$export_root" -cf "$4" .
        ;;
      start)
        start_calls=$((start_calls + 1))
        ;;
      stop)
        stop_calls=$((stop_calls + 1))
        ;;
      rm)
        rm_calls=$((rm_calls + 1))
        ;;
      exec)
        fail "upgrade should not exec into the stopped source container during export-backed recovery"
        ;;
      *)
        fail "Unexpected container invocation: $*"
        ;;
    esac
  }
  container_upgrade_info() {
    printf 'agent-plain\t/does/not/exist\trw\t2\t4G\n'
  }

  run_capture upgrade_cmd --name unit-test-container --workdir "$TEST_ROOT" --no-backup
  assert_status 0
  assert_contains "Exporting container filesystem for state backup: unit-test-container"
  assert_contains "without a backup image leaves no filesystem rollback"
  assert_contains "lacks a verified Python version and exact package lock"
  assert_contains "upgrade restore --name unit-test-container --status"
  [[ "$RUN_OUTPUT" == *"no filesystem rollback"*"Removing container: unit-test-container"* ]] \
    || fail "Expected the offline warning before source removal"
  assert_contains "Upgrade complete; recovery incomplete (target inspection failed): unit-test-container (backup skipped)"
  assert_contains "upgrade restore --name unit-test-container --replan"
  printf '%s' "$saved_ledger" | jq -e '
    .records[-1].python_environment.packages == [{name:"example",version:"1.0",requested:true}]
    and .records[-1].capture_limitations == ["python-lock"]
  ' >/dev/null || fail "Missing offline inventory after target inspection failed"
  assert_not_contains "Legacy source containers require a backup image for upgrade safety"
  printf '%s\n' "$create_args" | grep -F -- "src=$TEST_ROOT,dst=/workdir" >/dev/null || fail "Expected recreated mount to use override workdir, got: $create_args"
  [ "$export_calls" -eq 1 ] || fail "Expected 1 export call, got: $export_calls"
  [ "$start_calls" -eq 1 ] || fail "Expected 1 start call for recreated container, got: $start_calls"
  [ "$stop_calls" -eq 1 ] || fail "Expected 1 stop call for recreated container, got: $stop_calls"
  [ "$rm_calls" -eq 1 ] || fail "Expected 1 rm call, got: $rm_calls"

  run_capture upgrade_cmd --name unit-test-container --workdir "$TEST_ROOT" --backup-image fixture-backup
  assert_status 0
  assert_contains "Reusing exported container state for backup image: fixture-backup"
  assert_not_contains "no filesystem rollback"
}

test_container_baseline_manifest_starts_stopped_container_and_restores_state() {
  begin_test "container_baseline_manifest_json starts a stopped container and restores stopped state"

  load_agentctl_functions

  local start_calls=0
  local stop_calls=0

  CONTAINER_CMD=container
  container() {
    case "$1" in
      inspect) printf '{}\n' ;;
      start)
        start_calls=$((start_calls + 1))
        ;;
      stop)
        stop_calls=$((stop_calls + 1))
        ;;
      exec)
        shift
        if [ "${1:-}" = "unit-test-container" ]; then
          shift
        fi
        if [ "$*" = "true" ]; then
          return 0
        fi
        if [ "${1:-}" = "setpriv" ]; then
          shift 5
        fi
        case "$*" in
          "test -f /etc/agentctl/system-manifest.json")
            return 0
            ;;
          "cat /etc/agentctl/system-manifest.json")
            printf '{"package_manager":"apk","packages":["bash"]}\n'
            ;;
          *)
            fail "Unexpected container exec invocation: $*"
            ;;
        esac
        ;;
      *)
        fail "Unexpected container invocation: $*"
        ;;
    esac
  }
  container_exists() { [ "$1" = "unit-test-container" ]; }
  container_running() { return 1; }

  run_capture container_baseline_manifest_json unit-test-container
  assert_status 0
  assert_contains '"package_manager":"apk"'
  [ "$start_calls" -eq 1 ] || fail "Expected 1 start call, got: $start_calls"
  [ "$stop_calls" -eq 1 ] || fail "Expected 1 stop call, got: $stop_calls"
}

test_image_system_manifest_removes_temp_container_after_success() {
  begin_test "image_system_manifest_json removes temporary container after success"

  load_agentctl_functions

  local create_calls=0
  local start_calls=0
  local stop_calls=0
  local rm_calls=0

  temporary_system_manifest_container_name() { printf 'unit-manifest-temp\n'; }

  CONTAINER_CMD=container
  container() {
    case "$1" in
      create)
        create_calls=$((create_calls + 1))
        [ "$3 $4 $5" = "--init --name unit-manifest-temp" ] || fail "Expected named temp container with init, got: $*"
        ;;
      start)
        start_calls=$((start_calls + 1))
        [ "$2" = "unit-manifest-temp" ] || fail "Expected temp start, got: $*"
        ;;
      stop)
        stop_calls=$((stop_calls + 1))
        [ "$2" = "unit-manifest-temp" ] || fail "Expected temp stop, got: $*"
        ;;
      rm)
        rm_calls=$((rm_calls + 1))
        [ "$2" = "unit-manifest-temp" ] || fail "Expected temp rm, got: $*"
        ;;
      exec)
        shift
        [ "$1" = "unit-manifest-temp" ] || fail "Unexpected exec target: $*"
        shift
        if [ "${1:-}" = "setpriv" ]; then
          shift 5
        fi
        [ "$*" = "bash /usr/local/bin/agent.sh system manifest" ] || fail "Unexpected exec command: $*"
        printf '{"package_manager":"none"}\n'
        ;;
      *)
        fail "Unexpected container invocation: $*"
        ;;
    esac
  }

  run_capture image_system_manifest_json agent-plain target
  assert_status 0
  assert_contains '"package_manager":"none"'
  [ "$create_calls" -eq 1 ] || fail "Expected 1 create call, got: $create_calls"
  [ "$start_calls" -eq 1 ] || fail "Expected 1 start call, got: $start_calls"
  [ "$stop_calls" -eq 1 ] || fail "Expected 1 stop call, got: $stop_calls"
  [ "$rm_calls" -eq 1 ] || fail "Expected 1 rm call, got: $rm_calls"
}

test_image_system_manifest_removes_temp_container_after_exec_failure() {
  begin_test "image_system_manifest_json removes temporary container after exec failure"

  load_agentctl_functions

  local stop_calls=0
  local rm_calls=0

  temporary_system_manifest_container_name() { printf 'unit-manifest-temp\n'; }

  CONTAINER_CMD=container
  container() {
    case "$1" in
      create)
        [ "$3 $4 $5" = "--init --name unit-manifest-temp" ] || fail "Expected named temp container with init, got: $*"
        ;;
      start)
        [ "$2" = "unit-manifest-temp" ] || fail "Expected temp start, got: $*"
        ;;
      stop)
        stop_calls=$((stop_calls + 1))
        [ "$2" = "unit-manifest-temp" ] || fail "Expected temp stop, got: $*"
        ;;
      rm)
        rm_calls=$((rm_calls + 1))
        [ "$2" = "unit-manifest-temp" ] || fail "Expected temp rm, got: $*"
        ;;
      exec)
        return 1
        ;;
      *)
        fail "Unexpected container invocation: $*"
        ;;
    esac
  }

  run_capture image_system_manifest_json agent-plain target
  assert_status 1
  [ "$stop_calls" -eq 1 ] || fail "Expected 1 stop call, got: $stop_calls"
  [ "$rm_calls" -eq 1 ] || fail "Expected 1 rm call, got: $rm_calls"
}

test_collect_upgrade_container_preflight_starts_stopped_container_once() {
  begin_test "collect_upgrade_container_preflight reuses one start for manifest, baseline, and capability checks"

  load_agentctl_functions

  local start_calls=0
  local stop_calls=0
  local running=0
  local exec_log
  exec_log="$(mktemp "${TMPDIR:-/tmp}/agentctl-preflight-exec.XXXXXX")"
  register_dir_cleanup "$exec_log"

  CONTAINER_CMD=container
  container() {
    case "$1" in
      start)
        start_calls=$((start_calls + 1))
        running=1
        ;;
      stop)
        stop_calls=$((stop_calls + 1))
        running=0
        ;;
      exec)
        printf '%s\n' "$*" >>"$exec_log"
        shift
        if [ "${1:-}" = "unit-test-container" ]; then
          shift
        fi
        if [ "$*" = "true" ]; then
          return 0
        fi
        if [ "${1:-}" = "setpriv" ]; then
          shift 5
        fi
        case "$*" in
          "bash /usr/local/bin/agent.sh system manifest")
            printf '{"package_manager":"apk","packages":["bash"]}\n'
            ;;
          "test -f /etc/agentctl/system-manifest.json")
            return 0
            ;;
          "cat /etc/agentctl/system-manifest.json")
            printf '{"schema_version":2,"package_manager":"apk","packages":["bash"]}\n'
            ;;
          "bash /usr/local/bin/agent.sh help")
            printf 'Usage:\n  agent.sh help\n  agent.sh state export\n'
            ;;
          *)
            fail "Unexpected container exec invocation: $*"
            ;;
        esac
        ;;
      *)
        fail "Unexpected container invocation: $*"
        ;;
    esac
  }
  container_running() { [ "$running" -eq 1 ]; }
  container_published_sockets() { :; }

  collect_upgrade_container_preflight unit-test-container

  [ "$start_calls" -eq 1 ] || fail "Expected 1 start call, got: $start_calls"
  [ "$stop_calls" -eq 1 ] || fail "Expected 1 stop call, got: $stop_calls"
  [ "$(wc -l <"$exec_log" | tr -d '[:space:]')" = "5" ] || fail "Expected 5 exec calls, got: $(cat "$exec_log")"
  [ "$UPGRADE_PREFLIGHT_SOURCE_SUPPORTS_STATE_CONTRACT" -eq 1 ] || fail "Expected state contract support to be detected"
  printf '%s' "$UPGRADE_PREFLIGHT_CONTAINER_MANIFEST" | jq -e '.packages == ["bash"]' >/dev/null 2>&1 || fail "Expected cached container manifest, got: $UPGRADE_PREFLIGHT_CONTAINER_MANIFEST"
  printf '%s' "$UPGRADE_PREFLIGHT_BASELINE_MANIFEST" | jq -e '.schema_version == 2' >/dev/null 2>&1 || fail "Expected cached baseline manifest, got: $UPGRADE_PREFLIGHT_BASELINE_MANIFEST"
}

test_restore_normalizes_only_known_legacy_agents_link() {
  begin_test "state restore normalizes known legacy AGENTS links and preserves custom state"
  load_agentctl_functions
  local fixture normalize_script=""
  fixture="$(mktemp -d)"
  register_dir_cleanup "$fixture"
  mkdir -p "$fixture/home/coder/.codex"
  printf archive >"$fixture/state.tar"
  target_supports_state_contract() { return 0; }
  CONTAINER_CMD=container
  container() {
    local arg last=""
    for arg in "$@"; do last="$arg"; done
    case "$*" in
      *'agents_file='*) normalize_script="$last"; /bin/sh -c "$last" sh "$fixture" ;;
      *'exec -i '*) cat >/dev/null ;;
      *) return 0 ;;
    esac
  }
  ln -s /etc/codexctl/image.md "$fixture/home/coder/.codex/AGENTS.md"
  run_capture restore_codex_config fixture "$fixture/state.tar"
  assert_status 0
  [ "$(readlink "$fixture/home/coder/.codex/AGENTS.md")" = /etc/agentctl/image.md ] || fail "Expected legacy link normalized after import"
  rm "$fixture/home/coder/.codex/AGENTS.md"
  ln -s /custom/AGENTS.md "$fixture/home/coder/.codex/AGENTS.md"
  /bin/sh -c "$normalize_script" sh "$fixture"
  [ "$(readlink "$fixture/home/coder/.codex/AGENTS.md")" = /custom/AGENTS.md ] || fail "Must preserve custom AGENTS links"
  rm "$fixture/home/coder/.codex/AGENTS.md"
  printf custom >"$fixture/home/coder/.codex/AGENTS.md"
  /bin/sh -c "$normalize_script" sh "$fixture"
  [ "$(cat "$fixture/home/coder/.codex/AGENTS.md")" = custom ] || fail "Must preserve custom AGENTS content"
}

test_refresh_managed_tooling_failure_order() {
  begin_test "managed tooling refresh publishes version only after files and launchers succeed"
  load_agentctl_functions
  local events="" fail_path="" fail_launcher=0
  refresh_container_file() {
    events="${events}$3"$'\n'
    [ "$3" != "$fail_path" ]
  }
  refresh_container_tree() {
    events="${events}$3"$'\n'
    [ "$3" != "$fail_path" ]
  }
  migrate_legacy_runtime_config_files() { :; }
  refresh_codex_config_files() { :; }
  refresh_optional_runtime_default_files() { :; }
  CONTAINER_CMD=container
  container() {
    case "$*" in
      *'bash /usr/local/bin/agent.sh refresh')
        events="${events}launchers"$'\n'
        [ "$fail_launcher" -eq 0 ]
        ;;
      *) return 0 ;;
    esac
  }
  run_capture refresh_managed_container_tooling fixture
  assert_status 0
  [ "$(printf '%s' "$events" | tail -2)" = $'launchers\n/etc/agentctl/tooling-version' ] || fail "Expected version marker last: $events"
  if printf '%s' "$events" | grep -Fq /etc/agentctl/image-version; then fail "Must preserve image provenance"; fi
  fail_path=/usr/local/lib/agentctl/runtimes
  events=""
  run_capture refresh_managed_container_tooling fixture
  assert_status 1
  if printf '%s' "$events" | grep -Eq 'launchers|tooling-version'; then fail "Failed copy must stop synchronization"; fi
  fail_path=""
  fail_launcher=1
  events=""
  run_capture refresh_managed_container_tooling fixture
  assert_status 1
  if printf '%s' "$events" | grep -Fq tooling-version; then fail "Failed launcher refresh must not publish version"; fi
}

test_refresh_updates_managed_files_without_recreate() {
  begin_test "refresh updates managed files and preserves stopped state"

  load_agentctl_functions

  local start_calls=0
  local stop_calls=0
  local exec_log=""

  require_container() { return 0; }
  default_name() { printf 'unit-test-container\n'; }
  container_exists() { [ "$1" = "unit-test-container" ]; }
  container_running() { return 1; }
  remote_control_lock_acquire() { :; }
  remote_control_lock_release() { :; }
  mcp_lock_acquire() { :; }
  mcp_lock_release() { :; }
  mcp_require_no_active_leases() { :; }
  start_existing_container_managed() { start_calls=$((start_calls + 1)); }
  remote_control_quiesce_preserving_desired() { :; }
  mcp_stop_managed() { :; }
  CONTAINER_CMD=container
  container() {
    case "$1" in
      inspect) printf '{}\n' ;;
      copy)
        [ "${2:-}" = "--help" ] && return 1
        fail "Unexpected container copy invocation: $*"
        ;;
      stop)
        stop_calls=$((stop_calls + 1))
        ;;
      exec)
        if printf '%s\n' "$*" | grep -Fq 'candidate="$target.agentctl-stage.$$"'; then
          printf '/tmp/agentctl-refresh-stage.test\n'
        fi
        shift
        if [ "$1" = "-i" ]; then
          shift
          cat >/dev/null || true
        fi
        if [ "$1" = "-u" ]; then
          shift 2
        fi
        if [ "$1" = "unit-test-container" ]; then
          shift
        fi
        if [ "${1:-}" = "setpriv" ]; then
          shift 5
        fi
        exec_log="${exec_log}$(printf '%s\n' "$*")"
        ;;
      *)
        fail "Unexpected container invocation: $*"
        ;;
    esac
  }

  run_capture refresh_cmd --name unit-test-container
  assert_status 0
  assert_contains "Refresh complete: unit-test-container"
  [ "$start_calls" -eq 1 ] || fail "Expected 1 start call, got: $start_calls"
  [ "$stop_calls" -eq 1 ] || fail "Expected 1 stop call, got: $stop_calls"
  grep -Fq "/etc/agentctl/codex/config.toml" <<<"$exec_log" || fail "Expected refresh to update /etc/agentctl/codex/config.toml"
  grep -Fq "/etc/agentctl/codex/gpt-oss.config.toml" <<<"$exec_log" || fail "Expected refresh to update /etc/agentctl/codex/gpt-oss.config.toml"
  grep -Fq "/etc/agentctl/tooling-version" <<<"$exec_log" || fail "Expected refresh to update the agentctl tooling version marker"
  if grep -Fq "/etc/agentctl/image-version" <<<"$exec_log"; then fail "Tooling refresh must preserve image provenance"; fi
  grep -Fq "/etc/codexctl" <<<"$exec_log" || fail "Expected refresh to remove legacy Codex defaults"
  grep -Fq "/usr/local/bin/agent.sh" <<<"$exec_log" || fail "Expected refresh to update agent.sh"
  grep -Fq "/usr/local/lib/agentctl/runtimes" <<<"$exec_log" || fail "Expected refresh to update runtime adapters"
  grep -Fq "/etc/agentctl/runtimes.d" <<<"$exec_log" || fail "Expected refresh to update runtime registry"
  grep -Fq "/usr/local/lib/agentctl/features" <<<"$exec_log" || fail "Expected refresh to update feature adapters"
  grep -Fq "/etc/agentctl/features.d" <<<"$exec_log" || fail "Expected refresh to update feature registry"
  assert_contains "Active runtime configuration was preserved"
  assert_contains "refresh --name unit-test-container --reset-config"
}

test_refresh_restores_managed_mcp_for_stopped_container() {
  begin_test "refresh restores managed MCP while temporarily starting a stopped container"

  load_agentctl_functions

  local lifecycle=""
  local running=0
  require_container() { :; }
  container_exists() { return 0; }
  container_running() { [ "$running" -eq 1 ]; }
  remote_control_lock_acquire() { lifecycle="${lifecycle}remote-lock\n"; }
  remote_control_lock_release() { lifecycle="${lifecycle}remote-unlock\n"; }
  mcp_lock_acquire() { lifecycle="${lifecycle}mcp-lock\n"; }
  mcp_lock_release() { lifecycle="${lifecycle}mcp-unlock\n"; }
  mcp_require_no_active_leases() { lifecycle="${lifecycle}lease-check:$2\n"; }
  start_existing_container_managed() { running=1; lifecycle="${lifecycle}managed-start\n"; }
  remote_control_quiesce_preserving_desired() { lifecycle="${lifecycle}remote-quiesce\n"; }
  stop_existing_container_safely() { running=0; lifecycle="${lifecycle}container-stop\n"; }
  mcp_stop_managed() { lifecycle="${lifecycle}relay-stop\n"; }
  migrate_legacy_runtime_config_files() { :; }
  refresh_container_file() { :; }
  refresh_codex_config_files() { :; }
  refresh_optional_runtime_default_files() { :; }
  refresh_container_tree() { :; }
  sync_codex_managed_mcp_from_registry() { lifecycle="${lifecycle}codex-sync\n"; }
  CONTAINER_CMD=container
  container() {
    [ "$1" = exec ] || fail "Unexpected container invocation: $*"
  }

  run_capture refresh_cmd --name unit-test-container
  assert_status 0
  [ "$running" -eq 0 ] || fail "Expected refresh to restore the stopped container state"
  [ "$lifecycle" = 'remote-lock\nmcp-lock\nlease-check:refresh\nmanaged-start\ncodex-sync\nremote-quiesce\ncontainer-stop\nrelay-stop\nmcp-unlock\nremote-unlock\n' ] \
    || fail "Unexpected stopped-container refresh lifecycle: $lifecycle"
}

test_refresh_failure_restores_temporarily_started_container() {
  begin_test "refresh failure cleans up a temporarily started managed container"

  load_agentctl_functions

  local temp_dir lifecycle_file running_file
  temp_dir="$(new_workdir)"
  lifecycle_file="$temp_dir/lifecycle"
  running_file="$temp_dir/running"
  require_container() { :; }
  container_exists() { return 0; }
  container_running() { [ -f "$running_file" ]; }
  remote_control_lock_acquire() { printf '%s\n' remote-lock >>"$lifecycle_file"; }
  remote_control_lock_release() { printf '%s\n' remote-unlock >>"$lifecycle_file"; }
  mcp_lock_acquire() { printf '%s\n' mcp-lock >>"$lifecycle_file"; }
  mcp_lock_release() { printf '%s\n' mcp-unlock >>"$lifecycle_file"; }
  mcp_require_no_active_leases() { printf 'lease-check:%s\n' "$2" >>"$lifecycle_file"; }
  start_existing_container_managed() { : >"$running_file"; printf '%s\n' managed-start >>"$lifecycle_file"; }
  remote_control_quiesce_preserving_desired() { printf '%s\n' remote-quiesce >>"$lifecycle_file"; }
  stop_existing_container_safely() { rm -f "$running_file"; printf '%s\n' container-stop >>"$lifecycle_file"; }
  mcp_stop_managed() { printf '%s\n' relay-stop >>"$lifecycle_file"; }
  refresh_container_file() { die "Injected refresh copy failure"; }
  failed_refresh() { ( refresh_cmd --name unit-test-container ); }

  run_capture failed_refresh
  assert_status 1
  assert_contains "Refresh failed after temporarily starting unit-test-container; restoring its stopped state"
  [ ! -f "$running_file" ] || fail "Expected failed refresh to restore the stopped container state"
  [ "$(cat "$lifecycle_file")" = $'remote-lock\nmcp-lock\nlease-check:refresh\nmanaged-start\nremote-quiesce\ncontainer-stop\nrelay-stop\nmcp-unlock\nremote-unlock' ] \
    || fail "Unexpected failed-refresh cleanup lifecycle: $(cat "$lifecycle_file")"
  unset -f failed_refresh
}

test_refresh_propagates_runtime_launcher_refresh_failure() {
  begin_test "refresh propagates managed runtime launcher refresh failures"

  load_agentctl_functions

  local temp_dir lifecycle_file running_file
  temp_dir="$(new_workdir)"
  lifecycle_file="$temp_dir/lifecycle"
  running_file="$temp_dir/running"
  require_container() { :; }
  container_exists() { return 0; }
  container_running() { [ -f "$running_file" ]; }
  remote_control_lock_acquire() { printf '%s\n' remote-lock >>"$lifecycle_file"; }
  remote_control_lock_release() { printf '%s\n' remote-unlock >>"$lifecycle_file"; }
  mcp_lock_acquire() { printf '%s\n' mcp-lock >>"$lifecycle_file"; }
  mcp_lock_release() { printf '%s\n' mcp-unlock >>"$lifecycle_file"; }
  mcp_require_no_active_leases() { printf 'lease-check:%s\n' "$2" >>"$lifecycle_file"; }
  start_existing_container_managed() { : >"$running_file"; printf '%s\n' managed-start >>"$lifecycle_file"; }
  remote_control_quiesce_preserving_desired() { printf '%s\n' remote-quiesce >>"$lifecycle_file"; }
  stop_existing_container_safely() { rm -f "$running_file"; printf '%s\n' container-stop >>"$lifecycle_file"; }
  mcp_stop_managed() { printf '%s\n' relay-stop >>"$lifecycle_file"; }
  migrate_legacy_runtime_config_files() { :; }
  refresh_container_file() { :; }
  refresh_codex_config_files() { :; }
  refresh_optional_runtime_default_files() { :; }
  refresh_container_tree() { :; }
  CONTAINER_CMD=container
  container() {
    [ "$1" = exec ] || fail "Unexpected container invocation: $*"
    case "$*" in
      *" test -x /usr/local/bin/agent.sh") return 0 ;;
      *" bash /usr/local/bin/agent.sh refresh")
        printf '%s\n' 'Error: Codex sandbox failed with both the system and bundled bwrap.' >&2
        return 1
        ;;
      *) return 0 ;;
    esac
  }
  failed_runtime_refresh() { ( refresh_cmd --name unit-test-container ); }

  run_capture failed_runtime_refresh
  assert_status 1
  assert_contains "Codex sandbox failed with both the system and bundled bwrap"
  assert_contains "Failed to refresh managed runtime launchers in unit-test-container"
  assert_contains "Refresh failed after temporarily starting unit-test-container; restoring its stopped state"
  [ ! -f "$running_file" ] || fail "Expected runtime refresh failure to restore stopped state"
  [ "$(cat "$lifecycle_file")" = $'remote-lock\nmcp-lock\nlease-check:refresh\nmanaged-start\nremote-quiesce\ncontainer-stop\nrelay-stop\nmcp-unlock\nremote-unlock' ] \
    || fail "Unexpected runtime-refresh cleanup lifecycle: $(cat "$lifecycle_file")"
  unset -f failed_runtime_refresh
}

test_refresh_checks_container_state_under_lifecycle_locks() {
  begin_test "refresh checks container state after acquiring lifecycle locks"

  load_agentctl_functions

  local remote_locked=0 mcp_locked=0 managed_starts=0 stops=0
  require_container() { :; }
  container_exists() { return 0; }
  remote_control_lock_acquire() { remote_locked=1; }
  remote_control_lock_release() { remote_locked=0; }
  mcp_lock_acquire() { mcp_locked=1; }
  mcp_lock_release() { mcp_locked=0; }
  container_running() {
    [ "$remote_locked" -eq 1 ] && [ "$mcp_locked" -eq 1 ] \
      || fail "Container state was sampled without both lifecycle locks"
    return 0
  }
  start_existing_container_managed() { managed_starts=$((managed_starts + 1)); }
  stop_existing_container_safely() { stops=$((stops + 1)); }
  migrate_legacy_runtime_config_files() { :; }
  refresh_container_file() { :; }
  refresh_codex_config_files() { :; }
  refresh_optional_runtime_default_files() { :; }
  refresh_container_tree() { :; }
  CONTAINER_CMD=container
  container() { [ "$1" = exec ] || fail "Unexpected container invocation: $*"; }

  run_capture refresh_cmd --name unit-test-container
  assert_status 0
  [ "$managed_starts" -eq 0 ] || fail "Refresh started a container that was running after lock acquisition"
  [ "$stops" -eq 0 ] || fail "Refresh stopped a container that it did not start"
  [ "$remote_locked" -eq 0 ] && [ "$mcp_locked" -eq 0 ] || fail "Refresh did not release lifecycle locks"
}

test_refresh_reset_config_applies_refreshed_codex_defaults() {
  begin_test "refresh --reset-config applies refreshed Codex defaults after managed files update"

  load_agentctl_functions

  local lifecycle=""
  require_container() { return 0; }
  default_name() { printf 'unit-test-container\n'; }
  container_exists() { [ "$1" = "unit-test-container" ]; }
  container_running() { return 0; }
  remote_control_lock_acquire() { :; }
  remote_control_lock_release() { :; }
  mcp_lock_acquire() { :; }
  mcp_lock_release() { :; }
  migrate_legacy_runtime_config_files() { lifecycle="${lifecycle}migrate\n"; }
  refresh_container_file() { lifecycle="${lifecycle}file:$3\n"; }
  refresh_codex_config_files() { lifecycle="${lifecycle}codex-defaults\n"; }
  refresh_optional_runtime_default_files() { lifecycle="${lifecycle}optional-defaults\n"; }
  refresh_container_tree() { lifecycle="${lifecycle}tree:$3\n"; }
  reset_runtime_config_in_container() { lifecycle="${lifecycle}reset:$2\n"; }
  CONTAINER_CMD=container
  container() {
    [ "$1" = exec ] || fail "Unexpected container invocation: $*"
  }

  confirm_config_reset() { [ "$1" -eq 1 ]; }

  run_capture refresh_cmd --name unit-test-container --reset-config --yes
  assert_status 0
  assert_contains "Warning: refresh --reset-config will replace active Codex configuration"
  assert_contains "Active Codex configuration reset from refreshed defaults."
  case "$lifecycle" in
    *'codex-defaults\n'*'reset:codex\n') ;;
    *) fail "Expected refreshed defaults before reset-config, got: $lifecycle" ;;
  esac
}

test_doctor_reports_state_permission_problems() {
  begin_test "doctor reports user-state permission problems"

  load_agentctl_functions
  stub_doctor_transport_checks

  local running=0

  require_container() { return 0; }
  default_name() { printf 'unit-test-container\n'; }
  container_exists() { [ "$1" = "unit-test-container" ]; }
  container_running() { [ "$running" -eq 1 ]; }
  doctor_state_permissions() {
    [ "$1" = "unit-test-container" ] || fail "Unexpected doctor target: $1"
    [ "$2" = "0" ] || fail "Did not expect fix mode: $2"
    printf '%s\n' '.codex/config.toml' '.codex/history.jsonl'
    return 1
  }
  doctor_runtime_health() { return 0; }
  doctor_runtime_state_summary() { return 0; }

  CONTAINER_CMD=container
  container() {
    case "$1" in
      start) running=1 ;;
      stop) running=0 ;;
      exec) [ "$2" = "unit-test-container" ] && [ "$3" = "true" ] ;;
      *) fail "Unexpected container invocation: $*" ;;
    esac
  }

  run_capture doctor_cmd --name unit-test-container
  assert_status 1
  assert_contains "Starting container for doctor: unit-test-container"
  assert_contains "Doctor found user-state ownership/readability problems in unit-test-container:"
  assert_contains "  - .codex/config.toml"
  assert_contains "doctor --name unit-test-container --fix"
  assert_contains "Stopping container: unit-test-container"
}

test_doctor_excludes_managed_mcp_from_user_socket_failures() {
  begin_test "doctor treats a stopped managed MCP socket separately from user and published sockets"

  load_agentctl_functions
  container_extra_mounts() { printf '%s\t%s\n' '/tmp/agentctl-test/mcp.sock' "$MCP_GUEST_SOCKET"; }
  container_running() { return 1; }
  CONTAINER_CMD=container
  container() { [ "$1" = inspect ] && printf '%s\n' '{}'; }

  run_capture doctor_socket_mount_status unit-test-container
  assert_status 0
  assert_contains "no user-managed host Unix-socket mappings configured"
  assert_not_contains "host source unavailable"
  assert_not_contains "$MCP_GUEST_SOCKET"
}

test_doctor_checks_sockets_without_rejecting_directory_mounts() {
  begin_test "doctor skips project directory mounts and still reports an unavailable host socket"

  load_agentctl_functions
  local fixture
  fixture="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-doctor-mounts.XXXXXX")"
  register_dir_cleanup "$fixture"
  mkdir -p "$fixture/scratch" "$fixture/project one" "$fixture/project two"
  write_inspect_fixture() {
    jq -nc --arg root "$fixture" --argjson missing "$1" '[{configuration:{mounts:[
      {source:($root + "/scratch"),destination:"/workdir",type:{virtiofs:{}}},
      {source:($root + "/project one"),destination:"/mnt/project-1",type:{virtiofs:{}}},
      {source:($root + "/project two"),destination:"/mnt/project-2",type:{virtiofs:{}},options:["ro"]},
      if $missing then {source:($root + "/missing.sock"),destination:"/run/missing.sock",type:{virtiofs:{}}}
      else empty end
    ]}}]' >"$fixture/inspect.json"
  }
  CONTAINER_CMD=container
  container() {
    [ "$1" = inspect ] || fail "Unexpected container invocation: $*"
    cat "$fixture/inspect.json"
  }
  container_running() { return 1; }

  write_inspect_fixture false
  run_capture doctor_socket_mount_status unit-test-container
  assert_status 0
  assert_contains 'no user-managed host Unix-socket mappings configured'

  write_inspect_fixture true
  run_capture doctor_socket_mount_status unit-test-container
  assert_status 1
  assert_contains "host mount source unavailable: $fixture/missing.sock"
  assert_not_contains '/mnt/project-1'
  assert_not_contains '/mnt/project-2'
  unset -f container write_inspect_fixture
}

test_mcp_runtime_paths_normalize_trailing_tmpdir_separator() {
  begin_test "managed MCP runtime paths normalize trailing TMPDIR separators"

  load_agentctl_functions
  local TMPDIR="/private/tmp/agentctl-tests/" normalized
  normalized="$(mcp_runtime_dir)"
  [ "$normalized" = "/private/tmp/agentctl-tests/agentctl-$(id -u)" ] \
    || fail "Unexpected normalized MCP runtime directory: $normalized"
  mcp_paths_equal "/private/tmp/agentctl-tests//agentctl-1/socket" "/private/tmp/agentctl-tests/agentctl-1/socket" \
    || fail "Expected legacy double-slash MCP paths to compare equal"
}

test_mcp_lock_recreates_missing_runtime_directory() {
  begin_test "managed MCP locking recreates its reboot-volatile runtime directory"

  load_agentctl_functions
  local temp_root runtime_dir
  temp_root="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-mcp-runtime.XXXXXX")"
  register_dir_cleanup "$temp_root"
  local TMPDIR="$temp_root/temporary"
  mkdir -p "$TMPDIR"
  runtime_dir="$(mcp_runtime_dir)"
  [ ! -e "$runtime_dir" ] || fail "Expected managed MCP runtime directory to start absent"

  mcp_lock_acquire unit-test-container
  [ -d "$runtime_dir" ] || fail "Expected managed MCP runtime directory to be recreated"
  [ "$(host_path_mode "$runtime_dir")" = "700" ] || fail "Expected private runtime directory permissions"
  mcp_lock_release
}

test_mcp_lock_secures_existing_runtime_directory() {
  begin_test "managed MCP locking secures an existing permissive runtime directory"

  load_agentctl_functions
  local temp_root runtime_dir
  temp_root="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-mcp-runtime.XXXXXX")"
  register_dir_cleanup "$temp_root"
  local TMPDIR="$temp_root/temporary"
  mkdir -p "$TMPDIR"
  runtime_dir="$(mcp_runtime_dir)"
  mkdir -m 755 "$runtime_dir"

  mcp_lock_acquire unit-test-container
  [ "$(host_path_mode "$runtime_dir")" = "700" ] || fail "Expected existing runtime directory to be secured"
  mcp_lock_release
}

test_mcp_stop_managed_allows_relay_shutdown_grace_period() {
  begin_test "managed MCP shutdown allows the relay grace period before escalation"

  load_agentctl_functions
  local root socket metadata marker pid tries=0
  root="$(mktemp -d /tmp/agentctl-mcp-stop.XXXXXX)"
  register_dir_cleanup "$root"
  socket="$root/mcp-unit.sock"; metadata="$root/mcp-unit.process.json"; marker="$root/clean-exit"
  unset -f sleep kill 2>/dev/null || true
  node -e '
const fs=require("fs"); const net=require("net");
const socket=process.argv[1]; const marker=process.argv[2];
const server=net.createServer().listen(socket);
process.on("SIGTERM",()=>setTimeout(()=>{fs.writeFileSync(marker,"clean\\n"); server.close(()=>process.exit(0));},2100));
' "$socket" "$marker" &
  pid=$!
  while [ ! -S "$socket" ] && [ "$tries" -lt 50 ]; do sleep 0.02; tries=$((tries+1)); done
  [ -S "$socket" ] || fail "Timed relay fixture did not create its socket"
  printf '%s\n' "{\"pid\":$pid,\"nonce\":\"unit-nonce\",\"socket\":\"$socket\"}" >"$metadata"
  chmod 600 "$metadata"
  mcp_runtime_dir() { printf '%s\n' "$root"; }
  mcp_identity_hash() { printf '%s\n' unit; }
  mcp_socket_path() { printf '%s\n' "$socket"; }
  mcp_validate_private_file() { :; }
  mcp_paths_equal() { return 0; }
  curl() { printf '%s\n' "{\"ok\":true,\"nonce\":\"unit-nonce\",\"pid\":$pid}"; }

  mcp_stop_managed agent-unit
  [ -f "$marker" ] || fail "Managed MCP shutdown escalated before the relay grace period"
  [ ! -e "$metadata" ] || fail "Managed MCP shutdown did not remove relay metadata"
}

test_mcp_definition_parses_stdio_and_http_transports() {
  begin_test "managed MCP definitions validate stdio timeouts and discriminate HTTP transports"
  load_agentctl_functions
  local executable http_definition
  executable="$(command -v sh)"
  MCP_CONFIG_JSON='[]'; MCP_REQUESTED=0
  mcp_add_definition "{\"name\":\"stdio-explicit\",\"type\":\"stdio\",\"command\":\"$executable\",\"timeout_ms\":600000,\"max_timeout_ms\":7200000}"
  printf '%s' "$MCP_CONFIG_JSON" | jq -e '.[0].transport=="stdio" and .[0].name=="stdio-explicit" and .[0].timeout_ms==600000 and .[0].max_timeout_ms==7200000' >/dev/null || fail "Explicit stdio definition was not normalized: $MCP_CONFIG_JSON"
  run_capture mcp_add_definition "{\"name\":\"bad-timeout\",\"command\":\"$executable\",\"timeout_ms\":999}"
  assert_status 1
  assert_contains "Invalid MCP server definition"
  run_capture mcp_add_definition "{\"name\":\"bad-maximum\",\"command\":\"$executable\",\"max_timeout_ms\":86400001}"
  assert_status 1
  assert_contains "Invalid MCP server definition"
  run_capture mcp_add_definition "{\"name\":\"bad-timeout-order\",\"command\":\"$executable\",\"timeout_ms\":600000,\"max_timeout_ms\":300000}"
  assert_status 1
  assert_contains "Invalid MCP server definition"
  mcp_keychain_exists() { return 1; }
  mcp_prompt_keychain_credential() { fail "definition normalization must not prompt for Keychain credentials"; }
  mcp_keychain_read() { fail "definition normalization must not read Keychain credentials"; }
  http_definition='{"name":"web","type":"http","url":"http://127.0.0.1:9876/mcp?fixed=1","bearer_token_keychain":"web-token"}'
  mcp_add_definition "$http_definition"
  printf '%s' "$MCP_CONFIG_JSON" | jq -e '.[1].transport=="http" and .[1].url=="http://127.0.0.1:9876/mcp?fixed=1" and .[1].bearer_token_keychain=="web-token" and (.[1]|has("resolved_headers")|not)' >/dev/null \
    || fail "HTTP definition was not normalized safely: $MCP_CONFIG_JSON"
  mcp_definition_json xcode | jq -e '.name=="xcode" and .timeout_ms==600000' >/dev/null \
    || fail "Xcode MCP preset must use a 10-minute timeout"
}

test_mcp_http_definition_rejects_unsafe_urls_and_headers() {
  begin_test "managed HTTP MCP validation rejects non-loopback plaintext and reserved headers"
  load_agentctl_functions
  run_capture sh -c 'printf "%s" "$1" | node "$2/mcp/definition-helper.mjs" normalize-http' sh '{"name":"remote","type":"http","url":"http://example.test/mcp"}' "$TEST_ROOT"
  assert_status 1
  assert_contains "plaintext HTTP upstreams must use host loopback"
  run_capture sh -c 'printf "%s" "$1" | node "$2/mcp/definition-helper.mjs" normalize-http' sh '{"name":"reserved","type":"http","url":"https://example.test/mcp","headers":{"Host":"wrong.example"}}' "$TEST_ROOT"
  assert_status 1
  assert_contains "reserved header name"
  run_capture sh -c 'printf "%s" "$1" | node "$2/mcp/definition-helper.mjs" normalize-http' sh '{"name":"mixed","type":"http","url":"https://example.test/mcp","command":"bad"}' "$TEST_ROOT"
  assert_status 1
  assert_contains "unknown HTTP definition field"
}

test_host_artifacts_cli_permissions_and_activation() {
  begin_test "host-artifacts grants persist per container and use managed activation rollback"
  load_agentctl_functions
  local root test_registry source lifecycle fail_guest before grant_id definition_file canonical_source
  root="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-host-artifacts.XXXXXX")"; register_dir_cleanup "$root"
  test_registry="$root/agent-unit.json"; source="$root/source"; lifecycle="$root/lifecycle"; fail_guest="$root/fail-guest"
  mkdir "$source"; printf 'fixture\n' >"$source/file.txt"
  printf '%s\n' '{"schema_version":2,"container":"agent-unit","port":47123,"servers":[]}' >"$test_registry"; chmod 600 "$test_registry"
  mcp_registry_dir() { printf '%s\n' "$root"; }
  mcp_registry_path() { printf '%s\n' "$test_registry"; }
  require_container() { :; }
  container_exists() { return 0; }
  container_has_mcp_wiring() { return 0; }
  container_running() { return 1; }
  remote_control_lock_acquire() { :; }
  remote_control_lock_release() { :; }
  mcp_lock_acquire() { :; }
  mcp_lock_release() { :; }
  mcp_require_no_active_leases() { :; }
  mcp_stop_managed() { fail "Stopped artifact configuration must not stop a relay"; }
  mcp_start_from_registry() { fail "Stopped artifact configuration must not start a relay"; }
  mcp_configure_guest() { fail "Stopped artifact configuration must not start the guest proxy"; }
  sync_codex_managed_mcp_from_registry() { fail "Stopped artifact configuration must defer runtime synchronization"; }
  artifact_add() ( mcp_definition_mutate add agent-unit "$1" )
  artifact_command() ( mcp_cmd artifacts "$@" --name agent-unit )

  run_capture artifact_add host-artifacts
  assert_status 0
  jq -e '.schema_version==3 and .servers[0].builtin=="host-artifacts" and .servers[0].grants==[] and (.servers[0]|has("command")|not)' "$test_registry" >/dev/null || fail "Builtin definition did not persist safely"
  run_capture artifact_command list --json
  assert_status 0
  printf '%s' "$RUN_OUTPUT" | jq -e '.grants==[]' >/dev/null || fail "host-artifacts alone granted source access"
  run_capture artifact_command allow-directory "$source"
  assert_status 0
  before="$(cat "$test_registry")"
  run_capture artifact_command allow-directory "$source"
  assert_status 0; assert_contains "already configured"
  [ "$(cat "$test_registry")" = "$before" ] || fail "Repeated grant changed the registry"
  run_capture artifact_command allow-file-pattern '['
  assert_status 1
  [ "$(cat "$test_registry")" = "$before" ] || fail "Invalid regex changed the registry"
  run_capture artifact_command allow-file "$source"
  assert_status 1
  run_capture artifact_command allow-directory-pattern '^/somewhere/[^/]+\.xcresult$'
  assert_status 0
  grant_id="$(jq -r '.servers[0].grants[]|select(.kind=="directory")|.id' "$test_registry")"
  run_capture artifact_command revoke "$grant_id"
  assert_status 0
  jq -e '.servers[0].grants|all(.kind!="directory")' "$test_registry" >/dev/null || fail "Grant revocation did not persist"
  run_capture artifact_command allow-preset xcode
  assert_status 0
  run_capture artifact_command list --json
  assert_status 0
  printf '%s' "$RUN_OUTPUT" | jq -e '.presets[0].id=="preset:xcode" and (.grants|length)>0' >/dev/null || fail "Preset listing missing"
  run_capture artifact_command revoke preset:xcode
  assert_status 0
  before="$(cat "$test_registry")"
  mcp_require_no_active_leases() { die "Cannot change while an MCP lease is active"; }
  run_capture artifact_command allow-file "$source/file.txt"
  assert_status 1; assert_contains "lease is active"
  [ "$(cat "$test_registry")" = "$before" ] || fail "Active lease allowed a grant mutation"

  mcp_require_no_active_leases() { :; }
  container_running() { return 0; }
  mcp_stop_managed() { printf 'stop\n' >>"$lifecycle"; }
  mcp_start_from_registry() { mcp_load_registry_config "$test_registry"; printf 'start\n' >>"$lifecycle"; }
  mcp_configure_guest() { printf 'guest\n' >>"$lifecycle"; if [ -e "$fail_guest" ]; then rm "$fail_guest"; die "simulated guest failure"; fi; }
  sync_codex_managed_mcp_from_registry() { printf 'sync\n' >>"$lifecycle"; }
  : >"$fail_guest"
  run_capture artifact_command allow-file "$source/file.txt"
  assert_status 1; assert_contains "Recovering the previous managed MCP state"
  [ "$(cat "$test_registry")" = "$before" ] || fail "Failed activation did not restore artifact grants"
  [ "$(cat "$lifecycle")" = $'stop\nstart\nguest\nstop\nstart\nguest' ] || fail "Incorrect artifact rollback lifecycle"
  : >"$lifecycle"
  run_capture artifact_command allow-file "$source/file.txt"
  assert_status 0
  [ "$(cat "$lifecycle")" = $'stop\nstart\nguest\nsync' ] || fail "Incorrect artifact activation lifecycle"

  definition_file="$root/definition.json"
  printf '%s\n' '{"name":"host-artifacts","type":"builtin","grants":[{"kind":"directory","value":"source"}]}' >"$definition_file"; chmod 600 "$definition_file"
  MCP_CONFIG_JSON='[]'
  mcp_add_definition "@$definition_file"
  # macOS temporary paths may use /var while grants store /private/var.
  canonical_source="$(CDPATH= cd -- "$source" && pwd -P)"
  printf '%s' "$MCP_CONFIG_JSON" | jq -e --arg source "$canonical_source" '.[0].grants[0].value==$source' >/dev/null || fail "Relative grants did not resolve against the private definition file"
}

test_host_artifacts_guest_writer_is_refreshed_with_mcp() {
  begin_test "host-artifacts guest writer is deployed with managed MCP wiring"
  load_agentctl_functions
  local root calls
  root="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-artifact-refresh.XXXXXX")"; register_dir_cleanup "$root"
  calls="$root/calls"
  ensure_requested_feature_installed() { :; }
  refresh_container_file() { printf '%s\n' "$3" >>"$calls"; }
  mcp_guest_log_path() { printf '%s/log\n' "$root"; }
  mcp_prepare_rotating_log_file() { :; }
  artifact_fake_container() { return 0; }
  CONTAINER_CMD=artifact_fake_container
  mcp_configure_guest agent-unit
  grep -Fxq '/usr/local/lib/agentctl/host-artifacts-writer.mjs' "$calls" || fail "Guest writer was not refreshed"
  wait "$MCP_GUEST_EXEC_PID" || true
}

test_host_artifacts_refresh_updates_running_container_without_restart() {
  begin_test "refresh deploys artifact writer to running containers without disrupting MCP leases"
  load_agentctl_functions
  local root calls
  root="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-artifact-live-refresh.XXXXXX")"; register_dir_cleanup "$root"
  calls="$root/calls"
  require_container() { :; }
  container_exists() { return 0; }
  container_running() { return 0; }
  remote_control_lock_acquire() { :; }
  remote_control_lock_release() { :; }
  mcp_lock_acquire() { :; }
  mcp_lock_release() { :; }
  mcp_require_no_active_leases() { fail "Running refresh must preserve active leases"; }
  start_existing_container_managed() { fail "Running refresh must not start the container"; }
  mcp_configure_guest() { fail "Running refresh must not restart the guest proxy"; }
  mcp_stop_managed() { fail "Running refresh must not stop the host relay"; }
  refresh_container_file() { printf '%s\n' "$3" >>"$calls"; }
  migrate_legacy_runtime_config_files() { :; }
  refresh_codex_config_files() { :; }
  refresh_optional_runtime_default_files() { :; }
  refresh_container_tree() { :; }
  sync_codex_managed_mcp_from_registry() { :; }
  artifact_refresh_container() { [ "$1" = exec ] || fail "Unexpected lifecycle command: $*"; }
  CONTAINER_CMD=artifact_refresh_container
  run_capture refresh_cmd --name agent-unit
  assert_status 0
  grep -Fxq '/usr/local/lib/agentctl/host-artifacts-writer.mjs' "$calls" || fail "Running refresh did not deploy the writer"
}

test_host_artifacts_node_behavior() {
  begin_test "host-artifacts Node tools enforce permissions and transfer through interactive stdin"
  run_capture node "$TEST_ROOT/tests/run-host-artifacts-node-tests.mjs"
  assert_status 0
}

test_mcp_registry_v3_filters_secrets_and_reads_v1() {
  begin_test "managed MCP registry v3 filters secrets and retains schema v1 compatibility"
  load_agentctl_functions
  local root test_registry
  root="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-mcp-schema.XXXXXX")"; register_dir_cleanup "$root"
  mcp_registry_dir() { printf '%s\n' "$root"; }
  MCP_PORT=47123
  MCP_CONFIG_JSON='[{"name":"web","transport":"http","url":"https://example.test/mcp?private=query","headers":{"authorization":"literal-secret"},"resolved_headers":{"authorization":"Bearer resolved-secret"},"header_keychain_credentials":{"authorization":"web-token"},"missing_credentials":[],"missing_env_vars":[]}]'
  mcp_persist_registry agent-unit
  registry="$root/agent-unit.json"
  jq -e '.schema_version==3 and .servers[0].header_keychain_credentials.authorization=="web-token" and (.servers[0]|has("headers")|not) and (.servers[0]|has("resolved_headers")|not)' "$registry" >/dev/null \
    || fail "Unexpected registry v3 content: $(cat "$registry")"
  grep -Fq 'literal-secret' "$registry" && fail "Literal header leaked into registry"
  grep -Fq 'resolved-secret' "$registry" && fail "Resolved header leaked into registry"
  printf '%s\n' '{"schema_version":1,"container":"legacy","port":47123,"servers":[{"name":"old","command":"/bin/sh","args":[],"env_vars":[]}]}' >"$root/legacy.json"
  mcp_load_registry_config "$root/legacy.json"
  printf '%s' "$MCP_CONFIG_JSON" | jq -e '.[0].transport=="stdio" and .[0].name=="old"' >/dev/null || fail "Schema v1 registry did not normalize to stdio"
}

test_mcp_fingerprints_preserve_stdio_compatibility_and_detect_http_rotation() {
  begin_test "managed MCP fingerprints preserve stdio compatibility and detect HTTP credential rotation"
  load_agentctl_functions
  local legacy normalized legacy_fingerprint normalized_fingerprint first second
  legacy='[{"name":"old","command":"/bin/sh","args":[],"env":{},"env_vars":[],"inherited_env":{},"shared_process":false}]'
  normalized='[{"name":"old","transport":"stdio","command":"/bin/sh","args":[],"env":{},"env_vars":[],"inherited_env":{},"shared_process":false}]'
  MCP_CONFIG_JSON="$legacy"; legacy_fingerprint="$(mcp_config_fingerprint)"
  MCP_CONFIG_JSON="$normalized"; normalized_fingerprint="$(mcp_config_fingerprint)"
  [ "$legacy_fingerprint" = "$normalized_fingerprint" ] || fail "Explicit stdio transport changed the Phase 3 fingerprint"
  MCP_CONFIG_JSON='[{"name":"web","transport":"http","url":"https://example.test/mcp","resolved_headers":{"authorization":"Bearer first-secret"}}]'; first="$(mcp_config_fingerprint)"
  MCP_CONFIG_JSON='[{"name":"web","transport":"http","url":"https://example.test/mcp","resolved_headers":{"authorization":"Bearer second-secret"}}]'; second="$(mcp_config_fingerprint)"
  [ "$first" != "$second" ] || fail "HTTP credential rotation did not change the relay fingerprint"
  case "$first$second" in *first-secret*|*second-secret*) fail "HTTP fingerprint exposed a credential value" ;; esac
}

test_mcp_conflicting_active_relay_explains_how_to_reconfigure() (
  begin_test "managed MCP conflict identifies the active relay and stop command"
  load_agentctl_functions
  local root metadata
  root="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-mcp-conflict.XXXXXX")"; register_dir_cleanup "$root"
  metadata="$root/mcp-unit.process.json"
  printf '%s\n' '{"fingerprint":"active-definitions","pid":123,"nonce":"unit-nonce","socket":"/tmp/unit.sock"}' >"$metadata"
  chmod 600 "$metadata"
  CLI_NAME=agentctl

  mcp_runtime_dir() { printf '%s\n' "$root"; }
  mcp_identity_hash() { printf '%s\n' unit; }
  mcp_socket_path() { printf '%s\n' /tmp/unit.sock; }
  mcp_prepare_private_dir() { :; }
  mcp_resolve_config_credentials() { :; }
  mcp_lock_acquire() { :; }
  mcp_lock_release() { :; }
  mcp_lease_count() { :; }
  mcp_config_fingerprint() { printf '%s\n' requested-definitions; }
  mcp_validate_private_file() { :; }
  mcp_paths_equal() { return 0; }
  curl() { printf '%s\n' '{"ok":true,"nonce":"unit-nonce","pid":123}'; }
  mcp_start_relay() { fail "Conflict must not replace the active relay"; }
  attempt_conflict() ( mcp_acquire_relay agent-unit )

  run_capture attempt_conflict
  assert_status 1
  assert_contains "Managed MCP relay is already running with different definitions for container agent-unit"
  assert_contains "stop the container and its relay before changing definitions"
  assert_contains "agentctl stop --name agent-unit"
)

test_mcp_definition_commands_manage_stopped_registry_without_starting_container() {
  begin_test "managed MCP add and remove update a stopped container registry"
  load_agentctl_functions
  local root test_registry definition orphan_log
  root="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-mcp-definitions.XXXXXX")"; register_dir_cleanup "$root"
  test_registry="$root/agent-unit.json"
  printf '%s\n' '{"schema_version":2,"container":"agent-unit","port":47123,"servers":[]}' >"$test_registry"; chmod 600 "$test_registry"
  definition="$(jq -cn --arg command "$(command -v sh)" '{name:"shell",command:$command,args:["-c","exit 0"],env_vars:[]}')"
  mcp_registry_dir() { printf '%s\n' "$root"; }
  mcp_registry_path() { printf '%s\n' "$test_registry"; }
  container_exists() { return 0; }
  container_has_mcp_wiring() { return 0; }
  container_running() { return 1; }
  remote_control_lock_acquire() { :; }
  remote_control_lock_release() { :; }
  mcp_lock_acquire() { :; }
  mcp_lock_release() { :; }
  mcp_require_no_active_leases() { :; }
  mcp_stop_managed() { fail "Stopped definition mutation must not stop a relay"; }
  mcp_start_from_registry() { fail "Stopped definition mutation must not start a relay"; }
  mcp_configure_guest() { fail "Stopped definition mutation must not start the guest proxy"; }
  sync_codex_managed_mcp_from_registry() { fail "Stopped definition mutation must defer Codex synchronization"; }
  attempt_add() ( mcp_definition_mutate add agent-unit "$1" )
  attempt_remove() ( mcp_definition_mutate remove agent-unit "$1" )

  run_capture attempt_add "$definition"
  assert_status 0; assert_contains "Added managed MCP definition(s)"
  jq -e '.servers | length==1 and .[0].name=="shell"' "$test_registry" >/dev/null || fail "MCP add did not persist the definition"

  run_capture attempt_add "$definition"
  assert_status 0; assert_contains "already configured"
  jq -e '.servers | length==1' "$test_registry" >/dev/null || fail "Idempotent MCP add duplicated the definition"

  mcp_require_no_active_leases() { die "Cannot change managed MCP definitions while 1 managed MCP lease is active"; }
  run_capture attempt_remove shell
  assert_status 1; assert_contains "managed MCP lease is active"
  jq -e '.servers | length==1' "$test_registry" >/dev/null || fail "Active-lease rejection changed the registry"
  mcp_require_no_active_leases() { :; }

  local changed_definition
  changed_definition="$(jq -cn --arg command "$(command -v sh)" '{name:"shell",command:$command,args:["-c","echo changed"],env_vars:[]}')"
  run_capture attempt_add "$changed_definition"
  assert_status 1; assert_contains "remove it before adding the replacement"
  jq -e '.servers[0].args==["-c","exit 0"]' "$test_registry" >/dev/null || fail "Rejected MCP replacement changed the registry"

  run_capture attempt_remove shell
  assert_status 0; assert_contains "Removed managed MCP definition shell"
  jq -e '.servers==[]' "$test_registry" >/dev/null || fail "Removing the final definition did not preserve an empty registry"

  orphan_log="$root/orphan-log"; mkdir -p "$root/runtime"
  printf '%s\n' '{}' >"$root/runtime/mcp-unit.process.json"
  mcp_runtime_dir() { printf '%s\n' "$root/runtime"; }
  mcp_identity_hash() { printf '%s\n' unit; }
  mcp_socket_path() { printf '%s\n' "$root/runtime/mcp-unit.sock"; }
  mcp_stop_managed() { printf '%s\n' stop-orphan >>"$orphan_log"; rm -f "$root/runtime/mcp-unit.process.json"; }
  run_capture attempt_add "$definition"
  assert_status 0
  [ "$(cat "$orphan_log")" = stop-orphan ] || fail "Stopped-container mutation did not clean its owned orphan relay"
  jq -e '[.servers[].name]==["shell"]' "$test_registry" >/dev/null || fail "Stopped-container orphan cleanup lost the registry mutation"
}

test_mcp_definition_command_dispatches_container_scoped_actions() {
  begin_test "managed MCP command dispatches add remove and list with container selection"
  load_agentctl_functions
  local calls=""
  require_container() { :; }
  require_jq() { :; }
  default_name() { printf '%s\n' agent-default; }
  mcp_definition_mutate() { calls="${calls}$1:$2:$3"$'\n'; }
  mcp_definition_list() { calls="${calls}list:$1"$'\n'; }

  mcp_cmd add --name agent-explicit definition-json
  mcp_cmd remove old-route
  mcp_cmd list
  [ "$calls" = $'add:agent-explicit:definition-json\nremove:agent-default:old-route\nlist:agent-default\n' ] \
    || fail "Unexpected MCP command dispatch: $calls"
}

test_mcp_definition_commands_reject_transient_values_and_redact_list() {
  begin_test "managed MCP list shows commands and references while redacting secret values"
  load_agentctl_functions
  local root test_registry
  root="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-mcp-list.XXXXXX")"; register_dir_cleanup "$root"
  test_registry="$root/agent-unit.json"
  printf '%s\n' '{"schema_version":2,"container":"agent-unit","port":47123,"servers":[{"name":"shell","transport":"stdio","command":"/usr/local/bin/custom-mcp","args":["serve","--debug"],"env_vars":["MCP_PROFILE"]},{"name":"web","transport":"http","url":"https://example.test/private/path?token=query-secret","bearer_token_keychain":"web-token","header_env_vars":{"x-tenant":"MCP_TENANT"}}]}' >"$test_registry"; chmod 600 "$test_registry"
  mcp_registry_path() { printf '%s\n' "$test_registry"; }
  container_exists() { return 0; }
  container_has_mcp_wiring() { return 0; }
  mcp_keychain_exists() { return 0; }
  local MCP_PROFILE=dev
  export MCP_PROFILE

  run_capture mcp_definition_list agent-unit
  assert_status 0; assert_contains "shell"; assert_contains "'/usr/local/bin/custom-mcp' 'serve' '--debug'"
  assert_contains "Idle timeout         360000ms"
  assert_contains "Maximum duration     3600000ms"
  assert_contains "MCP_PROFILE (set)"; assert_contains "https://example.test"; assert_contains "Keychain web-token (present)"
  assert_contains "x-tenant <- environment MCP_TENANT (missing)"
  assert_not_contains "token=query-secret"

  run_capture mcp_definition_list agent-unit shell
  assert_status 0; assert_contains "custom-mcp"; assert_not_contains "web-token"
  attempt_list() ( mcp_definition_list "$@" )
  run_capture attempt_list agent-unit missing
  assert_status 1; assert_contains "Managed MCP server not found"

  attempt_reject_transient() ( mcp_definition_reject_transient_values "$1" )
  run_capture attempt_reject_transient '[{"name":"shell","transport":"stdio","env":{"TOKEN":"secret"}}]'
  assert_status 1; assert_contains "cannot contain literal env values"; assert_not_contains "secret"
  run_capture attempt_reject_transient '[{"name":"web","transport":"http","headers":{"authorization":"secret"}}]'
  assert_status 1; assert_contains "cannot contain literal HTTP headers"; assert_not_contains "secret"
}

test_mcp_status_reports_safe_recent_events_without_affecting_health() {
  begin_test "managed MCP status reports safe recent events and log paths"
  load_agentctl_functions
  local root relay_log guest_log
  root="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-mcp-status.XXXXXX")"; register_dir_cleanup "$root"
  relay_log="$root/mcp-unit.log"; guest_log="$root/guest-unit.log"
  MCP_TEST_RELAY_LOG="$relay_log"; MCP_TEST_GUEST_LOG="$guest_log"
  printf '%s\n' \
    '2026-09-16T12:00:00.000Z [agentctl-mcp-event] {"level":"error","event":"stdio_response_timeout","server":"custom","method":"unsafe\n\u001b[31mforged","timeout_kind":"idle","timeout_ms":30000,"timeout_source":"definition","idle_timeout_ms":30000,"max_timeout_ms":3600000,"progress_updates":2}' \
    '2026-09-16T12:00:01.000Z [agentctl-mcp-stderr] {"server":"custom","pid":12,"message":"raw-secret-diagnostic","truncated":false}' >"$relay_log.1"
  printf '%s\n' \
    '2026-09-16T12:00:02.000Z [agentctl-mcp-event] {"level":"error","event":"stdio_request_failed","server":"one"}' \
    '2026-09-16T12:00:02.100Z [agentctl-mcp-event] {"level":"error","event":"stdio_request_failed","server":"two"}' \
    '2026-09-16T12:00:02.200Z [agentctl-mcp-event] {"level":"error","event":"stdio_request_failed","server":"three"}' \
    '2026-09-16T12:00:02.300Z [agentctl-mcp-event] {"level":"error","event":"stdio_request_failed","server":"four"}' \
    '2026-09-16T12:00:02.400Z [agentctl-mcp-event] {"level":"error","event":"stdio_request_failed","server":"five"}' \
    '2026-09-16T12:00:02.500Z [agentctl-mcp-event] {"level":"error","event":"http_response","server":"web","status":401,"body":"must-not-print"}' \
    '2026-09-16T12:00:02.600Z [agentctl-mcp-event] {"level":"error","event":"stdio_server_exited","server":"custom","code":null,"signal":"SIGABRT","reason":"relay_shutdown"}' >"$relay_log"
  printf '%s\n' \
    '2026-09-16T12:00:03.000Z [agentctl-mcp-event] {"level":"error","event":"guest_upstream_unavailable","code":"ECONNREFUSED","message":"private-detail"}' >"$guest_log"
  chmod 600 "$relay_log" "$relay_log.1" "$guest_log"
  mcp_definition_target_prepare() { MCP_PORT=47123; MCP_CONFIG_JSON='[]'; }
  mcp_relay_log_path() { printf '%s\n' "$MCP_TEST_RELAY_LOG"; }
  mcp_guest_log_path() { printf '%s\n' "$MCP_TEST_GUEST_LOG"; }
  doctor_mcp_status() { printf '%s\n' 'host relay healthy' 'guest loopback proxy healthy'; return 0; }

  run_capture mcp_status agent-unit
  assert_status 0
  assert_contains "host relay healthy"; assert_contains "$relay_log"; assert_contains "$relay_log.1"
  assert_contains "Latest request timeout"
  assert_contains "server response idle timed out after 30000ms (definition); maximum 3600000ms; 2 progress updates"
  assert_not_contains "forged"
  assert_contains "server exited (code unknown, signal SIGABRT) during relay_shutdown"
  assert_contains "HTTP upstream returned status 401"
  assert_contains "guest proxy could not reach host relay"
  assert_contains "server emitted stderr; see host relay log"
  assert_not_contains "raw-secret-diagnostic"; assert_not_contains "must-not-print"; assert_not_contains "private-detail"

  printf '%s\n' \
    '2026-09-16T12:00:04.000Z [agentctl-mcp-event] {"level":"error","event":"stdio_response_timeout","server":"custom","timeout_kind":"maximum","timeout_ms":3600000,"timeout_source":"default","idle_timeout_ms":30000,"max_timeout_ms":3600000,"progress_updates":12}' >>"$relay_log"
  run_capture mcp_status agent-unit
  assert_status 0
  assert_contains "server response exceeded maximum duration after 3600000ms (default); idle 30000ms; 12 progress updates"

  doctor_mcp_status() { printf '%s\n' 'host relay unhealthy'; return 1; }
  run_capture mcp_status agent-unit
  assert_status 1
  assert_contains "HTTP upstream returned status 401"
}

test_mcp_definition_commands_activate_running_registry_and_roll_back_failures() {
  begin_test "managed MCP definition changes activate live and roll back failed relay replacement"
  load_agentctl_functions
  local root test_registry lifecycle fail_guest definition
  root="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-mcp-live-definitions.XXXXXX")"; register_dir_cleanup "$root"
  test_registry="$root/agent-unit.json"; lifecycle="$root/lifecycle"; fail_guest="$root/fail-guest"
  printf '%s\n' '{"schema_version":2,"container":"agent-unit","port":47123,"servers":[{"name":"old","transport":"stdio","command":"/bin/sh","args":[],"env_vars":[],"shared_process":false}]}' >"$test_registry"; chmod 600 "$test_registry"
  definition="$(jq -cn --arg command "$(command -v sh)" '{name:"new",command:$command,args:[],env_vars:[]}')"
  mcp_registry_dir() { printf '%s\n' "$root"; }
  mcp_registry_path() { printf '%s\n' "$test_registry"; }
  container_exists() { return 0; }
  container_has_mcp_wiring() { return 0; }
  container_running() { return 0; }
  remote_control_lock_acquire() { printf '%s\n' remote-lock >>"$lifecycle"; }
  remote_control_lock_release() { printf '%s\n' remote-unlock >>"$lifecycle"; }
  mcp_lock_acquire() { printf '%s\n' mcp-lock >>"$lifecycle"; }
  mcp_lock_release() { printf '%s\n' mcp-unlock >>"$lifecycle"; }
  mcp_require_no_active_leases() { :; }
  mcp_stop_managed() { printf '%s\n' stop >>"$lifecycle"; }
  mcp_start_from_registry() { mcp_load_registry_config "$test_registry"; MCP_REQUESTED=1; printf '%s\n' start >>"$lifecycle"; }
  mcp_configure_guest() {
    printf '%s\n' guest >>"$lifecycle"
    if [ -e "$fail_guest" ]; then rm -f "$fail_guest"; die "simulated guest activation failure"; fi
  }
  sync_codex_managed_mcp_from_registry() { printf '%s\n' sync >>"$lifecycle"; }
  attempt_live_add() ( mcp_definition_mutate add agent-unit "$definition" )

  run_capture attempt_live_add
  assert_status 0
  [ "$(cat "$lifecycle")" = $'remote-lock\nmcp-lock\nstop\nstart\nguest\nsync\nmcp-unlock\nremote-unlock' ] \
    || fail "Unexpected live MCP activation and lock sequence: $(cat "$lifecycle")"
  jq -e '[.servers[].name]|sort==["new","old"]' "$test_registry" >/dev/null || fail "Live MCP add did not persist both definitions"

  printf '%s\n' '{"schema_version":2,"container":"agent-unit","port":47123,"servers":[{"name":"old","transport":"stdio","command":"/bin/sh","args":[],"env_vars":[],"shared_process":false}]}' >"$test_registry"
  : >"$lifecycle"
  sync_codex_managed_mcp_from_registry() { printf '%s\n' sync >>"$lifecycle"; return 1; }
  run_capture attempt_live_add
  assert_status 1; assert_contains "definitions changed, but Codex synchronization is incomplete"
  jq -e '[.servers[].name]|sort==["new","old"]' "$test_registry" >/dev/null \
    || fail "Codex synchronization failure rolled back an active host registry"

  printf '%s\n' '{"schema_version":2,"container":"agent-unit","port":47123,"servers":[{"name":"old","transport":"stdio","command":"/bin/sh","args":[],"env_vars":[],"shared_process":false}]}' >"$test_registry"
  : >"$lifecycle"; : >"$fail_guest"
  sync_codex_managed_mcp_from_registry() { printf '%s\n' sync >>"$lifecycle"; }
  run_capture attempt_live_add
  assert_status 1; assert_contains "Recovering the previous managed MCP state"
  jq -e '[.servers[].name]==["old"]' "$test_registry" >/dev/null || fail "Failed live MCP activation did not restore the old registry"
  [ "$(cat "$lifecycle")" = $'remote-lock\nmcp-lock\nstop\nstart\nguest\nstop\nstart\nguest\nmcp-unlock\nremote-unlock' ] \
    || fail "Unexpected MCP rollback sequence: $(cat "$lifecycle")"

  printf '%s\n' '{"schema_version":2,"container":"agent-unit","port":47123,"servers":[{"name":"old","transport":"stdio","command":"/bin/sh","args":[],"env_vars":[],"shared_process":false}]}' >"$test_registry"
  : >"$lifecycle"
  mcp_stop_managed() { printf '%s\n' stop >>"$lifecycle"; die "simulated partial relay stop failure"; }
  run_capture attempt_live_add
  assert_status 1; assert_contains "simulated partial relay stop failure"
  [ "$(cat "$lifecycle")" = $'remote-lock\nmcp-lock\nstop\nstart\nguest\nmcp-unlock\nremote-unlock' ] \
    || fail "Partial relay stop failure did not restore the previous relay under both locks: $(cat "$lifecycle")"
  jq -e '[.servers[].name]==["old"]' "$test_registry" >/dev/null || fail "Partial relay stop failure changed the registry"
}

test_mcp_keychain_slots_are_separate_from_runtime_auth() {
  begin_test "managed MCP credentials use dedicated Keychain slots"
  load_agentctl_functions
  [ "$(mcp_credential_service ui-helper-token)" = agentctl-mcp-credential-ui-helper-token ] || fail "Unexpected MCP Keychain service"
  [ "$(mcp_credential_account ui-helper-token)" = mcp-credential-ui-helper-token ] || fail "Unexpected MCP Keychain account"
  [ "$(runtime_keychain_service codex json_refresh_token)" = agentctl-codex-json_refresh_token-auth ] || fail "Runtime auth Keychain slot changed"
}

test_mcp_credential_commands_use_keychain_without_printing_values() {
  begin_test "managed MCP credential commands use named Keychain slots without printing values"
  load_agentctl_functions
  local root fake_keychain calls values
  root="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-mcp-keychain.XXXXXX")"; register_dir_cleanup "$root"
  fake_keychain="$root/keychain"; calls="$root/calls"; values="$root/values"
  printf '%s\n' '#!/usr/bin/env bash' 'set -euo pipefail' 'printf "%s\t%s\t%s\n" "$KEYCHAIN_SERVICE_NAME" "$KEYCHAIN_ACCOUNT_NAME" "$1" >>"$MCP_TEST_CALLS"' 'case "$1" in write) cat >>"$MCP_TEST_VALUES" ;; read|read-raw) printf "${MCP_TEST_READ_VALUE:-stored-secret}" ;; verify) exit 0 ;; delete) : ;; esac' >"$fake_keychain"
  chmod +x "$fake_keychain"
  KEYCHAIN_SCRIPT="$fake_keychain"; export MCP_TEST_CALLS="$calls" MCP_TEST_VALUES="$values"
  mcp_registry_dir() { printf '%s\n' "$root/registry"; }
  run_capture mcp_cmd credential set ui-helper --stdin <<<"stored-secret"
  assert_status 0; assert_contains "Stored MCP credential: ui-helper"; assert_not_contains "stored-secret"
  [ "$(cat "$values")" = stored-secret ] || fail "Credential set did not send the exact value through stdin"
  grep -Fq $'agentctl-mcp-credential-ui-helper\tmcp-credential-ui-helper\twrite' "$calls" || fail "Credential set used the wrong Keychain slot"
  run_capture mcp_cmd credential status ui-helper
  assert_status 0; assert_contains "present"; assert_not_contains "stored-secret"
  run_capture mcp_cmd credential delete ui-helper
  assert_status 0; assert_contains "Deleted MCP credential: ui-helper"; assert_not_contains "stored-secret"
  MCP_TEST_READ_VALUE=abcdef12; export MCP_TEST_READ_VALUE
  [ "$(mcp_keychain_read ui-helper)" = abcdef12 ] || fail "Hex-only MCP credential was decoded or corrupted"
  MCP_TEST_READ_VALUE=abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789; export MCP_TEST_READ_VALUE
  [ "$(mcp_keychain_read ui-helper)" = "$MCP_TEST_READ_VALUE" ] || fail "64-character hex MCP credential was decoded or corrupted"
}

test_mcp_http_doctor_and_dry_run_redact_upstream_details() {
  begin_test "managed HTTP MCP doctor and dry-run output redact paths, queries, and values"
  load_agentctl_functions
  local root registry
  root="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-mcp-redaction.XXXXXX")"; register_dir_cleanup "$root"
  test_registry="$root/agent-unit.json"
  printf '%s\n' '{"schema_version":2,"container":"agent-unit","port":47123,"servers":[{"name":"web","transport":"http","url":"https://mcp.example.test/private/path?token=query-secret","header_keychain_credentials":{"authorization":"web-token"}}]}' >"$test_registry"; chmod 600 "$test_registry"
  mcp_registry_path() { printf '%s\n' "$test_registry"; }
  mcp_runtime_dir() { printf '%s\n' "$root/runtime"; }
  container_has_mcp_wiring() { return 0; }
  container_running() { return 1; }
  mcp_keychain_exists() { return 1; }
  run_capture doctor_mcp_status agent-unit
  assert_status 1
  assert_contains "route web: http; upstream https://mcp.example.test; upstream not probed"
  assert_contains "missing MCP Keychain credentials: web-token"
  assert_not_contains "private/path"; assert_not_contains "query-secret"
  MCP_CONFIG_JSON='[{"name":"web","transport":"http","url":"https://mcp.example.test/private/path?token=query-secret","resolved_headers":{"authorization":"value-secret"}}]'
  run_capture mcp_dry_run_summary
  assert_status 0; assert_contains "web:http:https://mcp.example.test"
  assert_not_contains "private/path"; assert_not_contains "query-secret"; assert_not_contains "value-secret"
}

test_mcp_http_resolution_marks_invalid_header_values_unavailable() {
  begin_test "managed HTTP MCP resolution rejects invalid environment and Keychain header values"
  load_agentctl_functions
  local BAD_MCP_HEADER=$'bad\nvalue' resolved
  export BAD_MCP_HEADER
  mcp_keychain_exists() { return 0; }
  mcp_keychain_read() { printf $'bad\rvalue'; }
  resolved="$(mcp_resolve_http_credentials '{"name":"web","transport":"http","url":"https://example.test/mcp","headers":{},"header_env_vars":{"x-env":"BAD_MCP_HEADER"},"header_keychain_credentials":{"x-key":"bad-keychain"},"bearer_token_env_var":null,"bearer_token_keychain":null}')"
  printf '%s' "$resolved" | jq -e '.invalid_env_vars==["BAD_MCP_HEADER"] and .invalid_credentials==["bad-keychain"] and (.resolved_headers|length)==0' >/dev/null \
    || fail "Invalid header values were not classified safely: $resolved"
}

test_doctor_temporarily_supervises_stopped_mcp_container() {
  begin_test "doctor temporarily supervises MCP while checking a stopped container"

  load_agentctl_functions
  local registry running=0 lifecycle=""
  registry="$(mktemp "${TMPDIR:-/tmp}/agentctl-mcp-registry.XXXXXX")"
  register_dir_cleanup "$registry"
  mcp_registry_path() { printf '%s\n' "$registry"; }
  require_container() { :; }
  default_name() { printf '%s\n' unit-test-container; }
  container_exists() { return 0; }
  container_running() { [ "$running" -eq 1 ]; }
  doctor_socket_mount_status() { printf '%s\n' 'no user-managed host Unix-socket mappings configured'; }
  doctor_published_socket_status() { printf '%s\n' 'no container-to-host published sockets configured'; }
  doctor_mcp_status() {
    if [ "$running" -eq 1 ]; then printf '%s\n' 'host relay healthy' 'guest loopback proxy healthy' 'guest-to-host MCP route healthy';
    else printf '%s\n' 'host relay inactive because the container is stopped'; fi
  }
  mcp_start_from_registry() { lifecycle="${lifecycle}relay-start\n"; }
  mcp_configure_guest() { lifecycle="${lifecycle}proxy-start\n"; }
  mcp_stop_managed() { lifecycle="${lifecycle}relay-stop\n"; }
  start_existing_container_safely() { running=1; lifecycle="${lifecycle}container-start\n"; }
  stop_existing_container_safely() { running=0; lifecycle="${lifecycle}container-stop\n"; }
  ensure_started_container_is_running() { return 0; }
  doctor_state_permissions() { return 0; }
  doctor_state_backup_readable() { return 0; }
  doctor_runtime_health() { return 0; }
  doctor_runtime_state_summary() { return 0; }
  doctor_ssh_status() { return 0; }

  run_capture doctor_cmd --name unit-test-container
  assert_status 0
  assert_contains "host relay inactive because the container is stopped"
  assert_contains "Doctor confirmed managed MCP health after temporarily starting unit-test-container"
  assert_not_contains "published-socket problem exists"
  [ "$lifecycle" = 'relay-start\ncontainer-start\nproxy-start\ncontainer-stop\nrelay-stop\n' ] \
    || fail "Unexpected MCP doctor lifecycle: $lifecycle"
}

test_host_doctor_reports_mcp_inventory_and_orphans() {
  begin_test "host doctor maps stopped MCP registries and reports orphan artifacts"

  load_agentctl_functions
  local root registry_path_dir runtime_path_dir logs_path_dir orphan
  root="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-mcp-doctor.XXXXXX")"; register_dir_cleanup "$root"
  registry_path_dir="$root/registry"; runtime_path_dir="$root/runtime"; logs_path_dir="$root/logs"
  mkdir -m 700 "$registry_path_dir" "$runtime_path_dir" "$logs_path_dir"
  printf '%s\n' '{"schema_version":1,"container":"agent-unit","port":47123,"servers":[{"name":"xcode","command":"/private/secret-command","args":["secret-argument"],"env":{"TOKEN":"secret-value"},"env_vars":[]}]}' >"$registry_path_dir/agent-unit.json"
  chmod 600 "$registry_path_dir/agent-unit.json"
  mcp_registry_dir() { printf '%s\n' "$registry_path_dir"; }
  mcp_runtime_dir() { printf '%s\n' "$runtime_path_dir"; }
  mcp_log_dir() { printf '%s\n' "$logs_path_dir"; }
  mcp_labeled_process_names() { :; }
  container_exists() { [ "$1" = agent-unit ]; }
  container_running() { return 1; }
  container_has_mcp_wiring() { return 0; }

  run_capture host_doctor_mcp_status
  assert_status 0
  assert_contains "Managed MCP relays"
  assert_contains "Container agent-unit"
  assert_contains "state                  stopped"
  assert_contains "definitions: xcode"
  assert_contains "host relay inactive because the container is stopped"
  assert_contains "active leases: 0"
  assert_contains "host relay log"
  assert_contains "$logs_path_dir/mcp-$(mcp_identity_hash agent-unit).log"
  assert_contains "guest proxy log"
  assert_contains "$logs_path_dir/guest-$(mcp_identity_hash agent-unit).log"
  assert_contains "$CLI_NAME mcp status --name agent-unit"
  assert_not_contains "secret-command"
  assert_not_contains "secret-argument"
  assert_not_contains "secret-value"

  orphan="$runtime_path_dir/mcp-deadbeef.sock"; : >"$orphan"; chmod 600 "$orphan"
  run_capture host_doctor_mcp_status
  assert_status 1
  assert_contains "unassociated managed MCP artifact: $orphan"
  [ -e "$orphan" ] || fail "Host doctor unexpectedly removed an orphan MCP artifact"
}

test_host_doctor_reports_managed_ollama_listeners() {
  begin_test "host doctor reports managed Ollama listener health"

  load_agentctl_functions

  local root doctor_ollama_runtime metadata
  root="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-ollama-doctor.XXXXXX")"
  register_dir_cleanup "$root"
  doctor_ollama_runtime="$root/runtime"
  mkdir -m 700 "$doctor_ollama_runtime"
  mcp_runtime_dir() { printf '%s\n' "$doctor_ollama_runtime"; }
  metadata="$(ollama_listener_metadata_path 192.168.64.1)"
  printf '%s\n' '{"schema_version":1,"gateway":"192.168.64.1","base_url":"http://192.168.64.1:11434","pid":123,"process_token":"token","process_marker":"agentctl-ollama-1-1-1","log_path":"/tmp/ollama.log"}' >"$metadata"
  chmod 600 "$metadata"
  ollama_listener_process_owned() { return 0; }
  ollama_listener_healthy() { return 0; }

  run_capture host_doctor_ollama_status
  assert_status 0
  assert_contains "Managed Ollama listeners"
  assert_contains "192.168.64.1             healthy; PID 123"

  ollama_listener_healthy() { return 1; }
  run_capture host_doctor_ollama_status
  assert_status 1
  assert_contains "unhealthy; run: $CLI_NAME ollama stop --gateway 192.168.64.1"

  ollama_listener_process_owned() { return 1; }
  run_capture host_doctor_ollama_status
  assert_status 1
  assert_contains "stale ownership record; run: $CLI_NAME ollama status"
  [ -f "$metadata" ] || fail "Host doctor must not remove stale listener metadata"

  ollama_listener_process_owned() { return 0; }

  ollama_listener_healthy() { fail "Did not expect health probe without curl"; }
  command() {
    if [ "$1" = -v ] && [ "$2" = curl ]; then return 1; fi
    builtin command "$@"
  }
  run_capture host_doctor_ollama_status
  assert_status 1
  assert_contains "health check unavailable: curl is missing"
  [ -f "$metadata" ] || fail "Host doctor must not remove listener metadata"
  unset -f command

  printf '%s\n' '{"schema_version":1,"gateway":"192.168.64.1"}' >"$metadata"
  chmod 600 "$metadata"
  run_capture host_doctor_ollama_status
  assert_status 1
  assert_contains "invalid metadata:"
  [ -f "$metadata" ] || fail "Host doctor must not remove invalid listener metadata"
}

test_host_doctor_ollama_reports_no_configured_listeners() {
  begin_test "host doctor reports when no managed Ollama listeners exist"

  load_agentctl_functions
  local root absent_runtime
  root="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-ollama-doctor-empty.XXXXXX")"
  register_dir_cleanup "$root"
  absent_runtime="$root/missing-runtime"
  mcp_runtime_dir() { printf '%s\n' "$absent_runtime"; }

  run_capture host_doctor_ollama_status
  assert_status 0
  assert_contains "Managed Ollama listeners"
  assert_contains "state                    none configured"
}

test_doctor_highlights_relay_left_by_external_container_stop() {
  begin_test "doctor highlights managed MCP relay state left by an external container stop"

  load_agentctl_functions
  local test_root test_registry test_metadata
  test_root="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-mcp-external-stop.XXXXXX")"
  register_dir_cleanup "$test_root"
  test_registry="$test_root/agent-unit.json"
  test_metadata="$test_root/mcp-unit.process.json"
  printf '%s\n' '{"schema_version":1,"container":"agent-unit","port":47123,"servers":[{"name":"xcode","command":"/usr/bin/xcrun","args":["mcpbridge"],"env_vars":[]}]}' >"$test_registry"
  : >"$test_metadata"
  chmod 600 "$test_registry" "$test_metadata"
  mcp_registry_path() { printf '%s\n' "$test_registry"; }
  mcp_runtime_dir() { printf '%s\n' "$test_root"; }
  mcp_identity_hash() { printf '%s\n' unit; }
  mcp_socket_path() { printf '%s\n' "$test_root/mcp-unit.sock"; }
  container_has_mcp_wiring() { return 0; }
  container_running() { return 1; }

  run_capture doctor_mcp_status agent-unit
  assert_status 1
  assert_contains "WARNING: managed host relay is still running although the container is stopped"
  assert_contains "Suggested action:"
  assert_contains "stop --name agent-unit"
}

test_doctor_reports_container_startup_problem() {
  begin_test "doctor reports containers that do not stay running"

  load_agentctl_functions
  stub_doctor_transport_checks

  require_container() { return 0; }
  default_name() { printf 'unit-test-container\n'; }
  container_exists() { [ "$1" = "unit-test-container" ]; }
  container_running() { return 1; }

  CONTAINER_CMD=container
  container() {
    case "$1" in
      start) : ;;
      logs) printf '%s\n' 'setpriv: apply bounding set: Operation not permitted' ;;
      *) fail "Unexpected container invocation: $*" ;;
    esac
  }

  run_capture doctor_cmd --name unit-test-container
  assert_status 1
  assert_contains "Warning: Container unit-test-container did not stay running after start during doctor."
  assert_contains "setpriv: apply bounding set: Operation not permitted"
  assert_contains "Doctor found a container startup problem in unit-test-container."
}

test_doctor_state_backup_readability_runs_real_export() {
  begin_test "doctor verifies state readability with the real export command"

  load_agentctl_functions

  container_supports_state_contract() { return 0; }
  CONTAINER_CMD=container
  container() {
    printf '%s\n' "tar: can't open '.codex/ollama-launch.config.toml': Permission denied" >&2
    return 1
  }

  run_capture doctor_state_backup_readable unit-test-container
  assert_status 1
  assert_contains "state export is not readable by coder"
  assert_contains ".codex/ollama-launch.config.toml"
}

test_doctor_state_permission_script_attaches_stdin() {
  begin_test "doctor attaches stdin when running the state permission script"

  load_agentctl_functions

  local exec_args_file
  local script_input_file

  exec_args_file="$(mktemp "${TMPDIR:-/tmp}/agentctl-exec-args.XXXXXX")"
  script_input_file="$(mktemp "${TMPDIR:-/tmp}/agentctl-script-input.XXXXXX")"
  register_dir_cleanup "$exec_args_file"
  register_dir_cleanup "$script_input_file"

  CONTAINER_CMD=container
  container() {
    printf '%s\n' "$*" >"$exec_args_file"
    cat >"$script_input_file"
  }

  run_capture doctor_state_permissions unit-test-container 1
  assert_status 0
  grep -Fq -- 'exec -i -u 0 unit-test-container sh -s 1' "$exec_args_file" \
    || fail "Expected doctor permission repair to attach stdin, got: $(cat "$exec_args_file")"
  grep -Fq 'home="/home/coder"' "$script_input_file" \
    || fail "Expected doctor permission repair script on stdin"
}

test_doctor_fix_repairs_state_permission_problems() {
  begin_test "doctor --fix repairs user-state permission problems"

  load_agentctl_functions
  stub_doctor_transport_checks

  require_container() { return 0; }
  default_name() { printf 'unit-test-container\n'; }
  container_exists() { [ "$1" = "unit-test-container" ]; }
  container_running() { return 0; }
  doctor_state_permissions() {
    [ "$1" = "unit-test-container" ] || fail "Unexpected doctor target: $1"
    [ "$2" = "1" ] || fail "Expected fix mode, got: $2"
    printf '%s\n' '.codex/config.toml'
    return 1
  }
  doctor_runtime_health() { return 0; }
  doctor_runtime_state_summary() { return 0; }

  CONTAINER_CMD=container
  container() {
    fail "Did not expect container lifecycle changes for a running container: $*"
  }

  run_capture doctor_cmd --name unit-test-container --fix
  assert_status 0
  assert_contains "Doctor repaired user-state ownership/readability problems in unit-test-container:"
  assert_contains "  - .codex/config.toml"
}

test_doctor_reports_runtime_health_problems() {
  begin_test "doctor reports runtime health problems"

  load_agentctl_functions
  stub_doctor_transport_checks

  require_container() { return 0; }
  default_name() { printf 'unit-test-container\n'; }
  container_exists() { [ "$1" = "unit-test-container" ]; }
  container_running() { return 0; }
  doctor_state_permissions() { return 0; }
  doctor_runtime_state_summary() { return 0; }
  doctor_runtime_health() {
    [ "$1" = "unit-test-container" ] || fail "Unexpected doctor target: $1"
    [ "$2" = "0" ] || fail "Did not expect fix mode: $2"
    printf '%s\n' 'preferred runtime not installed: codex'
    printf '%s\n' 'codex config missing model provider: myollama'
    printf '%s\n' 'codex AGENTS.md missing'
    return 1
  }

  CONTAINER_CMD=container
  container() {
    fail "Did not expect container lifecycle changes for a running container: $*"
  }

  run_capture doctor_cmd --name unit-test-container
  assert_status 1
  assert_contains "Doctor found no user-state ownership/readability problems in unit-test-container"
  assert_contains "Doctor found runtime health problems in unit-test-container:"
  assert_contains "  - preferred runtime not installed: codex"
  assert_contains "  - codex config missing model provider: myollama"
  assert_contains "  - codex AGENTS.md missing"
  assert_contains "doctor --name unit-test-container --fix"
}

test_doctor_fix_repairs_runtime_health_problems() {
  begin_test "doctor --fix repairs runtime health problems"

  load_agentctl_functions
  stub_doctor_transport_checks

  require_container() { return 0; }
  default_name() { printf 'unit-test-container\n'; }
  container_exists() { [ "$1" = "unit-test-container" ]; }
  container_running() { return 0; }
  doctor_state_permissions() { return 0; }
  doctor_runtime_state_summary() { return 0; }
  doctor_runtime_health() {
    [ "$1" = "unit-test-container" ] || fail "Unexpected doctor target: $1"
    [ "$2" = "1" ] || fail "Expected fix mode, got: $2"
    printf '%s\n' 'codex config missing model provider: myollama'
    printf '%s\n' 'codex AGENTS.md missing'
    return 1
  }

  CONTAINER_CMD=container
  container() {
    fail "Did not expect container lifecycle changes for a running container: $*"
  }

  run_capture doctor_cmd --name unit-test-container --fix
  assert_status 0
  assert_contains "Doctor found no user-state ownership/readability problems in unit-test-container"
  assert_contains "Doctor repaired runtime health problems in unit-test-container:"
  assert_contains "  - codex config missing model provider: myollama"
  assert_contains "  - codex AGENTS.md missing"
}

test_doctor_runtime_health_detects_codex_config_and_agents_problems() {
  begin_test "doctor runtime health detects Codex config and AGENTS problems"

  load_agentctl_functions

  run_agent_sh_in_container() {
    case "$2 $3" in
      "runtime list") printf '%s\n' codex ;;
      "preferred get") printf '%s\n' codex ;;
      "runtime info")
        [ "$4" = "codex" ] || fail "Unexpected runtime info target: $4"
        printf '%s\n' '{"id":"codex","command":"codex","installed":true,"capabilities":{"install":true}}'
        ;;
      *) fail "Unexpected agent.sh invocation: $*" ;;
    esac
  }
  doctor_runtime_command_available() { return 0; }
  doctor_codex_config_has_myollama() { return 1; }
  codex_agents_state() { printf '%s\n' missing; }

  run_capture doctor_runtime_health unit-test-container 0
  assert_status 1
  assert_contains "codex config missing model provider: myollama"
  assert_contains "codex AGENTS.md missing"
}

test_doctor_runtime_health_fix_reinstalls_runtime_and_restores_agents() {
  begin_test "doctor runtime health --fix reinstalls missing runtime and restores AGENTS"

  load_agentctl_functions

  local installed_runtime=""
  local reset_runtime=""
  local fixed_agents=0

  run_agent_sh_in_container() {
    case "$2 $3" in
      "runtime list") printf '%s\n' codex ;;
      "preferred get") printf '%s\n' codex ;;
      "runtime info")
        [ "$4" = "codex" ] || fail "Unexpected runtime info target: $4"
        printf '%s\n' '{"id":"codex","command":"codex","installed":false,"capabilities":{"install":true}}'
        ;;
      *) fail "Unexpected agent.sh invocation: $*" ;;
    esac
  }
  doctor_runtime_command_available() { return 1; }
  doctor_codex_config_has_myollama() { return 1; }
  codex_agents_state() { printf '%s\n' missing; }
  install_runtime_in_container() {
    installed_runtime="$2:$3"
    return 0
  }
  reset_runtime_config_in_container() {
    reset_runtime="$2"
    return 0
  }
  doctor_fix_missing_codex_agents() {
    fixed_agents=1
    return 0
  }

  run_capture doctor_runtime_health unit-test-container 1
  assert_status 1
  assert_contains "preferred runtime not installed: codex"
  assert_contains "runtime command unavailable: codex (codex)"
  assert_contains "codex config missing model provider: myollama"
  assert_contains "codex AGENTS.md missing"
  [ "$installed_runtime" = "codex:1" ] || fail "Expected Codex reinstall with skip preferred, got: $installed_runtime"
  [ "$reset_runtime" = "codex" ] || fail "Expected Codex reset-config, got: $reset_runtime"
  [ "$fixed_agents" -eq 1 ] || fail "Expected missing AGENTS.md to be restored"
}

test_doctor_reports_runtime_state_summary() {
  begin_test "doctor reports runtime state summary"

  load_agentctl_functions
  stub_doctor_transport_checks

  require_container() { return 0; }
  default_name() { printf 'unit-test-container\n'; }
  container_exists() { [ "$1" = "unit-test-container" ]; }
  container_running() { return 0; }
  doctor_state_permissions() { return 0; }
  doctor_runtime_health() { return 0; }
  doctor_runtime_state_summary() {
    printf '%s\n' 'Codex state: history lines 12, session files 3, session index lines 2'
    printf '%s\n' 'Claude state: credentials files 1, settings files 1, home state files 1, project files 4'
  }

  CONTAINER_CMD=container
  container() {
    fail "Did not expect container lifecycle changes for a running container: $*"
  }

  run_capture doctor_cmd --name unit-test-container
  assert_status 0
  assert_contains "Doctor runtime state summary in unit-test-container:"
  assert_contains "  - Codex state: history lines 12, session files 3, session index lines 2"
  assert_contains "  - Claude state: credentials files 1, settings files 1, home state files 1, project files 4"
}

test_container_state_permission_script_repairs_unreadable_state() {
  begin_test "container state permission script repairs unreadable user state"

  load_agentctl_functions

  local temp_home
  local script_file

  temp_home="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-doctor-home.XXXXXX")"
  register_dir_cleanup "$temp_home"
  script_file="$temp_home/doctor.sh"
  mkdir -p "$temp_home/.codex"
  printf 'config\n' >"$temp_home/.codex/config.toml"
  chmod 000 "$temp_home/.codex/config.toml"

  container_state_permission_script | sed "s#home=\"/home/coder\"#home=\"$temp_home\"#" >"$script_file"

  run_capture sh "$script_file" 0
  assert_status 0
  assert_contains ".codex/config.toml"
  [ ! -r "$temp_home/.codex/config.toml" ] || fail "Expected config.toml to remain unreadable without --fix"

  run_capture sh "$script_file" 1
  assert_status 0
  assert_contains ".codex/config.toml"
  [ -r "$temp_home/.codex/config.toml" ] || fail "Expected config.toml to become readable after fix"
}

test_refresh_container_file_streams_source_via_stdin() {
  begin_test "refresh_container_file uses interactive exec for stdin streaming"

  load_agentctl_functions

  local source_file
  local exec_log=""

  source_file="$(mktemp "${TMPDIR:-/tmp}/agentctl-refresh-file.XXXXXX")"
  register_dir_cleanup "$source_file"
  printf 'hello-refresh\n' >"$source_file"

  CONTAINER_CMD=container
  container() {
    case "$1" in
      copy)
        [ "${2:-}" = "--help" ] && return 1
        fail "Unexpected container copy invocation: $*"
        ;;
      exec)
        shift
        exec_log="${exec_log}$(printf '%s\n' "$*")"
        if printf '%s\n' "$*" | grep -Fq 'candidate="$target.agentctl-stage.$$"'; then
          printf '/usr/local/bin/agent.sh.agentctl-stage.test\n'
        fi
        if [ "${1:-}" = "-i" ]; then
          cat >/dev/null || true
        fi
        ;;
      *)
        fail "Unexpected container invocation: $*"
        ;;
    esac
  }

  refresh_container_file unit-test-container "$source_file" /usr/local/bin/agent.sh root:root 755
  printf '%s\n' "$exec_log" | grep -Fq -- '-i -u 0 unit-test-container sh -c cat > "$1" sh /usr/local/bin/agent.sh.agentctl-stage.test' || fail "Expected refresh_container_file to use exec -i for stdin streaming, got: $exec_log"
}

test_refresh_container_tree_suppresses_host_xattrs() {
  begin_test "refresh_container_tree suppresses host extended attributes"

  load_agentctl_functions

  local temp_dir
  local source_dir
  local tar_log
  temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-refresh-tree.XXXXXX")"
  register_dir_cleanup "$temp_dir"
  source_dir="$temp_dir/source"
  tar_log="$temp_dir/tar.log"
  mkdir -p "$source_dir"
  printf 'data\n' >"$source_dir/file.txt"

  CONTAINER_CMD=container
  container() {
    case "$1" in
      copy)
        [ "${2:-}" = "--help" ] && return 1
        fail "Unexpected container copy invocation: $*"
        ;;
      exec)
        if printf '%s\n' "$*" | grep -Fq 'tar -xf -'; then
          [ "${2:-}" = -i ] || fail "Expected interactive exec for the archive input"
          cat >"$temp_dir/received-stream"
        fi
        if printf '%s\n' "$*" | grep -Fq 'candidate="$target.agentctl-stage.$$"'; then
          printf '/etc/agentctl/runtimes.agentctl-stage.test\n'
        fi
        return 0
        ;;
      *)
        fail "Unexpected container invocation: $*"
        ;;
    esac
  }
  tar() {
    printf 'COPYFILE_DISABLE=%s args=%s\n' "${COPYFILE_DISABLE:-}" "$*" >>"$tar_log"
    case "$*" in
      "--no-xattrs -cf /dev/null -T /dev/null")
        return 0
        ;;
      "--no-xattrs -C $source_dir -cf - .")
        printf 'tar-stream'
        return 0
        ;;
      *)
        fail "Unexpected tar invocation: $*"
        ;;
    esac
  }

  run_capture refresh_container_tree unit-test-container "$source_dir" /etc/agentctl/runtimes root:root 644 755
  unset -f tar
  assert_status 0
  [ "$(cat "$temp_dir/received-stream")" = tar-stream ] || fail "Expected the guest to consume the archive stream"
  grep -Fq 'COPYFILE_DISABLE=1 args=--no-xattrs -C '"$source_dir"' -cf - .' "$tar_log" || fail "Expected refresh tar stream to disable xattrs, got: $(cat "$tar_log")"
}

test_refresh_container_streaming_bypasses_broken_copy() {
  begin_test "refresh streams exact content despite a silently broken copy backend"

  load_agentctl_functions

  local temp_dir
  local source_file
  local source_tree
  local target_file
  local target_tree
  local copy_help_calls=0
  local copy_calls=0
  local interactive_log
  local current_owner
  refresh_test_mode() {
    case "$(uname -s)" in
      Darwin|FreeBSD) stat -f %Lp "$1" ;;
      *) stat -c %a "$1" ;;
    esac
  }
  temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/agentctl refresh ünicode.XXXXXX")"
  register_dir_cleanup "$temp_dir"
  interactive_log="$temp_dir/interactive.log"
  source_file="$temp_dir/source file ü.txt"
  source_tree="$temp_dir/source tree ü"
  target_file="$temp_dir/guest/managed file"
  target_tree="$temp_dir/guest/managed tree"
  current_owner="$(id -u):$(id -g)"
  mkdir -p "$source_tree/sub" "$target_tree"
  printf 'new file\000binary\377\n' >"$source_file"
  printf 'tree data\n' >"$source_tree/sub/file.txt"
  ln -s sub/file.txt "$source_tree/link"
  printf 'old file\n' >"$target_file"
  printf 'stale\n' >"$target_tree/stale.txt"

  CONTAINER_CMD=container
  container() {
    case "$1" in
      copy)
        if [ "${2:-}" = "--help" ]; then
          copy_help_calls=$((copy_help_calls + 1))
          return 0
        fi
        copy_calls=$((copy_calls + 1))
        # Model the upstream bug: report success without delivering anything.
        return 0
        ;;
      exec)
        shift
        if [ "${1:-}" = "-i" ]; then
          printf 'interactive\n' >>"$interactive_log"
          shift
        fi
        [ "${1:-}" = "-u" ] && shift 2
        shift
        "$@"
        ;;
      *)
        fail "Unexpected container invocation: $*"
        ;;
    esac
  }

  run_capture refresh_container_file unit-test-container "$source_file" "$target_file" "$current_owner" 600
  assert_status 0
  [ -z "$RUN_OUTPUT" ] || fail "Expected managed streaming transfer to produce no output, got: $RUN_OUTPUT"
  cmp "$source_file" "$target_file" || fail "Expected exact streamed file content"
  [ "$(refresh_test_mode "$target_file")" = "600" ] || fail "Expected copied file mode 600"

  run_capture refresh_container_tree unit-test-container "$source_tree" "$target_tree" "$current_owner" 640 750
  assert_status 0
  cmp "$source_tree/sub/file.txt" "$target_tree/sub/file.txt" || fail "Expected exact streamed tree content"
  [ ! -e "$target_tree/stale.txt" ] || fail "Expected stale managed tree content to be removed"
  [ -L "$target_tree/link" ] || fail "Expected copied tree symlink to be preserved"
  [ "$(readlink "$target_tree/link")" = "sub/file.txt" ] || fail "Expected symlink target to be preserved"
  [ "$(refresh_test_mode "$target_tree/sub")" = "750" ] || fail "Expected copied directory mode 750"
  [ "$(refresh_test_mode "$target_tree/sub/file.txt")" = "640" ] || fail "Expected copied tree file mode 640"
  [ "$copy_help_calls" -eq 0 ] || fail "Managed transfers must not probe the broken copy backend"
  [ "$copy_calls" -eq 0 ] || fail "Managed transfers must bypass the broken copy backend"
  [ "$(wc -l <"$interactive_log" | tr -d ' ')" -eq 2 ] || fail "Expected interactive streaming for both transfers"
  unset -f refresh_test_mode
}

test_refresh_container_colon_path_uses_streaming_fallback() {
  begin_test "refresh colon path bypasses supported copy backend"

  load_agentctl_functions

  local temp_dir
  local source_file
  local target_file
  local copy_calls=0
  local interactive_calls=0
  local current_owner
  temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-refresh-colon.XXXXXX")"
  register_dir_cleanup "$temp_dir"
  source_file="$temp_dir/source:colon.txt"
  target_file="$temp_dir/target.txt"
  current_owner="$(id -u):$(id -g)"
  printf 'colon fallback\n' >"$source_file"

  CONTAINER_CMD=container
  container() {
    case "$1" in
      copy)
        if [ "${2:-}" = "--help" ]; then
          return 0
        fi
        copy_calls=$((copy_calls + 1))
        return 1
        ;;
      exec)
        shift
        if [ "${1:-}" = "-i" ]; then
          interactive_calls=$((interactive_calls + 1))
          shift
        fi
        [ "${1:-}" = "-u" ] && shift 2
        shift
        "$@"
        ;;
      *) fail "Unexpected container invocation: $*" ;;
    esac
  }

  refresh_container_file unit-test-container "$source_file" "$target_file" "$current_owner" 644
  [ "$(cat "$target_file")" = "colon fallback" ] || fail "Expected colon-path streaming content"
  [ "$copy_calls" -eq 0 ] || fail "Did not expect copy for a colon-containing host path"
  [ "$interactive_calls" -eq 1 ] || fail "Expected one interactive streaming fallback"
}

test_refresh_container_symlink_sources_use_streaming_fallback() {
  begin_test "refresh symlink file and tree sources are dereferenced through streaming"

  load_agentctl_functions

  local temp_dir
  local source_file
  local source_link
  local source_tree
  local source_tree_link
  local target_file
  local target_tree
  local copy_calls=0
  local interactive_log
  temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-refresh-symlink.XXXXXX")"
  register_dir_cleanup "$temp_dir"
  source_file="$temp_dir/source.txt"
  source_link="$temp_dir/source-link.txt"
  source_tree="$temp_dir/source-tree"
  source_tree_link="$temp_dir/source-tree-link"
  target_file="$temp_dir/target.txt"
  target_tree="$temp_dir/target-tree"
  interactive_log="$temp_dir/interactive.log"
  printf 'linked content\n' >"$source_file"
  ln -s source.txt "$source_link"
  mkdir "$source_tree"
  printf 'linked tree content\n' >"$source_tree/file.txt"
  ln -s source-tree "$source_tree_link"

  CONTAINER_CMD=container
  container() {
    case "$1" in
      copy)
        if [ "${2:-}" = "--help" ]; then
          return 0
        fi
        copy_calls=$((copy_calls + 1))
        return 1
        ;;
      exec)
        shift
        if [ "${1:-}" = "-i" ]; then
          printf 'interactive\n' >>"$interactive_log"
          shift
        fi
        [ "${1:-}" = "-u" ] && shift 2
        shift
        "$@"
        ;;
      *) fail "Unexpected container invocation: $*" ;;
    esac
  }

  refresh_container_file unit-test-container "$source_link" "$target_file" "$(id -u):$(id -g)" 644
  [ ! -L "$target_file" ] || fail "Expected a managed file, not a copied symlink"
  [ "$(cat "$target_file")" = "linked content" ] || fail "Expected symlink source contents"
  [ "$copy_calls" -eq 0 ] || fail "Did not expect copy for a symlink file source"
  [ "$(wc -l <"$interactive_log" | tr -d ' ')" -eq 1 ] || fail "Expected symlink file source to use interactive streaming"

  refresh_container_tree unit-test-container "$source_tree_link" "$target_tree" "$(id -u):$(id -g)" 644 755
  [ -d "$target_tree" ] && [ ! -L "$target_tree" ] || fail "Expected a managed directory, not a copied root symlink"
  [ "$(cat "$target_tree/file.txt")" = "linked tree content" ] || fail "Expected symlink tree source contents"
  [ "$copy_calls" -eq 0 ] || fail "Did not expect copy for a symlink tree source"
  [ "$(wc -l <"$interactive_log" | tr -d ' ')" -eq 2 ] || fail "Expected symlink tree source to use interactive streaming"
}

test_refresh_container_stream_failure_cleans_stage_and_activation_rolls_back() {
  begin_test "refresh stream failures clean staging and activation rolls back"

  load_agentctl_functions

  local temp_dir
  local source_file
  local target_file
  local stage_file
  local fake_bin
  temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-refresh-failure.XXXXXX")"
  register_dir_cleanup "$temp_dir"
  source_file="$temp_dir/source.txt"
  target_file="$temp_dir/target.txt"
  stage_file="$temp_dir/activation-stage"
  fake_bin="$temp_dir/bin"
  printf 'new\n' >"$source_file"
  printf 'old\n' >"$target_file"

  CONTAINER_CMD=container
  container() {
    local destination
    case "$1" in
      copy) fail "Unexpected container copy invocation: $*" ;;
      exec)
        shift
        if [ "${1:-}" = "-i" ]; then
          [ "${2:-}" = "-u" ] || fail "Expected root streaming exec"
          cat >/dev/null
          destination="${9}"
          printf 'partial\n' >"$destination"
          return 1
        fi
        [ "${1:-}" = "-u" ] && shift 2
        shift
        "$@"
        ;;
      *) fail "Unexpected container invocation: $*" ;;
    esac
  }

  refresh_copy_failure_call() {
    ( refresh_container_file unit-test-container "$source_file" "$target_file" "$(id -u):$(id -g)" 644 )
  }
  run_capture refresh_copy_failure_call
  unset -f refresh_copy_failure_call
  [ "$RUN_STATUS" -ne 0 ] || fail "Expected streaming failure to be reported"
  [ "$(cat "$target_file")" = "old" ] || fail "Expected streaming failure to preserve the managed target"
  if find "$temp_dir" -name 'target.txt.agentctl-stage.*' | grep -q .; then
    fail "Expected partial stream staging path to be cleaned"
  fi

  mkdir -p "$fake_bin"
  printf 'staged\n' >"$stage_file"
  cat >"$fake_bin/mv" <<EOF
#!/bin/sh
if [ "\${2:-}" = "$stage_file" ]; then
  exit 1
fi
exec /bin/mv "\$@"
EOF
  chmod +x "$fake_bin/mv"
  PATH="$fake_bin:$PATH" run_capture activate_container_refresh_stage unit-test-container "$stage_file" "$target_file"
  [ "$RUN_STATUS" -ne 0 ] || fail "Expected activation with a missing stage to fail"
  [ "$(cat "$target_file")" = "old" ] || fail "Expected failed activation to restore the previous target"
  if find "$temp_dir" -name 'target.txt.agentctl-backup.*' | grep -q .; then
    fail "Expected rollback not to leave a backup path"
  fi

  /bin/rm "$fake_bin/mv"
  printf 'installed despite cleanup warning\n' >"$stage_file"
  cat >"$fake_bin/rm" <<'EOF'
#!/bin/sh
case "$*" in
  *agentctl-backup*) exit 1 ;;
esac
exec /bin/rm "$@"
EOF
  chmod +x "$fake_bin/rm"
  PATH="$fake_bin:$PATH" run_capture activate_container_refresh_stage unit-test-container "$stage_file" "$target_file"
  assert_status 0
  assert_contains "Warning: installed managed target but could not remove backup:"
  [ "$(cat "$target_file")" = "installed despite cleanup warning" ] || fail "Expected backup cleanup failure to keep installed target"
  find "$temp_dir" -name 'target.txt.agentctl-backup.*' -exec /bin/rm -rf {} +
}

test_refresh_container_normalization_and_tree_stream_failures_clean_stages() {
  begin_test "refresh normalization and tree stream failures clean staging"

  load_agentctl_functions

  local temp_dir
  local source_file
  local source_tree
  local target_file
  local target_tree
  local fail_normalization=1
  local fail_tree_copy=0
  temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-refresh-cleanup.XXXXXX")"
  register_dir_cleanup "$temp_dir"
  source_file="$temp_dir/source.txt"
  source_tree="$temp_dir/source-tree"
  target_file="$temp_dir/target.txt"
  target_tree="$temp_dir/target-tree"
  mkdir -p "$source_tree" "$target_tree"
  printf 'new\n' >"$source_file"
  printf 'tree\n' >"$source_tree/file.txt"
  printf 'old\n' >"$target_file"
  printf 'stale\n' >"$target_tree/stale.txt"

  CONTAINER_CMD=container
  container() {
    local destination
    case "$1" in
      copy) fail "Unexpected container copy invocation: $*" ;;
      exec)
        if [ "$fail_normalization" -eq 1 ] && printf '%s\n' "$*" | grep -Fq '[ -f "$2" ]'; then
          return 1
        fi
        shift
        if [ "${1:-}" = "-i" ]; then
          shift
          if [ "$fail_tree_copy" -eq 1 ]; then
            cat >/dev/null
            destination="${8}"
            printf 'partial\n' >"$destination/partial.txt"
            return 1
          fi
        fi
        [ "${1:-}" = "-u" ] && shift 2
        shift
        "$@"
        ;;
      *) fail "Unexpected container invocation: $*" ;;
    esac
  }

  refresh_normalization_failure_call() {
    ( refresh_container_file unit-test-container "$source_file" "$target_file" "$(id -u):$(id -g)" 644 )
  }
  run_capture refresh_normalization_failure_call
  unset -f refresh_normalization_failure_call
  [ "$RUN_STATUS" -ne 0 ] || fail "Expected file normalization failure"
  [ "$(cat "$target_file")" = "old" ] || fail "Expected normalization failure to preserve target"
  if find "$temp_dir" -name 'target.txt.agentctl-stage.*' | grep -q .; then
    fail "Expected normalization failure to clean file stage"
  fi

  fail_normalization=0
  fail_tree_copy=1
  refresh_tree_copy_failure_call() {
    ( refresh_container_tree unit-test-container "$source_tree" "$target_tree" "$(id -u):$(id -g)" 644 755 )
  }
  run_capture refresh_tree_copy_failure_call
  unset -f refresh_tree_copy_failure_call
  [ "$RUN_STATUS" -ne 0 ] || fail "Expected partial tree copy failure"
  [ "$(cat "$target_tree/stale.txt")" = "stale" ] || fail "Expected tree copy failure to preserve target"
  if find "$temp_dir" -name 'target-tree.agentctl-stage.*' | grep -q .; then
    fail "Expected tree copy failure to clean partial stage"
  fi

  fail_tree_copy=0
  refresh_tree_archive_failure_call() {
    (
      tar_create_tree_stream() {
        command tar -C "$1" -cf - .
        return 1
      }
      refresh_container_tree unit-test-container "$source_tree" "$target_tree" "$(id -u):$(id -g)" 644 755
    )
  }
  run_capture refresh_tree_archive_failure_call
  unset -f refresh_tree_archive_failure_call
  [ "$RUN_STATUS" -ne 0 ] || fail "Expected archive producer failure even when guest extraction succeeds"
  [ "$(cat "$target_tree/stale.txt")" = "stale" ] || fail "Expected archive producer failure to preserve target"
  if find "$temp_dir" -name 'target-tree.agentctl-stage.*' | grep -q .; then
    fail "Expected archive producer failure to clean staging"
  fi
}

test_system_manifest_starts_stopped_container_and_restores_state() {
  begin_test "system-manifest starts a stopped container and restores stopped state"

  load_agentctl_functions

  local start_calls=0
  local stop_calls=0

  require_container() { return 0; }
  default_name() { printf 'unit-test-container\n'; }
  container_exists() { [ "$1" = "unit-test-container" ]; }
  container_running() { return 1; }
  CONTAINER_CMD=container
  container() {
    case "$1" in
      inspect) printf '{}\n' ;;
      start)
        start_calls=$((start_calls + 1))
        ;;
      stop)
        stop_calls=$((stop_calls + 1))
        ;;
      exec)
        printf '{"package_manager":"apk","packages":["bash"]}\n'
        ;;
      *)
        fail "Unexpected container invocation: $*"
        ;;
    esac
  }

  run_capture system_manifest_cmd --name unit-test-container
  assert_status 0
  assert_contains '"package_manager":"apk"'
  [ "$start_calls" -eq 1 ] || fail "Expected 1 start call, got: $start_calls"
  [ "$stop_calls" -eq 1 ] || fail "Expected 1 stop call, got: $stop_calls"
}

test_runtime_cmd_starts_stopped_container_and_restores_state() {
  begin_test "runtime list starts a stopped container and restores stopped state"

  load_agentctl_functions

  local start_calls=0
  local stop_calls=0
  local exec_log=""

  require_container() { return 0; }
  default_name() { printf 'unit-test-container\n'; }
  container_exists() { [ "$1" = "unit-test-container" ]; }
  container_running() { return 1; }
  CONTAINER_CMD=container
  container() {
    case "$1" in
      inspect) printf '{}\n' ;;
      start)
        start_calls=$((start_calls + 1))
        ;;
      stop)
        stop_calls=$((stop_calls + 1))
        ;;
      exec)
        shift
        if [ "$1" = "unit-test-container" ]; then
          shift
        fi
        if [ "${1:-}" = "setpriv" ]; then
          shift 5
        fi
        exec_log="${exec_log}$(printf '%s\n' "$*")"
        printf 'codex\n'
        ;;
      *)
        fail "Unexpected container invocation: $*"
        ;;
    esac
  }

  run_capture runtime_cmd --name unit-test-container list
  assert_status 0
  assert_contains "codex"
  [ "$start_calls" -eq 1 ] || fail "Expected 1 start call, got: $start_calls"
  [ "$stop_calls" -eq 1 ] || fail "Expected 1 stop call, got: $stop_calls"
  printf '%s\n' "$exec_log" | grep -Fq '/usr/local/bin/agent.sh runtime list' || fail "Expected runtime list to invoke agent.sh, got: $exec_log"
}

test_runtime_cmd_propagates_exec_failures() {
  begin_test "runtime commands propagate container exec failures"

  load_agentctl_functions

  require_container() { return 0; }
  default_name() { printf 'unit-test-container\n'; }
  container_exists() { [ "$1" = "unit-test-container" ]; }
  container_running() { return 0; }
  CONTAINER_CMD=container
  container() {
    case "$1" in
      exec)
        return 17
        ;;
      *)
        fail "Unexpected container invocation: $*"
        ;;
    esac
  }

  run_capture runtime_cmd --name unit-test-container info codex
  assert_status 17
}

test_use_cmd_sets_preferred_runtime_in_stopped_container() {
  begin_test "use sets the preferred runtime inside a stopped container"

  load_agentctl_functions

  local start_calls=0
  local stop_calls=0
  local exec_log=""

  require_container() { return 0; }
  default_name() { printf 'unit-test-container\n'; }
  container_exists() { [ "$1" = "unit-test-container" ]; }
  container_running() { return 1; }
  CONTAINER_CMD=container
  container() {
    case "$1" in
      inspect) printf '{}\n' ;;
      start)
        start_calls=$((start_calls + 1))
        ;;
      stop)
        stop_calls=$((stop_calls + 1))
        ;;
      exec)
        shift
        if [ "$1" = "unit-test-container" ]; then
          shift
        fi
        if [ "${1:-}" = "setpriv" ]; then
          shift 5
        fi
        exec_log="${exec_log}$(printf '%s\n' "$*")"
        ;;
      *)
        fail "Unexpected container invocation: $*"
        ;;
    esac
  }

  run_capture use_cmd --name unit-test-container codex
  assert_status 0
  assert_contains "Preferred runtime set to codex in unit-test-container"
  [ "$start_calls" -eq 1 ] || fail "Expected 1 start call, got: $start_calls"
  [ "$stop_calls" -eq 1 ] || fail "Expected 1 stop call, got: $stop_calls"
  printf '%s\n' "$exec_log" | grep -Fq '/usr/local/bin/agent.sh preferred set codex' || fail "Expected use to invoke agent.sh preferred set, got: $exec_log"
}

test_runtime_use_cmd_sets_preferred_runtime_in_stopped_container() {
  begin_test "runtime use sets the preferred runtime inside a stopped container"

  load_agentctl_functions

  local start_calls=0
  local stop_calls=0
  local exec_log=""

  require_container() { return 0; }
  default_name() { printf 'unit-test-container\n'; }
  container_exists() { [ "$1" = "unit-test-container" ]; }
  container_running() { return 1; }
  CONTAINER_CMD=container
  container() {
    case "$1" in
      inspect) printf '{}\n' ;;
      start)
        start_calls=$((start_calls + 1))
        ;;
      stop)
        stop_calls=$((stop_calls + 1))
        ;;
      exec)
        shift
        if [ "$1" = "unit-test-container" ]; then
          shift
        fi
        if [ "${1:-}" = "setpriv" ]; then
          shift 5
        fi
        exec_log="${exec_log}$(printf '%s\n' "$*")"
        ;;
      *)
        fail "Unexpected container invocation: $*"
        ;;
    esac
  }

  run_capture runtime_cmd --name unit-test-container use codex
  assert_status 0
  assert_contains "Preferred runtime set to codex in unit-test-container"
  [ "$start_calls" -eq 1 ] || fail "Expected 1 start call, got: $start_calls"
  [ "$stop_calls" -eq 1 ] || fail "Expected 1 stop call, got: $stop_calls"
  printf '%s\n' "$exec_log" | grep -Fq '/usr/local/bin/agent.sh preferred set codex' || fail "Expected runtime use to invoke agent.sh preferred set, got: $exec_log"
}

test_cleanup_temp_dir_handles_read_only_trees() {
  begin_test "cleanup_temp_dir removes read-only extracted trees"

  load_agentctl_functions

  local temp_dir
  temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-cleanup.XXXXXX")"
  register_dir_cleanup "$temp_dir"

  mkdir -p "$temp_dir/rootfs/pkg"
  : >"$temp_dir/rootfs/pkg/file.txt"
  chmod 500 "$temp_dir/rootfs" "$temp_dir/rootfs/pkg"
  chmod 400 "$temp_dir/rootfs/pkg/file.txt"

  cleanup_temp_dir "$temp_dir"

  [ ! -e "$temp_dir" ] || fail "Expected cleanup_temp_dir to remove $temp_dir"
}

test_extract_container_export_rootfs_respects_oci_layer_order() {
  begin_test "extract_container_export_rootfs applies OCI layers in manifest order"

  load_agentctl_functions

  local temp_dir
  local export_file
  local rootfs_dir
  local layout_dir
  local layer_one_src
  local layer_two_src
  local layer_one_tar
  local layer_two_tar
  local layer_one_digest
  local layer_two_digest
  local manifest_file
  local manifest_digest
  local nonce=0

  temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-oci-export.XXXXXX")"
  register_dir_cleanup "$temp_dir"
  export_file="$temp_dir/container-export.tar"
  rootfs_dir="$temp_dir/rootfs"
  layout_dir="$temp_dir/layout"
  layer_one_src="$temp_dir/layer-one"
  layer_two_src="$temp_dir/layer-two"
  layer_one_tar="$temp_dir/layer-one.tar"
  layer_two_tar="$temp_dir/layer-two.tar"

  mkdir -p "$layer_one_src/home/coder" "$layer_one_src/bin"
  printf '%s\n' old >"$layer_one_src/home/coder/state"
  printf '%s\n' '#!/bin/sh' >"$layer_one_src/bin/sh"
  tar -C "$layer_one_src" -cf "$layer_one_tar" .
  layer_one_digest="$(sha256sum "$layer_one_tar" | awk '{print $1}')"

  while :; do
    rm -rf "$layer_two_src"
    mkdir -p "$layer_two_src/home/coder"
    printf 'new-%s\n' "$nonce" >"$layer_two_src/home/coder/state"
    tar -C "$layer_two_src" -cf "$layer_two_tar" .
    layer_two_digest="$(sha256sum "$layer_two_tar" | awk '{print $1}')"
    if [[ "$layer_two_digest" < "$layer_one_digest" ]]; then
      break
    fi
    nonce=$((nonce + 1))
    [ "$nonce" -lt 200 ] || fail "Could not construct OCI layer digests for ordering regression"
  done

  mkdir -p "$layout_dir/blobs/sha256"
  printf '{"imageLayoutVersion":"1.0.0"}\n' >"$layout_dir/oci-layout"
  cp "$layer_one_tar" "$layout_dir/blobs/sha256/$layer_one_digest"
  cp "$layer_two_tar" "$layout_dir/blobs/sha256/$layer_two_digest"
  manifest_file="$temp_dir/manifest.json"
  printf '{"schemaVersion":2,"layers":[{"digest":"sha256:%s"},{"digest":"sha256:%s"}]}\n' \
    "$layer_one_digest" "$layer_two_digest" >"$manifest_file"
  manifest_digest="$(sha256sum "$manifest_file" | awk '{print $1}')"
  cp "$manifest_file" "$layout_dir/blobs/sha256/$manifest_digest"
  printf '{"schemaVersion":2,"manifests":[{"digest":"sha256:%s"}]}\n' "$manifest_digest" >"$layout_dir/index.json"
  tar -C "$layout_dir" -cf "$export_file" .

  extract_container_export_rootfs "$export_file" "$rootfs_dir"

  [ "$(cat "$rootfs_dir/home/coder/state")" = "new-$nonce" ] || fail "Expected later OCI layer to win"
  [ -e "$rootfs_dir/bin/sh" ] || fail "Expected earlier OCI layer contents to be preserved"
}

test_validate_backup_rootfs_accepts_shell_symlink() {
  begin_test "validate_backup_rootfs accepts shell symlinks"

  load_agentctl_functions

  local temp_dir
  temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-backup-rootfs.XXXXXX")"
  register_dir_cleanup "$temp_dir"

  mkdir -p "$temp_dir/rootfs/home/coder" "$temp_dir/rootfs/bin"
  ln -s /bin/busybox "$temp_dir/rootfs/bin/sh"

  validate_backup_rootfs "$temp_dir/rootfs" agent-test-backup
}

test_build_backup_image_uses_clean_context_for_exported_rootfs() {
  begin_test "build_backup_image_from_export uses a tarred rootfs build context"

  load_agentctl_functions

  local temp_dir
  local export_root
  local export_file
  local backup_root
  local backup_dockerfile
  local build_context=""
  local build_dockerfile=""
  local validated_image=""
  local buildkit_stopped=0

  temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-backup-build.XXXXXX")"
  register_dir_cleanup "$temp_dir"
  export_root="$temp_dir/export-root"
  export_file="$temp_dir/export.tar"
  backup_root="$temp_dir/rootfs"
  backup_dockerfile="$temp_dir/Dockerfile.backup"

  mkdir -p "$export_root/home/coder" "$export_root/bin"
  printf '*\n' >"$export_root/.dockerignore"
  printf '%s\n' state >"$export_root/home/coder/state"
  ln -s /bin/busybox "$export_root/bin/sh"
  tar -C "$export_root" -cf "$export_file" .

  CONTAINER_CMD=container
  container() {
    case "$1" in
      build)
        build_dockerfile="$5"
        build_context="$6"
        ;;
      *)
        fail "Unexpected container invocation: $*"
        ;;
    esac
  }
  stop_buildkit_container() { buildkit_stopped=1; }
  validate_backup_image() { validated_image="$1"; }

  build_backup_image_from_export agent-test-backup unit-test-container "$export_file" "$backup_root" "$backup_dockerfile"

  [ "$build_context" = "$backup_root.context" ] || fail "Expected clean wrapper build context, got: $build_context"
  [ "$build_dockerfile" = "$backup_root.context/Dockerfile" ] || fail "Expected in-context backup Dockerfile, got: $build_dockerfile"
  cmp "$build_dockerfile" "$backup_dockerfile" >/dev/null || fail "Expected external backup Dockerfile copy to match in-context Dockerfile"
  [ ! -e "$build_context/.dockerignore" ] || fail "Did not expect exported .dockerignore at build context root"
  [ -e "$build_context/rootfs/.dockerignore" ] || fail "Expected exported .dockerignore to be preserved under rootfs"
  tar -tf "$build_context/rootfs.tar" | grep -Fx './.dockerignore' >/dev/null || fail "Expected rootfs tar to preserve exported .dockerignore"
  tar -tf "$build_context/rootfs.tar" | grep -Fx './home/coder/state' >/dev/null || fail "Expected rootfs tar to include home state"
  grep -Fq 'ENV PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin' "$backup_dockerfile" || fail "Expected backup Dockerfile to set PATH"
  grep -Fq 'ADD rootfs.tar /' "$backup_dockerfile" || fail "Expected backup Dockerfile to add tarred rootfs"
  [ "$validated_image" = "agent-test-backup" ] || fail "Expected backup image validation, got: $validated_image"
  [ "$buildkit_stopped" -eq 1 ] || fail "Expected backup build to stop BuildKit"
}

test_build_backup_image_failure_reports_storage_and_preserves_source() {
  begin_test "backup image build failure reports storage without removing the source"

  load_agentctl_functions

  local temp_dir
  local export_root
  local export_file
  local backup_root
  local backup_dockerfile
  temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-backup-build-failure.XXXXXX")"
  register_dir_cleanup "$temp_dir"
  export_root="$temp_dir/export-root"
  export_file="$temp_dir/export.tar"
  backup_root="$temp_dir/rootfs"
  backup_dockerfile="$temp_dir/Dockerfile.backup"

  mkdir -p "$export_root/home/coder" "$export_root/bin"
  ln -s /bin/busybox "$export_root/bin/sh"
  tar -C "$export_root" -cf "$export_file" .

  CONTAINER_CMD=container
  container() {
    [ "$1" = "build" ] || fail "Unexpected container invocation: $*"
    return 1
  }
  stop_buildkit_container() { :; }
  report_backup_storage_diagnostics() { echo "storage diagnostic marker" >&2; return 1; }
  validate_backup_image() { fail "Failed backup image must not be validated"; }
  build_failure_wrapper() {
    ( build_backup_image_from_export agent-test-backup unit-test-container "$export_file" "$backup_root" "$backup_dockerfile" )
  }

  run_capture build_failure_wrapper
  assert_status 1
  assert_contains "storage diagnostic marker"
  assert_contains "Failed to build backup image agent-test-backup"
  assert_contains "original container unit-test-container was not removed"
  assert_not_contains "Restarting original container"
}

test_build_backup_image_failure_restarts_running_source() {
  begin_test "backup image build failure restarts an originally running source"

  load_agentctl_functions

  local temp_dir
  local export_root
  local export_file
  local backup_root
  local backup_dockerfile
  temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-backup-build-restart.XXXXXX")"
  register_dir_cleanup "$temp_dir"
  export_root="$temp_dir/export-root"
  export_file="$temp_dir/export.tar"
  backup_root="$temp_dir/rootfs"
  backup_dockerfile="$temp_dir/Dockerfile.backup"

  mkdir -p "$export_root/home/coder" "$export_root/bin"
  ln -s /bin/busybox "$export_root/bin/sh"
  tar -C "$export_root" -cf "$export_file" .

  CONTAINER_CMD=container
  container() {
    case "$1" in
      build) return 1 ;;
      inspect) printf '{}\n' ;;
      start) printf '%s\n' "$2" >"$temp_dir/start.log" ;;
      *) fail "Unexpected container invocation: $*" ;;
    esac
  }
  stop_buildkit_container() { :; }
  report_backup_storage_diagnostics() { return 1; }
  build_restart_failure_wrapper() {
    ( build_backup_image_from_export agent-test-backup unit-test-container "$export_file" "$backup_root" "$backup_dockerfile" 1 )
  }

  run_capture build_restart_failure_wrapper
  assert_status 1
  assert_contains "Restarting original container after failed backup image build: unit-test-container"
  assert_contains "Failed to build backup image agent-test-backup"
  [ "$(cat "$temp_dir/start.log")" = "unit-test-container" ] || fail "Expected source container restart"
}

test_build_backup_image_preserves_flat_export_tar() {
  begin_test "build_backup_image_from_export preserves flat export tar as build input"

  load_agentctl_functions

  local temp_dir
  local export_root
  local export_file
  local backup_root
  local backup_dockerfile
  local rootfs_tar

  temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-backup-flat.XXXXXX")"
  register_dir_cleanup "$temp_dir"
  export_root="$temp_dir/export-root"
  export_file="$temp_dir/export.tar"
  backup_root="$temp_dir/rootfs"
  backup_dockerfile="$temp_dir/Dockerfile.backup"
  rootfs_tar="$backup_root.context/rootfs.tar"

  mkdir -p "$export_root/home/coder" "$export_root/bin"
  printf '%s\n' state >"$export_root/home/coder/state"
  ln -s /bin/busybox "$export_root/bin/sh"
  tar -C "$export_root" -cf "$export_file" .

  CONTAINER_CMD=container
  container() {
    case "$1" in
      build) ;;
      *)
        fail "Unexpected container invocation: $*"
        ;;
    esac
  }
  stop_buildkit_container() { :; }
  validate_backup_image() { :; }

  build_backup_image_from_export agent-test-backup unit-test-container "$export_file" "$backup_root" "$backup_dockerfile"

  cmp "$export_file" "$rootfs_tar" >/dev/null || fail "Expected flat export tar to be reused as rootfs.tar"
}

test_validate_backup_image_rejects_unbootable_backup() {
  begin_test "validate_backup_image rejects backup images that cannot start /bin/sh"

  load_agentctl_functions

  sanitize_image_name() { printf '%s\n' "$1"; }
  CONTAINER_CMD=container
  container() {
    case "$1" in
      rm)
        ;;
      create)
        return 0
        ;;
      start)
        return 1
        ;;
      *)
        fail "Unexpected container invocation: $*"
        ;;
    esac
  }
  validate_backup_image_wrapper() {
    ( validate_backup_image "$@" )
  }

  run_capture validate_backup_image_wrapper agent-test-backup
  assert_status 1
  assert_contains "Backup image agent-test-backup was built but cannot start /bin/sh"
}

test_validate_backup_image_stops_validation_container_before_remove() {
  begin_test "validate_backup_image stops validation container before remove"

  load_agentctl_functions

  local call_log=""

  sanitize_image_name() { printf '%s\n' "$1"; }
  date() { printf '20260406120000\n'; }
  CONTAINER_CMD=container
  container() {
    case "$1" in
      rm)
        call_log="${call_log}rm $2"$'\n'
        ;;
      create)
        [ "$3 $6" = "--init agent-test-backup" ] || fail "Expected backup validation with init, got: $*"
        return 0
        ;;
      start)
        call_log="${call_log}start $2"$'\n'
        return 0
        ;;
      stop)
        call_log="${call_log}stop $2"$'\n'
        return 0
        ;;
      *)
        fail "Unexpected container invocation: $*"
        ;;
    esac
  }

  validate_backup_image agent-test-backup

  printf '%s\n' "$call_log" | grep -Fq "stop agentctl-backup-validate-20260406120000-$$" || fail "Expected validation container stop before removal, got: $call_log"
}

test_upgrade_recovery_plan_keeps_deferred_actions_across_images() {
  begin_test "upgrade recovery plan keeps deferred actions across image changes"

  load_agentctl_functions

  local ledger
  local first_plan
  local target
  ledger='{"ledger_schema_version":1,"records":[{"record_id":"first","system":{"package_manager":"apk","installed_runtimes":["codex","claude"],"installed_features":["office"],"requested_packages":["tree"],"preferred_runtime":"claude"},"python_environment":{"python":"Python 3.14.1","packages":[{"name":"httpx","version":"0.28.1","requested":true}]}}]}'
  target='{"system":{"package_manager":"dpkg","installed_runtimes":["codex"],"installed_features":[],"requested_packages":[]},"python_environment":{"python":"Python 3.14.5","packages":[]}}'

  run_capture recovery_plan_json "$ledger" "$target" mixed
  assert_status 0
  printf '%s' "$RUN_OUTPUT" | jq -e '
    (.actions[] | select(.id == "runtime:claude") | .restore_preference == true)
    and (.actions | map(.id) | index("feature:office"))
    and (.actions[] | select(.id == "os:apk:tree") | .status == "incompatible")
    and (.actions[] | select(.id == "python:httpx") | .status == "pending")
  ' >/dev/null || fail "Expected runtime, feature, deferred OS, and Python recovery actions, got: $RUN_OUTPUT"

  first_plan="$RUN_OUTPUT"
  ledger="$(jq -cn --argjson ledger "$ledger" --argjson plan "$first_plan" '
    $ledger
    | .records += [{record_id:"second", system:{package_manager:"dpkg", installed_runtimes:["codex"],
        installed_features:[], requested_packages:[], preferred_runtime:"codex"}, python_environment:null}]
    | .plans = [$plan]')"
  run_capture recovery_plan_json "$ledger" "$target" mixed
  assert_status 0
  printf '%s' "$RUN_OUTPUT" | jq -e '
    .actions[] | select(.id == "runtime:claude") | .restore_preference == true
  ' >/dev/null || fail "Expected deferred Claude preference intent to survive a later recovery plan, got: $RUN_OUTPUT"
}

test_upgrade_recovery_ledger_appends_immutable_records() {
  begin_test "upgrade recovery ledger appends immutable source records"

  load_agentctl_functions

  local ledger
  local source
  local updated
  ledger='{"ledger_schema_version":1,"records":[{"record_id":"first"}],"plans":[]}'
  source='{"record_id":"second","parent_record_id":"first","system":{"package_manager":"apk"}}'

  updated="$(jq -cn --argjson ledger "$ledger" --argjson source "$source" '$ledger + {records: ($ledger.records + [$source])}')"
  run_capture recovery_append_plan "$updated" '{"plan_schema_version":1,"actions":[{"id":"os:apk:tree","status":"pending"}]}'
  assert_status 0
  printf '%s' "$RUN_OUTPUT" | jq -e '(.records | length) == 2 and .records[0].record_id == "first" and .records[1].parent_record_id == "first"' >/dev/null \
    || fail "Expected ledger history to remain append-only, got: $RUN_OUTPUT"
}

test_upgrade_recovery_marks_successful_items_restored() {
  begin_test "upgrade recovery marks successful selected items restored"

  load_agentctl_functions

  run_capture recovery_mark_selected_restored \
    '{"ledger_schema_version":1,"plans":[{"actions":[{"id":"runtime:claude","status":"pending"},{"id":"os:apk:tree","status":"pending"}]}]}' \
    'runtime:claude'
  assert_status 0
  printf '%s' "$RUN_OUTPUT" | jq -e '.plans[-1].actions[] | select(.id == "runtime:claude") | .status == "restored"' >/dev/null \
    || fail "Expected selected recovery item to be marked restored, got: $RUN_OUTPUT"
  printf '%s' "$RUN_OUTPUT" | jq -e '.plans[-1].actions[] | select(.id == "os:apk:tree") | .status == "pending"' >/dev/null \
    || fail "Expected unselected recovery item to remain pending, got: $RUN_OUTPUT"
}

test_upgrade_recovery_summary_counts_outcomes() {
  begin_test "upgrade recovery summarizes restored failed and deferred actions"

  load_agentctl_functions

  run_capture recovery_print_summary \
    '{"actions":[{"status":"restored"},{"status":"restored"},{"status":"failed"},{"status":"pending"},{"status":"requires-confirmation"},{"status":"manual-required"},{"status":"dismissed"}]}'

  assert_status 0
  [ "$RUN_OUTPUT" = "Recovery summary: 2 restored, 1 failed, 3 deferred." ] \
    || fail "Expected concise recovery outcome counts, got: $RUN_OUTPUT"
}

test_upgrade_recovery_excludes_feature_owned_os_packages() {
  begin_test "upgrade recovery excludes OS packages owned by a missing feature"

  load_agentctl_functions

  local feature_registry
  local ledger
  local target
  local recovery_plan
  feature_registry="$(mktemp -d "${TMPDIR:-/tmp}/agentctl-feature-registry.XXXXXX")"
  register_dir_cleanup "$feature_registry"
  printf '%s\n' \
    '{"supported_image_families":["agent-python"],"system_packages":{"apk":["libreoffice","font-noto"]}}' \
    >"$feature_registry/office.json"
  AGENTCTL_HOST_FEATURE_REGISTRY_DIR="$feature_registry"
  ledger='{"ledger_schema_version":1,"records":[{"record_id":"source","system":{"package_manager":"apk","installed_features":["office"],"requested_packages":["tree","libreoffice","font-noto"]},"python_environment":null}],"plans":[{"actions":[{"id":"os:apk:libreoffice","kind":"os-package","name":"libreoffice","provider":"apk","default_selected":true,"status":"failed"}]}]}'
  target='{"system":{"package_manager":"apk","installed_features":[],"requested_packages":[]},"python_environment":null}'

  run_capture recovery_plan_json "$ledger" "$target" mixed agent-python

  assert_status 0
  recovery_plan="$RUN_OUTPUT"
  printf '%s' "$RUN_OUTPUT" | jq -e '
    any(.actions[]; .id == "feature:office")
    and ([.actions[] | select(.kind == "os-package" and .default_selected)] | map(.name)) == ["tree"]
    and all(.actions[]; .id != "os:apk:libreoffice" and .id != "os:apk:font-noto")
  ' >/dev/null || fail "Expected feature-owned packages to be absent from recovery actions, got: $RUN_OUTPUT"

  run_capture warn_upgrade_package_loss \
    unit-test-container agent-python agent-python \
    '{"package_manager":"apk","packages":["tree","libreoffice","font-noto"],"requested_packages":["tree","libreoffice","font-noto"],"installed_features":["office"]}' \
    '{"package_manager":"apk","packages":[],"requested_packages":[],"installed_features":[]}' \
    '{"package_manager":"apk","packages":[],"requested_packages":[],"installed_features":[]}' \
    unit-test-container '["office"]' summary
  assert_status 0
  assert_contains "Upgrade recovery will offer 1 top-level apk package(s)"
  [ "$(printf '%s' "$recovery_plan" | jq '[.actions[] | select(.kind == "os-package" and .default_selected)] | length')" -eq 1 ] \
    || fail "Expected concise count to match the recovery plan"
  local qualified_target=""
  for qualified_target in docker.io/library/agent-python:latest registry.example:5000/team/agent-python:pinned registry.example/team/agent-python@sha256:1234; do
    run_capture recovery_plan_json "$ledger" "$target" mixed "$qualified_target"
    assert_status 0
    printf '%s' "$RUN_OUTPUT" | jq -e '
      any(.actions[]; .id == "feature:office")
      and ([.actions[] | select(.kind == "os-package" and .default_selected)] | map(.name)) == ["tree"]
      and all(.actions[]; .id != "os:apk:libreoffice" and .id != "os:apk:font-noto")
    ' >/dev/null || fail "Qualified image lost feature package ownership: $RUN_OUTPUT"
    run_capture warn_upgrade_package_loss \
      unit-test-container agent-python "$qualified_target" \
      '{"package_manager":"apk","packages":["tree","libreoffice","font-noto"],"requested_packages":["tree","libreoffice","font-noto"],"installed_features":["office"]}' \
      '{"package_manager":"apk","packages":[],"requested_packages":[],"installed_features":[]}' \
      '{"package_manager":"apk","packages":[],"requested_packages":[],"installed_features":[]}' \
      unit-test-container '["office"]' summary
    assert_status 0
    assert_contains "Upgrade recovery will offer 1 top-level apk package(s)"
  done

}

test_upgrade_restore_reports_completed_plan_without_deferral() {
  begin_test "upgrade restore reports an already-completed plan without deferral"

  load_agentctl_functions
  require_container() { :; }
  remote_control_lock_acquire() { :; }
  remote_control_lock_release() { :; }
  mcp_lock_acquire() { :; }
  mcp_lock_release() { :; }

  container_exists() { return 0; }
  container_running() { return 0; }
  recovery_ledger_json() {
    printf '%s\n' '{"ledger_schema_version":1,"plans":[{"actions":[{"id":"os:apk:tree","status":"restored"},{"id":"runtime:claude","status":"dismissed"}]}]}'
  }

  run_capture upgrade_restore_cmd --name unit-test-container --all-compatible

  assert_status 0
  assert_contains "Recovery summary: 1 restored, 0 failed, 0 deferred."
  assert_contains "Recovery already complete: unit-test-container"
  assert_not_contains "Recovery deferred"
}

test_upgrade_recovery_dpkg_availability_uses_exact_versions() {
  begin_test "DPKG availability honors candidates, architecture, locked versions and probe failures"
  load_agentctl_functions
  local apt_policy_output='' probe_failure=0 call_log="$(new_workdir)/calls"
  CONTAINER_CMD=container
  container() {
    printf '%s\n' "$*" >>"$call_log"
    [ "$probe_failure" -eq 0 ] || return 100
    printf '%s\n' "$apt_policy_output"
  }
  apt_policy_output=$'example:arm64:\n  Installed: 1.0\n  Candidate: 2.0\n  Version table:\n     2.0 500\n        500 https://example.test stable/main arm64 Packages\n *** 1.0 100\n        100 /var/lib/dpkg/status'
  run_capture recovery_dpkg_package_available unit-test-container example:arm64
  assert_status 0
  run_capture recovery_dpkg_package_available unit-test-container example:arm64=1.0
  assert_status 0
  run_capture recovery_dpkg_package_available unit-test-container example:arm64=2.0
  assert_status 0
  run_capture recovery_dpkg_package_available unit-test-container example:arm64=1.00
  assert_status 1
  run_capture recovery_dpkg_package_available unit-test-container example:arm64=3.0
  assert_status 1
  grep -Fq 'env LC_ALL=C apt-cache policy example:arm64' "$call_log" || fail "Architecture qualifier was lost"
  apt_policy_output=$'example:\n  Installed: (none)\n  Candidate: (none)\n  Version table:'
  run_capture recovery_dpkg_package_available unit-test-container example
  assert_status 1
  apt_policy_output=''
  run_capture recovery_dpkg_package_available unit-test-container nonexistent
  assert_status 1
  apt_policy_output='unexpected output'
  run_capture recovery_dpkg_package_available unit-test-container example
  assert_status 2
  probe_failure=1
  run_capture recovery_dpkg_package_available unit-test-container example
  assert_status 2
}

test_upgrade_recovery_dpkg_filters_unavailable_requests() {
  begin_test "DPKG recovery restores available requests without obsolete package names blocking the batch"
  load_agentctl_functions
  local calls="$(new_workdir)/calls" available=0 update_failure=0 probe_failure=0
  local plan='{"actions":[{"id":"os:dpkg:tree","kind":"os-package","provider":"dpkg","name":"tree"},{"id":"os:dpkg:obsolete","kind":"os-package","provider":"dpkg","name":"obsolete"}]}'
  CONTAINER_CMD=container
  container() {
    printf '%s\n' "$*" >>"$calls"
    case "$*" in
      *"apt-get update -o APT::Update::Error-Mode=any") [ "$update_failure" -eq 0 ] ;;
      *"apt-cache policy tree") printf 'tree:\n  Candidate: 2.0\n'; ;;
      *"apt-cache policy obsolete")
        [ "$probe_failure" -eq 0 ] || return 100
        if [ "$available" -eq 1 ]; then printf 'obsolete:\n  Candidate: 1.0\n'; fi
        ;;
      *"apt-get install"*) return 0 ;;
      *"dpkg-query"*) return 1 ;;
      *) fail "Unexpected call: $*" ;;
    esac
  }
  run_capture recovery_apply_selected unit-test-container "$plan" $'os:dpkg:tree\nos:dpkg:obsolete' mixed
  assert_status 1
  assert_contains 'Restoring 1 DPKG package(s) in one transaction.'
  assert_contains 'Unavailable DPKG request: obsolete'
  [ "$RECOVERY_RESTORED_IDS" = os:dpkg:tree ] || fail "Available package was not restored"
  [ "$RECOVERY_FAILED_IDS" = os:dpkg:obsolete ] || fail "Missing package was not retained as failed"
  [ "$(grep -c 'apt-get update' "$calls")" -eq 1 ] || fail "Expected one metadata update"
  grep 'apt-get install' "$calls" | grep -q 'sh tree$' || fail "Unavailable package reached install"

  # A later attempt must recheck availability, not permanently discard the item.
  available=1
  run_capture recovery_apply_selected unit-test-container "$plan" os:dpkg:obsolete mixed
  assert_status 0
  [ "$RECOVERY_RESTORED_IDS" = os:dpkg:obsolete ] || fail "Retry did not restore the now-available request"

  available=0
  : >"$calls"
  run_capture recovery_apply_selected unit-test-container "$plan" os:dpkg:obsolete mixed
  assert_status 1
  if grep -q 'apt-get install' "$calls"; then fail "All-unavailable recovery attempted installation"; fi

  update_failure=1
  : >"$calls"
  run_capture recovery_apply_selected unit-test-container "$plan" $'os:dpkg:tree\nos:dpkg:obsolete' mixed
  assert_status 1
  assert_contains 'Unable to update APT metadata'
  assert_not_contains 'Unavailable DPKG request'
  if grep -Eq 'apt-cache|apt-get install' "$calls"; then fail "Failed update was followed by metadata queries or install"; fi

  update_failure=0
  probe_failure=1
  : >"$calls"
  run_capture recovery_apply_selected unit-test-container "$plan" $'os:dpkg:tree\nos:dpkg:obsolete' mixed
  assert_status 1
  assert_contains 'Unable to inspect APT metadata'
  if grep -q 'apt-get install' "$calls"; then fail "Incomplete metadata probes allowed installation"; fi
}

test_upgrade_recovery_dpkg_locked_missing_version_preserves_installed_state() {
  begin_test "DPKG recovery keeps locked requests exact and accepts already satisfied manual packages"
  load_agentctl_functions
  local calls="$(new_workdir)/calls"
  local plan='{"actions":[{"id":"os:dpkg:old","kind":"os-package","provider":"dpkg","name":"old","version":"1.0"},{"id":"os:dpkg:installed","kind":"os-package","provider":"dpkg","name":"installed","version":"1.0"},{"id":"os:dpkg:automatic","kind":"os-package","provider":"dpkg","name":"automatic","version":"1.0"}]}'
  CONTAINER_CMD=container
  container() {
    printf '%s\n' "$*" >>"$calls"
    case "$*" in
      *"apt-get update -o APT::Update::Error-Mode=any") return 0 ;;
      *"apt-cache policy old") printf 'old:\n  Candidate: 2.0\n  Version table:\n     2.0 500\n' ;;
      *"apt-cache policy installed") printf 'installed:\n  Candidate: (none)\n' ;;
      *"apt-cache policy automatic") printf 'automatic:\n  Candidate: 1.0\n  Version table:\n *** 1.0 100\n' ;;
      *"apt-get install"*) return 0 ;;
      *"dpkg-query"*" installed") printf 'ii \t1.0\n' ;;
      *"dpkg-query"*" old") return 1 ;;
      *"apt-mark showmanual") printf 'installed\n' ;;
      *) fail "Unexpected call: $*" ;;
    esac
  }
  run_capture recovery_apply_selected unit-test-container "$plan" $'os:dpkg:old\nos:dpkg:installed\nos:dpkg:automatic' locked
  assert_status 1
  assert_contains 'Unavailable DPKG request: old=1.0'
  assert_not_contains 'Unavailable DPKG request: installed'
  [ "$RECOVERY_FAILED_IDS" = os:dpkg:old ] || fail "Locked version mismatch was not retained"
  [ "$RECOVERY_RESTORED_IDS" = $'os:dpkg:installed\nos:dpkg:automatic' ] || fail "Installed/manual package recovery was lost"
  grep 'apt-get install' "$calls" | grep -q 'sh automatic=1.0$' || fail "Locked recovery silently changed requested versions"
}

# File-backed fixtures survive the command's subshell and exercise real cleanup.
setup_upgrade_restore_fixture() {
  restore_dir="$(new_workdir)"
  printf '%s\n' '{"ledger_schema_version":1,"records":[],"plans":[{"actions":[{"id":"runtime:example","kind":"runtime","name":"example","status":"pending","default_selected":true}]}]}' >"$restore_dir/ledger"
  require_container() { :; }
  container_exists() { return 0; }
  container_running() { [ -f "$restore_dir/running" ]; }
  remote_control_lock_acquire() { printf '%s\n' remote-lock >>"$restore_dir/calls"; }
  remote_control_lock_release() { printf '%s\n' remote-unlock >>"$restore_dir/calls"; }
  mcp_lock_acquire() { printf '%s\n' mcp-lock >>"$restore_dir/calls"; }
  mcp_lock_release() { printf '%s\n' mcp-unlock >>"$restore_dir/calls"; }
  mcp_require_no_active_leases() { printf '%s\n' lease-check >>"$restore_dir/calls"; }
  start_existing_container_managed() {
    printf 'managed-start:%s\n' "$*" >>"$restore_dir/calls"
    : >"$restore_dir/running"
    [ "${restore_failure:-}" != start ]
  }
  ensure_started_container_is_running() { [ "${restore_failure:-}" != health ]; }
  remote_control_quiesce_preserving_desired() { printf '%s\n' remote-quiesce >>"$restore_dir/calls"; }
  stop_existing_container_safely() { printf '%s\n' stop >>"$restore_dir/calls"; rm -f "$restore_dir/running"; }
  mcp_stop_managed() { printf '%s\n' relay-stop >>"$restore_dir/calls"; }
  recovery_ledger_json() {
    printf '%s\n' read >>"$restore_dir/calls"
    [ "${restore_failure:-}" != read ] || return 1
    cat "$restore_dir/ledger"
  }
  recovery_write_ledger() {
    printf '%s\n' write >>"$restore_dir/calls"
    [ "${restore_failure:-}" != write ] || return 1
    printf '%s\n' "$2" >"$restore_dir/ledger"
  }
  recovery_selected_ids() { printf '%s' "${restore_selection-runtime:example}"; }
  recovery_apply_selected() {
    printf '%s\n' apply >>"$restore_dir/calls"
    RECOVERY_RESTORED_IDS=''
    RECOVERY_FAILED_IDS=''
    case "${restore_failure:-}" in
      apply) RECOVERY_FAILED_IDS=runtime:example; return 1 ;;
      signal) sh -c 'kill -TERM "$PPID"'; return 0 ;;
    esac
    RECOVERY_RESTORED_IDS=runtime:example
  }
  CONTAINER_CMD=container
  container() {
    printf '%s\n' inspect-presence >>"$restore_dir/calls"
    [ "${restore_failure:-}" != exec ] || return 1
    if [ -f "$restore_dir/ledger" ]; then printf present; else printf missing; fi
  }
}

test_upgrade_restore_preserves_stopped_and_running_state() {
  begin_test "upgrade restore starts stopped containers with managed MCP and restores their prior state"
  load_agentctl_functions
  local restore_dir mode
  setup_upgrade_restore_fixture
  for mode in --status --history --interactive --all-compatible; do
    : >"$restore_dir/calls"
    run_capture upgrade_restore_cmd --name unit-test-container "$mode"
    assert_status 0
    [ ! -f "$restore_dir/running" ] || fail "Stopped state was not restored for $mode"
    [ "$(head -4 "$restore_dir/calls")" = $'remote-lock\nmcp-lock\nlease-check\nmanaged-start:unit-test-container 0 0' ] || fail "Wrong managed startup order"
    [ "$(tail -5 "$restore_dir/calls")" = $'remote-quiesce\nstop\nrelay-stop\nmcp-unlock\nremote-unlock' ] || fail "Wrong cleanup order"
    if [ "$mode" = --status ] || [ "$mode" = --history ]; then
      if grep -Eq '^(apply|write)$' "$restore_dir/calls"; then fail "Inspection changed recovery state"; fi
    fi
  done
  run_capture upgrade_restore_cmd --name unit-test-container --dismiss runtime:example
  assert_status 0
  [ ! -f "$restore_dir/running" ] || fail "Dismiss did not restore stopped state"
  jq -e '.plans[-1].actions[0].status == "dismissed"' "$restore_dir/ledger" >/dev/null || fail "Dismiss did not persist"

  : >"$restore_dir/running"
  : >"$restore_dir/calls"
  run_capture upgrade_restore_cmd --name unit-test-container --status
  assert_status 0
  [ -f "$restore_dir/running" ] || fail "Initially running container was stopped"
  if grep -Eq '^(managed-start|stop|relay-stop|remote-quiesce)' "$restore_dir/calls"; then fail "Running-container inspection changed lifecycle"; fi
}

test_upgrade_restore_replans_large_interrupted_ledger() {
  begin_test "upgrade restore rebuilds and saves a missing plan from large recovery records"
  load_agentctl_functions
  local restore_dir large_manifest ledger source
  setup_upgrade_restore_fixture
  run_agent_sh_in_container() {
    [ "$*" = 'unit-test-container recovery manifest' ] || fail "Unexpected manifest request: $*"
    printf '%s\n' "$large_manifest"
  }

  # Exceed macOS's total argument limit and Linux's per-argument limit.
  large_manifest="$(jq -cn '{
    manifest_schema_version: 1, system: {package_manager: "dpkg", requested_packages: []},
    package_details: [range(10000) | {name: ("fixture-package-" + tostring), version: "1.0"}]
  }')"
  ledger="$(jq -c '.plans[0].source_record_id = "older"' "$restore_dir/ledger")"
  source="$(jq -c '. + {record_id: "older"}' <<<"$large_manifest")"
  ledger="$(recovery_append_source "$ledger" "$source")"
  source="$(jq -c '. + {record_id: "interrupted", system: (.system + {requested_packages: ["fixture-package-1"]})}' <<<"$large_manifest")"
  ledger="$(recovery_append_source "$ledger" "$source")"
  printf '%s\n' "$ledger" >"$restore_dir/ledger"

  run_capture upgrade_restore_cmd --name unit-test-container --replan --restore-version-policy locked
  assert_status 0
  assert_contains "Recovery plan saved"
  assert_contains "upgrade restore --name unit-test-container --interactive --restore-version-policy locked"
  [ ! -f "$restore_dir/running" ] || fail "Replanning left the stopped container running"
  if grep -Fxq apply "$restore_dir/calls"; then fail "Replanning installed packages"; fi
  jq -e '
    (.records | map(.record_id)) == ["older", "interrupted"]
    and (.plans | length) == 2
    and .plans[-1].source_record_id == "interrupted"
    and .plans[-1].policy == "locked"
    and any(.plans[-1].actions[]; .id == "os:dpkg:fixture-package-1" and .status == "pending")
  ' "$restore_dir/ledger" >/dev/null || fail "Replanning lost source history or package intent"
  run_capture upgrade_restore_cmd --name unit-test-container --all-compatible --restore-version-policy locked
  assert_status 0
  jq -e 'any(.plans[-1].actions[]; .id == "runtime:example" and .status == "restored")' \
    "$restore_dir/ledger" >/dev/null || fail "Restore could not update the large ledger"

  run_capture upgrade_restore_cmd --name unit-test-container --replan
  assert_status 0
  assert_contains "A recovery plan already exists"
  jq -e '(.plans | length) == 2' "$restore_dir/ledger" >/dev/null || fail "Replanning duplicated the current plan"
}

test_upgrade_restore_requires_plan_for_latest_offline_inventory() {
  begin_test "upgrade restore requires a current plan after offline target inspection fails"
  load_agentctl_functions
  local restore_dir prior_plan mode
  setup_upgrade_restore_fixture
  run_agent_sh_in_container() {
    [ "$*" = 'unit-test-container recovery manifest' ] || fail "Unexpected manifest request: $*"
    printf '%s\n' '{"manifest_schema_version":1,"system":{"package_manager":"apk"},"python_environment":{"python":"Python 3.14.1","packages":[]}}'
  }
  for prior_plan in false true; do
    : >"$restore_dir/calls"
    jq -n --argjson prior "$prior_plan" '{
      ledger_schema_version:1,
      records:([{record_id:"older"}] + [{
        record_id:"offline",target_image:"agent-python",capture_limitations:["python-lock"],
        system:{package_manager:"apk"},
        python_environment:{python:"unknown",packages:[{name:"latest",version:"1.0",requested:true}]}
      }]),
      plans:(if $prior then [{source_record_id:"older",actions:[
        {id:"runtime:example",kind:"runtime",name:"example",status:"pending",default_selected:true}
      ]}] else [] end)
    }' >"$restore_dir/ledger"
    for mode in --status --interactive --all-compatible; do
      run_capture upgrade_restore_cmd --name unit-test-container "$mode"
      assert_status 1
      assert_contains "latest source inventory in unit-test-container has no recovery plan"
      assert_contains "upgrade restore --name unit-test-container --replan"
      assert_contains "then use --status"
      assert_not_contains "runtime:example"
      [ ! -f "$restore_dir/running" ] || fail "Stale plan check left the container running"
    done
    if grep -Eq '^(apply|write)$' "$restore_dir/calls"; then fail "Stale plan changed recovery state"; fi
    run_capture upgrade_restore_cmd --name unit-test-container --history
    assert_status 0
    assert_contains "offline"
    run_capture upgrade_restore_cmd --name unit-test-container --replan
    assert_status 0
    jq -e '.plans[-1].source_record_id == "offline"' "$restore_dir/ledger" >/dev/null \
      || fail "Replan did not use the latest inventory"
    run_capture upgrade_restore_cmd --name unit-test-container --status
    assert_status 0
    assert_contains $'latest\t1.0\ttrue'
    assert_not_contains "--replan"
  done
}

test_recovery_write_ledger_preserves_previous_state_on_transfer_failure() {
  begin_test "recovery only replaces the ledger after a successful interactive stdin transfer"
  load_agentctl_functions
  local ledger_dir transfer_failure
  local original='{"ledger_schema_version":1,"records":[],"plans":[]}'
  local updated='{"ledger_schema_version":1,"records":[{"record_id":"new"}],"plans":[]}'
  ledger_dir="$(new_workdir)"
  register_dir_cleanup "$ledger_dir"
  RECOVERY_LEDGER_FILE="$ledger_dir/ledger.json"
  mkdir "$ledger_dir/bin"
  printf '%s\n' '#!/bin/sh' 'test "$1" = coder:coder' >"$ledger_dir/bin/chown"
  chmod +x "$ledger_dir/bin/chown"

  CONTAINER_CMD=container
  container() {
    local interactive=0
    [ "$1" = exec ] || fail "Unexpected container command: $*"
    shift
    if [ "$1" = -i ]; then interactive=1; shift; fi
    [ "$1 $2 $3" = "-u 0 unit-test-container" ] || fail "Unexpected container exec target: $*"
    shift 3
    if [[ "$*" == *'cat >'* ]]; then
      [ "$interactive" -eq 1 ] || fail "Ledger transfer must attach stdin"
      if [ "$transfer_failure" = truncated ]; then
        cat >/dev/null
        printf '%s' '{"ledger_schema_version":' | "$@"
        return
      fi
      "$@" || return $?
      if [ "$transfer_failure" = transport ]; then return 45; fi
      return 0
    fi
    PATH="$ledger_dir/bin:$PATH" "$@"
  }

  printf '%s\n' "$original" >"$RECOVERY_LEDGER_FILE"
  for transfer_failure in transport truncated; do
    run_capture recovery_write_ledger unit-test-container "$updated"
    assert_status 1
    [ "$(cat "$RECOVERY_LEDGER_FILE")" = "$original" ] || fail "Failed transfer changed the saved ledger"
    [ -z "$(find "$ledger_dir" -name 'ledger.json.*')" ] || fail "Failed transfer left a temporary ledger"
  done
  transfer_failure=""
  run_capture recovery_write_ledger unit-test-container "$updated"
  assert_status 0
  [ "$(cat "$RECOVERY_LEDGER_FILE")" = "$updated" ] || fail "Successful transfer did not replace the ledger"
}

test_upgrade_restore_dry_run_and_conflicting_options_do_not_mutate() {
  begin_test "upgrade restore dry-run stays stopped and conflicting modes fail before mutation"
  load_agentctl_functions
  local restore_dir
  setup_upgrade_restore_fixture
  run_capture upgrade_restore_cmd --name unit-test-container --dry-run
  assert_status 1
  assert_contains 'dry-run will not start it'
  assert_contains 'start --name unit-test-container'
  if grep -Eq 'managed-start|^read$|^write$|^apply$' "$restore_dir/calls"; then fail "Stopped dry-run touched container state"; fi
  : >"$restore_dir/running"
  : >"$restore_dir/calls"
  run_capture upgrade_restore_cmd --name unit-test-container --dry-run
  assert_status 0
  assert_contains 'Upgrade recovery plan'
  if grep -Eq '^write$|^apply$' "$restore_dir/calls"; then fail "Running dry-run mutated recovery state"; fi
  : >"$restore_dir/calls"
  run_capture upgrade_restore_cmd --name unit-test-container --dry-run --dismiss runtime:example
  assert_status 1
  assert_contains 'Cannot combine upgrade restore modes'
  [ ! -s "$restore_dir/calls" ] || fail "Conflicting options reached lifecycle work"
  run_capture upgrade_restore_cmd --name unit-test-container --status --restore-version-policy locked
  assert_status 1
  assert_contains 'requires a recovery installation'
}

test_upgrade_restore_failures_cleanup_and_report_distinct_errors() {
  begin_test "upgrade restore distinguishes ledger errors and cleans up startup, write and selected-action failures"
  load_agentctl_functions
  local restore_dir restore_failure expected
  setup_upgrade_restore_fixture
  for restore_failure in start health read write apply; do
    : >"$restore_dir/calls"
    run_capture upgrade_restore_cmd --name unit-test-container --all-compatible
    assert_status 1
    case "$restore_failure" in
      start) expected='Unable to start container' ;;
      health) expected='Container startup failed' ;;
      read) expected='Unable to read upgrade recovery ledger' ;;
      write) expected='Unable to save upgrade recovery ledger' ;;
      apply) expected='Recovery has 1 failed action(s)' ;;
    esac
    assert_contains "$expected"
    assert_not_contains 'No upgrade recovery ledger found'
    [ ! -f "$restore_dir/running" ] || fail "Failure $restore_failure leaked running container"
    [ "$(tail -3 "$restore_dir/calls")" = $'relay-stop\nmcp-unlock\nremote-unlock' ] || fail "Failure $restore_failure leaked services/locks"
  done
  jq -e '.plans[-1].actions[0].status == "failed"' "$restore_dir/ledger" >/dev/null || fail "Failed action was not saved before exit"
  restore_failure=''
  printf broken >"$restore_dir/ledger"
  run_capture upgrade_restore_cmd --name unit-test-container --status
  assert_status 1
  assert_contains 'Invalid or unsupported upgrade recovery ledger'
  [ ! -f "$restore_dir/running" ] || fail "Invalid ledger leaked running container"
  printf '%s' '{"ledger_schema_version":1,"plans":[]}' >"$restore_dir/ledger"
  run_capture upgrade_restore_cmd --name unit-test-container --status
  assert_status 1
  assert_contains 'No recovery plan found'
  rm "$restore_dir/ledger"
  run_capture upgrade_restore_cmd --name unit-test-container --status
  assert_status 1
  assert_contains 'No upgrade recovery ledger found'
  restore_failure=exec
  run_capture upgrade_restore_cmd --name unit-test-container --status
  assert_status 1
  assert_contains 'Unable to inspect upgrade recovery ledger'
  assert_not_contains 'No upgrade recovery ledger found'
  [ ! -f "$restore_dir/running" ] || fail "Ledger failures leaked running container"
}

test_upgrade_restore_interrupt_cleans_up() {
  begin_test "upgrade restore interruption restores stopped state and releases managed services"
  load_agentctl_functions
  local restore_dir restore_failure=signal
  setup_upgrade_restore_fixture
  run_capture upgrade_restore_cmd --name unit-test-container --all-compatible
  assert_status 143
  [ ! -f "$restore_dir/running" ] || fail "Interrupt leaked running container"
  [ "$(tail -5 "$restore_dir/calls")" = $'remote-quiesce\nstop\nrelay-stop\nmcp-unlock\nremote-unlock' ] || fail "Interrupt leaked managed services or locks"
  restore_failure=''
  remote_control_quiesce_preserving_desired() { die "Injected service cleanup failure"; }
  run_capture upgrade_restore_cmd --name unit-test-container --status
  assert_status 1
  assert_contains 'Unable to finish recovery cleanup'
  [ ! -f "$restore_dir/running" ] || fail "Cleanup error skipped container stop"
  [ "$(tail -4 "$restore_dir/calls")" = $'stop\nrelay-stop\nmcp-unlock\nremote-unlock' ] || fail "Cleanup error skipped release of services or locks"
}

test_upgrade_restore_reports_saved_failures_after_successful_subset() {
  begin_test "successful recovery subsets do not mislabel earlier failures as deferred"
  load_agentctl_functions
  local restore_dir restore_selection='runtime:example'
  setup_upgrade_restore_fixture
  jq -n '{ledger_schema_version:1, records:[], plans:[{actions:([range(52) | {id:("restored:" + tostring), status:"restored"}] + [{id:"runtime:example",status:"pending"},{id:"os:dpkg:libapt-pkg6.0t64",status:"failed"},{id:"os:dpkg:libassuan0",status:"failed"}])}]}' >"$restore_dir/ledger"
  run_capture upgrade_restore_cmd --name unit-test-container --all-compatible
  assert_status 0
  assert_contains 'Recovery summary: 53 restored, 2 failed, 0 deferred.'
  assert_contains 'Recovery has 2 failed action(s)'
  assert_not_contains 'deferred action(s)'
  run_capture recovery_completion_suffix "$(jq '.plans[-1]' "$restore_dir/ledger")"
  assert_status 0
  [ "$RUN_OUTPUT" = '; recovery incomplete (2 failed, 0 deferred)' ] || fail "Wrong completion suffix"
  run_capture recovery_report_outstanding unit-test-container '{"actions":[{"status":"pending"},{"status":"failed"}]}'
  assert_status 0
  assert_contains '1 failed action(s)'
  assert_contains '1 deferred action(s)'
  run_capture recovery_report_outstanding unit-test-container '{"actions":[{"status":"pending"}]}'
  assert_status 0
  assert_contains '1 deferred action(s)'
  assert_not_contains 'failed action(s)'
  run_capture recovery_completion_suffix '{"actions":[{"status":"restored"},{"status":"dismissed"}]}'
  assert_status 0
  [ -z "$RUN_OUTPUT" ] || fail "Complete recovery should not have an incomplete suffix"
}

test_upgrade_recovery_batches_compatible_os_packages() {
  begin_test "upgrade recovery batches compatible DPKG and APK packages"

  load_agentctl_functions
  recovery_dpkg_package_available() { return 0; }

  local call_log=""
  local plan='{"actions":[{"id":"os:dpkg:curl","kind":"os-package","name":"curl","provider":"dpkg"},{"id":"os:dpkg:tree","kind":"os-package","name":"tree","provider":"dpkg"},{"id":"os:apk:git","kind":"os-package","name":"git@edgecommunity=2.0","provider":"apk"},{"id":"os:apk:ripgrep","kind":"os-package","name":"ripgrep","provider":"apk"}]}'
  CONTAINER_CMD=container
  container() {
    call_log="${call_log}$*"$'\n'
    return 0
  }

  run_capture recovery_apply_selected unit-test-container "$plan" \
    $'os:dpkg:curl\nos:dpkg:tree\nos:apk:git\nos:apk:ripgrep' mixed

  assert_status 0
  [ "$(printf '%s' "$call_log" | grep -Fc 'DEBIAN_FRONTEND=noninteractive apt-get install -y "$@"')" -eq 1 ] \
    || fail "Expected one batched APT transaction, got: $call_log"
  printf '%s' "$call_log" | grep -Fq "sh curl tree" \
    || fail "Expected both DPKG packages in one transaction, got: $call_log"
  [ "$(printf '%s' "$call_log" | grep -Fc 'apk add --no-cache')" -eq 1 ] \
    || fail "Expected one batched APK transaction, got: $call_log"
  printf '%s' "$call_log" | grep -Fq "apk add --no-cache git@edgecommunity ripgrep" \
    || fail "Expected one unpinned mixed-policy APK transaction, got: $call_log"
  [ "$RECOVERY_RESTORED_IDS" = $'os:apk:git\nos:apk:ripgrep\nos:dpkg:curl\nos:dpkg:tree' ] \
    || fail "Expected every batched package action to be restored, got: $RECOVERY_RESTORED_IDS"
  [ -z "$RECOVERY_FAILED_IDS" ] || fail "Expected no failed package actions, got: $RECOVERY_FAILED_IDS"
}

test_upgrade_recovery_locked_apk_uses_captured_version_once() {
  begin_test "upgrade recovery locked APK normalizes constraints before applying the captured version"

  load_agentctl_functions

  local call_log=""
  local plan='{"actions":[{"id":"os:apk:go@customrepo=1.24","kind":"os-package","name":"go@customrepo=1.24","provider":"apk","version":"1.25.1-r0"}]}'
  CONTAINER_CMD=container
  container() {
    call_log="${call_log}$*"$'\n'
    return 0
  }

  run_capture recovery_apply_selected unit-test-container "$plan" 'os:apk:go@customrepo=1.24' locked

  assert_status 0
  printf '%s' "$call_log" | grep -Fq "apk add --no-cache go@customrepo=1.25.1-r0" \
    || fail "Expected one normalized locked APK constraint, got: $call_log"
  if printf '%s' "$call_log" | grep -Fq "go@customrepo=1.24=1.25.1-r0"; then
    fail "Did not expect doubled APK constraints: $call_log"
  fi
}

test_upgrade_recovery_verifies_each_package_after_batch_failure() {
  begin_test "upgrade recovery preserves per-package results after a failed batch"

  load_agentctl_functions
  recovery_dpkg_package_available() { return 0; }

  local call_log=""
  local plan='{"actions":[{"id":"os:dpkg:curl","kind":"os-package","name":"curl","provider":"dpkg"},{"id":"os:dpkg:tree","kind":"os-package","name":"tree","provider":"dpkg"}]}'
  CONTAINER_CMD=container
  container() {
    call_log="${call_log}$*"$'\n'
    case "$*" in
      *"apt-get update -o APT::Update::Error-Mode=any") return 0 ;;
      *"DEBIAN_FRONTEND=noninteractive apt-get install"*) return 1 ;;
      *"dpkg-query"*" curl") printf 'ii \t8.0\n'; return 0 ;;
      *"dpkg-query"*" tree") return 1 ;;
      *"apt-mark showmanual"*) printf 'curl\n'; return 0 ;;
      *) fail "Unexpected container invocation: $*" ;;
    esac
  }

  run_capture recovery_apply_selected unit-test-container "$plan" $'os:dpkg:curl\nos:dpkg:tree' mixed

  assert_status 1
  [ "$(printf '%s' "$call_log" | grep -Fc 'DEBIAN_FRONTEND=noninteractive apt-get install -y "$@"')" -eq 1 ] \
    || fail "Expected one failed APT transaction, got: $call_log"
  [ "$RECOVERY_RESTORED_IDS" = "os:dpkg:curl" ] \
    || fail "Expected installed package to be recorded as restored, got: $RECOVERY_RESTORED_IDS"
  [ "$RECOVERY_FAILED_IDS" = "os:dpkg:tree" ] \
    || fail "Expected missing package to remain failed, got: $RECOVERY_FAILED_IDS"
}

test_upgrade_recovery_rejects_false_success_after_failed_locked_batch() {
  begin_test "upgrade recovery rejects automatic and wrong-version packages after a failed locked batch"

  load_agentctl_functions
  recovery_dpkg_package_available() { return 0; }

  local plan='{"actions":[{"id":"os:dpkg:auto","kind":"os-package","name":"auto","provider":"dpkg","version":"1.0"},{"id":"os:dpkg:wrong","kind":"os-package","name":"wrong","provider":"dpkg","version":"2.0"},{"id":"os:dpkg:exact","kind":"os-package","name":"exact","provider":"dpkg","version":"3.0"}]}'
  CONTAINER_CMD=container
  container() {
    case "$*" in
      *"apt-get update -o APT::Update::Error-Mode=any") return 0 ;;
      *"DEBIAN_FRONTEND=noninteractive apt-get install"*) return 1 ;;
      *"dpkg-query"*" auto") printf 'ii \t1.0\n'; return 0 ;;
      *"dpkg-query"*" wrong") printf 'ii \t1.5\n'; return 0 ;;
      *"dpkg-query"*" exact") printf 'ii \t3.0\n'; return 0 ;;
      *"apt-mark showmanual"*) printf 'wrong\nexact\n'; return 0 ;;
      *) fail "Unexpected container invocation: $*" ;;
    esac
  }

  run_capture recovery_apply_selected unit-test-container "$plan" \
    $'os:dpkg:auto\nos:dpkg:wrong\nos:dpkg:exact' locked

  assert_status 1
  [ "$RECOVERY_RESTORED_IDS" = "os:dpkg:exact" ] \
    || fail "Expected only the manual exact-version package restored, got: $RECOVERY_RESTORED_IDS"
  [ "$RECOVERY_FAILED_IDS" = $'os:dpkg:auto\nos:dpkg:wrong' ] \
    || fail "Expected automatic and wrong-version packages to remain failed, got: $RECOVERY_FAILED_IDS"
}

test_upgrade_recovery_applies_actions_in_dependency_order() {
  begin_test "upgrade recovery applies repositories packages features runtimes and Python in order"

  load_agentctl_functions

  local call_log=""
  local plan='{"actions":[{"id":"python:httpx","kind":"python-package","name":"httpx","version":"0.28.1"},{"id":"runtime:claude","kind":"runtime","name":"claude"},{"id":"feature:office","kind":"feature","name":"office"},{"id":"os:apk:tree","kind":"os-package","name":"tree","provider":"apk"},{"id":"apk-repository:@edgecommunity https://example.test/community","kind":"apk-repository","name":"@edgecommunity https://example.test/community"}]}'
  CONTAINER_CMD=container
  SETPRIV_ARGS=(setpriv)
  container() {
    case "$*" in
      *"/etc/apk/repositories"*) call_log="${call_log}repository"$'\n'; return 1 ;;
      *"apk add --no-cache tree"*) call_log="${call_log}os-package"$'\n'; return 0 ;;
      *"pip install"*) call_log="${call_log}python-package"$'\n'; return 0 ;;
      *) fail "Unexpected container invocation: $*" ;;
    esac
  }
  run_agent_sh_in_container_root() {
    call_log="${call_log}feature"$'\n'
    return 0
  }
  install_runtime_in_container() {
    call_log="${call_log}runtime"$'\n'
    return 0
  }

  run_capture recovery_apply_selected unit-test-container "$plan" \
    $'python:httpx\nruntime:claude\nfeature:office\nos:apk:tree\napk-repository:@edgecommunity https://example.test/community' mixed

  assert_status 1
  [ "$call_log" = $'repository\nos-package\nfeature\nruntime\npython-package\n' ] \
    || fail "Expected dependency-safe recovery order, got: $call_log"
  [ "$RECOVERY_FAILED_IDS" = "apk-repository:@edgecommunity https://example.test/community" ] \
    || fail "Expected failed repository accounting, got: $RECOVERY_FAILED_IDS"
  [ "$RECOVERY_RESTORED_IDS" = $'os:apk:tree\nfeature:office\nruntime:claude\npython:httpx' ] \
    || fail "Expected later per-action accounting to continue, got: $RECOVERY_RESTORED_IDS"
}

test_upgrade_recovery_runtime_install_preserves_preferred_runtime() {
  begin_test "upgrade recovery installs runtimes without changing the preferred runtime"

  load_agentctl_functions

  local normal_install_called=0
  local skip_preferred_install_called=0
  local preferred_runtime="codex"
  local plan='{"actions":[{"id":"runtime:claude","kind":"runtime","name":"claude"}]}'

  runtime_install_memory_pressure_limit() { return 1; }
  recovery_apply_os_package_batch() { return 0; }
  run_agent_sh_in_container() {
    normal_install_called=1
    preferred_runtime="$4"
  }
  run_agent_sh_in_container_env() {
    [ "$2" = "AGENTCTL_SKIP_PREFERRED_SET=1" ] \
      && [ "$3" = "--" ] \
      && [ "$4" = "runtime" ] \
      && [ "$5" = "install" ] \
      && [ "$6" = "claude" ] \
      || fail "Expected recovery runtime install to skip preference changes, got: $*"
    skip_preferred_install_called=1
  }

  run_capture recovery_apply_selected unit-test-container "$plan" runtime:claude mixed

  assert_status 0
  [ "$normal_install_called" -eq 0 ] \
    || fail "Did not expect recovery to use a preference-changing runtime install"
  [ "$skip_preferred_install_called" -eq 1 ] \
    || fail "Expected recovery to use the skip-preference runtime install path"
  [ "$preferred_runtime" = "codex" ] \
    || fail "Expected preferred runtime to remain codex, got: $preferred_runtime"
  [ "$RECOVERY_RESTORED_IDS" = "runtime:claude" ] \
    || fail "Expected Claude recovery to be recorded as restored, got: $RECOVERY_RESTORED_IDS"
}

test_upgrade_recovery_restores_deferred_preferred_runtime() {
  begin_test "upgrade recovery reselects a successfully restored preferred runtime"

  load_agentctl_functions

  local install_status=0
  local preferred_set=""
  local plan='{"actions":[{"id":"runtime:claude","kind":"runtime","name":"claude","restore_preference":true}]}'

  recovery_apply_os_package_batch() { return 0; }
  install_runtime_in_container() {
    [ "$3" = "1" ] || fail "Expected recovery installation to skip its implicit preference change"
    return "$install_status"
  }
  set_preferred_runtime_in_container() {
    preferred_set="$2"
  }

  run_capture recovery_apply_selected unit-test-container "$plan" runtime:claude mixed

  assert_status 0
  [ "$preferred_set" = "claude" ] \
    || fail "Expected a successfully restored preferred runtime to be reselected, got: $preferred_set"
  [ "$RECOVERY_RESTORED_IDS" = "runtime:claude" ] \
    || fail "Expected Claude recovery to be recorded as restored, got: $RECOVERY_RESTORED_IDS"

  install_status=42
  preferred_set=""
  run_capture recovery_apply_selected unit-test-container "$plan" runtime:claude mixed

  assert_status 1
  [ -z "$preferred_set" ] \
    || fail "Did not expect a failed runtime restoration to change the preferred runtime"
  [ "$RECOVERY_FAILED_IDS" = "runtime:claude" ] \
    || fail "Expected failed Claude recovery to remain retryable, got: $RECOVERY_FAILED_IDS"
}

test_install_runtime_in_container_propagates_install_failure() {
  begin_test "runtime installation helper propagates normal and skip-preference failures"

  load_agentctl_functions

  runtime_install_memory_pressure_limit() { return 1; }
  run_agent_sh_in_container() { return 42; }
  run_agent_sh_in_container_env() { return 43; }

  run_capture install_runtime_in_container unit-test-container claude
  assert_status 42

  run_capture install_runtime_in_container unit-test-container claude 1
  assert_status 43
}

test_upgrade_recovery_retries_failed_actions() {
  begin_test "upgrade recovery makes failed compatible actions retryable"

  load_agentctl_functions

  local ledger
  local target
  ledger='{"ledger_schema_version":1,"records":[{"record_id":"next","system":{"package_manager":"apk","installed_runtimes":[],"installed_features":[],"requested_packages":[]},"python_environment":null}],"plans":[{"actions":[{"id":"os:apk:tree","kind":"os-package","name":"tree","provider":"apk","default_selected":true,"status":"failed"}]}]}'
  target='{"system":{"package_manager":"apk","installed_runtimes":[],"installed_features":[],"requested_packages":[]},"python_environment":null}'

  run_capture recovery_plan_json "$ledger" "$target" mixed
  assert_status 0
  printf '%s' "$RUN_OUTPUT" | jq -e '.actions[] | select(.id == "os:apk:tree") | .status == "pending" and .default_selected == true' >/dev/null \
    || fail "Expected failed compatible action to become retryable, got: $RUN_OUTPUT"
}

test_upgrade_recovery_restore_selects_failed_actions() {
  begin_test "upgrade recovery restore selects failed actions for retry"

  load_agentctl_functions

  run_capture recovery_selected_ids \
    '{"actions":[{"id":"os:apk:tree","kind":"os-package","name":"tree","default_selected":true,"status":"failed"}]}' \
    default
  assert_status 0
  [ "$RUN_OUTPUT" = "os:apk:tree" ] \
    || fail "Expected --all-compatible recovery to retry failed default action, got: $RUN_OUTPUT"
}

test_upgrade_recovery_interactive_all_confirms_repository_actions() {
  begin_test "upgrade --restore=all selects the same actions as interactive all"

  load_agentctl_functions

  local plan='{"actions":[{"id":"os:apk:tree","default_selected":true,"status":"pending"},{"id":"apk-repository:@edge https://example.test","default_selected":false,"status":"requires-confirmation"},{"id":"os:apk:nano@edge","default_selected":false,"status":"requires-confirmation"},{"id":"manual:repo","default_selected":false,"status":"manual-required"},{"id":"os:dpkg:sqlite3","default_selected":false,"status":"incompatible"}]}'
  local table=$'os:apk:tree\tpackage\napk-repository:@edge https://example.test\trepository\nos:apk:nano@edge\ttagged package'
  local all_selected

  run_capture recovery_ids_for_interactive_answer "$plan" "$table" ""
  assert_status 0
  [ "$RUN_OUTPUT" = "os:apk:tree" ] \
    || fail "Expected the empty answer to keep the recommended selection, got: $RUN_OUTPUT"

  run_capture recovery_ids_for_interactive_answer "$plan" "$table" all
  assert_status 0
  [ "$RUN_OUTPUT" = $'os:apk:tree\napk-repository:@edge https://example.test\nos:apk:nano@edge' ] \
    || fail "Expected explicit all to include confirmation-required actions, got: $RUN_OUTPUT"
  all_selected="$RUN_OUTPUT"

  run_capture recovery_selected_ids "$plan" all
  assert_status 0
  [ "$RUN_OUTPUT" = "$all_selected" ] || fail "Expected --restore=all to match interactive all"

  run_capture "$AGENTCTL" upgrade --restore=all --no-restore
  assert_status 1
  assert_contains "Cannot combine --restore or --restore=all with --no-restore"
}

test_upgrade_recovery_reports_export_capture_limitations() {
  begin_test "upgrade recovery reports stopped export capture limitations"

  load_agentctl_functions

  local ledger
  local target
  ledger='{"ledger_schema_version":1,"records":[{"record_id":"exported","capture_limitations":["apt-sources","python-lock"],"system":{"package_manager":"dpkg","installed_runtimes":[],"installed_features":[],"requested_packages":[]},"apt_sources":[],"python_environment":{"path":"/opt/venv","python":"unknown","packages":[],"freeze":[]}}]}'
  target='{"system":{"package_manager":"dpkg","installed_runtimes":[],"installed_features":[],"requested_packages":[]},"apt_sources":[],"python_environment":{"path":"/opt/venv","python":"Python 3.14.1","packages":[]}}'

  run_capture recovery_plan_json "$ledger" "$target" mixed
  assert_status 0
  printf '%s' "$RUN_OUTPUT" | jq -e '
    (.actions[] | select(.id == "manual:apt-sources") | .status == "manual-required")
    and (.actions[] | select(.id == "manual:python-lock") | .status == "manual-required")
  ' >/dev/null || fail "Expected explicit manual recovery items for stopped export limitations, got: $RUN_OUTPUT"
  assert_not_contains "inspect the backup image"
}

test_upgrade_restore_reviews_manual_python_inventory() {
  begin_test "upgrade restore shows the saved offline Python inventory and avoids empty retries"
  load_agentctl_functions
  local restore_dir restore_selection=""
  setup_upgrade_restore_fixture
  jq -n '{
    ledger_schema_version:1,
    records:[
      {record_id:"older",python_environment:{packages:[{name:"unrelated",version:"3.0",requested:true}]}},
      {record_id:"offline", capture_limitations:["python-lock"],
       python_environment:{packages:[{name:"example",version:"1.0",requested:true},
                                     {name:"dependency",version:"2.0",requested:false}]}}
    ],
    plans:[{source_record_id:"offline", actions:[
      {id:"manual:python-lock",kind:"manual-recovery",status:"manual-required",
       name:"Exact /opt/venv package lock (inspect the backup image)"}
    ]}]
  }' >"$restore_dir/ledger"
  run_capture upgrade_restore_cmd --name unit-test-container --interactive
  assert_status 0
  assert_contains "No items are selectable"
  assert_contains "upgrade restore --name unit-test-container --status"
  assert_not_contains "--interactive"
  run_capture upgrade_restore_cmd --name unit-test-container --status
  assert_status 0
  assert_contains "Python version unverified, no exact lock"
  assert_contains $'example\t1.0\ttrue'
  assert_contains $'dependency\t2.0\tfalse'
  assert_not_contains "unrelated"
  assert_not_contains "inspect the backup image"
  if grep -Eq '^(apply|write)$' "$restore_dir/calls"; then fail "Review changed the ledger"; fi

  run_capture recovery_report_outstanding unit-test-container \
    '{"actions":[{"id":"manual:python-lock","status":"manual-required"},{"id":"runtime:example","status":"pending"}]}'
  assert_status 0
  assert_contains "upgrade restore --name unit-test-container --interactive"
  assert_contains "Use --status to review distributions"
}

test_shared_assertions_handle_long_output() {
  begin_test "shared assertions preserve results with long output and early matches"
  local long_output="" status=0 assertion=""
  long_output="$(awk 'BEGIN { print "early.literal[42]"; for (i=0; i<32768; i++) print "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789--"; print "last-marker" }')"
  RUN_OUTPUT="$long_output"
  assert_contains 'early.literal[42]'
  assert_contains 'last-marker'
  assert_matches '^early[.]literal\[42\]$'
  assert_not_contains 'absent-marker'
  assert_not_contains 'earlyXliteral4'
  for assertion in contains_missing regex_missing negative_match; do
    status=0
    (
      case "$assertion" in
        contains_missing) assert_contains 'absent-marker' ;;
        regex_missing) assert_matches '^absent-marker$' ;;
        negative_match) assert_not_contains 'early.literal[42]' ;;
      esac
    ) >/dev/null 2>&1 || status=$?
    [ "$status" -eq 1 ] || fail "Expected $assertion to fail, got $status"
  done
  RUN_OUTPUT='-leading-option'
  assert_contains '-leading-option'
  assert_matches '^-leading-option$'
  RUN_OUTPUT=''
  assert_not_contains 'absent-marker'
  status=0
  (assert_matches '^$') >/dev/null 2>&1 || status=$?
  [ "$status" -eq 1 ] || fail "Empty output must not acquire a synthetic blank line"
}

test_shared_container_checks_drain_long_output() {
  begin_test "shared container checks consume long listings and preserve producer failures"
  local fixture="" status=0 previous_container_cmd="$CONTAINER_CMD"
  fixture="$(mktemp "${TMPDIR:-/tmp}/agentctl-listing.XXXXXX")"
  register_dir_cleanup "$fixture"
  awk 'BEGIN { print "fixture running"; for (i=0; i<32768; i++) print "another-container running padding-padding-padding-padding-padding" }' >"$fixture"
  CONTAINER_CMD=unit_container_listing
  unit_container_listing() { cat "$fixture"; }
  container_exists fixture || fail "Lost existing container in long listing"
  container_running fixture || fail "Lost running container in long listing"
  if container_exists absent; then fail "Found an absent container"; fi
  if container_running absent; then fail "Found an absent running container"; fi
  unit_container_listing() { cat "$fixture"; return 7; }
  status=0
  container_exists fixture || status=$?
  [ "$status" -eq 7 ] || fail "Lost listing command failure: $status"
  CONTAINER_CMD="$previous_container_cmd"
  unset -f unit_container_listing
}

test_upgrade_completion_test_helpers() {
  begin_test "upgrade completion assertions accept deferred recovery but reject failures"
  local completion="" output="" status=0
  for completion in 'Upgrade complete' 'Upgrade complete; recovery incomplete (0 failed, 1 deferred)'; do
    RUN_OUTPUT="build output
$completion: fixture (backup image: fixture-backup)"
    assert_upgrade_complete 'fixture (backup image: fixture-backup)'
    [ "$(extract_backup_image)" = fixture-backup ] || fail "Could not extract backup from $completion"
    RUN_OUTPUT="$completion: fixture (backup skipped)"
    assert_upgrade_complete 'fixture (backup skipped)'
  done
  for completion in \
    'Upgrade complete; recovery incomplete (1 failed, 0 deferred)' \
    'Upgrade complete; recovery incomplete (ledger unavailable)' \
    'Upgrade complete; recovery incomplete (target inspection failed)' \
    'Upgrade complete; recovery incomplete (0 failed, bogus deferred)' \
    'Not complete'; do
    RUN_OUTPUT="$completion: fixture (backup image: fixture-backup)"
    status=0
    output="$(assert_upgrade_complete 'fixture (backup image: fixture-backup)' 2>&1)" || status=$?
    [ "$status" -ne 0 ] || fail "Accepted invalid completion: $completion"
  done
  RUN_OUTPUT='Upgrade complete: another-container (backup image: fixture-backup)'
  status=0
  output="$(assert_upgrade_complete 'fixture (backup image: fixture-backup)' 2>&1)" || status=$?
  [ "$status" -ne 0 ] || fail "Accepted completion for the wrong container"
  RUN_OUTPUT='Upgrade complete; recovery incomplete (2 failed, 1 deferred): fixture (backup image: fixture-backup)'
  [ "$(extract_backup_image)" = fixture-backup ] || fail "Lost backup reference when recovery failed"
}

test_container_compat_harness() {
  begin_test "real-runtime compatibility harness supervision and reporting"
  run_capture env COMPAT_TEST_BASH="$BASH" "$BASH" "$TEST_ROOT/tests/run-container-compat-unit-tests.sh"
  assert_status 0
  assert_contains "Compatibility harness checks passed"
}

test_agentvm_command_routes_help_without_a_mac_build() {
  begin_test "AgentVM command routes help without a Mac build"
  run_capture "$BASH" "$AGENTCTL_IMPL" --help
  assert_status 0
  assert_contains "Create and manage local macOS virtual machines"

  run_capture "$BASH" "$AGENTCTL_IMPL" vm create --help
  assert_status 0
  assert_contains "create --ipsw FILE"
  assert_contains "create --base BASE"
  assert_contains "--guest-user NAME --password-stdin"
  assert_contains "--enable-ssh|--install-guest"

  run_capture "$BASH" "$AGENTCTL_IMPL" vm start --help
  assert_status 0
  assert_contains "start --name NAME [--headless] [--no-network] [--password-stdin]"
  assert_contains "[--allow-exec|--no-exec] [--wait-for-guest [--guest-timeout SECONDS]]"

  run_capture "$BASH" "$AGENTCTL_IMPL" vm exec --help
  assert_status 0
  assert_contains "exec --name NAME [--tty] -- COMMAND [ARGUMENT ...]"

  run_capture "$BASH" "$AGENTCTL_IMPL" vm share --help
  assert_status 0
  assert_contains "share add --name NAME --folder PATH [--share-name NAME] [--read-write] [--this-boot]"
  assert_contains "share list --name NAME"
  assert_contains "share verify --name NAME --share-name NAME --file RELATIVE_PATH"
  assert_contains "share disconnect --name NAME --share-name NAME --confirm"
  assert_contains "share reconnect --name NAME --share-name NAME --confirm"
  assert_contains "share remove --name NAME --share-name NAME [--confirm]"
  assert_contains "Open writes may fail. Mac files stay in place."

  run_capture "$BASH" "$AGENTCTL_IMPL" vm xcode-mcp --help
  assert_status 0
  assert_contains "xcode-mcp --name NAME --approval ordinary"
  assert_contains "xcode-mcp --name NAME --approval all-agents --confirm-all-agents"

  run_capture "$BASH" "$AGENTCTL_IMPL" vm manager --help
  assert_status 0
  assert_contains "  manager"

  run_capture "$BASH" "$AGENTCTL_IMPL" vm chatgpt --help
  assert_status 0
  assert_contains "chatgpt sign-in [--add|ID]"
  assert_contains "chatgpt status | accounts | models"

  run_capture "$BASH" "$AGENTCTL_IMPL" vm codex --help
  assert_status 0
  assert_contains "codex --name NAME --online [--tty] [--model SLUG]"
  assert_contains "codex --name NAME --online --serve"
  assert_contains "codex --name NAME --disable-relay"

  run_capture "$BASH" "$AGENTCTL_IMPL" vm base --help
  assert_status 0
  assert_contains "base save --vm NAME --name BASE"
  assert_contains "base test --name BASE"

  run_capture "$BASH" "$AGENTCTL_IMPL" vm unknown-command
  assert_status 1
  assert_contains "Unknown command unknown-command"
}

main() {
  log "Using agentctl at $AGENTCTL"
  log "Using agentctl implementation at $AGENTCTL_IMPL"
  if [ -n "$TEST_FILTER" ]; then
    log "Filtering unit tests by: $TEST_FILTER"
  fi
  if [ -n "$TEST_START_FROM" ]; then
    log "Running unit tests from: $TEST_START_FROM"
  fi

  run_selected_test test_container_compat_harness "test_container_compat_harness"
  run_selected_test test_agentvm_command_routes_help_without_a_mac_build "test_agentvm_command_routes_help_without_a_mac_build"
  run_selected_test test_shared_assertions_handle_long_output "test_shared_assertions_handle_long_output"
  run_selected_test test_shared_container_checks_drain_long_output "test_shared_container_checks_drain_long_output"
  run_selected_test test_upgrade_completion_test_helpers "test_upgrade_completion_test_helpers"
  run_selected_test test_run_config_wires_runtime_config_json "test_run_config_wires_runtime_config_json"
  run_selected_test test_run_project_cwd_maps_the_current_host_directory "test_run_project_cwd_maps_the_current_host_directory"
  run_selected_test test_run_cmd_wires_ollama_host_to_custom_command "test_run_cmd_wires_ollama_host_to_custom_command"
  run_selected_test test_run_help_reports_generic_runtime_config "test_run_help_reports_generic_runtime_config"
  run_selected_test test_run_help_reports_runtime_options "test_run_help_reports_runtime_options"
  run_selected_test test_run_reset_config_requires_confirmation_or_yes "test_run_reset_config_requires_confirmation_or_yes"
  run_selected_test test_reset_config_yes_requires_reset_config "test_reset_config_yes_requires_reset_config"
  run_selected_test test_ollama_help_reports_lifecycle_commands "test_ollama_help_reports_lifecycle_commands"
  run_selected_test test_run_start_ollama_wires_host_pre_exec "test_run_start_ollama_wires_host_pre_exec"
  run_selected_test test_run_start_ollama_accepts_diagnostics "test_run_start_ollama_accepts_diagnostics"
  run_selected_test test_run_ollama_diagnostics_validate_dependencies "test_run_ollama_diagnostics_validate_dependencies"
  run_selected_test test_run_start_ollama_rejects_incompatible_options "test_run_start_ollama_rejects_incompatible_options"
  run_selected_test test_ollama_listener_starts_gateway_bound_server "test_ollama_listener_starts_gateway_bound_server"
  run_selected_test test_ollama_listener_passes_diagnostics_to_server "test_ollama_listener_passes_diagnostics_to_server"
  run_selected_test test_ollama_listener_uses_container_default_route_gateway "test_ollama_listener_uses_container_default_route_gateway"
  run_selected_test test_ollama_listener_skips_healthy_gateway "test_ollama_listener_skips_healthy_gateway"
  run_selected_test test_ollama_listener_reports_missing_host_cli "test_ollama_listener_reports_missing_host_cli"
  run_selected_test test_ollama_listener_timeout_kills_unhealthy_process "test_ollama_listener_timeout_kills_unhealthy_process"
  run_selected_test test_ollama_listener_lock_recovers_stale_owner_and_observes_competing_health "test_ollama_listener_lock_recovers_stale_owner_and_observes_competing_health"
  run_selected_test test_ollama_listener_status_and_stop_manage_owned_listener "test_ollama_listener_status_and_stop_manage_owned_listener"
  run_selected_test test_ollama_listener_control_cleans_stale_and_preserves_unowned_processes "test_ollama_listener_control_cleans_stale_and_preserves_unowned_processes"
  run_selected_test test_ollama_listener_reports_dangling_session "test_ollama_listener_reports_dangling_session"
  run_selected_test test_ollama_start_restores_a_stopped_container "test_ollama_start_restores_a_stopped_container"
  run_selected_test test_ollama_cmd_dispatches_start_and_limits_name_option "test_ollama_cmd_dispatches_start_and_limits_name_option"
  run_selected_test test_ollama_start_accepts_diagnostics "test_ollama_start_accepts_diagnostics"
  run_selected_test test_ollama_listener_metadata_supports_diagnostics_and_legacy_records "test_ollama_listener_metadata_supports_diagnostics_and_legacy_records"
  run_selected_test test_ollama_listener_rejects_diagnostics_mismatch "test_ollama_listener_rejects_diagnostics_mismatch"
  run_selected_test test_ollama_listener_rejects_diagnostics_for_unmanaged_server "test_ollama_listener_rejects_diagnostics_for_unmanaged_server"
  run_selected_test test_ollama_stop_gateway_filter_leaves_other_listener_untouched "test_ollama_stop_gateway_filter_leaves_other_listener_untouched"
  run_selected_test test_ollama_listener_lock_recovers_pid_token_mismatch "test_ollama_listener_lock_recovers_pid_token_mismatch"
  run_selected_test test_ollama_listener_requires_its_unique_process_marker "test_ollama_listener_requires_its_unique_process_marker"
  run_selected_test test_exec_help_reports_stdio_option "test_exec_help_reports_stdio_option"
  run_selected_test test_remote_control_help_reports_experimental_commands "test_remote_control_help_reports_experimental_commands"
  run_selected_test test_remote_control_status_json_reports_missing_container "test_remote_control_status_json_reports_missing_container"
  run_selected_test test_remote_control_status_json_normalizes_connected_protocol_state "test_remote_control_status_json_normalizes_connected_protocol_state"
  run_selected_test test_remote_control_status_json_reports_healthy_server_as_running "test_remote_control_status_json_reports_healthy_server_as_running"
  run_selected_test test_remote_control_login_exec_preserves_arguments_and_codex_home "test_remote_control_login_exec_preserves_arguments_and_codex_home"
  run_selected_test test_remote_control_start_uses_login_environment_for_all_backends "test_remote_control_start_uses_login_environment_for_all_backends"
  run_selected_test test_remote_control_native_standalone_failure_falls_back_to_direct "test_remote_control_native_standalone_failure_falls_back_to_direct"
  run_selected_test test_remote_control_lock_recovers_abandoned_owner "test_remote_control_lock_recovers_abandoned_owner"
  run_selected_test test_remote_control_quiesce_stops_before_auth_sync "test_remote_control_quiesce_stops_before_auth_sync"
  run_selected_test test_remote_control_registry_rejects_traversal_and_unsafe_files "test_remote_control_registry_rejects_traversal_and_unsafe_files"
  run_selected_test test_remote_control_modern_stop_propagates_and_verifies_failures "test_remote_control_modern_stop_propagates_and_verifies_failures"
  run_selected_test test_remote_control_direct_stop_uses_owned_pid_when_health_is_down "test_remote_control_direct_stop_uses_owned_pid_when_health_is_down"
  run_selected_test test_remote_control_modern_capture_filters_candidates_and_rolls_back_failure "test_remote_control_modern_capture_filters_candidates_and_rolls_back_failure"
  run_selected_test test_remote_control_start_rolls_back_auto_started_container "test_remote_control_start_rolls_back_auto_started_container"
  run_selected_test test_remote_control_start_restores_mcp_for_stopped_container "test_remote_control_start_restores_mcp_for_stopped_container"
  run_selected_test test_remote_control_start_cleans_mcp_after_proxy_failure "test_remote_control_start_cleans_mcp_after_proxy_failure"
  run_selected_test test_remote_control_stop_refuses_unowned_direct_server "test_remote_control_stop_refuses_unowned_direct_server"
  run_selected_test test_remote_control_pair_json_normalizes_codex_response "test_remote_control_pair_json_normalizes_codex_response"
  run_selected_test test_rm_force_stops_running_container_before_remove "test_rm_force_stops_running_container_before_remove"
  run_selected_test test_rm_missing_container_reports_not_found_before_inspect "test_rm_missing_container_reports_not_found_before_inspect"
  run_selected_test test_run_cmd_wires_home_mount "test_run_cmd_wires_home_mount"
  run_selected_test test_doctor_help_reports_fix_option "test_doctor_help_reports_fix_option"
  run_selected_test test_agentctl_version_matches_version_file "test_agentctl_version_matches_version_file"
  run_selected_test test_doctor_host_reports_runtime_and_capabilities "test_doctor_host_reports_runtime_and_capabilities"
  run_selected_test test_storage_usage_parser_rejects_invalid_data_and_renders_valid_data "test_storage_usage_parser_rejects_invalid_data_and_renders_valid_data"
  run_selected_test test_doctor_host_tolerates_unsupported_storage_accounting "test_doctor_host_tolerates_unsupported_storage_accounting"
  run_selected_test test_doctor_host_rejects_malformed_supported_storage_data "test_doctor_host_rejects_malformed_supported_storage_data"
  run_selected_test test_jq_dependency_version_checks "test_jq_dependency_version_checks"
  run_selected_test test_host_address_reads_container_1_1_gateway "test_host_address_reads_container_1_1_gateway"
  run_selected_test test_host_address_supports_custom_network_subnet_fallback "test_host_address_supports_custom_network_subnet_fallback"
  run_selected_test test_host_address_handles_non_24_and_rejects_malformed_networks "test_host_address_handles_non_24_and_rejects_malformed_networks"
  run_selected_test test_network_json_normalization_reports_mode_subnets_and_ownership "test_network_json_normalization_reports_mode_subnets_and_ownership"
  run_selected_test test_network_create_adds_ownership_and_standard_options "test_network_create_adds_ownership_and_standard_options"
  run_selected_test test_network_selection_enforces_host_only_isolation "test_network_selection_enforces_host_only_isolation"
  run_selected_test test_network_remove_refuses_foreign_networks "test_network_remove_refuses_foreign_networks"
  run_selected_test test_container_network_specs_preserve_attachment_options "test_container_network_specs_preserve_attachment_options"
  run_selected_test test_container_network_names_propagates_inspect_failure "test_container_network_names_propagates_inspect_failure"
  run_selected_test test_online_run_and_host_alias_fail_closed_on_network_inspect_errors "test_online_run_and_host_alias_fail_closed_on_network_inspect_errors"
  run_selected_test test_network_text_names_emits_readable_ordered_records "test_network_text_names_emits_readable_ordered_records"
  run_selected_test test_inspect_json_helpers_handle_schema_shapes_and_invalid_input "test_inspect_json_helpers_handle_schema_shapes_and_invalid_input"
  run_selected_test test_socket_mapping_helpers_validate_parse_and_merge "test_socket_mapping_helpers_validate_parse_and_merge"
  run_selected_test test_run_container_passes_socket_mount_as_one_exact_argument "test_run_container_passes_socket_mount_as_one_exact_argument"
  run_selected_test test_published_socket_helpers_validate_parse_merge_and_inspect "test_published_socket_helpers_validate_parse_merge_and_inspect"
  run_selected_test test_published_socket_safe_lifecycle_helpers_refuse_collisions_and_report_leftovers "test_published_socket_safe_lifecycle_helpers_refuse_collisions_and_report_leftovers"
  run_selected_test test_run_container_passes_published_socket_as_one_exact_argument "test_run_container_passes_published_socket_as_one_exact_argument"
  run_selected_test test_shared_memory_size_helpers_normalize_and_compare_values "test_shared_memory_size_helpers_normalize_and_compare_values"
  run_selected_test test_container_shm_size_reads_apple_container_inspect_shape "test_container_shm_size_reads_apple_container_inspect_shape"
  run_selected_test test_container_ssh_enabled_reads_inspect_shapes "test_container_ssh_enabled_reads_inspect_shapes"
  run_selected_test test_configure_container_ssh_socket_preserves_private_access "test_configure_container_ssh_socket_preserves_private_access"
  run_selected_test test_upgrade_ssh_feature_preservation_decision "test_upgrade_ssh_feature_preservation_decision"
  run_selected_test test_shared_memory_support_check_fails_before_use "test_shared_memory_support_check_fails_before_use"
  run_selected_test test_run_container_passes_shared_memory_size_to_create "test_run_container_passes_shared_memory_size_to_create"
  run_selected_test test_run_container_passes_ssh_to_create "test_run_container_passes_ssh_to_create"
  run_selected_test test_create_cmd_delegates_initial_setup_to_the_first_run_path "test_create_cmd_delegates_initial_setup_to_the_first_run_path"
  run_selected_test test_run_container_stops_its_remote_control_and_mcp_lifecycle "test_run_container_stops_its_remote_control_and_mcp_lifecycle"
  run_selected_test test_configure_container_host_alias_replaces_stale_entry "test_configure_container_host_alias_replaces_stale_entry"
  run_selected_test test_migrate_legacy_runtime_config_files "test_migrate_legacy_runtime_config_files"
  run_selected_test test_migrate_legacy_runtime_config_files_preserves_source_on_copy_failure "test_migrate_legacy_runtime_config_files_preserves_source_on_copy_failure"
  run_selected_test test_runtime_default_files_apply_local_overrides "test_runtime_default_files_apply_local_overrides"
  run_selected_test test_run_container_refreshes_host_alias_before_exec "test_run_container_refreshes_host_alias_before_exec"
  run_selected_test test_container_agentctl_version_warning_distinguishes_image_and_tooling "test_container_agentctl_version_warning_distinguishes_image_and_tooling"
  run_selected_test test_new_container_launch_checks_agentctl_versions "test_new_container_launch_checks_agentctl_versions"
  run_selected_test test_start_and_restart_refresh_host_alias "test_start_and_restart_refresh_host_alias"
  run_selected_test test_rescue_help_reports_backup_image_options "test_rescue_help_reports_backup_image_options"
  run_selected_test test_run_model_wires_selected_model "test_run_model_wires_selected_model"
  run_selected_test test_run_rejects_non_url_ollama_host "test_run_rejects_non_url_ollama_host"
  run_selected_test test_build_help_reports_primary_base_images "test_build_help_reports_primary_base_images"
  run_selected_test test_image_reference_prefers_exact_registry_image "image references bypass stale annotations"
  run_selected_test test_build_cmd_uses_exact_images_and_propagates_failures "build exact references and failure propagation"
  run_selected_test test_build_cmd_passes_feature_list_only_to_requested_image "test_build_cmd_passes_feature_list_only_to_requested_image"
  run_selected_test test_build_cmd_rejects_incompatible_feature "test_build_cmd_rejects_incompatible_feature"
  run_selected_test test_build_cmd_passes_runtime_list_build_args "test_build_cmd_passes_runtime_list_build_args"
  run_selected_test test_build_cmd_expands_all_registered_runtimes "test_build_cmd_expands_all_registered_runtimes"
  run_selected_test test_build_cmd_all_rejects_manifest_filename_id_mismatch "test_build_cmd_all_rejects_manifest_filename_id_mismatch"
  run_selected_test test_build_cmd_uses_first_runtime_as_default_when_unspecified "test_build_cmd_uses_first_runtime_as_default_when_unspecified"
  run_selected_test test_build_cmd_default_runtime_alone_installs_only_that_runtime "test_build_cmd_default_runtime_alone_installs_only_that_runtime"
  run_selected_test test_build_cmd_rebuilds_existing_image_when_runtime_selection_is_overridden "test_build_cmd_rebuilds_existing_image_when_runtime_selection_is_overridden"
  run_selected_test test_build_cmd_rebuilds_and_snapshots_local_dependencies "test_build_cmd_rebuilds_and_snapshots_local_dependencies"
  run_selected_test test_build_cmd_snapshots_existing_image_when_timestamp_missing "test_build_cmd_snapshots_existing_image_when_timestamp_missing"
  run_selected_test test_build_cmd_skips_existing_image_when_timestamp_matches "test_build_cmd_skips_existing_image_when_timestamp_matches"
  run_selected_test test_build_cmd_recognizes_container_1_image_snapshot_schema "test_build_cmd_recognizes_container_1_image_snapshot_schema"
  run_selected_test test_container_lookup_uses_quiet_exact_ids "test_container_lookup_uses_quiet_exact_ids"
  run_selected_test test_run_cmd_runtime_selection_does_not_auto_install_for_new_container "test_run_cmd_runtime_selection_does_not_auto_install_for_new_container"
  run_selected_test test_run_cmd_runtime_selection_does_not_auto_install_for_existing_container "test_run_cmd_runtime_selection_does_not_auto_install_for_existing_container"
  run_selected_test test_build_cmd_warns_for_legacy_office_image "test_build_cmd_warns_for_legacy_office_image"
  run_selected_test test_build_cmd_rejects_runtime_override_snapshot_combo "test_build_cmd_rejects_runtime_override_snapshot_combo"
  run_selected_test test_build_cmd_rejects_default_runtime_outside_runtime_list "test_build_cmd_rejects_default_runtime_outside_runtime_list"
  run_selected_test test_run_cmd_rejects_invalid_runtime_config "test_run_cmd_rejects_invalid_runtime_config"
  run_selected_test test_run_cmd_rejects_install_runtime_without_runtime "test_run_cmd_rejects_install_runtime_without_runtime"
  run_selected_test test_run_cmd_rejects_auth_without_online "test_run_cmd_rejects_auth_without_online"
  run_selected_test test_run_pre_exec_syncs_selected_runtime_auth_when_available "test_run_pre_exec_syncs_selected_runtime_auth_when_available"
  run_selected_test test_run_pre_exec_updates_codex_via_runtime_helper "test_run_pre_exec_updates_codex_via_runtime_helper"
  run_selected_test test_run_pre_exec_updates_legacy_npm_codex_via_root_helper "test_run_pre_exec_updates_legacy_npm_codex_via_root_helper"
  run_selected_test test_run_container_reset_config_uses_runtime_helper "test_run_container_reset_config_uses_runtime_helper"
  run_selected_test test_run_container_reset_config_uses_selected_runtime "test_run_container_reset_config_uses_selected_runtime"
  run_selected_test test_run_container_reset_config_preserves_preferred_runtime "test_run_container_reset_config_preserves_preferred_runtime"
  run_selected_test test_run_pre_exec_syncs_auth_for_preferred_runtime_when_unspecified "test_run_pre_exec_syncs_auth_for_preferred_runtime_when_unspecified"
  run_selected_test test_run_pre_exec_runs_local_model_preflight_for_preferred_claude "test_run_pre_exec_runs_local_model_preflight_for_preferred_claude"
  run_selected_test test_run_pre_exec_runs_local_model_preflight_for_preferred_codex "test_run_pre_exec_runs_local_model_preflight_for_preferred_codex"
  run_selected_test test_run_cmd_default_entrypoint_enables_local_runtime_preflight "test_run_cmd_default_entrypoint_enables_local_runtime_preflight"
  run_selected_test test_sync_runtime_auth_to_container_if_available_skips_missing_keychain "test_sync_runtime_auth_to_container_if_available_skips_missing_keychain"
  run_selected_test test_exec_cmd_no_tty_omits_interactive_flags "test_exec_cmd_no_tty_omits_interactive_flags"
  run_selected_test test_exec_cmd_stdio_uses_interactive_without_tty "test_exec_cmd_stdio_uses_interactive_without_tty"
  run_selected_test test_exec_cmd_stdio_requires_delimiter_and_command "test_exec_cmd_stdio_requires_delimiter_and_command"
  run_selected_test test_exec_cmd_stdio_requires_running_container "test_exec_cmd_stdio_requires_running_container"
  run_selected_test test_run_cmd_stdio_uses_interactive_without_tty "test_run_cmd_stdio_uses_interactive_without_tty"
  run_selected_test test_run_cmd_stdio_suppresses_lifecycle_stdout "test_run_cmd_stdio_suppresses_lifecycle_stdout"
  run_selected_test test_run_cmd_stdio_suppresses_existing_start_stdout "test_run_cmd_stdio_suppresses_existing_start_stdout"
  run_selected_test test_run_container_stdio_detaches_pre_exec_stdin "test_run_container_stdio_detaches_pre_exec_stdin"
  run_selected_test test_run_cmd_stdio_requires_cmd "test_run_cmd_stdio_requires_cmd"
  run_selected_test test_run_cmd_stdio_rejects_shell "test_run_cmd_stdio_rejects_shell"
  run_selected_test test_auth_cmd_warns_for_legacy_office_image "test_auth_cmd_warns_for_legacy_office_image"
  run_selected_test test_feature_cmd_installs_via_root_helper "test_feature_cmd_installs_via_root_helper"
  run_selected_test test_runtime_cmd_install_uses_user_helper "test_runtime_cmd_install_uses_user_helper"
  run_selected_test test_runtime_cmd_install_claude_warns_on_undersized_container "test_runtime_cmd_install_claude_warns_on_undersized_container"
  run_selected_test test_runtime_cmd_install_claude_reports_memory_guidance_on_failure "test_runtime_cmd_install_claude_reports_memory_guidance_on_failure"
  run_selected_test test_runtime_cmd_update_uses_user_helper "test_runtime_cmd_update_uses_user_helper"
  run_selected_test test_bootstrap_cmd_bootstraps_alpine_container_and_restores_stopped_state "test_bootstrap_cmd_bootstraps_alpine_container_and_restores_stopped_state"
  run_selected_test test_bootstrap_cmd_creates_and_bootstraps_new_alpine_container "test_bootstrap_cmd_creates_and_bootstraps_new_alpine_container"
  run_selected_test test_bootstrap_cmd_bootstraps_apt_container "test_bootstrap_cmd_bootstraps_apt_container"
  run_selected_test test_bootstrap_cmd_rejects_unsupported_base "test_bootstrap_cmd_rejects_unsupported_base"
  run_selected_test test_agentctl_wrapper_usage_banner "test_agentctl_wrapper_usage_banner"
  run_selected_test test_host_test_filter_normalizes_case_hyphens_spaces_and_underscores "test_host_test_filter_normalizes_case_hyphens_spaces_and_underscores"
  run_selected_test test_host_leak_snapshot_preserves_running_buildkit "test_host_leak_snapshot_preserves_running_buildkit"
  run_selected_test test_upgrade_help_reports_package_detail_option "test_upgrade_help_reports_package_detail_option"
  run_selected_test test_refresh_help_reports_new_command "test_refresh_help_reports_new_command"
  run_selected_test test_bootstrap_help_reports_new_command "test_bootstrap_help_reports_new_command"
  run_selected_test test_system_manifest_help_reports_new_command "test_system_manifest_help_reports_new_command"
  run_selected_test test_runtime_help_reports_new_command "test_runtime_help_reports_new_command"
  run_selected_test test_feature_help_reports_new_command "test_feature_help_reports_new_command"
  run_selected_test test_use_help_reports_new_command "test_use_help_reports_new_command"
  run_selected_test test_images_help_reports_subcommand_options "test_images_help_reports_subcommand_options"
  run_selected_test test_images_print_sorted_keeps_compact_output "test_images_print_sorted_keeps_compact_output"
  run_selected_test test_images_print_metadata_uses_runtime_image_details "test_images_print_metadata_uses_runtime_image_details"
  run_selected_test test_images_list_defaults_to_metadata_and_supports_raw_output "test_images_list_defaults_to_metadata_and_supports_raw_output"
  run_selected_test test_images_list_uses_resolved_latest_image_metadata "test_images_list_uses_resolved_latest_image_metadata"
  run_selected_test test_images_list_falls_back_to_refs_when_metadata_is_unavailable "test_images_list_falls_back_to_refs_when_metadata_is_unavailable"
  run_selected_test test_images_prune_keeps_refs_for_container_digests "test_images_prune_keeps_refs_for_container_digests"
  run_selected_test test_images_prune_without_containers_keeps_existing_behavior "test_images_prune_without_containers_keeps_existing_behavior"
  run_selected_test test_image_refs_matching_container_digests_normalizes_backups_and_variants "test_image_refs_matching_container_digests_normalizes_backups_and_variants"
  run_selected_test test_images_prune_fails_closed_when_usage_metadata_is_unavailable "test_images_prune_fails_closed_when_usage_metadata_is_unavailable"
  run_selected_test test_rm_help_reports_force_option "test_rm_help_reports_force_option"
  run_selected_test test_agent_sh_runtime_info_reports_registry_metadata "test_agent_sh_runtime_info_reports_registry_metadata"
  run_selected_test test_agent_sh_codex_mcp_sync_reconciles_only_owned_servers "test_agent_sh_codex_mcp_sync_reconciles_only_owned_servers"
  run_selected_test test_agent_sh_codex_mcp_sync_conservatively_adopts_legacy_route "test_agent_sh_codex_mcp_sync_conservatively_adopts_legacy_route"
  run_selected_test test_agentctl_codex_mcp_sync_uses_registry_port_and_capability_contract "test_agentctl_codex_mcp_sync_uses_registry_port_and_capability_contract"
  run_selected_test test_run_pre_exec_does_not_reconcile_from_mutated_mcp_lifecycle_state "test_run_pre_exec_does_not_reconcile_from_mutated_mcp_lifecycle_state"
  run_selected_test test_agent_sh_feature_list_reports_declared_features "test_agent_sh_feature_list_reports_declared_features"
  run_selected_test test_agent_sh_feature_info_reports_manifest_metadata "test_agent_sh_feature_info_reports_manifest_metadata"
  run_selected_test test_agent_sh_feature_install_office_creates_feature_state "test_agent_sh_feature_install_office_creates_feature_state"
  run_selected_test test_agent_sh_feature_install_ssh_supports_apk "test_agent_sh_feature_install_ssh_supports_apk"
  run_selected_test test_agent_sh_feature_install_ssh_supports_apt "test_agent_sh_feature_install_ssh_supports_apt"
  run_selected_test test_agent_sh_feature_info_reports_installed_after_office_install "test_agent_sh_feature_info_reports_installed_after_office_install"
  run_selected_test test_agent_sh_runtime_list_reports_installed_runtimes_only "test_agent_sh_runtime_list_reports_installed_runtimes_only"
  run_selected_test test_agent_sh_runtime_list_ignores_dangling_runtime_launcher "test_agent_sh_runtime_list_ignores_dangling_runtime_launcher"
  run_selected_test test_agent_sh_runtime_info_prefers_tool_bin_over_user_path "test_agent_sh_runtime_info_prefers_tool_bin_over_user_path"
  run_selected_test test_agent_sh_runtime_capabilities_reports_manifest_commands "test_agent_sh_runtime_capabilities_reports_manifest_commands"
  run_selected_test test_agent_sh_claude_runtime_info_reports_skeleton_metadata "test_agent_sh_claude_runtime_info_reports_skeleton_metadata"
  run_selected_test test_agent_sh_opencode_runtime_info_reports_local_only_metadata "test_agent_sh_opencode_runtime_info_reports_local_only_metadata"
  run_selected_test test_agent_sh_qwen_runtime_info_reports_local_only_metadata "test_agent_sh_qwen_runtime_info_reports_local_only_metadata"
  run_selected_test test_agent_sh_pi_runtime_info_reports_local_only_metadata "test_agent_sh_pi_runtime_info_reports_local_only_metadata"
  run_selected_test test_agent_sh_system_manifest_includes_runtime_feature_and_preference_state "test_agent_sh_system_manifest_includes_runtime_feature_and_preference_state"
  run_selected_test test_agent_sh_system_manifest_reports_unknown_version_markers "test_agent_sh_system_manifest_reports_unknown_version_markers"
  run_selected_test test_agent_sh_system_manifest_reports_apk_requested_packages "test_agent_sh_system_manifest_reports_apk_requested_packages"
  run_selected_test test_agent_sh_system_manifest_reports_dpkg_requested_packages "test_agent_sh_system_manifest_reports_dpkg_requested_packages"
  run_selected_test test_agent_sh_claude_runtime_install_runs_native_installer "test_agent_sh_claude_runtime_install_runs_native_installer"
  run_selected_test test_agent_sh_claude_runtime_update_calls_claude_update "test_agent_sh_claude_runtime_update_calls_claude_update"
  run_selected_test test_agent_sh_codex_runtime_install_runs_standalone_installer "test_agent_sh_codex_runtime_install_runs_standalone_installer"
  run_selected_test test_agent_sh_codex_runtime_install_falls_back_to_direct_package "test_agent_sh_codex_runtime_install_falls_back_to_direct_package"
  run_selected_test test_codex_restored_daemon_startup "Codex restored daemon startup"
  run_selected_test test_codex_daemon_selection_and_repair_guards "Codex daemon selection and repair guards"
  run_selected_test test_agent_sh_codex_update_repairs_daemon_after_launcher_refresh "native Codex update repairs daemon after launcher refresh"
  run_selected_test test_agent_sh_codex_runtime_update_calls_codex_update "test_agent_sh_codex_runtime_update_calls_codex_update"
  run_selected_test test_agent_sh_codex_refresh_keeps_working_system_bwrap "test_agent_sh_codex_refresh_keeps_working_system_bwrap"
  run_selected_test test_agent_sh_codex_refresh_selects_bundled_bwrap_and_warns "test_agent_sh_codex_refresh_selects_bundled_bwrap_and_warns"
  run_selected_test test_agent_sh_codex_refresh_fails_when_both_bwrap_probes_fail "test_agent_sh_codex_refresh_fails_when_both_bwrap_probes_fail"
  run_selected_test test_agent_sh_codex_image_build_defers_blocked_bwrap_probe "test_agent_sh_codex_image_build_defers_blocked_bwrap_probe"
  run_selected_test test_agent_sh_codex_updates_reprobe_and_disable_bundled_bwrap "test_agent_sh_codex_updates_reprobe_and_disable_bundled_bwrap"
  run_selected_test test_agent_sh_opencode_runtime_install_uses_npm_prefix "test_agent_sh_opencode_runtime_install_uses_npm_prefix"
  run_selected_test test_agent_sh_opencode_runtime_update_uses_npm_prefix "test_agent_sh_opencode_runtime_update_uses_npm_prefix"
  run_selected_test test_agent_sh_qwen_runtime_install_uses_npm_prefix "test_agent_sh_qwen_runtime_install_uses_npm_prefix"
  run_selected_test test_agent_sh_pi_runtime_install_uses_npm_prefix "test_agent_sh_pi_runtime_install_uses_npm_prefix"
  run_selected_test test_agent_sh_qwen_runtime_install_rejects_old_node "test_agent_sh_qwen_runtime_install_rejects_old_node"
  run_selected_test test_agent_sh_pi_runtime_install_rejects_old_node "test_agent_sh_pi_runtime_install_rejects_old_node"
  run_selected_test test_agent_sh_qwen_runtime_update_uses_npm_prefix "test_agent_sh_qwen_runtime_update_uses_npm_prefix"
  run_selected_test test_agent_sh_pi_runtime_update_uses_npm_prefix "test_agent_sh_pi_runtime_update_uses_npm_prefix"
  run_selected_test test_agent_sh_claude_runtime_reset_config_restores_settings "test_agent_sh_claude_runtime_reset_config_restores_settings"
  run_selected_test test_agent_sh_codex_runtime_reset_config_warns_about_lost_configuration "test_agent_sh_codex_runtime_reset_config_warns_about_lost_configuration"
  run_selected_test test_agent_sh_opencode_runtime_reset_config_writes_ollama_config "test_agent_sh_opencode_runtime_reset_config_writes_ollama_config"
  run_selected_test test_agent_sh_qwen_runtime_reset_config_writes_ollama_config "test_agent_sh_qwen_runtime_reset_config_writes_ollama_config"
  run_selected_test test_agent_sh_pi_runtime_reset_config_writes_ollama_config "test_agent_sh_pi_runtime_reset_config_writes_ollama_config"
  run_selected_test test_agent_sh_codex_run_defaults_to_workdir_cd "test_agent_sh_codex_run_defaults_to_workdir_cd"
  run_selected_test test_agent_sh_codex_run_repairs_broken_bundled_rg "test_agent_sh_codex_run_repairs_broken_bundled_rg"
  run_selected_test test_agent_sh_codex_run_replaces_working_bundled_rg_symlink "test_agent_sh_codex_run_replaces_working_bundled_rg_symlink"
  run_selected_test test_agent_sh_codex_run_uses_running_shared_app_server_on_alpine "test_agent_sh_codex_run_uses_running_shared_app_server_on_alpine"
  run_selected_test test_agent_sh_codex_run_keeps_older_cli_compatible_on_alpine "test_agent_sh_codex_run_keeps_older_cli_compatible_on_alpine"
  run_selected_test test_agent_sh_codex_run_uses_runtime_profile_config "test_agent_sh_codex_run_uses_runtime_profile_config"
  run_selected_test test_agent_sh_accepts_explicit_empty_runtime_config_json "test_agent_sh_accepts_explicit_empty_runtime_config_json"
  run_selected_test test_agent_sh_codex_run_uses_model_override "test_agent_sh_codex_run_uses_model_override"
  run_selected_test test_agent_sh_codex_online_run_skips_catalog_update "test_agent_sh_codex_online_run_skips_catalog_update"
  run_selected_test test_agent_sh_codex_local_run_updates_config_and_catalog "test_agent_sh_codex_local_run_updates_config_and_catalog"
  run_selected_test test_agent_sh_codex_ollama_thinking_metadata "test_agent_sh_codex_ollama_thinking_metadata"
  run_selected_test test_agent_sh_codex_removes_bundled_context_overrides "test_agent_sh_codex_removes_bundled_context_overrides"
  run_selected_test test_agent_sh_codex_local_run_uses_ollama_host_env "test_agent_sh_codex_local_run_uses_ollama_host_env"
  run_selected_test test_agent_sh_codex_local_run_config_ollama_host_overrides_env "test_agent_sh_codex_local_run_config_ollama_host_overrides_env"
  run_selected_test test_agent_sh_codex_local_run_reports_unreachable_ollama_host "test_agent_sh_codex_local_run_reports_unreachable_ollama_host"
  run_selected_test test_agent_sh_codex_local_run_suggests_managed_ollama_listener "test_agent_sh_codex_local_run_suggests_managed_ollama_listener"
  run_selected_test test_agent_sh_codex_local_metadata_status_uses_stderr "test_agent_sh_codex_local_metadata_status_uses_stderr"
  run_selected_test test_agent_sh_codex_local_run_with_explicit_profile_updates_catalog "test_agent_sh_codex_local_run_with_explicit_profile_updates_catalog"
  run_selected_test test_agent_sh_codex_local_run_updates_stale_catalog_entry "test_agent_sh_codex_local_run_updates_stale_catalog_entry"
  run_selected_test test_agent_sh_codex_local_run_reports_unchanged_catalog_entry "test_agent_sh_codex_local_run_reports_unchanged_catalog_entry"
  run_selected_test test_agent_sh_codex_local_run_migrates_inactive_catalog_entries "test_agent_sh_codex_local_run_migrates_inactive_catalog_entries"
  run_selected_test test_agent_sh_codex_local_run_uses_model_override_for_catalog "test_agent_sh_codex_local_run_uses_model_override_for_catalog"
  run_selected_test test_agent_sh_codex_local_run_uses_explicit_model_arg_for_catalog "test_agent_sh_codex_local_run_uses_explicit_model_arg_for_catalog"
  run_selected_test test_agent_sh_codex_local_run_creates_missing_catalog "test_agent_sh_codex_local_run_creates_missing_catalog"
  run_selected_test test_agent_sh_codex_local_run_rejects_invalid_catalog_without_overwrite "test_agent_sh_codex_local_run_rejects_invalid_catalog_without_overwrite"
  run_selected_test test_agent_sh_codex_local_run_rejects_missing_myollama_provider "test_agent_sh_codex_local_run_rejects_missing_myollama_provider"
  run_selected_test test_agent_sh_codex_local_run_api_show_failure_preserves_catalog "test_agent_sh_codex_local_run_api_show_failure_preserves_catalog"
  run_selected_test test_agent_sh_claude_run_uses_local_ollama_defaults "test_agent_sh_claude_run_uses_local_ollama_defaults"
  run_selected_test test_agent_sh_claude_run_respects_explicit_model "test_agent_sh_claude_run_respects_explicit_model"
  run_selected_test test_agent_sh_claude_run_uses_model_override "test_agent_sh_claude_run_uses_model_override"
  run_selected_test test_agent_sh_claude_run_uses_runtime_flag_config "test_agent_sh_claude_run_uses_runtime_flag_config"
  run_selected_test test_agent_sh_opencode_run_uses_local_ollama_defaults "test_agent_sh_opencode_run_uses_local_ollama_defaults"
  run_selected_test test_agent_sh_opencode_run_uses_model_override "test_agent_sh_opencode_run_uses_model_override"
  run_selected_test test_agent_sh_opencode_run_respects_explicit_model "test_agent_sh_opencode_run_respects_explicit_model"
  run_selected_test test_agent_sh_qwen_run_uses_local_ollama_defaults "test_agent_sh_qwen_run_uses_local_ollama_defaults"
  run_selected_test test_agent_sh_qwen_run_uses_model_override "test_agent_sh_qwen_run_uses_model_override"
  run_selected_test test_agent_sh_qwen_run_respects_explicit_model "test_agent_sh_qwen_run_respects_explicit_model"
  run_selected_test test_agent_sh_qwen_run_merges_existing_settings "test_agent_sh_qwen_run_merges_existing_settings"
  run_selected_test test_agent_sh_qwen_run_rejects_missing_ollama_model "test_agent_sh_qwen_run_rejects_missing_ollama_model"
  run_selected_test test_agent_sh_pi_run_uses_local_ollama_defaults "test_agent_sh_pi_run_uses_local_ollama_defaults"
  run_selected_test test_agent_sh_pi_run_uses_model_override "test_agent_sh_pi_run_uses_model_override"
  run_selected_test test_agent_sh_pi_run_respects_explicit_model "test_agent_sh_pi_run_respects_explicit_model"
  run_selected_test test_agent_sh_pi_run_merges_existing_models_config "test_agent_sh_pi_run_merges_existing_models_config"
  run_selected_test test_agent_sh_pi_run_rejects_missing_ollama_model "test_agent_sh_pi_run_rejects_missing_ollama_model"
  run_selected_test test_agent_sh_rejects_unknown_runtime "test_agent_sh_rejects_unknown_runtime"
  run_selected_test test_agent_sh_preferred_round_trip "test_agent_sh_preferred_round_trip"
  run_selected_test test_agent_sh_preferred_set_as_root_repairs_ownership "test_agent_sh_preferred_set_as_root_repairs_ownership"
  run_selected_test test_agent_sh_preferred_set_rejects_uninstalled_runtime "test_agent_sh_preferred_set_rejects_uninstalled_runtime"
  run_selected_test test_agent_sh_auth_read_rejects_invalid_codex_auth "test_agent_sh_auth_read_rejects_invalid_codex_auth"
  run_selected_test test_agent_sh_auth_write_rejects_invalid_codex_auth "test_agent_sh_auth_write_rejects_invalid_codex_auth"
  run_selected_test test_agent_sh_auth_write_codex_does_not_require_user_config_dir "test_agent_sh_auth_write_codex_does_not_require_user_config_dir"
  run_selected_test test_agent_sh_claude_auth_read_includes_optional_home_state "test_agent_sh_claude_auth_read_includes_optional_home_state"
  run_selected_test test_agent_sh_claude_auth_read_rejects_invalid_credentials "test_agent_sh_claude_auth_read_rejects_invalid_credentials"
  run_selected_test test_agent_sh_claude_auth_write_restores_credentials_and_home_state "test_agent_sh_claude_auth_write_restores_credentials_and_home_state"
  run_selected_test test_agent_sh_claude_auth_write_rejects_invalid_payload "test_agent_sh_claude_auth_write_rejects_invalid_payload"
  run_selected_test test_agent_sh_state_export_includes_known_user_state "test_agent_sh_state_export_includes_known_user_state"
  run_selected_test test_agent_sh_state_export_uses_installed_runtime_hooks "test_agent_sh_state_export_uses_installed_runtime_hooks"
  run_selected_test test_agent_sh_opencode_state_export_uses_runtime_hooks "test_agent_sh_opencode_state_export_uses_runtime_hooks"
  run_selected_test test_agent_sh_qwen_state_export_uses_runtime_hooks "test_agent_sh_qwen_state_export_uses_runtime_hooks"
  run_selected_test test_agent_sh_pi_state_export_uses_runtime_hooks "test_agent_sh_pi_state_export_uses_runtime_hooks"
  run_selected_test test_agent_sh_state_export_continues_after_missing_optional_runtime_paths "test_agent_sh_state_export_continues_after_missing_optional_runtime_paths"
  run_selected_test test_agent_sh_state_import_continues_after_missing_optional_runtime_paths "test_agent_sh_state_import_continues_after_missing_optional_runtime_paths"
  run_selected_test test_agent_sh_state_paths_fail_before_export_or_import_mutation "test_agent_sh_state_paths_fail_before_export_or_import_mutation"
  run_selected_test test_backup_codex_config_from_export_excludes_codex_packages "test_backup_codex_config_from_export_excludes_codex_packages"
  run_selected_test test_verify_state_backup_inventory_rejects_omitted_runtime_state "test_verify_state_backup_inventory_rejects_omitted_runtime_state"
  run_selected_test test_verify_state_backup_inventory_accepts_complete_state_and_ignores_codex_packages "test_verify_state_backup_inventory_accepts_complete_state_and_ignores_codex_packages"
  run_selected_test test_backup_codex_config_aborts_on_partial_state_export "test_backup_codex_config_aborts_on_partial_state_export"
  run_selected_test test_backup_known_state_from_container_excludes_codex_packages "test_backup_known_state_from_container_excludes_codex_packages"
  run_selected_test test_agent_sh_state_import_restores_known_user_state "test_agent_sh_state_import_restores_known_user_state"
  run_selected_test test_agent_sh_state_import_uses_installed_runtime_hooks "test_agent_sh_state_import_uses_installed_runtime_hooks"
  run_selected_test test_agent_sh_state_import_preserves_image_owned_codex_packages "test_agent_sh_state_import_preserves_image_owned_codex_packages"
  run_selected_test test_agent_sh_state_import_with_empty_stdin_preserves_existing_state "test_agent_sh_state_import_with_empty_stdin_preserves_existing_state"
  run_selected_test test_state_backup_keeps_mounted_home_boundary "test_state_backup_keeps_mounted_home_boundary"
  run_selected_test test_state_restore_attaches_stdin_and_leaves_target_stopped "test_state_restore_attaches_stdin_and_leaves_target_stopped"
  run_selected_test test_state_restore_managed_mcp "test_state_restore_managed_mcp"
  run_selected_test test_state_restore_dry_run_preflights_destination "test_state_restore_dry_run_preflights_destination"
  run_selected_test test_verify_restored_codex_state_passes_when_counts_match "test_verify_restored_codex_state_passes_when_counts_match"
  run_selected_test test_verify_restored_codex_state_fails_when_counts_drop "test_verify_restored_codex_state_fails_when_counts_drop"
  run_selected_test test_verify_restored_claude_state_passes_when_counts_match "test_verify_restored_claude_state_passes_when_counts_match"
  run_selected_test test_verify_restored_claude_state_fails_when_counts_drop "test_verify_restored_claude_state_fails_when_counts_drop"
  run_selected_test test_container_auth_info_uses_agent_sh_auth_read "test_container_auth_info_uses_agent_sh_auth_read"
  run_selected_test test_write_auth_blob_to_container_uses_agent_sh_auth_write "test_write_auth_blob_to_container_uses_agent_sh_auth_write"
  run_selected_test test_write_auth_blob_to_container_falls_back_for_legacy_codex "test_write_auth_blob_to_container_falls_back_for_legacy_codex"
  run_selected_test test_write_auth_blob_to_container_does_not_fallback_on_non_legacy_error "test_write_auth_blob_to_container_does_not_fallback_on_non_legacy_error"
  run_selected_test test_sync_runtime_auth_to_container_uses_runtime_parameters "test_sync_runtime_auth_to_container_uses_runtime_parameters"
  run_selected_test test_sync_runtime_auth_to_container_skips_matching_auth "test_sync_runtime_auth_to_container_skips_matching_auth"
  run_selected_test test_sync_runtime_auth_to_container_uses_newer_keychain_auth "test_sync_runtime_auth_to_container_uses_newer_keychain_auth"
  run_selected_test test_sync_runtime_auth_to_container_promotes_newer_container_auth "test_sync_runtime_auth_to_container_promotes_newer_container_auth"
  run_selected_test test_sync_runtime_auth_to_container_rejects_inconclusive_conflict "test_sync_runtime_auth_to_container_rejects_inconclusive_conflict"
  run_selected_test test_sync_runtime_auth_from_container_uses_runtime_parameters "test_sync_runtime_auth_from_container_uses_runtime_parameters"
  run_selected_test test_auth_info_from_json_parses_claude_oauth_payload "test_auth_info_from_json_parses_claude_oauth_payload"
  run_selected_test test_auth_info_from_json_preserves_escaped_tokens_and_normalizes_timestamps "test_auth_info_from_json_preserves_escaped_tokens_and_normalizes_timestamps"
  run_selected_test test_run_auth_flow_uses_agent_sh_auth_contract "test_run_auth_flow_uses_agent_sh_auth_contract"
  run_selected_test test_run_auth_flow_skips_keychain_write_when_auth_unchanged "test_run_auth_flow_skips_keychain_write_when_auth_unchanged"
  run_selected_test test_run_auth_flow_rejects_runtime_without_host_auth_support "test_run_auth_flow_rejects_runtime_without_host_auth_support"
  run_selected_test test_run_auth_flow_installs_runtime_before_claude_auth "test_run_auth_flow_installs_runtime_before_claude_auth"
  run_selected_test test_run_keychain_for_runtime_uses_runtime_specific_codex_slot "test_run_keychain_for_runtime_uses_runtime_specific_codex_slot"
  run_selected_test test_run_keychain_for_runtime_uses_runtime_specific_slot "test_run_keychain_for_runtime_uses_runtime_specific_slot"
  run_selected_test test_rm_force_stops_running_container_before_remove "test_rm_force_stops_running_container_before_remove"
  run_selected_test test_rescue_runs_command_in_temporary_backup_container "test_rescue_runs_command_in_temporary_backup_container"
  run_selected_test test_rescue_keep_leaves_container_running "test_rescue_keep_leaves_container_running"
  run_selected_test test_image_ref_for_runtime_falls_back_to_legacy_when_present "test_image_ref_for_runtime_falls_back_to_legacy_when_present"
  run_selected_test test_ls_raw_filters_non_codex_containers "test_ls_raw_filters_non_codex_containers"
  run_selected_test test_ls_reports_stopped_container_service "test_ls_reports_stopped_container_service"
  run_selected_test test_container_requirement_reports_stopped_service "test_container_requirement_reports_stopped_service"
  run_selected_test test_ls_reports_matching_snapshot_ref_by_default "test_ls_reports_matching_snapshot_ref_by_default"
  run_selected_test test_ls_sorts_running_containers_first_then_by_state_and_name "test_ls_sorts_running_containers_first_then_by_state_and_name"
  run_selected_test test_ls_reports_unknown_snapshot_when_timestamp_missing "test_ls_reports_unknown_snapshot_when_timestamp_missing"
  run_selected_test test_ls_keeps_row_when_inspect_fails "test_ls_keeps_row_when_inspect_fails"
  run_selected_test test_ls_handles_malformed_image_list_json "test_ls_handles_malformed_image_list_json"
  run_selected_test test_upgrade_backup_support_check "test_upgrade_backup_support_check"
  run_selected_test test_upgrade_requires_init_before_touching_source "test_upgrade_requires_init_before_touching_source"
  run_selected_test test_run_rejects_resource_flags_for_existing_container "test_run_rejects_resource_flags_for_existing_container"
  run_selected_test test_upgrade_rejects_no_backup_for_legacy_source "test_upgrade_rejects_no_backup_for_legacy_source"
  run_selected_test test_upgrade_uses_explicit_resource_overrides "test_upgrade_uses_explicit_resource_overrides"
  run_selected_test test_upgrade_rejects_invalid_shared_memory_before_container_access "test_upgrade_rejects_invalid_shared_memory_before_container_access"
  run_selected_test test_upgrade_can_rename_container_during_recreation "test_upgrade_can_rename_container_during_recreation"
  run_selected_test test_upgrade_export_failure_restarts_running_source "test_upgrade_export_failure_restarts_running_source"
  run_selected_test test_upgrade_copy_keeps_running_source_container "test_upgrade_copy_keeps_running_source_container"
  run_selected_test test_upgrade_copy_requires_new_name "test_upgrade_copy_requires_new_name"
  run_selected_test test_upgrade_dry_run_reports_plan_without_recreating_container "test_upgrade_dry_run_reports_plan_without_recreating_container"
  run_selected_test test_upgrade_copy_dry_run_reports_copy_plan "test_upgrade_copy_dry_run_reports_copy_plan"
  run_selected_test test_upgrade_stopped_dry_run_does_not_start_source "test_upgrade_stopped_dry_run_does_not_start_source"
  run_selected_test test_upgrade_warns_about_added_packages_missing_from_target_image "test_upgrade_warns_about_added_packages_missing_from_target_image"
  run_selected_test test_upgrade_package_summary_uses_top_level_apk_count "test_upgrade_package_summary_uses_top_level_apk_count"
  run_selected_test test_upgrade_recovery_repository_compatibility "upgrade recovery repository compatibility"
  run_selected_test test_upgrade_recovery_repository_execution_guards "upgrade recovery repository execution guards"
  run_selected_test test_upgrade_recovery_plan_restores_missing_apk_repository_tags "test_upgrade_recovery_plan_restores_missing_apk_repository_tags"
  run_selected_test test_upgrade_recovery_plan_reports_unknown_apk_repository_tags "test_upgrade_recovery_plan_reports_unknown_apk_repository_tags"
  run_selected_test test_upgrade_recovery_plan_keeps_inherited_tagged_packages_gated "test_upgrade_recovery_plan_keeps_inherited_tagged_packages_gated"
  run_selected_test test_upgrade_warns_about_image_packages_removed_from_target "test_upgrade_warns_about_image_packages_removed_from_target"
  run_selected_test test_upgrade_package_summary_uses_top_level_dpkg_count "test_upgrade_package_summary_uses_top_level_dpkg_count"
  run_selected_test test_upgrade_package_warning_excludes_reinstalled_feature_packages "test_upgrade_package_warning_excludes_reinstalled_feature_packages"
  run_selected_test test_upgrade_reinstalls_added_runtimes_and_features_in_target "test_upgrade_reinstalls_added_runtimes_and_features_in_target"
  run_selected_test test_upgrade_reinstalls_missing_default_runtime_after_restore "test_upgrade_reinstalls_missing_default_runtime_after_restore"
  run_selected_test test_upgrade_warns_and_clears_missing_preferred_runtime "test_upgrade_warns_and_clears_missing_preferred_runtime"
  run_selected_test test_upgrade_uses_stored_baseline_when_current_image_is_missing "test_upgrade_uses_stored_baseline_when_current_image_is_missing"
  run_selected_test test_upgrade_accepts_workdir_override_when_original_mount_is_missing "test_upgrade_accepts_workdir_override_when_original_mount_is_missing"
  run_selected_test test_upgrade_unpublishes_stale_mapping_without_starting_stopped_source "test_upgrade_unpublishes_stale_mapping_without_starting_stopped_source"
  run_selected_test test_upgrade_allows_no_backup_for_modern_export_source "test_upgrade_allows_no_backup_for_modern_export_source"
  run_selected_test test_upgrade_recovery_plan_keeps_deferred_actions_across_images "test_upgrade_recovery_plan_keeps_deferred_actions_across_images"
  run_selected_test test_upgrade_recovery_ledger_appends_immutable_records "test_upgrade_recovery_ledger_appends_immutable_records"
  run_selected_test test_upgrade_recovery_marks_successful_items_restored "test_upgrade_recovery_marks_successful_items_restored"
  run_selected_test test_upgrade_recovery_summary_counts_outcomes "test_upgrade_recovery_summary_counts_outcomes"
  run_selected_test test_upgrade_recovery_excludes_feature_owned_os_packages "test_upgrade_recovery_excludes_feature_owned_os_packages"
  run_selected_test test_upgrade_restore_reports_completed_plan_without_deferral "test_upgrade_restore_reports_completed_plan_without_deferral"
  run_selected_test test_upgrade_recovery_dpkg_availability_uses_exact_versions "test_upgrade_recovery_dpkg_availability_uses_exact_versions"
  run_selected_test test_upgrade_recovery_dpkg_filters_unavailable_requests "test_upgrade_recovery_dpkg_filters_unavailable_requests"
  run_selected_test test_upgrade_recovery_dpkg_locked_missing_version_preserves_installed_state "test_upgrade_recovery_dpkg_locked_missing_version_preserves_installed_state"
  run_selected_test test_upgrade_restore_preserves_stopped_and_running_state "test_upgrade_restore_preserves_stopped_and_running_state"
  run_selected_test test_upgrade_restore_replans_large_interrupted_ledger "test_upgrade_restore_replans_large_interrupted_ledger"
  run_selected_test test_upgrade_restore_requires_plan_for_latest_offline_inventory "test_upgrade_restore_requires_plan_for_latest_offline_inventory"
  run_selected_test test_recovery_write_ledger_preserves_previous_state_on_transfer_failure "test_recovery_write_ledger_preserves_previous_state_on_transfer_failure"
  run_selected_test test_upgrade_restore_dry_run_and_conflicting_options_do_not_mutate "test_upgrade_restore_dry_run_and_conflicting_options_do_not_mutate"
  run_selected_test test_upgrade_restore_failures_cleanup_and_report_distinct_errors "test_upgrade_restore_failures_cleanup_and_report_distinct_errors"
  run_selected_test test_upgrade_restore_interrupt_cleans_up "test_upgrade_restore_interrupt_cleans_up"
  run_selected_test test_upgrade_restore_reports_saved_failures_after_successful_subset "test_upgrade_restore_reports_saved_failures_after_successful_subset"
  run_selected_test test_upgrade_recovery_batches_compatible_os_packages "test_upgrade_recovery_batches_compatible_os_packages"
  run_selected_test test_upgrade_recovery_locked_apk_uses_captured_version_once "test_upgrade_recovery_locked_apk_uses_captured_version_once"
  run_selected_test test_upgrade_recovery_verifies_each_package_after_batch_failure "test_upgrade_recovery_verifies_each_package_after_batch_failure"
  run_selected_test test_upgrade_recovery_rejects_false_success_after_failed_locked_batch "test_upgrade_recovery_rejects_false_success_after_failed_locked_batch"
  run_selected_test test_upgrade_recovery_applies_actions_in_dependency_order "test_upgrade_recovery_applies_actions_in_dependency_order"
  run_selected_test test_upgrade_recovery_runtime_install_preserves_preferred_runtime "test_upgrade_recovery_runtime_install_preserves_preferred_runtime"
  run_selected_test test_upgrade_recovery_restores_deferred_preferred_runtime "test_upgrade_recovery_restores_deferred_preferred_runtime"
  run_selected_test test_install_runtime_in_container_propagates_install_failure "test_install_runtime_in_container_propagates_install_failure"
  run_selected_test test_upgrade_recovery_retries_failed_actions "test_upgrade_recovery_retries_failed_actions"
  run_selected_test test_upgrade_recovery_restore_selects_failed_actions "test_upgrade_recovery_restore_selects_failed_actions"
  run_selected_test test_upgrade_recovery_interactive_all_confirms_repository_actions "test_upgrade_recovery_interactive_all_confirms_repository_actions"
  run_selected_test test_upgrade_recovery_reports_export_capture_limitations "test_upgrade_recovery_reports_export_capture_limitations"
  run_selected_test test_upgrade_restore_reviews_manual_python_inventory "test_upgrade_restore_reviews_manual_python_inventory"
  run_selected_test test_container_baseline_manifest_starts_stopped_container_and_restores_state "test_container_baseline_manifest_starts_stopped_container_and_restores_state"
  run_selected_test test_image_system_manifest_removes_temp_container_after_success "test_image_system_manifest_removes_temp_container_after_success"
  run_selected_test test_image_system_manifest_removes_temp_container_after_exec_failure "test_image_system_manifest_removes_temp_container_after_exec_failure"
  run_selected_test test_collect_upgrade_container_preflight_starts_stopped_container_once "test_collect_upgrade_container_preflight_starts_stopped_container_once"
  run_selected_test test_restore_normalizes_only_known_legacy_agents_link "restore known legacy AGENTS link"
  run_selected_test test_refresh_managed_tooling_failure_order "managed tooling refresh failure order"
  run_selected_test test_refresh_updates_managed_files_without_recreate "test_refresh_updates_managed_files_without_recreate"
  run_selected_test test_refresh_restores_managed_mcp_for_stopped_container "test_refresh_restores_managed_mcp_for_stopped_container"
  run_selected_test test_refresh_failure_restores_temporarily_started_container "test_refresh_failure_restores_temporarily_started_container"
  run_selected_test test_refresh_propagates_runtime_launcher_refresh_failure "test_refresh_propagates_runtime_launcher_refresh_failure"
  run_selected_test test_refresh_checks_container_state_under_lifecycle_locks "test_refresh_checks_container_state_under_lifecycle_locks"
  run_selected_test test_refresh_reset_config_applies_refreshed_codex_defaults "test_refresh_reset_config_applies_refreshed_codex_defaults"
  run_selected_test test_doctor_reports_state_permission_problems "test_doctor_reports_state_permission_problems"
  run_selected_test test_doctor_excludes_managed_mcp_from_user_socket_failures "test_doctor_excludes_managed_mcp_from_user_socket_failures"
  run_selected_test test_doctor_checks_sockets_without_rejecting_directory_mounts "test_doctor_checks_sockets_without_rejecting_directory_mounts"
  run_selected_test test_mcp_runtime_paths_normalize_trailing_tmpdir_separator "test_mcp_runtime_paths_normalize_trailing_tmpdir_separator"
  run_selected_test test_mcp_lock_recreates_missing_runtime_directory "test_mcp_lock_recreates_missing_runtime_directory"
  run_selected_test test_mcp_lock_secures_existing_runtime_directory "test_mcp_lock_secures_existing_runtime_directory"
  run_selected_test test_mcp_stop_managed_allows_relay_shutdown_grace_period "test_mcp_stop_managed_allows_relay_shutdown_grace_period"
  run_selected_test test_mcp_definition_parses_stdio_and_http_transports "test_mcp_definition_parses_stdio_and_http_transports"
  run_selected_test test_mcp_http_definition_rejects_unsafe_urls_and_headers "test_mcp_http_definition_rejects_unsafe_urls_and_headers"
  run_selected_test test_host_artifacts_cli_permissions_and_activation "test_host_artifacts_cli_permissions_and_activation"
  run_selected_test test_host_artifacts_guest_writer_is_refreshed_with_mcp "test_host_artifacts_guest_writer_is_refreshed_with_mcp"
  run_selected_test test_host_artifacts_refresh_updates_running_container_without_restart "test_host_artifacts_refresh_updates_running_container_without_restart"
  run_selected_test test_host_artifacts_node_behavior "test_host_artifacts_node_behavior"
  run_selected_test test_mcp_registry_v3_filters_secrets_and_reads_v1 "test_mcp_registry_v3_filters_secrets_and_reads_v1"
  run_selected_test test_mcp_fingerprints_preserve_stdio_compatibility_and_detect_http_rotation "test_mcp_fingerprints_preserve_stdio_compatibility_and_detect_http_rotation"
  run_selected_test test_mcp_conflicting_active_relay_explains_how_to_reconfigure "test_mcp_conflicting_active_relay_explains_how_to_reconfigure"
  run_selected_test test_mcp_definition_commands_manage_stopped_registry_without_starting_container "test_mcp_definition_commands_manage_stopped_registry_without_starting_container"
  run_selected_test test_mcp_definition_command_dispatches_container_scoped_actions "test_mcp_definition_command_dispatches_container_scoped_actions"
  run_selected_test test_mcp_definition_commands_reject_transient_values_and_redact_list "test_mcp_definition_commands_reject_transient_values_and_redact_list"
  run_selected_test test_mcp_status_reports_safe_recent_events_without_affecting_health "test_mcp_status_reports_safe_recent_events_without_affecting_health"
  run_selected_test test_mcp_definition_commands_activate_running_registry_and_roll_back_failures "test_mcp_definition_commands_activate_running_registry_and_roll_back_failures"
  run_selected_test test_mcp_keychain_slots_are_separate_from_runtime_auth "test_mcp_keychain_slots_are_separate_from_runtime_auth"
  run_selected_test test_mcp_credential_commands_use_keychain_without_printing_values "test_mcp_credential_commands_use_keychain_without_printing_values"
  run_selected_test test_mcp_http_doctor_and_dry_run_redact_upstream_details "test_mcp_http_doctor_and_dry_run_redact_upstream_details"
  run_selected_test test_mcp_http_resolution_marks_invalid_header_values_unavailable "test_mcp_http_resolution_marks_invalid_header_values_unavailable"
  run_selected_test test_doctor_temporarily_supervises_stopped_mcp_container "test_doctor_temporarily_supervises_stopped_mcp_container"
  run_selected_test test_host_doctor_reports_mcp_inventory_and_orphans "test_host_doctor_reports_mcp_inventory_and_orphans"
  run_selected_test test_host_doctor_reports_managed_ollama_listeners "test_host_doctor_reports_managed_ollama_listeners"
  run_selected_test test_host_doctor_ollama_reports_no_configured_listeners "test_host_doctor_ollama_reports_no_configured_listeners"
  run_selected_test test_doctor_highlights_relay_left_by_external_container_stop "test_doctor_highlights_relay_left_by_external_container_stop"
  run_selected_test test_doctor_reports_container_startup_problem "test_doctor_reports_container_startup_problem"
  run_selected_test test_doctor_state_backup_readability_runs_real_export "test_doctor_state_backup_readability_runs_real_export"
  run_selected_test test_doctor_state_permission_script_attaches_stdin "test_doctor_state_permission_script_attaches_stdin"
  run_selected_test test_doctor_fix_repairs_state_permission_problems "test_doctor_fix_repairs_state_permission_problems"
  run_selected_test test_doctor_reports_runtime_health_problems "test_doctor_reports_runtime_health_problems"
  run_selected_test test_doctor_fix_repairs_runtime_health_problems "test_doctor_fix_repairs_runtime_health_problems"
  run_selected_test test_doctor_runtime_health_detects_codex_config_and_agents_problems "test_doctor_runtime_health_detects_codex_config_and_agents_problems"
  run_selected_test test_doctor_runtime_health_fix_reinstalls_runtime_and_restores_agents "test_doctor_runtime_health_fix_reinstalls_runtime_and_restores_agents"
  run_selected_test test_doctor_reports_runtime_state_summary "test_doctor_reports_runtime_state_summary"
  run_selected_test test_container_state_permission_script_repairs_unreadable_state "test_container_state_permission_script_repairs_unreadable_state"
  run_selected_test test_refresh_container_file_streams_source_via_stdin "test_refresh_container_file_streams_source_via_stdin"
  run_selected_test test_refresh_container_tree_suppresses_host_xattrs "test_refresh_container_tree_suppresses_host_xattrs"
  run_selected_test test_refresh_container_streaming_bypasses_broken_copy "test_refresh_container_streaming_bypasses_broken_copy"
  run_selected_test test_refresh_container_colon_path_uses_streaming_fallback "test_refresh_container_colon_path_uses_streaming_fallback"
  run_selected_test test_refresh_container_symlink_sources_use_streaming_fallback "test_refresh_container_symlink_sources_use_streaming_fallback"
  run_selected_test test_refresh_container_stream_failure_cleans_stage_and_activation_rolls_back "test_refresh_container_stream_failure_cleans_stage_and_activation_rolls_back"
  run_selected_test test_refresh_container_normalization_and_tree_stream_failures_clean_stages "test_refresh_container_normalization_and_tree_stream_failures_clean_stages"
  run_selected_test test_system_manifest_starts_stopped_container_and_restores_state "test_system_manifest_starts_stopped_container_and_restores_state"
  run_selected_test test_runtime_cmd_starts_stopped_container_and_restores_state "test_runtime_cmd_starts_stopped_container_and_restores_state"
  run_selected_test test_runtime_cmd_propagates_exec_failures "test_runtime_cmd_propagates_exec_failures"
  run_selected_test test_use_cmd_sets_preferred_runtime_in_stopped_container "test_use_cmd_sets_preferred_runtime_in_stopped_container"
  run_selected_test test_runtime_use_cmd_sets_preferred_runtime_in_stopped_container "test_runtime_use_cmd_sets_preferred_runtime_in_stopped_container"
  run_selected_test test_cleanup_temp_dir_handles_read_only_trees "test_cleanup_temp_dir_handles_read_only_trees"
  run_selected_test test_extract_container_export_rootfs_respects_oci_layer_order "test_extract_container_export_rootfs_respects_oci_layer_order"
  run_selected_test test_validate_backup_rootfs_accepts_shell_symlink "test_validate_backup_rootfs_accepts_shell_symlink"
  run_selected_test test_build_backup_image_uses_clean_context_for_exported_rootfs "test_build_backup_image_uses_clean_context_for_exported_rootfs"
  run_selected_test test_build_backup_image_failure_reports_storage_and_preserves_source "test_build_backup_image_failure_reports_storage_and_preserves_source"
  run_selected_test test_build_backup_image_failure_restarts_running_source "test_build_backup_image_failure_restarts_running_source"
  run_selected_test test_build_backup_image_preserves_flat_export_tar "test_build_backup_image_preserves_flat_export_tar"
  run_selected_test test_validate_backup_image_rejects_unbootable_backup "test_validate_backup_image_rejects_unbootable_backup"
  run_selected_test test_validate_backup_image_stops_validation_container_before_remove "test_validate_backup_image_stops_validation_container_before_remove"
  assert_selected_tests_ran

  log "PASS: all shell unit tests completed"
}

main "$@"
