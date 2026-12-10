CODEX_DEFAULT_PROFILE="${AGENTCTL_CODEX_PROFILE:-gpt-oss}"
CODEX_DEFAULT_CONFIG_DIR="${AGENTCTL_CODEX_DEFAULT_CONFIG_DIR:-/etc/agentctl/codex}"

codex_standalone_command() {
  local install_home="$1"
  local command_path="$install_home/packages/standalone/current/bin/codex"

  [ -x "$command_path" ] || return 1
  printf '%s\n' "$command_path"
}

codex_installer_bin_dir() {
  printf '%s/bin\n' "$1"
}

codex_launcher_dir() {
  printf '%s/launcher\n' "$1"
}

codex_bwrap_mode_file() {
  printf '%s/bwrap-mode\n' "$(codex_launcher_dir "$1")"
}

codex_bundled_resources_dir() {
  printf '%s/packages/standalone/current/codex-resources\n' "$1"
}

codex_path_without_entry() {
  local path_value="$1"
  local excluded="$2"
  local remaining="$path_value"
  local entry=""
  local result=""
  local last=0

  while [ "$last" -eq 0 ]; do
    case "$remaining" in
      *:*)
        entry="${remaining%%:*}"
        remaining="${remaining#*:}"
        ;;
      *)
        entry="$remaining"
        last=1
        ;;
    esac
    [ "$entry" = "$excluded" ] && continue
    if [ -n "$result" ]; then
      result="$result:$entry"
    else
      result="$entry"
    fi
  done
  printf '%s\n' "$result"
}

codex_print_probe_log() {
  local label="$1"
  local path="$2"

  printf '%s\n' "$label" >&2
  if [ -s "$path" ]; then
    sed -n '1,20p' "$path" >&2
  else
    printf '%s\n' '(no stderr output)' >&2
  fi
}

codex_probe_bwrap_mode() {
  local install_home="$1"
  local codex_command=""
  local resources_dir=""
  local mode_file=""
  local system_path=""
  local system_bwrap=""
  local system_version=""
  local probe_dir=""
  local next_mode=""
  local temporary_mode=""

  codex_command="$(codex_standalone_command "$install_home")" \
    || die "managed standalone Codex binary is missing under $install_home"
  resources_dir="$(codex_bundled_resources_dir "$install_home")"
  mode_file="$(codex_bwrap_mode_file "$install_home")"
  system_path="$(codex_path_without_entry "$PATH" "$resources_dir")"
  [ -n "$system_path" ] || system_path="/usr/local/bin:/usr/bin:/bin"
  probe_dir="$(mktemp -d)"

  if PATH="$system_path" "$codex_command" sandbox /bin/true \
      >"$probe_dir/system.stdout" 2>"$probe_dir/system.stderr"; then
    next_mode="system"
  elif [ -x "$resources_dir/bwrap" ] \
      && PATH="$resources_dir:$system_path" "$codex_command" sandbox /bin/true \
        >"$probe_dir/bundled.stdout" 2>"$probe_dir/bundled.stderr"; then
    next_mode="bundled"
    system_bwrap="$(PATH="$system_path" command -v bwrap 2>/dev/null || true)"
    system_bwrap="${system_bwrap:-not found on PATH}"
    system_version="$(PATH="$system_path" bwrap --version 2>/dev/null | head -n 1 || true)"
    if [ -n "$system_version" ]; then
      system_bwrap="$system_bwrap, $system_version"
    fi
    printf 'Warning: system bwrap (%s) cannot start the Codex sandbox; using Codex bundled bwrap at %s for Codex launches.\n' \
      "$system_bwrap" "$resources_dir/bwrap" >&2
  else
    if [ "${AGENTCTL_CODEX_DEFER_BWRAP_PROBE:-0}" = "1" ] \
        && [ -x "$resources_dir/bwrap" ] \
        && grep -Fq 'No permissions to create a new namespace' "$probe_dir/system.stderr" \
        && grep -Fq 'No permissions to create a new namespace' "$probe_dir/bundled.stderr"; then
      next_mode="pending"
      printf '%s\n' 'Warning: the image build environment blocks user namespaces; deferring Codex bwrap selection until the first Codex launch.' >&2
    else
      printf '%s\n' 'Error: Codex sandbox failed with both the system and bundled bwrap.' >&2
      codex_print_probe_log 'System bwrap probe stderr:' "$probe_dir/system.stderr"
      if [ -x "$resources_dir/bwrap" ]; then
        codex_print_probe_log 'Bundled bwrap probe stderr:' "$probe_dir/bundled.stderr"
      else
        printf 'Bundled bwrap is missing or not executable: %s\n' "$resources_dir/bwrap" >&2
      fi
      rm -rf "$probe_dir"
      return 1
    fi
  fi

  mkdir -p "$(dirname "$mode_file")"
  temporary_mode="$(mktemp "${mode_file}.tmp.XXXXXX")"
  printf '%s\n' "$next_mode" >"$temporary_mode"
  chmod 0644 "$temporary_mode"
  mv -f "$temporary_mode" "$mode_file"
  rm -rf "$probe_dir"
}

codex_write_managed_launcher() {
  local install_home="$1"
  local launcher_dir=""
  local launcher_path=""
  local temporary_launcher=""
  local public_launcher=""
  local installer_bin_dir=""
  local codex_command=""

  codex_command="$(codex_standalone_command "$install_home")" \
    || die "managed standalone Codex binary is missing under $install_home"
  launcher_dir="$(codex_launcher_dir "$install_home")"
  launcher_path="$launcher_dir/codex"
  public_launcher="$(agent_tools_bin_dir)/codex"
  installer_bin_dir="$(codex_installer_bin_dir "$install_home")"
  mkdir -p "$launcher_dir" "$installer_bin_dir" "$(agent_tools_bin_dir)"
  ln -sfn "$codex_command" "$installer_bin_dir/codex"
  temporary_launcher="$(mktemp "$launcher_dir/.codex.XXXXXX")"
  cat >"$temporary_launcher" <<'EOF'
#!/bin/sh
set -eu

launcher_path="$(readlink -f -- "$0" 2>/dev/null || printf '%s\n' "$0")"
launcher_dir="$(CDPATH= cd -- "$(dirname -- "$launcher_path")" && pwd -P)"
install_home="$(dirname -- "$launcher_dir")"
codex_command="$install_home/packages/standalone/current/bin/codex"
resources_dir="$install_home/packages/standalone/current/codex-resources"
mode_file="$launcher_dir/bwrap-mode"

[ -x "$codex_command" ] || {
  printf 'Error: managed Codex binary is missing: %s\n' "$codex_command" >&2
  exit 127
}
[ -f "$mode_file" ] || {
  printf 'Error: Codex bwrap mode is missing; run agentctl refresh.\n' >&2
  exit 1
}
mode="$(sed -n '1p' "$mode_file")"
if [ "$mode" = pending ]; then
  agent_sh_path="${AGENTCTL_AGENT_SH_PATH:-/usr/local/bin/agent.sh}"
  [ -x "$agent_sh_path" ] || {
    printf '%s\n' 'Error: deferred Codex sandbox probe is unavailable; run agentctl refresh.' >&2
    exit 1
  }
  bash "$agent_sh_path" refresh >/dev/null
  mode="$(sed -n '1p' "$mode_file")"
fi
case "$mode" in
  system) ;;
  bundled)
    [ -x "$resources_dir/bwrap" ] || {
      printf 'Error: bundled Codex bwrap is missing: %s\n' "$resources_dir/bwrap" >&2
      exit 1
    }
    PATH="$resources_dir:$PATH"
    export PATH
    ;;
  *)
    printf 'Error: invalid Codex bwrap mode: %s\n' "$mode" >&2
    exit 1
    ;;
esac

if [ "${1:-}" = update ]; then
  if CODEX_HOME="$install_home" CODEX_INSTALL_DIR="$install_home/bin" "$codex_command" "$@"; then
    update_status=0
  else
    update_status=$?
  fi
  [ "$update_status" -eq 0 ] || exit "$update_status"
  agent_sh_path="${AGENTCTL_AGENT_SH_PATH:-/usr/local/bin/agent.sh}"
  [ -x "$agent_sh_path" ] || {
    printf '%s\n' 'Error: Codex updated but the managed sandbox probe is unavailable.' >&2
    exit 1
  }
  exec bash "$agent_sh_path" refresh >/dev/null
fi

exec "$codex_command" "$@"
EOF
  chmod 0755 "$temporary_launcher"
  mv -f "$temporary_launcher" "$launcher_path"
  ln -sfn "$launcher_path" "$public_launcher"
}

