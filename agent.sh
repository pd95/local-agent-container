#!/usr/bin/env bash
set -euo pipefail

readonly IMAGE_NAME="${IMAGE_NAME:-agent-plain}"
readonly DEFAULT_RUNTIME_FILE="/etc/agentctl/preferred-runtime"
readonly USER_CONFIG_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/agentctl"
readonly USER_RUNTIME_FILE="${USER_CONFIG_DIR}/preferred-runtime"
readonly RUNTIME_CONFIG_JSON="${AGENTCTL_RUNTIME_CONFIG_JSON-}"
readonly RUNTIME_OVERRIDE="${AGENTCTL_RUNTIME_OVERRIDE-}"
readonly MODEL_OVERRIDE="${AGENTCTL_MODEL_OVERRIDE:-}"
readonly RUN_MODE="${AGENTCTL_RUN_MODE:-local}"
readonly RUNTIME_REGISTRY_DIR="${AGENTCTL_RUNTIME_REGISTRY_DIR:-/etc/agentctl/runtimes.d}"
readonly RUNTIME_ADAPTER_DIR="${AGENTCTL_RUNTIME_ADAPTER_DIR:-/usr/local/lib/agentctl/runtimes}"
readonly FEATURE_REGISTRY_DIR="${AGENTCTL_FEATURE_REGISTRY_DIR:-/etc/agentctl/features.d}"
readonly FEATURE_ADAPTER_DIR="${AGENTCTL_FEATURE_ADAPTER_DIR:-/usr/local/lib/agentctl/features}"

die() {
  printf '%s\n' "$*" >&2
  exit 1
}

runtime_default() {
  if [ -f "$DEFAULT_RUNTIME_FILE" ]; then
    tr -d '[:space:]' <"$DEFAULT_RUNTIME_FILE"
    return
  fi
  printf '%s\n' codex
}

runtime_preferred() {
  if [ -n "${AGENTCTL_PREFERRED_RUNTIME:-}" ]; then
    printf '%s\n' "$AGENTCTL_PREFERRED_RUNTIME"
    return
  fi

  if [ -f "$USER_RUNTIME_FILE" ]; then
    tr -d '[:space:]' <"$USER_RUNTIME_FILE"
    return
  fi

  runtime_default
}

has_explicit_runtime_model() {
  local arg
  for arg in "$@"; do
    case "$arg" in
      -m|-m=*|--model|--model=*) return 0 ;;
    esac
  done
  return 1
}

runtime_model_arg_value() {
  local arg
  local next_is_model=0

  for arg in "$@"; do
    if [ "$next_is_model" -eq 1 ]; then
      printf '%s\n' "$arg"
      return 0
    fi
    case "$arg" in
      -m|--model)
        next_is_model=1
        ;;
      -m=*|--model=*)
        printf '%s\n' "${arg#*=}"
        return 0
        ;;
    esac
  done
  return 1
}

ensure_user_config_dir() {
  mkdir -p "$USER_CONFIG_DIR"
  if [ "$(id -u)" -eq 0 ]; then
    chown "$(home_owner)" "$USER_CONFIG_DIR"
  fi
}

home_owner() {
  stat -c '%u:%g' "$HOME" 2>/dev/null \
    || stat -f '%u:%g' "$HOME" 2>/dev/null \
    || printf '%s\n' "coder:coder"
}

agent_tools_home() {
  printf '%s\n' "${AGENTCTL_TOOLS_HOME:-/opt/agentctl}"
}

agent_tools_bin_dir() {
  printf '%s\n' "${AGENTCTL_TOOLS_BIN_DIR:-$(agent_tools_home)/bin}"
}

runtime_tool_home() {
  local runtime="$1"
  local env_name=""
  local value=""

  env_name="AGENTCTL_$(printf '%s' "$runtime" | tr '[:lower:]-' '[:upper:]_')_TOOLS_HOME"
  eval "value=\"\${$env_name:-}\""
  if [ -n "$value" ]; then
    printf '%s\n' "$value"
    return 0
  fi
  printf '%s/%s\n' "$(agent_tools_home)" "$runtime"
}

agent_export_tools_path() {
  local tools_bin=""

  tools_bin="$(agent_tools_bin_dir)"
  case ":$PATH:" in
    *":$tools_bin:"*) ;;
    *) export PATH="$tools_bin:$PATH" ;;
  esac
}

runtime_tool_env() {
  local runtime="$1"
  shift

  env \
    "AGENTCTL_TOOLS_HOME=$(agent_tools_home)" \
    "PATH=$(agent_tools_bin_dir):$PATH" \
    "$@"
}

runtime_manifest_path() {
  local runtime="$1"
  local path="${RUNTIME_REGISTRY_DIR}/${runtime}.json"

  [ -f "$path" ] || return 1
  printf '%s\n' "$path"
}

runtime_adapter_path() {
  local runtime="$1"
  local path="${RUNTIME_ADAPTER_DIR}/${runtime}.sh"

  [ -f "$path" ] || return 1
  printf '%s\n' "$path"
}

feature_manifest_path() {
  local feature="$1"
  local path="${FEATURE_REGISTRY_DIR}/${feature}.json"

  [ -f "$path" ] || return 1
  printf '%s\n' "$path"
}

feature_adapter_path() {
  local feature="$1"
  local path="${FEATURE_ADAPTER_DIR}/${feature}.sh"

  [ -f "$path" ] || return 1
  printf '%s\n' "$path"
}

runtime_manifest_string() {
  local runtime="$1" key="$2"
  local manifest

  manifest="$(runtime_manifest_path "$runtime")" || return 1
  jq -er "$key // empty" "$manifest"
}

runtime_manifest_json() {
  local runtime="$1" key="$2"
  local manifest

  manifest="$(runtime_manifest_path "$runtime")" || return 1
  jq -c "$key // []" "$manifest"
}

feature_manifest_string() {
  local feature="$1" key="$2"
  local manifest

  manifest="$(feature_manifest_path "$feature")" || return 1
  jq -er "$key // empty" "$manifest"
}

feature_manifest_json() {
  local feature="$1" key="$2"
  local manifest

  manifest="$(feature_manifest_path "$feature")" || return 1
  jq -c "$key // []" "$manifest"
}