codex_configure_managed_launcher() {
  local install_home="$1"

  codex_probe_bwrap_mode "$install_home"
  codex_write_managed_launcher "$install_home"
}

codex_normalize_release() {
  case "$1" in
    ""|latest) printf '%s\n' latest ;;
    rust-v*) printf '%s\n' "${1#rust-v}" ;;
    v*) printf '%s\n' "${1#v}" ;;
    *) printf '%s\n' "$1" ;;
  esac
}

codex_resolve_release() {
  local release=""
  local release_json=""
  local resolved=""

  release="$(codex_normalize_release "${CODEX_RELEASE:-latest}")"
  if [ "$release" != "latest" ]; then
    printf '%s\n' "$release"
    return 0
  fi
  release_json="$(curl -fsSL https://api.github.com/repos/openai/codex/releases/latest)"
  resolved="$(printf '%s\n' "$release_json" | sed -n 's/.*"tag_name":[[:space:]]*"rust-v\([^"]*\)".*/\1/p' | head -n 1)"
  [ -n "$resolved" ] || die "Failed to resolve the latest Codex release version"
  printf '%s\n' "$resolved"
}

codex_vendor_target() {
  local os=""
  local arch=""

  os="$(uname -s)"
  arch="$(uname -m)"
  case "$arch" in
    x86_64|amd64) arch="x86_64" ;;
    arm64|aarch64) arch="aarch64" ;;
    *) die "Unsupported architecture for Codex install: $(uname -m)" ;;
  esac

  case "$os:$arch" in
    Linux:aarch64) printf '%s\n' "aarch64-unknown-linux-musl" ;;
    Linux:x86_64) printf '%s\n' "x86_64-unknown-linux-musl" ;;
    Darwin:aarch64) printf '%s\n' "aarch64-apple-darwin" ;;
    Darwin:x86_64) printf '%s\n' "x86_64-apple-darwin" ;;
    *) die "Unsupported OS for Codex install: $os" ;;
  esac
}

codex_file_sha256() {
  local path="$1"

  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$path" | awk '{print $1}'
    return 0
  fi
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$path" | awk '{print $1}'
    return 0
  fi
  die "sha256sum or shasum is required to verify Codex downloads"
}

codex_install_standalone_package_direct() {
  local install_home="$1"
  local install_dir="$2"
  local version=""
  local target=""
  local asset=""
  local base_url=""
  local tmp_dir=""
  local archive_path=""
  local checksum_path=""
  local expected_digest=""
  local actual_digest=""
  local release_name=""
  local release_dir=""
  local releases_dir=""
  local standalone_root=""
  local stage_release=""

  version="$(codex_resolve_release)"
  target="$(codex_vendor_target)"
  asset="codex-package-${target}.tar.gz"
  base_url="https://github.com/openai/codex/releases/download/rust-v${version}"
  tmp_dir="$(mktemp -d)"
  archive_path="$tmp_dir/$asset"
  checksum_path="$tmp_dir/codex-package_SHA256SUMS"
  standalone_root="$install_home/packages/standalone"
  releases_dir="$standalone_root/releases"
  release_name="${version}-${target}"
  release_dir="$releases_dir/$release_name"
  stage_release="$releases_dir/.staging.$release_name.$$"

  trap 'rm -rf "${tmp_dir:-}" "${stage_release:-}"' RETURN
  mkdir -p "$releases_dir" "$install_dir"
  curl -fsSL "$base_url/codex-package_SHA256SUMS" -o "$checksum_path"
  expected_digest="$(awk -v asset="$asset" '$2 == asset && $1 ~ /^[0-9a-fA-F]{64}$/ { print tolower($1); found = 1; exit } END { if (!found) exit 1 }' "$checksum_path" 2>/dev/null || true)"
  [ -n "$expected_digest" ] || die "Could not find SHA-256 digest for $asset in codex-package_SHA256SUMS"
  curl -fsSL "$base_url/$asset" -o "$archive_path"
  actual_digest="$(codex_file_sha256 "$archive_path")"
  [ "$actual_digest" = "$expected_digest" ] || die "Downloaded Codex archive checksum did not match expected digest"

  rm -rf "$stage_release"
  mkdir -p "$stage_release"
  tar -xzf "$archive_path" -C "$stage_release"
  chmod 0755 "$stage_release/bin/codex" "$stage_release/codex-path/rg"
  if [ -f "$stage_release/codex-resources/bwrap" ]; then
    chmod 0755 "$stage_release/codex-resources/bwrap"
  fi
  ln -sf "bin/codex" "$stage_release/codex"
  rm -rf "$release_dir"
  mv "$stage_release" "$release_dir"
  ln -sfn "$release_dir" "$standalone_root/current"
  ln -sfn "$standalone_root/current/bin/codex" "$install_dir/codex"
  rm -rf "$tmp_dir"
  trap - RETURN
}

codex_working_system_rg() {
  local install_home="$1"
  local candidate=""

  for candidate in /usr/bin/rg /bin/rg "$(command -v rg 2>/dev/null || true)"; do
    [ -n "$candidate" ] || continue
    case "$candidate" in
      "$install_home"/*) continue ;;
    esac
    [ -x "$candidate" ] || continue
    "$candidate" --version >/dev/null 2>&1 || continue
    printf '%s\n' "$candidate"
    return 0
  done
  return 1
}

codex_repair_bundled_rg() {
  local install_home="$1"
  local bundled_rg=""
  local bundled_rg_dir=""
  local system_rg=""
  local temporary_rg=""

  bundled_rg="$install_home/packages/standalone/current/codex-path/rg"
  bundled_rg_dir="$(dirname "$bundled_rg")"
  [ -d "$bundled_rg_dir" ] || return 0
  if [ -e "$bundled_rg" ] && [ ! -L "$bundled_rg" ] \
      && "$bundled_rg" --version >/dev/null 2>&1; then
    return 0
  fi
  system_rg="$(codex_working_system_rg "$install_home" || true)"
  if [ -z "$system_rg" ]; then
    printf 'Warning: Codex bundled ripgrep is not executable and no working system rg was found: %s\n' "$bundled_rg" >&2
    return 0
  fi
  temporary_rg="$(mktemp "$bundled_rg_dir/.rg.XXXXXX")"
  if ! cp "$system_rg" "$temporary_rg"; then
    rm -f "$temporary_rg"
    return 1
  fi
  chmod 0755 "$temporary_rg"
  mv -f "$temporary_rg" "$bundled_rg"
  printf 'Repaired Codex bundled ripgrep from system executable: %s\n' "$bundled_rg" >&2
}

codex_home_dir() {
  printf '%s\n' "${HOME}/.codex"
}

codex_config_file() {
  printf '%s\n' "$(codex_home_dir)/config.toml"
}

codex_profile_config_file() {
  local profile="$1"

  codex_profile_name_is_safe "$profile" || return 1
  printf '%s\n' "$(codex_home_dir)/${profile}.config.toml"
}

codex_profile_name_is_safe() {
  local profile="$1"

  case "$profile" in
    ''|*[!abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-]*)
      return 1
      ;;
  esac
  return 0
}

codex_model_catalog_file() {
  printf '%s\n' "$(codex_home_dir)/local_models.json"
}

codex_auth_file() {
  printf '%s\n' "$(codex_home_dir)/auth.json"
}

codex_shared_app_server_running() {
  local codex_command="$1"
  local status=""

  status="$("$codex_command" app-server daemon version 2>/dev/null || true)"
  case "$status" in
    *'"status":"running"'*) return 0 ;;
  esac
  return 1
}

codex_prepare_alpine_daemon_mode() {
  local codex_command="$1"
  shift
  local alpine_release_file="${AGENTCTL_ALPINE_RELEASE_FILE:-/etc/alpine-release}"
  local arg=""

  [ -f "$alpine_release_file" ] || return 0
  codex_shared_app_server_running "$codex_command" && return 0
  for arg in "$@"; do
    case "$arg" in
      --no-daemon|--remote|--remote=*) return 0 ;;
    esac
  done
  "$codex_command" --no-daemon --version >/dev/null 2>&1 || return 0
  printf '%s\n' 'Warning: Codex native background daemon is incompatible with Alpine; launching without it.' >&2
  printf '%s\n' --no-daemon
}

codex_ensure_home_dir() {
  mkdir -p "$(codex_home_dir)"
}

codex_ensure_config_file() {
  local config_file=""

  codex_ensure_home_dir
  config_file="$(codex_config_file)"
  if [ -f "$config_file" ]; then
    codex_copy_missing_default_profile_configs
    return 0
  fi
  if [ -f "$CODEX_DEFAULT_CONFIG_DIR/config.toml" ]; then
    cp "$CODEX_DEFAULT_CONFIG_DIR/config.toml" "$config_file"
    codex_copy_missing_default_profile_configs
    return 0
  fi
  die "missing Codex config: $config_file"
}

codex_copy_missing_default_profile_configs() {
  local profile_config=""
  local target=""

  [ -d "$CODEX_DEFAULT_CONFIG_DIR" ] || return 0
  for profile_config in "$CODEX_DEFAULT_CONFIG_DIR"/*.config.toml; do
    [ -e "$profile_config" ] || continue
    target="$(codex_home_dir)/$(basename "$profile_config")"
    [ -f "$target" ] && continue
    cp "$profile_config" "$target"
  done
}

codex_remove_bundled_context_overrides() {
  local profile=""
  local profile_file=""
  local tmp_file=""

  for profile in gpt-oss qwen gemma; do
    profile_file="$(codex_home_dir)/${profile}.config.toml"
    [ -f "$profile_file" ] || continue
    [ ! -L "$profile_file" ] || continue
    if ! grep -Eq '^[[:space:]]*model_context_window[[:space:]]*=[[:space:]]*131072[[:space:]]*$' "$profile_file"; then
      continue
    fi
    tmp_file="$(mktemp "${profile_file}.tmp.XXXXXX")"
    cp -p "$profile_file" "$tmp_file"
    if ! sed '/^[[:space:]]*model_context_window[[:space:]]*=[[:space:]]*131072[[:space:]]*$/d' "$profile_file" >"$tmp_file"; then
      rm -f "$tmp_file"
      die "failed to update Codex profile: $profile_file"
    fi
    mv -f "$tmp_file" "$profile_file"
  done
}

codex_warn_mcp_config_reset() {
  local config_file="$1"
  local mcp_config=""

  [ -f "$config_file" ] || return 0
  mcp_config="$(awk '
    function is_header(line) {
      return line ~ /^\[[^]]+\][[:space:]]*$/
    }
    function is_mcp_header(line) {
      return line ~ /^\[mcp_servers\.[^]]+\][[:space:]]*$/
    }
    {
      if (is_header($0)) {
        in_mcp = is_mcp_header($0)
      }
      if (in_mcp) {
        print
      }
    }
  ' "$config_file")"
  if [ -n "$mcp_config" ]; then
    printf 'Existing Codex MCP configuration that reset-config will replace:\n%s\n' "$mcp_config" >&2
  fi
}

codex_has_explicit_profile() {
  local arg=""
  for arg in "$@"; do
    case "$arg" in
      --profile|--profile=*) return 0 ;;
    esac
  done
  return 1
}

codex_has_explicit_cd() {
  local arg=""
  for arg in "$@"; do
    case "$arg" in
      --cd|--cd=*) return 0 ;;
    esac
  done
  return 1
}

codex_arg_value() {
  local flag_short="$1"
  local flag_long="$2"
  shift 2
  local arg=""
  local previous=""

  for arg in "$@"; do
    if { [ -n "$flag_short" ] && [ "$previous" = "$flag_short" ]; } || { [ -n "$flag_long" ] && [ "$previous" = "$flag_long" ]; }; then
      printf '%s\n' "$arg"
      return 0
    fi
    case "$arg" in
      "$flag_short"=*)
        if [ -n "$flag_short" ]; then
          printf '%s\n' "${arg#*=}"
          return 0
        fi
        ;;
      "$flag_long"=*)
        printf '%s\n' "${arg#*=}"
        return 0
        ;;
    esac
    previous="$arg"
  done
  return 1
}

codex_profile_model() {
  local profile="$1"
  local model=""

  codex_ensure_config_file
  model="$(codex_profile_value "$profile" model || true)"
  [ -n "$model" ] && printf '%s\n' "$model"
}

codex_profile_provider() {
  local profile="$1"
  local provider=""

  codex_ensure_config_file
  provider="$(codex_profile_value "$profile" model_provider || true)"
  [ -n "$provider" ] && printf '%s\n' "$provider"
}

codex_profile_value() {
  local profile="$1"
  local key="$2"
  local profile_file=""
  local value=""

  profile_file="$(codex_profile_config_file "$profile" || true)"
  if [ -n "$profile_file" ] && [ -f "$profile_file" ]; then
    value="$(codex_top_level_config_value "$profile_file" "$key")"
    if [ -n "$value" ]; then
      printf '%s\n' "$value"
      return 0
    fi
  fi
  codex_legacy_profile_value "$profile" "$key"
}

codex_top_level_config_value() {
  local config_file="$1"
  local key="$2"

  awk -v key="$key" '
    /^\[[^]]+\][[:space:]]*$/ {
      in_section=1
      next
    }
    in_section {
      next
    }
    $0 ~ "^[[:space:]]*" key "[[:space:]]*=" {
      line=$0
      sub(/^[^"]*"/, "", line)
      sub(/".*$/, "", line)
      print line
      exit
    }
  ' "$config_file"
}

codex_legacy_profile_value() {
  local profile="$1"
  local key="$2"
  local config_file=""

  config_file="$(codex_config_file)"
  awk -v profile="$profile" -v key="$key" '
    /^\[profiles\.[^]]+\][[:space:]]*$/ {
      current=$0
      sub(/^\[profiles\./, "", current)
      sub(/\][[:space:]]*$/, "", current)
      in_profile=(current == profile)
      next
    }
    /^\[[^]]+\][[:space:]]*$/ {
      in_profile=0
    }
    in_profile && $0 ~ "^[[:space:]]*" key "[[:space:]]*=" {
      line=$0
      sub(/^[^"]*"/, "", line)
      sub(/".*$/, "", line)
      print line
      exit
    }
  ' "$config_file"
}

codex_require_myollama_profile() {
  local profile="$1"
  local provider=""

  provider="$(codex_profile_provider "$profile")"
  [ "$provider" = "myollama" ] || die "Codex profile must use model_provider \"myollama\" for local Ollama mode: $profile"
}

codex_effective_model() {
  local profile="$1"
  shift
  local model=""

  model="$(codex_arg_value -m --model "$@" || true)"
  if [ -n "$model" ]; then
    printf '%s\n' "$model"
    return 0
  fi
  model="$(codex_profile_model "$profile")"
  [ -n "$model" ] || die "unable to determine Codex model for profile: $profile"
  printf '%s\n' "$model"
}

codex_update_ollama_base_url() {
  local ollama_base_url="$1"
  local config_file=""
  local tmp_file=""
  local openai_base_url="${ollama_base_url%/}/v1"

  codex_ensure_config_file
  config_file="$(codex_config_file)"
  tmp_file="$(mktemp)"
  awk -v provider="myollama" -v base_url="$openai_base_url" '
    BEGIN {
      section_header = "[model_providers." provider "]"
      in_provider = 0
      wrote_base_url = 0
    }
    /^\[[^]]+\][[:space:]]*$/ {
      if (in_provider && !wrote_base_url) {
        print "base_url = \"" base_url "\""
        wrote_base_url = 1
      }
      in_provider = ($0 == section_header)
      print
      next
    }
    in_provider && /^[[:space:]]*base_url[[:space:]]*=/ {
      print "base_url = \"" base_url "\""
      wrote_base_url = 1
      next
    }
    {
      print
    }
    END {
      if (in_provider && !wrote_base_url) {
        print "base_url = \"" base_url "\""
      }
    }
  ' "$config_file" >"$tmp_file"
  if ! awk -v provider="myollama" '
    BEGIN { section_header = "[model_providers." provider "]" }
    $0 == section_header { found = 1 }
    END { exit found ? 0 : 1 }
  ' "$tmp_file"; then
    rm -f "$tmp_file"
    die "missing Codex model provider in config: myollama"
  fi
  if cmp -s "$tmp_file" "$config_file"; then
    rm -f "$tmp_file"
    return 0
  fi
  mv "$tmp_file" "$config_file" || {
    rm -f "$tmp_file"
    die "failed to update Codex config: $config_file"
  }
}

codex_parse_positive_int() {
  local value="$1"
  case "$value" in
    ''|*[!0-9]*) return 1 ;;
  esac
  [ "$value" -gt 0 ] || return 1
  printf '%s\n' "$value"
}

codex_show_model() {
  local ollama_base_url="$1"
  local model="$2"
  local show_file="$3"

  ollama_show_model "$ollama_base_url" "$model" "$show_file"
  jq -e 'type == "object"' "$show_file" >/dev/null || die "invalid Ollama /api/show response for: $model"
}

codex_build_model_entry() {
  local model="$1"
  local show_file="$2"
  local entry_file="$3"
  local context_window=""
  local base_instructions=""
  local input_modalities=""
  local reasoning_contract=""

  context_window="$(jq -r '
    [ .model_info? // {} | to_entries[]
      | select(.key | test("\\.context_length$"))
      | .value
      | numbers
      | floor
      | select(. > 0)
    ] | max // 0
  ' "$show_file")"
  if [ "$(jq -r '.details.format // ""' "$show_file")" != "safetensors" ]; then
    local num_ctx=""
    num_ctx="$(jq -r '
      (.parameters // "")
      | split("\n")[]
      | capture("^[[:space:]]*num_ctx[[:space:]]+(?<value>[0-9]+(?:\\.[0-9]+)?)")?
      | .value
      | tonumber
      | floor
    ' "$show_file" 2>/dev/null | tail -n 1 || true)"
    if [ -n "$num_ctx" ] && codex_parse_positive_int "$num_ctx" >/dev/null \
        && { [ "$context_window" -eq 0 ] || [ "$num_ctx" -lt "$context_window" ]; }; then
      context_window="$num_ctx"
    fi
  fi
  if [ "$context_window" = "0" ]; then
    printf 'Warning: Ollama model metadata did not include a context length for %s; using context_window=0\n' "$model" >&2
  fi

  base_instructions="$(jq -r '.system // ""' "$show_file")"
  input_modalities="$(jq -c '
    if ((.capabilities // []) | index("vision")) then
      ["text", "image"]
    else
      ["text"]
    end
  ' "$show_file")"
  reasoning_contract="$(jq -c '
    def effort:
      if . == false then "none"
      elif . == true then "high"
      elif type == "string" and length > 0 then .
      else null end;
    if (.thinking | type) == "object" and (.thinking.values | type) == "array" then
      (.thinking.values | map({raw: ., effort: (effort)}) | map(select(.effort != null))) as $entries
      | (reduce $entries[] as $entry ([];
          if any(.[]; . == $entry.effort) then . else . + [$entry.effort] end
        )) as $efforts
      | .thinking.default as $raw_default
      | ($raw_default | effort) as $default
      | {
          levels: ($efforts | if . == ["none"] then [] else map({effort: ., description: (if . == "none" then "Turn reasoning off" else "Reasoning effort: \(.)" end)}) end),
          default: (if $default != null
            and ($entries | any(.raw == $raw_default))
            and ($entries | map(select(.effort == $default)) | unique_by(.raw) | length) == 1
            and $efforts != ["none"]
            then $default else null end),
          summaries: ($efforts | any(. != "none"))
        }
    elif ((.capabilities // []) | index("thinking")) then
      {levels: [], default: null, summaries: true}
    else
      {levels: [], default: null, summaries: false}
    end
  ' "$show_file")"

  jq -n \
    --arg slug "$model" \
    --arg display_name "$model" \
    --arg base_instructions "$base_instructions" \
    --argjson context_window "$context_window" \
    --argjson input_modalities "$input_modalities" \
    --argjson reasoning_contract "$reasoning_contract" \
    '({
      slug: $slug,
      display_name: $display_name,
      context_window: $context_window,
      apply_patch_tool_type: "freeform",
      shell_type: "unified_exec",
      visibility: "list",
      supported_in_api: true,
      priority: 0,
      truncation_policy: {
        mode: "bytes",
        limit: 10000
      },
      input_modalities: $input_modalities,
      base_instructions: $base_instructions,
      support_verbosity: true,
      default_verbosity: "low",
      supports_parallel_tool_calls: false,
      supports_reasoning_summaries: $reasoning_contract.summaries,
      supported_reasoning_levels: $reasoning_contract.levels,
      experimental_supported_tools: []
    } + (if $reasoning_contract.summaries then
      {default_reasoning_summary: "auto"}
    else {} end)
    + (if $reasoning_contract.default != null then
      {default_reasoning_level: $reasoning_contract.default}
    else {} end))' >"$entry_file"
}

codex_upsert_model_catalog() {
  local model="$1"
  local entry_file="$2"
  local tmp_dir="${3:-}"
  local catalog_file=""
  local catalog_tmp=""
  local updated_file=""
  local own_tmp_dir=0
  local changed_fields=""
  local status=""

  catalog_file="$(codex_model_catalog_file)"
  mkdir -p "$(dirname "$catalog_file")"
  if [ -z "$tmp_dir" ]; then
    tmp_dir="$(mktemp -d)"
    own_tmp_dir=1
    trap 'rm -rf "${tmp_dir:-}"' EXIT
  fi
  catalog_tmp="$tmp_dir/catalog.json"
  updated_file="$tmp_dir/updated.json"

  if [ -f "$catalog_file" ]; then
    jq '
      if type != "object" then
        error("catalog must be a JSON object")
      elif has("models") and (.models | type != "array") then
        error("catalog .models must be an array")
      elif has("models") then
        .
      else
        . + {models: []}
      end
    ' "$catalog_file" >"$catalog_tmp" || die "invalid Codex model catalog: $catalog_file"
  else
    printf '{ "models": [] }\n' >"$catalog_tmp"
  fi

  changed_fields="$(jq -r --slurpfile entry "$entry_file" --arg slug "$model" '
    ($entry[0]) as $new
    | (.models[]? | select(.slug == $slug)) as $old
    | if $old == null then
        ""
      else
        [ ([ $new | keys_unsorted[] ] + [
            "reasoning_summary_format",
            "default_reasoning_summary",
            "default_reasoning_level"
          ])[]
          | . as $key
          | select(($old | has($key)) or ($new | has($key)))
          | select(($old[$key] // null) != ($new[$key] // null))
        ] | join(",")
      end
  ' "$catalog_tmp")"

  status="$(jq -r --arg slug "$model" '.models[]? | select(.slug == $slug) | .slug' "$catalog_tmp" | head -n 1)"
  jq --slurpfile entry "$entry_file" '
    ($entry[0]) as $new
    | (.models | any(.slug == $new.slug)) as $exists
    | .models = (
        (.models | map(
          if .slug == $new.slug then
            del(.reasoning_summary_format, .default_reasoning_summary, .default_reasoning_level) + $new
          else
            if .apply_patch_tool_type == "function" then
              .apply_patch_tool_type = "freeform"
            else
              .
            end
          end
        ))
        + (if $exists then [] else [$new] end)
      )
  ' "$catalog_tmp" >"$updated_file"
  jq -e 'type == "object" and (.models | type == "array")' "$updated_file" >/dev/null || die "failed to build Codex model catalog"
  if [ -f "$catalog_file" ] && cmp -s "$updated_file" "$catalog_file"; then
    :
  else
    mv "$updated_file" "$catalog_file"
  fi
  if [ "$own_tmp_dir" -eq 1 ]; then
    rm -rf "$tmp_dir"
    trap - EXIT
  fi

  if [ -z "$status" ]; then
    printf 'added model metadata: %s\n' "$model" >&2
  elif [ -n "$changed_fields" ]; then
    printf 'updated model metadata: %s fields=%s\n' "$model" "$changed_fields" >&2
  else
    printf 'model metadata unchanged: %s\n' "$model" >&2
  fi
}

codex_prepare_local_ollama_model() {
  local profile="$1"
  shift
  local ollama_base_url=""
  local model=""
  local show_file=""
  local entry_file=""
  local tmp_dir=""

  codex_require_myollama_profile "$profile"
  ollama_base_url="$(ollama_resolve_base_url)"
  codex_update_ollama_base_url "$ollama_base_url"
  model="$(codex_effective_model "$profile" "$@")"
  tmp_dir="$(mktemp -d)"
  trap 'rm -rf "${tmp_dir:-}"' EXIT
  show_file="$tmp_dir/show.json"
  entry_file="$tmp_dir/entry.json"
  codex_show_model "$ollama_base_url" "$model" "$show_file"
  codex_build_model_entry "$model" "$show_file" "$entry_file"
  codex_upsert_model_catalog "$model" "$entry_file" "$tmp_dir"
  codex_remove_bundled_context_overrides
  rm -rf "$tmp_dir"
  trap - EXIT
}

agent_runtime_run() {
  local runtime="$1"
  shift

  [ "$runtime" = "codex" ] || die "unsupported runtime adapter: $runtime"
  local -a codex_args=()
  local codex_command=""
  local daemon_mode=""
  local install_home=""
  local profile=""
  local project_cwd=""

  if [ "${1:-}" = --project-cwd ]; then
    case "${2:-}" in /*) project_cwd="$2" ;; *) die "Codex project directory must be absolute" ;; esac
    CDPATH= cd -- "$project_cwd" || die "Unable to enter Codex project directory: $project_cwd"
    shift 2
  fi
  codex_command="$(runtime_command_path "$runtime")" || die "runtime not installed: $runtime (run: agent.sh runtime install $runtime)"
  install_home="$(runtime_tool_home "$runtime")"
  codex_repair_bundled_rg "$install_home"
  export CODEX_HOME="$(codex_home_dir)"

  if [ "$#" -gt 0 ]; then
    codex_args=("$@")
  fi

  if [ "${#codex_args[@]}" -gt 0 ]; then
    daemon_mode="$(codex_prepare_alpine_daemon_mode "$codex_command" "${codex_args[@]}")"
  else
    daemon_mode="$(codex_prepare_alpine_daemon_mode "$codex_command")"
  fi
  if [ "${#codex_args[@]}" -gt 0 ]; then
    codex_prepare_restored_daemon "$codex_command" "${codex_args[@]}" || return 1
  else
    codex_prepare_restored_daemon "$codex_command" || return 1
  fi
  if [ -n "$daemon_mode" ]; then
    if [ "${#codex_args[@]}" -gt 0 ]; then
      codex_args=("$daemon_mode" "${codex_args[@]}")
    else
      codex_args=("$daemon_mode")
    fi
  fi

  if [ -n "$project_cwd" ]; then
    codex_args=(-c 'tui.resume_cwd="session"' ${codex_args[@]+"${codex_args[@]}"})
  elif [ "${#codex_args[@]}" -eq 0 ]; then
    codex_args=(--cd /workdir)
  elif ! codex_has_explicit_cd "${codex_args[@]}"; then
    codex_args=(--cd /workdir "${codex_args[@]}")
  fi

  if [ -n "$MODEL_OVERRIDE" ] && ! has_explicit_runtime_model "${codex_args[@]}"; then
    codex_args=(-m "$MODEL_OVERRIDE" "${codex_args[@]}")
  fi

  profile="$(runtime_config_value profile)"
  case "$RUN_MODE" in
    online)
      if [ -n "$profile" ] && ! codex_has_explicit_profile "${codex_args[@]}"; then
        codex_args=(--profile "$profile" "${codex_args[@]}")
      fi
      exec "$codex_command" "${codex_args[@]}"
      ;;
  esac
  if [ "${#codex_args[@]}" -gt 0 ] && codex_has_explicit_profile "${codex_args[@]}"; then
    if [ "$RUN_MODE" = "local" ]; then
      profile="$(codex_arg_value "" --profile "${codex_args[@]}" || true)"
      profile="${profile:-$CODEX_DEFAULT_PROFILE}"
      codex_prepare_local_ollama_model "$profile" "${codex_args[@]}"
    fi
    exec "$codex_command" "${codex_args[@]}"
  fi
  profile="${profile:-$(runtime_config_value profile "$CODEX_DEFAULT_PROFILE")}"
  if [ "$RUN_MODE" = "local" ]; then
    codex_prepare_local_ollama_model "$profile" "${codex_args[@]}"
  fi
  if [ "${#codex_args[@]}" -eq 0 ]; then
    exec "$codex_command" --profile "$profile"
  fi
  exec "$codex_command" --profile "$profile" "${codex_args[@]}"
}

agent_runtime_install() {
  local runtime="$1"
  local install_home=""
  local install_dir=""
  local install_log=""

  [ "$runtime" = "codex" ] || die "unsupported runtime adapter: $runtime"
  install_home="$(runtime_tool_home "$runtime")"
  install_dir="$(codex_installer_bin_dir "$install_home")"
  mkdir -p "$install_home" "$install_dir"
  install_log="$(mktemp)"
  if ! {
    curl -fsSL https://chatgpt.com/codex/install.sh | \
      CODEX_HOME="$install_home" \
      CODEX_INSTALL_DIR="$install_dir" \
      CODEX_NON_INTERACTIVE=1 \
      PATH="$install_dir:$PATH" \
      sh
  } >"$install_log" 2>&1; then
    if grep -Fq "Could not find Codex package or platform npm release assets" "$install_log"; then
      cat "$install_log" >&2
      printf '%s\n' "Falling back to direct Codex standalone package install." >&2
      codex_install_standalone_package_direct "$install_home" "$install_dir"
    else
      cat "$install_log" >&2
      rm -f "$install_log"
      return 1
    fi
  else
    cat "$install_log"
  fi
  rm -f "$install_log"
  codex_repair_bundled_rg "$install_home"
  codex_configure_managed_launcher "$install_home"
  runtime_command_path "$runtime" >/dev/null 2>&1 || die "codex installer finished but launcher was not found in $(agent_tools_bin_dir) or legacy user bin dirs"
  if [ "${AGENTCTL_SKIP_PREFERRED_SET:-0}" != "1" ]; then
    preferred_set "$runtime"
  fi
}

# Match Codex's dedicated/legacy selection precedence, including dangling links.
codex_daemon_command() {
  local codex_state_home="$1"
  local root="$codex_state_home/packages/app-server-daemon"
  local name=""
  local prefix=""
  if [ ! -e "$root/current" ] && [ ! -L "$root/current" ]; then
    for prefix in daemon app-server; do
      for name in "$prefix.pid" "$prefix.stderr.log" "$prefix-updater.pid" "$prefix-updater.stderr.log"; do
        if [ -e "$codex_state_home/app-server-daemon/$name" ] || [ -L "$codex_state_home/app-server-daemon/$name" ]; then
          if [ "$prefix" = app-server ]; then
            root="$codex_state_home/packages/standalone"
          fi
          break 2
        fi
      done
    done
  fi
  if [ -f "$root/current/bin/codex" ] || [ ! -f "$root/current/codex" ]; then
    printf '%s\n' "$root/current/bin/codex"
  else
    printf '%s\n' "$root/current/codex"
  fi
}

# Restored state omits packages but can retain native daemon selection artifacts.
# Let Codex handle a genuinely fresh home; repair only an existing broken selection.
codex_prepare_restored_daemon() {
  local codex_command="$1"
  shift
  local arg="" state_home="" marker="" selected="" command_seen=0
  while [ "$#" -gt 0 ]; do
    arg="$1"
    shift
    case "$arg" in
      --) break ;;
      --no-daemon|--remote|--remote=*|--help|-h|--version|-V) return 0 ;;
      --config|-c|--profile|-p|--model|-m|--cd|-C|--image|-i|--sandbox|-s|--ask-for-approval|-a|--local-provider|--add-dir|--enable|--disable|--remote-auth-token-env)
        # Values such as a profile named "review" are not subcommands.
        [ "$#" -gt 0 ] || return 0
        shift
        ;;
      -*) ;;
      *)
        if [ "$command_seen" -eq 0 ]; then
          command_seen=1
          case "$arg" in
            exec|e|review|login|logout|mcp|mcp-server|plugin|app-server|remote-control|completion|update|doctor|sandbox|debug|apply|a|queue|archive|delete|migrate-rollouts|migrate-nfs-db|unarchive|cloud|exec-server|features|help)
              return 0 ;;
          esac
        fi
        ;;
    esac
  done
  [ ! -f "${AGENTCTL_ALPINE_RELEASE_FILE:-/etc/alpine-release}" ] || return 0
  state_home="$(codex_home_dir)"
  selected="$(codex_daemon_command "$state_home")"
  [ ! -x "$selected" ] || return 0
  for marker in "$state_home/packages/app-server-daemon/current" \
      "$state_home/app-server-daemon/daemon.pid" "$state_home/app-server-daemon/daemon.stderr.log" \
      "$state_home/app-server-daemon/daemon-updater.pid" "$state_home/app-server-daemon/daemon-updater.stderr.log" \
      "$state_home/app-server-daemon/app-server.pid" "$state_home/app-server-daemon/app-server.stderr.log" \
      "$state_home/app-server-daemon/app-server-updater.pid" "$state_home/app-server-daemon/app-server-updater.stderr.log"; do
    if [ -e "$marker" ] || [ -L "$marker" ]; then
      codex_repair_missing_daemon "$codex_command"
      return $?
    fi
  done
  return 0
}

codex_repair_missing_daemon() (
  local codex_command="$1"
  local codex_state_home=""
  local installer=""
  local selected=""
  [ ! -f "${AGENTCTL_ALPINE_RELEASE_FILE:-/etc/alpine-release}" ] || return 0
  codex_state_home="$(codex_home_dir)"
  CODEX_HOME="$codex_state_home" "$codex_command" app-server daemon pid-update-loop --check-package-ownership >/dev/null 2>&1 || return 0
  # Require the public package-management interface as well as the internal probe.
  # Older releases must not acquire a daemon installation through this repair.
  CODEX_HOME="$codex_state_home" "$codex_command" app-server daemon update --help 2>/dev/null | grep -Fq -- --from-cli || return 0
  selected="$(codex_daemon_command "$codex_state_home")"
  [ ! -x "$selected" ] || return 0
  printf '%s\n' 'Repairing missing Codex daemon package...' >&2
  installer="$(mktemp)" || return 1
  trap 'rm -f "$installer"' EXIT
  if ! curl -fsSL https://chatgpt.com/codex/install.sh -o "$installer"; then
    printf '%s\n' 'Error: daemon installer download failed.' >&2
    return 1
  fi
  if ! grep -Fq CODEX_INSTALL_DAEMON_ONLY "$installer" \
      || ! grep -Fq CODEX_INSTALL_IF_CURRENT "$installer"; then
    printf '%s\n' 'Error: installer lacks guarded daemon-only support.' >&2
    return 1
  fi
  # Reserve a broken selection under the native locks. The installer checks
  # this token under its own install lock, so even an updater which does not
  # take daemon.lock cannot replace a concurrently repaired/pinned package.
  if ! command -v flock >/dev/null 2>&1; then
    printf '%s\n' 'Error: daemon repair requires flock for safe coordination.' >&2
    return 1
  fi
  umask 077
  local package_root="$codex_state_home/packages/app-server-daemon"
  local placeholder=""
  local original_target=""
  local had_selection=0
  mkdir -p "$codex_state_home/app-server-daemon" "$package_root/releases" || return 1
  exec 8>>"$codex_state_home/app-server-daemon/daemon.lock" || return 1
  if ! flock -x -w 30 8; then
    printf '%s\n' 'Error: daemon repair could not acquire its operation lock within 30 seconds; retry the command.' >&2
    return 1
  fi
  exec 9>>"$package_root/install.lock" || return 1
  if ! flock -x -w 30 9; then
    printf '%s\n' 'Error: daemon repair could not acquire its install lock within 30 seconds; retry the command.' >&2
    return 1
  fi
  selected="$(codex_daemon_command "$codex_state_home")"
  case "$selected" in
    "$codex_state_home/packages/standalone/"*)
      mkdir -p "$codex_state_home/packages/standalone" || return 1
      exec 7>>"$codex_state_home/packages/standalone/install.lock" || return 1
      if ! flock -x -w 30 7; then
        printf '%s\n' 'Error: daemon repair could not acquire the legacy install lock; retry the command.' >&2
        return 1
      fi
      ;;
  esac
  selected="$(codex_daemon_command "$codex_state_home")"
  [ ! -x "$selected" ] || return 0
  if [ -L "$package_root/current" ]; then
    original_target="$(readlink "$package_root/current")" || return 1
    had_selection=1
  elif [ -e "$package_root/current" ]; then
    printf '%s\n' 'Error: daemon current is not a symlink; repair it manually.' >&2
    return 1
  fi
  placeholder="$(mktemp -d "$package_root/releases/agentctl-repair.XXXXXX")" || return 1
  codex_cleanup_daemon_repair() {
    # The install lock serializes rollback with upstream package publication.
    if flock -x -w 30 9; then
      if [ "$(readlink "$package_root/current" 2>/dev/null || true)" = "$placeholder" ]; then
        if [ "$had_selection" -eq 1 ]; then
          ln -sfn "$original_target" "$package_root/current" || return 1
        else
          rm -f "$package_root/current" || return 1
        fi
      fi
      if [ "$(readlink "$package_root/current" 2>/dev/null || true)" != "$placeholder" ]; then
        rmdir "$placeholder" || return 1
      fi
    else
      printf '%s\n' 'Warning: could not lock daemon selection for repair cleanup; retry the command.' >&2
      return 1
    fi
    rm -f "$installer"
  }
  trap 'codex_cleanup_daemon_repair; rm -f "$installer"' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  ln -sfn "$placeholder" "$package_root/current" || return 1
  flock -u 9 || return 1
  if ! CODEX_HOME="$codex_state_home" CODEX_INSTALL_DAEMON_ONLY=1 CODEX_NON_INTERACTIVE=1 \
    CODEX_RELEASE=latest CODEX_INSTALL_DEFER_SELECTION=0 CODEX_INSTALL_IF_LATEST=0 \
    CODEX_INSTALL_IF_CURRENT=1 CODEX_UPDATE_FROM_RELEASE="${placeholder##*/}" sh "$installer"; then
    selected="$(codex_daemon_command "$codex_state_home")"
    if [ -x "$selected" ]; then
      printf '%s\n' 'Codex daemon was repaired concurrently; preserving its selection.' >&2
      return 0
    fi
    printf '%s\n' 'Error: daemon repair failed; existing releases were preserved.' >&2
    return 1
  fi
  if [ ! -x "$codex_state_home/packages/app-server-daemon/current/bin/codex" ] \
      || ! CODEX_HOME="$codex_state_home" "$codex_state_home/packages/app-server-daemon/current/bin/codex" --version >/dev/null 2>&1; then
    printf '%s\n' 'Error: repaired daemon executable verification failed.' >&2
    return 1
  fi
  printf '%s\n' 'Repaired Codex daemon package; no running server was restarted.' >&2
)