runtime_known() {
  runtime_manifest_path "$1" >/dev/null 2>&1
}

feature_known() {
  feature_manifest_path "$1" >/dev/null 2>&1
}

runtime_ids() {
  local path

  [ -d "$RUNTIME_REGISTRY_DIR" ] || return 0
  for path in "$RUNTIME_REGISTRY_DIR"/*.json; do
    [ -e "$path" ] || continue
    basename "$path" .json
  done | sort
}

feature_ids() {
  local path

  [ -d "$FEATURE_REGISTRY_DIR" ] || return 0
  for path in "$FEATURE_REGISTRY_DIR"/*.json; do
    [ -e "$path" ] || continue
    basename "$path" .json
  done | sort
}

runtime_ids_installed() {
  local runtime

  while IFS= read -r runtime; do
    [ -n "$runtime" ] || continue
    if runtime_command_exists "$runtime"; then
      printf '%s\n' "$runtime"
    fi
  done < <(runtime_ids)
}

feature_ids_installed() {
  local feature

  while IFS= read -r feature; do
    [ -n "$feature" ] || continue
    if [ "$(feature_installed_json "$feature")" = "true" ]; then
      printf '%s\n' "$feature"
    fi
  done < <(feature_ids)
}

runtime_command_name() {
  runtime_manifest_string "$1" '.command'
}

runtime_command_path() {
  local runtime="$1"
  local command_name=""
  local candidate=""
  local command_path=""

  command_name="$(runtime_command_name "$runtime")" || return 1
  candidate="$(agent_tools_bin_dir)/$command_name"
  if [ -x "$candidate" ]; then
    printf '%s\n' "$candidate"
    return 0
  fi
  command_path="$(command -v "$command_name" 2>/dev/null || true)"
  if [ -n "$command_path" ] && [ -x "$command_path" ]; then
    printf '%s\n' "$command_path"
    return 0
  fi
  for candidate in "$HOME/.local/bin/$command_name" "$HOME/bin/$command_name"; do
    if [ -x "$candidate" ]; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done
  return 1
}

runtime_install_method() {
  runtime_manifest_string "$1" '.install_method'
}

runtime_default_config_dir() {
  runtime_manifest_string "$1" '.default_config_dir'
}

runtime_auth_formats_json() {
  runtime_manifest_json "$1" '.auth_formats'
}

runtime_capabilities_json() {
  runtime_manifest_json "$1" '.capabilities'
}

runtime_commands_json() {
  runtime_manifest_json "$1" '.commands'
}

runtime_launch_configs_json() {
  local runtime="$1"
  local manifest

  manifest="$(runtime_manifest_path "$runtime")" || return 1
  jq -c '.launch_configs // {}' "$manifest"
}

feature_display_name() {
  feature_manifest_string "$1" '.display_name'
}

feature_install_method() {
  feature_manifest_string "$1" '.install_method'
}

feature_description() {
  feature_manifest_string "$1" '.description'
}

feature_capabilities_json() {
  feature_manifest_json "$1" '.capabilities'
}

feature_commands_json() {
  feature_manifest_json "$1" '.commands'
}

runtime_command_exists() {
  runtime_command_path "$1" >/dev/null 2>&1
}

runtime_installed_json() {
  local runtime="$1"
  if runtime_command_exists "$runtime"; then
    printf '%s\n' true
  else
    printf '%s\n' false
  fi
}

ensure_runtime_known() {
  local runtime="$1"
  runtime_known "$runtime" || die "unsupported runtime: $runtime"
}

ensure_feature_known() {
  local feature="$1"
  feature_known "$feature" || die "unsupported feature: $feature"
}

reset_runtime_hooks() {
  unset -f \
    agent_runtime_run \
    agent_runtime_refresh \
    agent_runtime_install \
    agent_runtime_update \
    agent_runtime_reset_config \
    agent_runtime_state_paths \
    agent_runtime_auth_read \
    agent_runtime_auth_write \
    agent_runtime_auth_login \
    agent_runtime_mcp_add \
    agent_runtime_mcp_sync \
    >/dev/null 2>&1 || true
}

reset_feature_hooks() {
  unset -f \
    agent_feature_installed \
    agent_feature_install \
    agent_feature_remove \
    agent_feature_update \
    >/dev/null 2>&1 || true
}

load_runtime_adapter() {
  local runtime="$1"
  local adapter

  ensure_runtime_known "$runtime"
  adapter="$(runtime_adapter_path "$runtime")" || die "missing runtime adapter: $runtime"
  reset_runtime_hooks
  # shellcheck source=/dev/null
  . "$adapter"
}

load_feature_adapter() {
  local feature="$1"
  local adapter

  ensure_feature_known "$feature"
  adapter="$(feature_adapter_path "$feature")" || die "missing feature adapter: $feature"
  reset_feature_hooks
  # shellcheck source=/dev/null
  . "$adapter"
}

ensure_runtime_installed() {
  local runtime="$1"
  ensure_runtime_known "$runtime"
  runtime_command_exists "$runtime" && return 0
  die "runtime not installed: $runtime (run: agent.sh runtime install $runtime)"
}

feature_installed_json() {
  local feature="$1"

  ensure_feature_known "$feature"
  load_feature_adapter "$feature"
  if agent_feature_installed "$feature"; then
    printf '%s\n' true
  else
    printf '%s\n' false
  fi
}

run_runtime() {
  local runtime="$1"
  shift

  ensure_runtime_installed "$runtime"
  load_runtime_adapter "$runtime"
  agent_runtime_run "$runtime" "$@"
}

runtime_config_json() {
  local config_json="$RUNTIME_CONFIG_JSON"

  if [ -z "$config_json" ]; then
    config_json='{}'
  fi

  printf '%s' "$config_json" | jq -c '
    if type == "object" then
      with_entries(.value |= if . == null then "" else tostring end)
    else
      error("runtime config must be an object")
    end
  ' 2>/dev/null || die "invalid runtime launch config JSON"
}

runtime_config_value() {
  local key="$1"
  local default_value="${2:-}"
  local value=""

  value="$(runtime_config_json | jq -er --arg key "$key" '.[$key] // empty' 2>/dev/null || true)"
  if [ -n "$value" ]; then
    printf '%s\n' "$value"
    return 0
  fi
  printf '%s\n' "$default_value"
}

runtime_config_enabled() {
  local key="$1"
  local value=""

  value="$(runtime_config_value "$key")"
  case "$value" in
    1|true|TRUE|yes|YES|on|ON) return 0 ;;
    *) return 1 ;;
  esac
}

ollama_detect_gateway() {
  local route_file="${AGENTCTL_OLLAMA_ROUTE_FILE:-/proc/net/route}"

  awk '
    function hex2dec(hex,   i, c, n, v) {
      n = 0
      hex = toupper(hex)
      for (i = 1; i <= length(hex); i++) {
        c = substr(hex, i, 1)
        v = index("0123456789ABCDEF", c) - 1
        if (v < 0) {
          exit 1
        }
        n = (n * 16) + v
      }
      return n
    }
    $2 == "00000000" && length($3) == 8 {
      printf "%s.%s.%s.%s\n",
        hex2dec(substr($3, 7, 2)),
        hex2dec(substr($3, 5, 2)),
        hex2dec(substr($3, 3, 2)),
        hex2dec(substr($3, 1, 2))
      exit
    }
  ' "$route_file" 2>/dev/null || true
}

ollama_configured_base_url() {
  local value=""

  value="$(runtime_config_value ollama_host)"
  if [ -z "$value" ]; then
    value="${OLLAMA_HOST:-}"
  fi
  [ -n "$value" ] || return 1

  while [ "${value%/}" != "$value" ]; do
    value="${value%/}"
  done
  [ -n "$value" ] || die "invalid Ollama host: $value"
  printf '%s\n' "$value"
}

ollama_resolve_base_url() {
  local configured_base_url=""
  local gateway=""
  local api_url=""
  local ollama_port="11434"

  command -v curl >/dev/null 2>&1 || die "Missing curl required for local Ollama connectivity checks"
  configured_base_url="$(ollama_configured_base_url || true)"
  if [ -n "$configured_base_url" ]; then
    api_url="${configured_base_url}/api/version"
    if curl -fsS --max-time 3 "$api_url" >/dev/null 2>&1; then
      printf '%s\n' "$configured_base_url"
      return 0
    fi

    die "Local Ollama is not reachable from the container.

Tried:
- Configured Ollama host: $api_url

Use a URL reachable from inside the container, for example:
  OLLAMA_HOST=http://host.container.internal:11439"
  fi

  gateway="$(ollama_detect_gateway)"
  [ -n "$gateway" ] || die "Unable to determine the container host gateway for local Ollama"
  api_url="http://${gateway}:${ollama_port}/api/version"
  if curl -fsS --max-time 3 "$api_url" >/dev/null 2>&1; then
    printf 'http://%s:%s\n' "$gateway" "$ollama_port"
    return 0
  fi

  die "Local Ollama is not reachable from the container.

Tried:
- Detected host gateway: $api_url

Expose or proxy Ollama onto the container network.
See docs/networking.md.

Host-side fixes:
- Rerun the agent from the macOS host with a managed listener:
  agentctl run --start-ollama

- Start a second Ollama listener:
  OLLAMA_HOST=http://${gateway}:${ollama_port} ollama serve

- Proxy localhost with socat (needs \`brew install socat\`):
  socat TCP-LISTEN:${ollama_port},fork,bind=${gateway} TCP:127.0.0.1:${ollama_port}"
}

ollama_show_model() {
  local ollama_base_url="$1"
  local model="$2"
  local output_file="$3"

  command -v curl >/dev/null 2>&1 || die "Missing curl required for local Ollama model checks"
  command -v jq >/dev/null 2>&1 || die "Missing jq required for local Ollama model checks"
  if ! jq -n --arg model "$model" '{model: $model}' \
    | curl -fsS --max-time 10 \
      -H 'Content-Type: application/json' \
      -d @- \
      "${ollama_base_url%/}/api/show" >"$output_file"; then
    die "Local Ollama model is not available: $model

Pull it on the host first:
  ollama pull $model"
  fi
}

ollama_require_model() {
  local ollama_base_url="$1"
  local model="$2"

  ollama_show_model "$ollama_base_url" "$model" /dev/null
}

json_runtime_info() {
  local runtime="$1"
  local installed_json preferred_json commands_json capabilities_json launch_configs_json command_path_json command_path

  ensure_runtime_known "$runtime"
  installed_json="$(runtime_installed_json "$runtime")"
  commands_json="$(runtime_commands_json "$runtime")"
  capabilities_json="$(runtime_capabilities_json "$runtime")"
  launch_configs_json="$(runtime_launch_configs_json "$runtime")"
  if command_path="$(runtime_command_path "$runtime" 2>/dev/null)"; then
    command_path_json="$(printf '%s' "$command_path" | jq -R .)"
  else
    command_path_json='null'
  fi
  if [ "$(runtime_preferred)" = "$runtime" ]; then
    preferred_json=true
  else
    preferred_json=false
  fi

  jq -n \
    --arg runtime "$runtime" \
    --arg image "$IMAGE_NAME" \
    --arg preferred "$(runtime_preferred)" \
    --arg launcher "/usr/local/bin/agent.sh run" \
    --arg command_name "$(runtime_command_name "$runtime")" \
    --arg tools_home "$(agent_tools_home)" \
    --arg tools_bin_dir "$(agent_tools_bin_dir)" \
    --arg runtime_tool_home "$(runtime_tool_home "$runtime")" \
    --arg install_method "$(runtime_install_method "$runtime")" \
    --arg config_dir "$(runtime_default_config_dir "$runtime")" \
    --argjson auth_formats "$(runtime_auth_formats_json "$runtime")" \
    --argjson capabilities "$capabilities_json" \
    --argjson commands "$commands_json" \
    --argjson launch_configs "$launch_configs_json" \
    --argjson command_path "$command_path_json" \
    --argjson installed "$installed_json" \
    --argjson selected "$preferred_json" \
    '{
      runtime: $runtime,
      image: $image,
      installed: $installed,
      preferred: $selected,
      preferred_runtime: $preferred,
      launcher: $launcher,
      command: $command_name,
      command_path: $command_path,
      tools_home: $tools_home,
      tools_bin_dir: $tools_bin_dir,
      runtime_tool_home: $runtime_tool_home,
      install_method: $install_method,
      auth_formats: $auth_formats,
      capabilities: $capabilities,
      commands: $commands,
      launch_configs: $launch_configs,
      default_config_dir: $config_dir,
      phase: 2
    }'
}

json_runtime_capabilities() {
  local runtime="$1"
  local capabilities_json launch_configs_json

  ensure_runtime_known "$runtime"
  capabilities_json="$(runtime_capabilities_json "$runtime")"
  launch_configs_json="$(runtime_launch_configs_json "$runtime")"
  jq -n \
    --arg runtime "$runtime" \
    --argjson auth_formats "$(runtime_auth_formats_json "$runtime")" \
    --argjson capabilities "$capabilities_json" \
    --argjson commands "$(runtime_commands_json "$runtime")" \
    --argjson launch_configs "$launch_configs_json" \
    '{
      runtime: $runtime,
      auth_formats: $auth_formats,
      capabilities: $capabilities,
      commands: $commands,
      launch_configs: $launch_configs
    }'
}

json_feature_info() {
  local feature="$1"
  local installed_json commands_json capabilities_json

  ensure_feature_known "$feature"
  installed_json="$(feature_installed_json "$feature")"
  commands_json="$(feature_commands_json "$feature")"
  capabilities_json="$(feature_capabilities_json "$feature")"

  jq -n \
    --arg feature "$feature" \
    --arg image "$IMAGE_NAME" \
    --arg display_name "$(feature_display_name "$feature")" \
    --arg install_method "$(feature_install_method "$feature")" \
    --arg description "$(feature_description "$feature")" \
    --argjson commands "$commands_json" \
    --argjson capabilities "$capabilities_json" \
    --argjson installed "$installed_json" \
    '{
      feature: $feature,
      image: $image,
      display_name: $display_name,
      installed: $installed,
      install_method: $install_method,
      description: $description,
      capabilities: $capabilities,
      commands: $commands
    }'
}

json_system_manifest() {
  local package_manager packages_json requested_packages_json apk_repositories_json runtimes_json features_json default_runtime preferred_runtime image_version tooling_version
  local apk_world_file="${AGENTCTL_APK_WORLD_FILE:-/etc/apk/world}"
  local apk_repositories_file="${AGENTCTL_APK_REPOSITORIES_FILE:-/etc/apk/repositories}"
  local image_version_file="${AGENTCTL_IMAGE_VERSION_FILE:-/etc/agentctl/image-version}"
  local tooling_version_file="${AGENTCTL_TOOLING_VERSION_FILE:-/etc/agentctl/tooling-version}"

  if command -v apk >/dev/null 2>&1; then
    package_manager=apk
    packages_json="$(apk info -q 2>/dev/null | sort -u | jq -R . | jq -s .)"
    if [ -f "$apk_world_file" ]; then
      requested_packages_json="$(sed '/^[[:space:]]*$/d' "$apk_world_file" 2>/dev/null | sort -u | jq -R . | jq -s .)"
    else
      requested_packages_json='[]'
    fi
    if [ -f "$apk_repositories_file" ]; then
      apk_repositories_json="$(sed '/^[[:space:]]*#/d;/^[[:space:]]*$/d' "$apk_repositories_file" 2>/dev/null | sort -u | jq -R . | jq -s .)"
    else
      apk_repositories_json='[]'
    fi
  elif command -v dpkg-query >/dev/null 2>&1; then
    package_manager=dpkg
    packages_json="$(dpkg-query -W -f='${Package}\n' 2>/dev/null | sort -u | jq -R . | jq -s .)"
    if command -v apt-mark >/dev/null 2>&1; then
      requested_packages_json="$(apt-mark showmanual 2>/dev/null | sort -u | jq -R . | jq -s .)"
    else
      requested_packages_json='[]'
    fi
    apk_repositories_json='[]'
  else
    package_manager=unknown
    packages_json='[]'
    requested_packages_json='[]'
    apk_repositories_json='[]'
  fi
  runtimes_json="$(runtime_ids_installed | jq -R . | jq -s .)"
  features_json="$(feature_ids_installed | jq -R . | jq -s .)"
  default_runtime="$(runtime_default)"
  preferred_runtime="$(runtime_preferred)"
  if [ -f "$image_version_file" ]; then
    image_version="$(tr -d '[:space:]' <"$image_version_file")"
  fi
  if [ -f "$tooling_version_file" ]; then
    tooling_version="$(tr -d '[:space:]' <"$tooling_version_file")"
  fi
  image_version="${image_version:-unknown}"
  tooling_version="${tooling_version:-unknown}"

  jq -n \
    --arg package_manager "$package_manager" \
    --arg tools_home "$(agent_tools_home)" \
    --arg tools_bin_dir "$(agent_tools_bin_dir)" \
    --argjson packages "$packages_json" \
    --argjson requested_packages "$requested_packages_json" \
    --argjson apk_repositories "$apk_repositories_json" \
    --argjson installed_runtimes "$runtimes_json" \
    --argjson installed_features "$features_json" \
    --arg default_runtime "$default_runtime" \
    --arg preferred_runtime "$preferred_runtime" \
    --arg image_version "$image_version" \
    --arg tooling_version "$tooling_version" \
    '{
      package_manager: $package_manager,
      packages: $packages,
      requested_packages: $requested_packages,
      apk_repositories: $apk_repositories,
      tools_home: $tools_home,
      tools_bin_dir: $tools_bin_dir,
      installed_runtimes: $installed_runtimes,
      installed_features: $installed_features,
      default_runtime: $default_runtime,
      preferred_runtime: $preferred_runtime,
      image_version: $image_version,
      tooling_version: $tooling_version
    }'
}

json_recovery_manifest() {
  local system_manifest package_details='[]' apt_sources='[]' python_environment='null'
  local venv_dir="${AGENTCTL_RECOVERY_VENV_DIR:-/opt/venv}"
  local inspect_json='{}' freeze_text='' inspect_file=''

  system_manifest="$(json_system_manifest | jq '.apk_repositories |= map(gsub("://[^/@[:space:]]+@"; "://") | split("?")[0])')"
  case "$(printf '%s' "$system_manifest" | jq -r '.package_manager')" in
    apk)
      if command -v apk >/dev/null 2>&1; then
        package_details="$(apk query --format json --installed 2>/dev/null || printf '[]')"
      fi
      ;;
    dpkg)
      if command -v dpkg-query >/dev/null 2>&1; then
        package_details="$(dpkg-query -W -f='${binary:Package}\t${Version}\n' 2>/dev/null | jq -R 'split("\t") | {name: .[0], version: .[1]}' | jq -s .)"
      fi
      if [ -r /etc/apt/sources.list ] || [ -d /etc/apt/sources.list.d ]; then
        apt_sources="$({
          [ ! -r /etc/apt/sources.list ] || sed -n '/^[[:space:]]*deb[[:space:]]/ { s#//[^/@[:space:]]*@#//#g; s/?[^[:space:]]*$//; p; }' /etc/apt/sources.list
          for source_file in /etc/apt/sources.list.d/*.list /etc/apt/sources.list.d/*.sources; do
            [ -r "$source_file" ] || continue
            # deb822 (.sources) files are deliberately not flattened into a
            # sources.list file; they require their structured key material.
            case "$source_file" in
              *.list) sed -n '/^[[:space:]]*deb[[:space:]]/ { s#//[^/@[:space:]]*@#//#g; s/?[^[:space:]]*$//; p; }' "$source_file" ;;
            esac
          done
        } 2>/dev/null | sort -u | jq -R . | jq -s .)"
      fi
      ;;
  esac

  if [ -x "$venv_dir/bin/python" ]; then
    inspect_json="$("$venv_dir/bin/python" -m pip inspect --local 2>/dev/null || printf '{}')"
    freeze_text="$("$venv_dir/bin/python" -m pip freeze --all 2>/dev/null | sed 's#//[^/@[:space:]]*@#//#g; s/?[^[:space:]]*$//' || true)"
    inspect_file="$(mktemp)"
    printf '%s' "$inspect_json" >"$inspect_file"
    python_environment="$(jq -cn \
      --arg path "$venv_dir" \
      --arg python "$("$venv_dir/bin/python" --version 2>&1 || true)" \
      --arg pip "$("$venv_dir/bin/python" -m pip --version 2>&1 || true)" \
      --arg freeze "$freeze_text" \
      --slurpfile inspect_file "$inspect_file" \
      '{path: $path, python: $python, pip: $pip,
        packages: [(($inspect_file[0] // {}).installed // [])[] | {
          name: (.metadata.name // ""), version: (.metadata.version // ""),
          requested: (.requested // false),
          direct_url: ((.direct_url.url // null) | if . == null then null else gsub("://[^/@[:space:]]+@"; "://") | split("?")[0] end)
        }],
        freeze: ($freeze | split("\n") | map(select(length > 0)))}')"
    rm -f "$inspect_file"
  fi

  jq -cn \
    --argjson system "$system_manifest" \
    --argjson package_details "$package_details" \
    --argjson apt_sources "$apt_sources" \
    --argjson python_environment "$python_environment" \
    --arg architecture "$(uname -m)" \
    '{manifest_schema_version: 1, kind: "agentctl-upgrade-recovery-source",
      captured_at: (now | todateiso8601), architecture: $architecture,
      system: $system, package_details: $package_details, apt_sources: $apt_sources,
      python_environment: $python_environment}'
}

state_unique_paths() {
  awk 'NF && !seen[$0]++'
}

state_runtime_paths() {
  local runtime="$1"

  ensure_runtime_known "$runtime"
  load_runtime_adapter "$runtime"
  if declare -F agent_runtime_state_paths >/dev/null 2>&1; then
    agent_runtime_state_paths "$runtime" || return $?
  fi
  return 0
}

state_legacy_paths() {
  local codex_home_dir="${HOME}/.codex"
  local claude_home_dir="${HOME}/.claude"
  local claude_home_state_file="${HOME}/.claude.json"
  local codex_paths_file=""
  local path=""

  if [ -e "$codex_home_dir" ]; then
    codex_paths_file="$(mktemp)"
    if ! (
      cd "$codex_home_dir" && \
        find . -mindepth 1 -maxdepth 1 ! -name packages -exec basename {} \;
    ) >"$codex_paths_file"; then
      rm -f "$codex_paths_file"
      return 1
    fi
    while IFS= read -r path; do
      [ -n "$path" ] || continue
      printf '%s\n' ".codex/$path"
    done <"$codex_paths_file"
    rm -f "$codex_paths_file"
  fi
  if [ -e "$claude_home_dir" ]; then
    printf '%s\n' ".claude"
  fi
  if [ -e "$claude_home_state_file" ]; then
    printf '%s\n' ".claude.json"
  fi
  return 0
}

state_shell_paths() {
  local path=""

  for path in \
    .profile \
    .bashrc \
    .bash_profile \
    .bash_login \
    .bash_logout \
    .bash_history \
    .zshrc \
    .zprofile \
    .zlogin \
    .zlogout \
    .zshenv \
    .zsh_history \
    .ash_history \
    .sh_history; do
    if [ -e "$HOME/$path" ]; then
      printf '%s\n' "$path"
    fi
  done
  return 0
}

state_export_paths() {
  local installed_runtimes=""

  state_shell_paths || return $?
  if [ -e "$USER_CONFIG_DIR" ]; then
    printf '%s\n' ".config/agentctl"
  fi
  installed_runtimes="$(runtime_ids_installed)" || return $?
  if [ -n "$installed_runtimes" ]; then
    while IFS= read -r runtime; do
      [ -n "$runtime" ] || continue
      state_runtime_paths "$runtime" || return $?
    done <<<"$installed_runtimes"
  else
    state_legacy_paths || return $?
  fi
  return 0
}

state_import_paths() {
  local installed_runtimes=""

  printf '%s\n' ".config/agentctl"
  installed_runtimes="$(runtime_ids_installed)" || return $?
  if [ -n "$installed_runtimes" ]; then
    while IFS= read -r runtime; do
      [ -n "$runtime" ] || continue
      state_runtime_paths "$runtime" || return $?
    done <<<"$installed_runtimes"
  else
    printf '%s\n' ".codex" ".claude" ".claude.json"
  fi
  return 0
}

state_collect_paths() {
  local generator="$1"
  local output_file="$2"
  local raw_file=""
  local status=0

  raw_file="$(mktemp)"
  if "$generator" >"$raw_file"; then
    if state_unique_paths <"$raw_file" >"$output_file"; then
      :
    else
      status=$?
    fi
  else
    status=$?
  fi
  rm -f "$raw_file"
  return "$status"
}

state_export() {
  local -a paths=()
  local path=""
  local paths_file=""

  paths_file="$(mktemp)"
  if ! state_collect_paths state_export_paths "$paths_file"; then
    rm -f "$paths_file"
    die "failed to enumerate state export paths"
  fi
  while IFS= read -r path; do
    [ -n "$path" ] || continue
    paths+=("$path")
  done <"$paths_file"
  rm -f "$paths_file"

  if [ "${#paths[@]}" -eq 0 ]; then
    return 0
  fi

  tar -C "$HOME" -cf - "${paths[@]}"
}

state_import() {
  local import_file=""
  local path=""
  local paths_file=""
  local packages_backup=""

  if [ -t 0 ]; then
    return 0
  fi

  import_file="$(mktemp)"
  cat >"$import_file"
  if [ ! -s "$import_file" ]; then
    rm -f "$import_file"
    return 0
  fi
  if ! tar -tf "$import_file" >/dev/null 2>&1; then
    rm -f "$import_file"
    die "invalid state import archive"
  fi

  paths_file="$(mktemp)"
  if ! state_collect_paths state_import_paths "$paths_file"; then
    rm -f "$paths_file" "$import_file"
    die "failed to enumerate state import paths"
  fi
  mkdir -p "$HOME"
  packages_backup="$(mktemp -d)"
  if [ -e "$HOME/.codex/packages" ]; then
    mkdir -p "$packages_backup/.codex"
    mv "$HOME/.codex/packages" "$packages_backup/.codex/packages"
  fi
  while IFS= read -r path; do
    [ -n "$path" ] || continue
    rm -rf "$HOME/$path"
  done <"$paths_file"
  rm -f "$paths_file"
  tar -C "$HOME" -xf "$import_file"
  rm -rf "$HOME/.codex/packages"
  if [ -e "$packages_backup/.codex/packages" ]; then
    mkdir -p "$HOME/.codex"
    mv "$packages_backup/.codex/packages" "$HOME/.codex/packages"
  fi
  rm -rf "$packages_backup"
  rm -f "$import_file"
}

state_import_codex_history() (
  local codex_dir="$HOME/.codex" scratch="" archive="" path="" codex_command=""
  local installed=0 previous="" initial="" current="" version="" installed_version=""

  state_restore_home_digest() {
    if [ -L "$1" ]; then
      return 1
    elif [ -d "$1" ]; then
      tar -C "$1" -cf - . | sha256sum
    elif [ ! -e "$1" ]; then
      printf '%s\n' absent
    else
      return 1
    fi
  }

  state_restore_check_writers() {
    local status
    if pgrep -u "$(id -u)" '^codex($|-)' >/dev/null; then
      die "Stop Codex processes before restoring history"
    else
      status="$?"
      [ "$status" -eq 1 ] || die "Unable to check for running Codex processes"
    fi
  }

  state_restore_check_fresh() {
    local path
    for path in "$codex_dir"/{sessions,archived_sessions,attachments,session_index.jsonl,state_*.sqlite*,thread_history_*.sqlite*}; do
      if [ -e "$path" ] || [ -L "$path" ]; then
        die "Codex history restore requires a fresh target. Existing history was preserved"
      fi
    done
  }

  [ ! -L "$codex_dir" ] || die "Codex history restore requires a regular Codex home"
  [ "${CODEX_HOME:-$codex_dir}" = "$codex_dir" ] && [ "${CODEX_SQLITE_HOME:-$codex_dir}" = "$codex_dir" ] \
    || die "Codex history restore requires the default Codex and SQLite home"
  if [ -f "$codex_dir/config.toml" ] && grep -Eq '^[[:space:]]*sqlite_home[[:space:]]*=' "$codex_dir/config.toml"; then
    die "Codex history restore requires the default SQLite home"
  fi
  state_restore_check_writers
  codex_command="$(runtime_command_path codex)" || die "Install the plan's Codex version in the target"
  state_restore_check_fresh
  initial="$(state_restore_home_digest "$codex_dir")" || die "Unable to snapshot the target Codex home"
  state_restore_check_fresh

  umask 077
  scratch="$(mktemp -d "$HOME/.agentctl-codex-state.XXXXXX")"
  trap '
    if [ -n "$previous" ]; then
      if [ "$installed" -eq 0 ] && [ ! -e "$codex_dir" ] && [ ! -L "$codex_dir" ]; then
        mv -nT -- "$previous/.codex" "$codex_dir" || true
      fi
      if [ -e "$previous/.codex" ] || [ -L "$previous/.codex" ]; then
        printf "Previous Codex home retained at %s\n" "$previous/.codex" >&2
      else
        rmdir -- "$previous" || true
      fi
    fi
    rm -rf -- "$scratch"
  ' EXIT
  trap 'exit 1' HUP INT TERM
  archive="$scratch/history.tar"
  cat >"$archive"
  tar -tvf "$archive" | awk 'substr($0, 1, 1) != "-" {bad=1} END {exit bad}' \
    || die "Invalid file type in Codex history archive"
  tar -tf "$archive" >"$scratch/members" || die "Invalid Codex history archive"
  while IFS= read -r path; do
    case "$path/" in *'/../'*|*'/./'*|*'//'*|*\\*) die "Unsafe path in Codex history archive" ;; esac
    case "$path" in
      .codex/sessions/*|.codex/archived_sessions/*|.codex/attachments/*|.codex/session_index.jsonl|.codex/state_5.sqlite|.codex/thread_history_1.sqlite|agentctl-codex.sha256|agentctl-codex.version) ;;
      *) die "Unexpected file in Codex history archive" ;;
    esac
  done <"$scratch/members"
  mkdir -p "$scratch/new/.codex"
  if [ -d "$codex_dir" ]; then
    # BusyBox applies the umask when an unprivileged user extracts the copy.
    tar -C "$codex_dir" -cf - . | (umask 000; tar -C "$scratch/new/.codex" -xopf -) \
      || die "Unable to preserve the target Codex home"
  fi
  tar -C "$scratch/new" -xokf "$archive" || die "Unable to extract Codex history archive"
  LC_ALL=C grep -vx 'agentctl-codex.sha256' "$scratch/members" | LC_ALL=C sort >"$scratch/expected"
  awk '
    length(substr($0,1,64)) != 64 || substr($0,1,64) !~ /^[0-9a-f]+$/ || substr($0,65,2) != "  " {exit 1}
    {print substr($0,67)}
  ' "$scratch/new/agentctl-codex.sha256" >"$scratch/checksums" || die "Invalid Codex history checksums"
  LC_ALL=C sort "$scratch/checksums" >"$scratch/checked"
  cmp -s "$scratch/expected" "$scratch/checked" || die "Codex history checksums do not match extracted files"
  [ -f "$scratch/new/.codex/state_5.sqlite" ] && [ -f "$scratch/new/.codex/thread_history_1.sqlite" ] \
    || die "The Codex history archive is missing its SQLite stores"
  (CDPATH= cd -- "$scratch/new" && sha256sum -c agentctl-codex.sha256 >/dev/null) \
    || die "Codex history checksum failed"
  [ -f "$scratch/new/agentctl-codex.version" ] || die "Missing Codex history version"
  version="$(cat "$scratch/new/agentctl-codex.version")"
  case "$version" in
    0.175.0|0.179.0|0.180.0) ;;
    *) die "Unsupported Codex history version" ;;
  esac
  printf '%s\n' "$version" | cmp -s - "$scratch/new/agentctl-codex.version" || die "Invalid Codex history version"
  # Even --version can create helper aliases under CODEX_HOME/tmp.
  # Keep those writes outside both the target snapshot and the staged home.
  mkdir "$scratch/probe"
  installed_version="$(HOME="$scratch/probe" CODEX_HOME="$scratch/probe" CODEX_SQLITE_HOME="$scratch/probe" \
    "$codex_command" --version)" || die "Unable to check the target Codex version"
  [ "$installed_version" = "codex-cli $version" ] || die "This bundle requires Codex $version"

  state_restore_check_writers
  current="$(state_restore_home_digest "$codex_dir")" || die "Unable to recheck the target Codex home"
  [ "$current" = "$initial" ] || die "Target Codex home changed during restore"
  if [ "$initial" != absent ]; then
    previous="$(mktemp -d "$HOME/.agentctl-codex-previous.XXXXXX")"
    mv -T -- "$codex_dir" "$previous/.codex"
    current="$(state_restore_home_digest "$previous/.codex")" || die "Unable to recheck the previous Codex home"
    [ "$current" = "$initial" ] || die "Target Codex home changed during publication"
  fi
  state_restore_check_writers
  mv -nT -- "$scratch/new/.codex" "$codex_dir" || die "Unable to publish restored Codex state"
  [ ! -e "$scratch/new/.codex" ] || die "Target Codex home reappeared during publication"
  installed=1
)

auth_read() {
  local runtime="$1" key="$2"
  ensure_runtime_known "$runtime"
  load_runtime_adapter "$runtime"
  agent_runtime_auth_read "$runtime" "$key"
}

auth_write() {
  local runtime="$1" key="$2" value="${3:-}"
  ensure_runtime_known "$runtime"
  load_runtime_adapter "$runtime"
  agent_runtime_auth_write "$runtime" "$key" "$value"
}

auth_login() {
  local runtime="$1"
  ensure_runtime_installed "$runtime"
  load_runtime_adapter "$runtime"
  agent_runtime_auth_login "$runtime"
}

feature_list() {
  feature_ids
}

feature_install() {
  local feature="${1:-}"

  ensure_feature_known "$feature"
  load_feature_adapter "$feature"
  if ! printf '%s' "$(feature_capabilities_json "$feature")" | jq -e '(.install // false) == true' >/dev/null; then
    die "feature does not support install: $feature"
  fi
  agent_feature_install "$feature"
}

feature_remove() {
  local feature="${1:-}"

  ensure_feature_known "$feature"
  load_feature_adapter "$feature"
  if ! printf '%s' "$(feature_capabilities_json "$feature")" | jq -e '(.remove // false) == true' >/dev/null; then
    die "feature does not support remove: $feature"
  fi
  agent_feature_remove "$feature"
}

feature_update() {
  local feature="${1:-}"

  ensure_feature_known "$feature"
  load_feature_adapter "$feature"
  if ! printf '%s' "$(feature_capabilities_json "$feature")" | jq -e '(.update // false) == true' >/dev/null; then
    die "feature does not support update: $feature"
  fi
  agent_feature_update "$feature"
}

preferred_get() {
  runtime_preferred
}

preferred_set() {
  local runtime="${1:-}"
  ensure_runtime_installed "$runtime"
  ensure_user_config_dir
  printf '%s\n' "$runtime" >"$USER_RUNTIME_FILE"
  if [ "$(id -u)" -eq 0 ]; then
    chown "$(home_owner)" "$USER_RUNTIME_FILE"
  fi
}

runtime_list() {
  runtime_ids_installed
}

runtime_install() {
  local runtime="${1:-}"
  ensure_runtime_known "$runtime"
  load_runtime_adapter "$runtime"
  agent_runtime_install "$runtime"
}

runtime_update() {
  local runtime="${1:-}"
  ensure_runtime_known "$runtime"
  load_runtime_adapter "$runtime"
  agent_runtime_update "$runtime"
}

runtime_reset_config() {
  local runtime="${1:-}"
  ensure_runtime_known "$runtime"
  load_runtime_adapter "$runtime"
  agent_runtime_reset_config "$runtime" "$(runtime_default_config_dir "$runtime")"
}

runtime_mcp_add() {
  local runtime="${1:-}"
  local name="${2:-}"
  local url="${3:-}"
  ensure_runtime_known "$runtime"
  [ -n "$name" ] && [ -n "$url" ] || die "runtime mcp-add requires RUNTIME NAME URL"
  load_runtime_adapter "$runtime"
  declare -F agent_runtime_mcp_add >/dev/null 2>&1 || die "runtime does not support managed HTTP MCP configuration: $runtime"
  agent_runtime_mcp_add "$runtime" "$name" "$url"
}

runtime_mcp_sync() {
  local runtime="${1:-}"
  local desired_json="${2:-}"
  local legacy_json="${3:-[]}"
  ensure_runtime_known "$runtime"
  [ -n "$desired_json" ] || die "runtime mcp-sync requires RUNTIME DESIRED_JSON"
  printf '%s' "$desired_json" | jq -e 'type == "array" and all(.[]; type == "object" and (.name|type) == "string" and (.name|test("^[A-Za-z0-9][A-Za-z0-9._-]{0,62}$")) and (.url|type) == "string" and (.url|startswith("http://127.0.0.1:")))' >/dev/null \
    || die "runtime mcp-sync requires an array of name/url objects"
  printf '%s' "$legacy_json" | jq -e 'type == "array" and all(.[]; type == "object" and (.name|type) == "string" and (.name|test("^[A-Za-z0-9][A-Za-z0-9._-]{0,62}$")) and (.url|type) == "string" and (.url|startswith("http://127.0.0.1:")))' >/dev/null \
    || die "runtime mcp-sync legacy state requires an array of name/url objects"
  load_runtime_adapter "$runtime"
  declare -F agent_runtime_mcp_sync >/dev/null 2>&1 || die "runtime does not support managed HTTP MCP synchronization: $runtime"
  agent_runtime_mcp_sync "$runtime" "$desired_json" "$legacy_json"
}

refresh_agent() {
  local runtime=""

  while IFS= read -r runtime; do
    [ -n "$runtime" ] || continue
    load_runtime_adapter "$runtime"
    if declare -F agent_runtime_refresh >/dev/null 2>&1; then
      agent_runtime_refresh "$runtime"
    fi
  done < <(runtime_ids_installed)

  jq -n \
    --arg preferred "$(runtime_preferred)" \
    --argjson runtimes "$(runtime_ids | jq -R . | jq -s .)" \
    '{status: "ok", preferred_runtime: $preferred, runtimes: $runtimes}'
}

usage() {
  cat <<'EOF'
Usage:
  agent.sh help
  agent.sh run [codex args...]
  agent.sh version
  agent.sh refresh
  agent.sh runtime list
  agent.sh feature list
  agent.sh preferred get
  agent.sh preferred set codex
  agent.sh runtime info codex
  agent.sh runtime capabilities codex
  agent.sh runtime install codex
  agent.sh runtime update codex
  agent.sh runtime reset-config codex
  agent.sh runtime mcp-add codex NAME URL
  agent.sh runtime mcp-sync codex '[{"name":"example","url":"http://127.0.0.1:47123/mcp/example"}]'
  agent.sh feature info office
  agent.sh feature install office
  agent.sh feature remove office
  agent.sh auth login codex
  agent.sh auth read codex json_refresh_token
  agent.sh auth write codex json_refresh_token [VALUE]
  agent.sh state export
  agent.sh state import
  agent.sh state import --codex-history
  agent.sh system manifest
  agent.sh recovery manifest
EOF
}

main() {
  local command="${1:-help}"
  shift || true

  case "$command" in
    help|-h|--help)
      usage
      ;;
    run)
      run_runtime "${RUNTIME_OVERRIDE:-$(runtime_preferred)}" "$@"
      ;;
    version)
      printf '%s\n' "agent.sh phase2"
      ;;
    refresh)
      refresh_agent
      ;;
    runtime)
      case "${1:-}" in
        list)
          runtime_list
          ;;
        info)
          json_runtime_info "${2:-}"
          ;;
        capabilities)
          json_runtime_capabilities "${2:-}"
          ;;
        install)
          runtime_install "${2:-}"
          ;;
        update)
          runtime_update "${2:-}"
          ;;
        reset-config)
          runtime_reset_config "${2:-}"
          ;;
        mcp-add)
          runtime_mcp_add "${2:-}" "${3:-}" "${4:-}"
          ;;
        mcp-sync)
          runtime_mcp_sync "${2:-}" "${3:-}" "${4:-[]}"
          ;;
        *)
          die "unknown runtime command: ${1:-}"
          ;;
      esac
      ;;
    feature)
      case "${1:-}" in
        list)
          feature_list
          ;;
        info)
          json_feature_info "${2:-}"
          ;;
        install)
          feature_install "${2:-}"
          ;;
        remove)
          feature_remove "${2:-}"
          ;;
        update)
          feature_update "${2:-}"
          ;;
        *)
          die "unknown feature command: ${1:-}"
          ;;
      esac
      ;;
    preferred)
      case "${1:-}" in
        get)
          preferred_get
          ;;
        set)
          preferred_set "${2:-}"
          ;;
        *)
          die "unknown preferred command: ${1:-}"
          ;;
      esac
      ;;
    auth)
      case "${1:-}" in
        login)
          auth_login "${2:-}"
          ;;
        read)
          auth_read "${2:-}" "${3:-}"
          ;;
        write)
          auth_write "${2:-}" "${3:-}" "${4:-}"
          ;;
        *)
          die "unknown auth command: ${1:-}"
          ;;
      esac
      ;;
    state)
      case "${1:-}" in
        export)
          state_export
          ;;
        import)
          if [ "${2:-}" = --codex-history ]; then
            state_import_codex_history
          else
            state_import
          fi
          ;;
        *)
          die "unknown state command: ${1:-}"
          ;;
      esac
      ;;
    system)
      case "${1:-}" in
        manifest)
          json_system_manifest
          ;;
        *)
          die "unknown system command: ${1:-}"
          ;;
      esac
      ;;
    recovery)
      case "${1:-}" in
        manifest)
          json_recovery_manifest
          ;;
        *)
          die "unknown recovery command: ${1:-}"
          ;;
      esac
      ;;
    *)
      die "unknown command: $command"
      ;;
  esac
}

main "$@"