agent_runtime_update() {
  local runtime="$1"
  local install_home=""
  local install_dir=""
  local codex_command=""

  [ "$runtime" = "codex" ] || die "unsupported runtime adapter: $runtime"
  install_home="$(runtime_tool_home "$runtime")"
  if codex_command="$(codex_standalone_command "$install_home" 2>/dev/null)"; then
    install_dir="$(codex_installer_bin_dir "$install_home")"
  else
    codex_command="$(runtime_command_path "$runtime")" || die "runtime not installed: $runtime"
    install_dir="$(agent_tools_bin_dir)"
  fi
  mkdir -p "$install_home" "$install_dir"
  CODEX_HOME="$install_home" \
    CODEX_INSTALL_DIR="$install_dir" \
    PATH="$install_dir:$PATH" \
    "$codex_command" update || return $?
  codex_repair_bundled_rg "$install_home" || return 1
  if codex_standalone_command "$install_home" >/dev/null 2>&1; then
    codex_configure_managed_launcher "$install_home" || return 1
    codex_command="$(runtime_command_path "$runtime")" || return 1
    codex_repair_missing_daemon "$codex_command" || return 1
  fi
}

agent_runtime_refresh() {
  local runtime="$1"
  local install_home=""

  [ "$runtime" = "codex" ] || die "unsupported runtime adapter: $runtime"
  install_home="$(runtime_tool_home "$runtime")"
  codex_standalone_command "$install_home" >/dev/null 2>&1 || return 0
  codex_configure_managed_launcher "$install_home"
}

agent_runtime_mcp_add() {
  local runtime="$1"
  local name="$2"
  local url="$3"
  local codex_command=""

  [ "$runtime" = "codex" ] || die "unsupported runtime adapter: $runtime"
  codex_command="$(runtime_command_path "$runtime")" || die "runtime not installed: $runtime"
  codex_ensure_home_dir
  export CODEX_HOME="$(codex_home_dir)"
  "$codex_command" mcp remove "$name" >/dev/null 2>&1 || true
  "$codex_command" mcp add "$name" --url "$url" >/dev/null
}

codex_managed_mcp_state_file() {
  printf '%s\n' "${HOME}/.config/agentctl/codex-managed-mcp.json"
}

codex_mcp_normalized_json() {
  jq -cSe '
    select(type == "object" and (.name|type) == "string" and (.enabled|type) == "boolean"
      and (.transport|type) == "object" and (.transport.type|type) == "string")
    | {name,enabled,transport,enabled_tools:(.enabled_tools // null),disabled_tools:(.disabled_tools // null),
       startup_timeout_sec:(.startup_timeout_sec // null),tool_timeout_sec:(.tool_timeout_sec // null)}
  '
}

codex_mcp_fingerprint() {
  local normalized="$1"
  if command -v sha256sum >/dev/null 2>&1; then
    printf '%s' "$normalized" | sha256sum | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    printf '%s' "$normalized" | shasum -a 256 | awk '{print $1}'
  else
    die "sha256sum or shasum is required for managed Codex MCP ownership"
  fi
}

codex_mcp_get_normalized() {
  local codex_command="$1" name="$2" result=""
  result="$("$codex_command" mcp get "$name" --json)" || return 1
  printf '%s' "$result" | codex_mcp_normalized_json
}

codex_mcp_is_plain_managed_entry() {
  local normalized="$1" url="$2"
  printf '%s' "$normalized" | jq -e --arg url "$url" '
    .enabled == true and .transport.type == "streamable_http" and .transport.url == $url
    and .transport.bearer_token_env_var == null and .transport.http_headers == null
    and .transport.env_http_headers == null and .transport.http_headers_helper == null
    and .enabled_tools == null and .disabled_tools == null
    and .startup_timeout_sec == null and .tool_timeout_sec == null
  ' >/dev/null
}

codex_write_managed_mcp_state() {
  local state="$1" servers="$2" directory="" temporary=""
  directory="$(dirname "$state")"
  [ ! -L "$directory" ] || die "unsafe managed Codex MCP state directory symlink: $directory"
  [ ! -e "$directory" ] || [ -d "$directory" ] || die "managed Codex MCP state directory is not a directory: $directory"
  mkdir -p "$directory"
  chmod 700 "$directory"
  [ ! -L "$state" ] || die "unsafe managed Codex MCP state symlink: $state"
  [ ! -e "$state" ] || [ -f "$state" ] || die "managed Codex MCP state is not a regular file: $state"
  temporary="$(mktemp "${state}.tmp.XXXXXX")"
  jq -cn --argjson servers "$servers" '{schema_version:2,servers:($servers|sort_by(.name))}' >"$temporary"
  chmod 600 "$temporary"
  mv "$temporary" "$state"
}

agent_runtime_mcp_sync() {
  local runtime="$1" desired="$2" legacy="${3:-[]}" codex_command="" state="" owned='[]' names='[]'
  local entry name url record='' normalized='' fingerprint='' status='' recorded_fingerprint='' failed=0

  [ "$runtime" = "codex" ] || die "unsupported runtime adapter: $runtime"
  codex_command="$(runtime_command_path "$runtime")" || die "runtime not installed: $runtime"
  codex_ensure_home_dir
  export CODEX_HOME="$(codex_home_dir)"
  state="$(codex_managed_mcp_state_file)"
  if [ -e "$state" ]; then
    [ -f "$state" ] && [ ! -L "$state" ] || die "unsafe managed Codex MCP state: $state"
    chmod 600 "$state"
    owned="$(jq -ce 'select(.schema_version == 2 and (.servers|type) == "array"
      and ((.servers|map(.name)|length) == (.servers|map(.name)|unique|length))
      and all(.servers[]; (.name|type) == "string" and (.name|test("^[A-Za-z0-9][A-Za-z0-9._-]{0,62}$"))
        and (.url|type) == "string" and (.url|startswith("http://127.0.0.1:"))
        and ((.fingerprint == null) or ((.fingerprint|type) == "string" and (.fingerprint|test("^[0-9a-f]{64}$"))))
        and (.status as $status | (["installed","pending-add","pending-update"] | index($status)) != null)
        and (if .status == "pending-add" then .fingerprint == null else (.fingerprint|type) == "string" end))) | .servers' "$state" 2>/dev/null)" \
      || die "invalid managed Codex MCP state: $state"
  fi
  desired="$(printf '%s' "$desired" | jq -ce 'if (map(.name)|length) != (map(.name)|unique|length) then error("duplicate names") else sort_by(.name) end')" \
    || die "invalid desired managed Codex MCP state"
  legacy="$(printf '%s' "$legacy" | jq -ce 'if (map(.name)|length) != (map(.name)|unique|length) then error("duplicate names") else sort_by(.name) end')" \
    || die "invalid legacy managed Codex MCP state"
  names="$("$codex_command" mcp list --json | jq -ce 'select(type == "array") | map(.name)')" \
    || die "failed to inspect Codex MCP configuration"

  # Conservative migration: adopt only an exact, plain entry described by the
  # previous host registry. Ambiguous legacy entries remain user-owned.
  while IFS= read -r entry; do
    [ -n "$entry" ] || continue
    name="$(printf '%s' "$entry" | jq -r .name)"; url="$(printf '%s' "$entry" | jq -r .url)"
    printf '%s' "$owned" | jq -e --arg name "$name" 'any(.[]; .name == $name)' >/dev/null && continue
    printf '%s' "$names" | jq -e --arg name "$name" 'index($name) != null' >/dev/null || continue
    normalized="$(codex_mcp_get_normalized "$codex_command" "$name")" || die "failed to inspect Codex MCP server: $name"
    if codex_mcp_is_plain_managed_entry "$normalized" "$url"; then
      fingerprint="$(codex_mcp_fingerprint "$normalized")"
      record="$(jq -cn --arg name "$name" --arg url "$url" --arg fingerprint "$fingerprint" '{name:$name,url:$url,fingerprint:$fingerprint,status:"installed"}')"
      owned="$(printf '%s' "$owned" | jq -c --argjson record "$record" '. + [$record]')"
      codex_write_managed_mcp_state "$state" "$owned"
    fi
  done < <(printf '%s' "$legacy" | jq -c '.[]')

  # Remove no-longer-desired entries only while their complete configuration
  # still matches the snapshot agentctl installed.
  while IFS= read -r record; do
    [ -n "$record" ] || continue
    name="$(printf '%s' "$record" | jq -r .name)"
    printf '%s' "$desired" | jq -e --arg name "$name" 'any(.[]; .name == $name)' >/dev/null && continue
    if ! printf '%s' "$names" | jq -e --arg name "$name" 'index($name) != null' >/dev/null; then
      owned="$(printf '%s' "$owned" | jq -c --arg name "$name" 'map(select(.name != $name))')"
      codex_write_managed_mcp_state "$state" "$owned"
      continue
    fi
    normalized="$(codex_mcp_get_normalized "$codex_command" "$name")" || die "failed to inspect Codex MCP server: $name"
    fingerprint="$(codex_mcp_fingerprint "$normalized")"
    status="$(printf '%s' "$record" | jq -r '.status // "installed"')"
    recorded_fingerprint="$(printf '%s' "$record" | jq -r '.fingerprint // empty')"
    if [ "$status" = installed ] && [ "$fingerprint" = "$recorded_fingerprint" ]; then
      :
    elif [ "$status" = pending-update ] && { [ "$fingerprint" = "$recorded_fingerprint" ] || codex_mcp_is_plain_managed_entry "$normalized" "$(printf '%s' "$record" | jq -r .url)"; }; then
      :
    elif [ "$status" = pending-add ] && codex_mcp_is_plain_managed_entry "$normalized" "$(printf '%s' "$record" | jq -r .url)"; then
      :
    else
      printf 'Warning: preserving user-modified Codex MCP server: %s\n' "$name" >&2; failed=1; continue
    fi
    "$codex_command" mcp remove "$name" >/dev/null || { printf 'Warning: failed to remove managed Codex MCP server: %s\n' "$name" >&2; failed=1; continue; }
    owned="$(printf '%s' "$owned" | jq -c --arg name "$name" 'map(select(.name != $name))')"
    names="$(printf '%s' "$names" | jq -c --arg name "$name" 'map(select(. != $name))')"
    codex_write_managed_mcp_state "$state" "$owned"
  done < <(printf '%s' "$owned" | jq -c '.[]')

  # Add or update desired entries. A pending record is written before mutation
  # so an interrupted remove/add sequence can be retried safely.
  while IFS= read -r entry; do
    [ -n "$entry" ] || continue
    name="$(printf '%s' "$entry" | jq -r .name)"; url="$(printf '%s' "$entry" | jq -r .url)"
    record="$(printf '%s' "$owned" | jq -c --arg name "$name" '.[] | select(.name == $name)' | head -n 1)"
    if [ -n "$record" ]; then
      status="$(printf '%s' "$record" | jq -r '.status // "installed"')"
      if printf '%s' "$names" | jq -e --arg name "$name" 'index($name) != null' >/dev/null; then
        normalized="$(codex_mcp_get_normalized "$codex_command" "$name")" || die "failed to inspect Codex MCP server: $name"
        fingerprint="$(codex_mcp_fingerprint "$normalized")"
        recorded_fingerprint="$(printf '%s' "$record" | jq -r '.fingerprint // empty')"
        case "$status" in
          installed)
            if [ "$fingerprint" != "$recorded_fingerprint" ]; then
              printf 'Warning: preserving user-modified Codex MCP server: %s\n' "$name" >&2; failed=1; continue
            fi
            if [ "$url" = "$(printf '%s' "$record" | jq -r .url)" ]; then continue; fi
            record="$(printf '%s' "$record" | jq -c --arg url "$url" '.url=$url | .status="pending-update"')"
            owned="$(printf '%s' "$owned" | jq -c --arg name "$name" --argjson record "$record" 'map(if .name == $name then $record else . end)')"
            codex_write_managed_mcp_state "$state" "$owned"
            ;;
          pending-update)
            if codex_mcp_is_plain_managed_entry "$normalized" "$url"; then
              record="$(jq -cn --arg name "$name" --arg url "$url" --arg fingerprint "$fingerprint" '{name:$name,url:$url,fingerprint:$fingerprint,status:"installed"}')"
              owned="$(printf '%s' "$owned" | jq -c --arg name "$name" --argjson record "$record" 'map(if .name == $name then $record else . end)')"
              codex_write_managed_mcp_state "$state" "$owned"
              continue
            fi
            if [ "$fingerprint" != "$recorded_fingerprint" ]; then
              printf 'Warning: preserving conflicting Codex MCP server during managed update: %s\n' "$name" >&2; failed=1; continue
            fi
            record="$(printf '%s' "$record" | jq -c --arg url "$url" '.url=$url')"
            owned="$(printf '%s' "$owned" | jq -c --arg name "$name" --argjson record "$record" 'map(if .name == $name then $record else . end)')"
            codex_write_managed_mcp_state "$state" "$owned"
            ;;
          pending-add)
            if codex_mcp_is_plain_managed_entry "$normalized" "$url"; then
              record="$(jq -cn --arg name "$name" --arg url "$url" --arg fingerprint "$fingerprint" '{name:$name,url:$url,fingerprint:$fingerprint,status:"installed"}')"
              owned="$(printf '%s' "$owned" | jq -c --arg name "$name" --argjson record "$record" 'map(if .name == $name then $record else . end)')"
              codex_write_managed_mcp_state "$state" "$owned"
              continue
            fi
            printf 'Warning: preserving conflicting Codex MCP server during managed add: %s\n' "$name" >&2; failed=1; continue
            ;;
          *) die "invalid managed Codex MCP state status for $name: $status" ;;
        esac
        "$codex_command" mcp remove "$name" >/dev/null \
          || { printf 'Warning: failed to prepare managed Codex MCP update: %s\n' "$name" >&2; failed=1; continue; }
        names="$(printf '%s' "$names" | jq -c --arg name "$name" 'map(select(. != $name))')"
      elif [ "$status" = installed ]; then
        printf 'Warning: preserving user-removed Codex MCP server: %s\n' "$name" >&2; failed=1; continue
      else
        record="$(printf '%s' "$record" | jq -c --arg url "$url" '.url=$url')"
        owned="$(printf '%s' "$owned" | jq -c --arg name "$name" --argjson record "$record" 'map(if .name == $name then $record else . end)')"
      fi
    else
      if printf '%s' "$names" | jq -e --arg name "$name" 'index($name) != null' >/dev/null; then
        printf 'Warning: preserving existing unowned Codex MCP server: %s\n' "$name" >&2; failed=1; continue
      fi
      record="$(jq -cn --arg name "$name" --arg url "$url" '{name:$name,url:$url,fingerprint:null,status:"pending-add"}')"
      owned="$(printf '%s' "$owned" | jq -c --argjson record "$record" '. + [$record]')"
    fi
    codex_write_managed_mcp_state "$state" "$owned"
    "$codex_command" mcp add "$name" --url "$url" >/dev/null \
      || { printf 'Warning: failed to add managed Codex MCP server: %s\n' "$name" >&2; failed=1; continue; }
    normalized="$(codex_mcp_get_normalized "$codex_command" "$name")" || die "failed to verify managed Codex MCP server: $name"
    codex_mcp_is_plain_managed_entry "$normalized" "$url" \
      || die "Codex created an unexpected MCP configuration for managed server: $name"
    fingerprint="$(codex_mcp_fingerprint "$normalized")"
    record="$(jq -cn --arg name "$name" --arg url "$url" --arg fingerprint "$fingerprint" '{name:$name,url:$url,fingerprint:$fingerprint,status:"installed"}')"
    owned="$(printf '%s' "$owned" | jq -c --arg name "$name" --argjson record "$record" 'map(if .name == $name then $record else . end)')"
    names="$(printf '%s' "$names" | jq -c --arg name "$name" '. + [$name] | unique')"
    codex_write_managed_mcp_state "$state" "$owned"
  done < <(printf '%s' "$desired" | jq -c '.[]')

  [ "$failed" -eq 0 ]
}

agent_runtime_reset_config() {
  local runtime="$1"
  local config_dir="$2"
  local codex_dir=""
  local profile_config=""
  local state_file=""

  [ "$runtime" = "codex" ] || die "unsupported runtime adapter: $runtime"
  codex_dir="$(codex_home_dir)"
  codex_ensure_home_dir
  printf 'Warning: resetting Codex configuration will replace ~/.codex/config.toml, default ~/.codex/*.config.toml profiles, ~/.codex/local_models.json, ~/.codex/AGENTS.md, and may remove custom profiles, MCP servers, providers, local model metadata, and runtime preference.\n' >&2
  codex_warn_mcp_config_reset "$codex_dir/config.toml"
  cp "$config_dir/config.toml" "$codex_dir/config.toml"
  for profile_config in "$config_dir"/*.config.toml; do
    [ -e "$profile_config" ] || continue
    cp "$profile_config" "$codex_dir/"
  done
  if [ -f "$config_dir/local_models.json" ]; then
    cp "$config_dir/local_models.json" "$codex_dir/local_models.json"
  else
    rm -f "$codex_dir/local_models.json"
  fi
  ln -sf /etc/agentctl/image.md "$codex_dir/AGENTS.md"
  state_file="$(codex_managed_mcp_state_file)"
  [ ! -L "$state_file" ] || die "unsafe managed Codex MCP state symlink: $state_file"
  rm -f "$state_file"
  rm -f "$USER_RUNTIME_FILE"
}

agent_runtime_state_paths() {
  local runtime="$1"
  local codex_dir=""
  local paths_file=""
  local path=""

  [ "$runtime" = "codex" ] || die "unsupported runtime adapter: $runtime"
  codex_dir="$(codex_home_dir)"
  [ -e "$codex_dir" ] || return 0
  paths_file="$(mktemp)"
  if ! (
    cd "$codex_dir" && \
      find . -mindepth 1 -maxdepth 1 ! -name packages -exec basename {} \;
  ) >"$paths_file"; then
    rm -f "$paths_file"
    return 1
  fi
  while IFS= read -r path; do
    [ -n "$path" ] || continue
    printf '%s\n' ".codex/$path"
  done <"$paths_file"
  rm -f "$paths_file"
  return 0
}

codex_auth_payload_valid() {
  jq -e '
    type == "object" and (
      ((.refresh_token? // "") | type == "string" and length > 0) or
      ((.tokens.refresh_token? // "") | type == "string" and length > 0)
    )
  ' >/dev/null 2>&1
}

agent_runtime_auth_read() {
  local runtime="$1"
  local key="$2"
  local auth_file=""

  [ "$runtime" = "codex" ] || die "unsupported runtime adapter: $runtime"
  [ "$key" = "json_refresh_token" ] || die "unsupported auth format: $key"
  auth_file="$(codex_auth_file)"
  [ -f "$auth_file" ] || exit 1
  codex_auth_payload_valid <"$auth_file" || die "invalid auth state: $auth_file"
  cat "$auth_file"
}

agent_runtime_auth_write() {
  local runtime="$1"
  local key="$2"
  local value="${3:-}"
  local auth_file=""

  [ "$runtime" = "codex" ] || die "unsupported runtime adapter: $runtime"
  [ "$key" = "json_refresh_token" ] || die "unsupported auth format: $key"
  codex_ensure_home_dir
  auth_file="$(codex_auth_file)"
  if [ -z "$value" ] && [ ! -t 0 ]; then
    value="$(cat)"
  fi
  [ -n "$value" ] || die "empty auth payload for codex"
  printf '%s' "$value" | codex_auth_payload_valid || die "invalid auth payload for codex"
  printf '%s' "$value" >"$auth_file"
}

agent_runtime_auth_login() {
  local runtime="$1"
  local codex_command=""

  [ "$runtime" = "codex" ] || die "unsupported runtime adapter: $runtime"
  codex_command="$(runtime_command_path "$runtime")" || die "runtime not installed: $runtime (run: agent.sh runtime install $runtime)"
  CODEX_HOME="$(codex_home_dir)" exec "$codex_command" login --device-auth
}
