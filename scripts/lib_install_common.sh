#!/usr/bin/env bash
# Shared Bash 3.2-compatible helpers for AgentBar repo-local macOS scripts.
# Standalone release scripts (packaging/install_release.sh and
# scripts/uninstall_touchbar_helper.sh) must NOT source this file.

AGENTBAR_LABEL="com.local.codex-touchbar-helper"
AGENTBAR_APP_NAME="CodexTouchBarHelper.app"
AGENTBAR_EXECUTABLE_NAME="CodexTouchBarHelper"
AGENTBAR_MIN_MACOS_MAJOR=12

# System tool paths (overridable via AGENTBAR_* env vars for testing).
UNAME_BIN="${AGENTBAR_UNAME:-uname}"
SW_VERS_BIN="${AGENTBAR_SW_VERS:-/usr/bin/sw_vers}"
SYSCTL_BIN="${AGENTBAR_SYSCTL:-/usr/sbin/sysctl}"
XCODE_SELECT_BIN="${AGENTBAR_XCODE_SELECT:-/usr/bin/xcode-select}"
XCRUN_BIN="${AGENTBAR_XCRUN:-/usr/bin/xcrun}"
SWIFT_BIN="${AGENTBAR_SWIFT:-swift}"
SWIFTC_BIN="${AGENTBAR_SWIFTC:-swiftc}"
LIPO_BIN="${AGENTBAR_LIPO:-/usr/bin/lipo}"
CODESIGN_BIN="${AGENTBAR_CODESIGN:-/usr/bin/codesign}"
XATTR_BIN="${AGENTBAR_XATTR:-/usr/bin/xattr}"
PLUTIL_BIN="${AGENTBAR_PLUTIL:-/usr/bin/plutil}"
DITTO_BIN="${AGENTBAR_DITTO:-/usr/bin/ditto}"
LAUNCHCTL_BIN="${AGENTBAR_LAUNCHCTL:-/bin/launchctl}"
PGREP_BIN="${AGENTBAR_PGREP:-/usr/bin/pgrep}"
PKILL_BIN="${AGENTBAR_PKILL:-/usr/bin/pkill}"
OPEN_BIN="${AGENTBAR_OPEN:-/usr/bin/open}"
SLEEP_BIN="${AGENTBAR_SLEEP:-/bin/sleep}"
STAT_BIN="${AGENTBAR_STAT:-stat}"
ZIP_BIN="${AGENTBAR_ZIP:-/usr/bin/zip}"
SHASUM_BIN="${AGENTBAR_SHASUM:-/usr/bin/shasum}"
CLT_DIR="${AGENTBAR_CLT_DIR:-/Library/Developer/CommandLineTools}"

agentbar_has_command() {
  local tool="$1"
  if [[ -z "${tool}" ]]; then
    return 1
  fi
  if [[ "${tool}" == */* ]]; then
    [[ -x "${tool}" ]]
  else
    command -v "${tool}" >/dev/null 2>&1
  fi
}

agentbar_normalize_app_dir() {
  local raw="$1"
  if [[ -z "${raw}" ]]; then
    raw="${HOME}/Applications/${AGENTBAR_APP_NAME}"
  fi

  case "${raw}" in
    "~")
      raw="${HOME}"
      ;;
    "~/"*)
      raw="${HOME}/${raw#\~/}"
      ;;
  esac

  case "${raw}" in
    /*) ;;
    *) raw="${PWD}/${raw}" ;;
  esac

  # Trim trailing slashes while keeping root "/".
  while [[ "${raw}" != "/" && "${raw}" == */ ]]; do
    raw="${raw%/}"
  done

  # Collapse any "/./" segments cleanly without touching symlink targets.
  while [[ "${raw}" == *"/./"* ]]; do
    raw="${raw%%/./*}/${raw#*/./}"
  done
  if [[ "${raw}" == */. ]]; then
    raw="${raw%/.}"
    if [[ -z "${raw}" ]]; then
      raw="/"
    fi
  fi

  if [[ "${raw}" != *.app ]]; then
    if [[ "${raw}" == "/" ]]; then
      echo "Refusing unsafe app directory: ${raw}" >&2
      return 1
    fi
    raw="${raw}/${AGENTBAR_APP_NAME}"
  fi

  agentbar_validate_safe_app_dir "${raw}" || return 1
  printf '%s\n' "${raw}"
}

agentbar_validate_safe_app_dir() {
  local path="$1"
  local home_trimmed="${HOME}"
  while [[ "${home_trimmed}" != "/" && "${home_trimmed}" == */ ]]; do
    home_trimmed="${home_trimmed%/}"
  done

  if [[ -z "${path}" || "${path}" != *.app ]]; then
    echo "Refusing unsafe app directory (must end in .app): ${path}" >&2
    return 1
  fi
  if [[ "${path}" == "/" || "${path}" == "${home_trimmed}" || "${path}" == "/Applications" || "${path}" == "${home_trimmed}/Applications" ]]; then
    echo "Refusing unsafe app directory: ${path}" >&2
    return 1
  fi
  case "${path}" in
    *..*)
      # Allow harmless filenames containing ".." only if not a path traversal segment.
      case "/${path}/" in
        */../*)
          echo "Refusing app directory containing parent traversal (..): ${path}" >&2
          return 1
          ;;
      esac
      ;;
  esac
  if [[ "${path}" == ".app" || "${path}" == "/.app" ]]; then
    echo "Refusing unsafe app directory: ${path}" >&2
    return 1
  fi
  return 0
}

agentbar_xml_escape() {
  local value="$1"
  value="${value//&/&amp;}"
  value="${value//</&lt;}"
  value="${value//>/&gt;}"
  value="${value//\"/&quot;}"
  value="${value//\'/&apos;}"
  printf '%s' "${value}"
}

agentbar_ere_escape() {
  printf '%s' "$1" | sed -e 's/[][\\.^$*+?(){}|]/\\&/g'
}

agentbar_require_macos() {
  local os_name
  os_name="$("${UNAME_BIN}" -s 2>/dev/null || echo unknown)"
  if [[ "${os_name}" != "Darwin" ]]; then
    echo "AgentBar requires macOS (detected OS: ${os_name})." >&2
    exit 4
  fi

  if ! agentbar_has_command "${SW_VERS_BIN}"; then
    echo "Could not verify macOS version: ${SW_VERS_BIN} not found." >&2
    exit 4
  fi

  local os_version major
  os_version="$("${SW_VERS_BIN}" -productVersion 2>/dev/null || true)"
  major="${os_version%%.*}"
  case "${major}" in
    ""|*[!0-9]*)
      echo "Could not parse macOS version: '${os_version}'." >&2
      exit 4
      ;;
  esac

  if [[ "${major}" -lt "${AGENTBAR_MIN_MACOS_MAJOR}" ]]; then
    echo "AgentBar requires macOS ${AGENTBAR_MIN_MACOS_MAJOR}.0 or later (detected: ${os_version})." >&2
    exit 4
  fi
}

agentbar_resolve_host_arch() {
  local machine arm64_cap
  machine="$("${UNAME_BIN}" -m 2>/dev/null || echo unknown)"
  if [[ "${machine}" == "arm64" ]]; then
    printf 'arm64\n'
    return 0
  fi
  if [[ "${machine}" == "x86_64" ]] && agentbar_has_command "${SYSCTL_BIN}"; then
    arm64_cap="$("${SYSCTL_BIN}" -n hw.optional.arm64 2>/dev/null || echo 0)"
    if [[ "${arm64_cap}" == "1" ]]; then
      printf 'arm64\n'
      return 0
    fi
  fi
  printf '%s\n' "${machine}"
}

agentbar_normalize_arch() {
  local raw="${1:-}"
  case "${raw}" in
    ""|native|auto)
      agentbar_resolve_host_arch
      ;;
    arm64|aarch64)
      printf 'arm64\n'
      ;;
    x86_64|amd64|intel)
      printf 'x86_64\n'
      ;;
    universal|all)
      printf 'universal\n'
      ;;
    *)
      echo "Unsupported architecture '${raw}'. Use one of: native, arm64, x86_64, universal." >&2
      return 1
      ;;
  esac
}

agentbar_build_jobs() {
  local jobs="${AGENTBAR_BUILD_JOBS:-}"
  case "${jobs}" in
    ""|*[!0-9]*|0)
      jobs=""
      ;;
  esac
  if [[ -n "${jobs}" ]]; then
    printf '%s\n' "${jobs}"
    return 0
  fi
  if agentbar_has_command "${SYSCTL_BIN}"; then
    jobs="$("${SYSCTL_BIN}" -n hw.ncpu 2>/dev/null || true)"
    case "${jobs}" in
      ""|*[!0-9]*|0)
        jobs=""
        ;;
    esac
  fi
  if [[ -n "${jobs}" ]]; then
    printf '%s\n' "${jobs}"
  else
    printf '4\n'
  fi
}

agentbar_require_swift_toolchain() {
  local selected_dev_dir=""
  if agentbar_has_command "${XCODE_SELECT_BIN}"; then
    if ! selected_dev_dir="$("${XCODE_SELECT_BIN}" -p 2>/dev/null)"; then
      echo "Xcode Command Line Tools are not installed or configured." >&2
      echo "Install them with: xcode-select --install" >&2
      exit 3
    fi
    if [[ "${selected_dev_dir}" == "${CLT_DIR}" \
      && -f "${selected_dev_dir}/usr/include/swift/module.modulemap" \
      && -f "${selected_dev_dir}/usr/include/swift/bridging.modulemap" ]]; then
      echo "Detected conflicting Xcode Command Line Tools Swift module maps (stale module.modulemap alongside bridging.modulemap)." >&2
      echo "This Xcode CLT 16.x upgrade leftover causes: error: redefinition of module 'SwiftBridging'." >&2
      echo "Fix with:" >&2
      echo "  sudo rm /Library/Developer/CommandLineTools/usr/include/swift/module.modulemap" >&2
      echo "  rm -rf \"\${TMPDIR:-/tmp}/codex-touchbar-clang-cache\"" >&2
      exit 3
    fi
  fi

  if ! agentbar_has_command "${SWIFT_BIN}"; then
    echo "Swift compiler ('${SWIFT_BIN}') is required. Install Xcode Command Line Tools with: xcode-select --install" >&2
    exit 3
  fi

  if ! agentbar_has_command "${SWIFTC_BIN}"; then
    echo "swiftc ('${SWIFTC_BIN}') is required. Install Xcode Command Line Tools with: xcode-select --install" >&2
    exit 3
  fi

  if ! agentbar_has_command "${XCRUN_BIN}" || ! "${XCRUN_BIN}" --sdk macosx --show-sdk-path >/dev/null 2>&1; then
    echo "macOS SDK is unavailable via '${XCRUN_BIN}'. Run: xcode-select --install (or select Xcode with sudo xcode-select -s /Applications/Xcode.app)." >&2
    exit 3
  fi
}

agentbar_check_writable_parent() {
  local target="$1"
  local dir
  dir="$(dirname "${target}")"
  while [[ ! -e "${dir}" && "${dir}" != "/" ]]; do
    dir="$(dirname "${dir}")"
  done
  if [[ ! -d "${dir}" || ! -w "${dir}" ]]; then
    echo "Install destination parent is not writable: ${dir}" >&2
    echo "Try a user-writable location instead of sudo, e.g.: --app-dir ~/Applications/${AGENTBAR_APP_NAME}" >&2
    exit 5
  fi
}

agentbar_file_size() {
  local file="$1"
  local size=""
  if size="$("${STAT_BIN}" -f%z "${file}" 2>/dev/null)"; then
    printf '%s\n' "${size}"
    return 0
  fi
  if size="$("${STAT_BIN}" -c%s "${file}" 2>/dev/null)"; then
    printf '%s\n' "${size}"
    return 0
  fi
  wc -c < "${file}" | tr -d '[:space:]'
}

agentbar_rotate_logs() {
  local cache_dir="$1"
  local max_bytes=2097152
  local log_file size
  for log_file in "${cache_dir}/helper.out.log" "${cache_dir}/helper.err.log"; do
    if [[ -f "${log_file}" ]]; then
      size="$(agentbar_file_size "${log_file}")"
      case "${size}" in
        ""|*[!0-9]*) continue ;;
      esac
      if [[ "${size}" -gt "${max_bytes}" ]]; then
        mv "${log_file}" "${log_file}.old"
      fi
    fi
  done
}

agentbar_sign_app_bundle() {
  local app_dir="$1"
  local sign_identity="${2:--}"

  if agentbar_has_command "${XATTR_BIN}"; then
    "${XATTR_BIN}" -cr "${app_dir}" >/dev/null 2>&1 || true
  fi

  if [[ "${sign_identity}" == "none" ]]; then
    echo "Warning: skipping code signing (--no-sign). macOS Gatekeeper or Accessibility may block the helper." >&2
    return 0
  fi

  if ! agentbar_has_command "${CODESIGN_BIN}"; then
    echo "codesign tool not found at ${CODESIGN_BIN}. Cannot sign ${app_dir}." >&2
    return 1
  fi

  "${CODESIGN_BIN}" --force --deep --sign "${sign_identity}" "${app_dir}"
  "${CODESIGN_BIN}" --verify --deep --strict "${app_dir}"
}

agentbar_atomic_replace_app() {
  local staged_app="$1"
  local target_app="$2"

  agentbar_validate_safe_app_dir "${target_app}" || return 1

  local parent_dir new_app bak_app
  parent_dir="$(dirname "${target_app}")"
  mkdir -p "${parent_dir}"

  new_app="${target_app}.new.$$"
  bak_app="${target_app}.bak.$$"
  rm -rf "${new_app}" "${bak_app}"

  if agentbar_has_command "${DITTO_BIN}"; then
    "${DITTO_BIN}" "${staged_app}" "${new_app}"
  else
    cp -R "${staged_app}" "${new_app}"
  fi

  if [[ -e "${target_app}" ]]; then
    if ! mv "${target_app}" "${bak_app}"; then
      rm -rf "${new_app}"
      echo "Failed to stage previous app bundle aside: ${target_app}" >&2
      return 1
    fi
  fi

  if ! mv "${new_app}" "${target_app}"; then
    if [[ -e "${bak_app}" ]]; then
      mv "${bak_app}" "${target_app}" >/dev/null 2>&1 || true
    fi
    rm -rf "${new_app}"
    echo "Failed to install app bundle into: ${target_app}" >&2
    return 1
  fi

  rm -rf "${bak_app}"
  return 0
}

agentbar_read_plist_executable() {
  local plist_path="$1"
  if [[ ! -f "${plist_path}" ]]; then
    return 0
  fi
  if ! agentbar_has_command "${PLUTIL_BIN}"; then
    return 0
  fi
  "${PLUTIL_BIN}" -extract ProgramArguments.0 raw "${plist_path}" 2>/dev/null || true
}

agentbar_app_dir_from_executable() {
  local exec_path="$1"
  local suffix="/Contents/MacOS/${AGENTBAR_EXECUTABLE_NAME}"
  if [[ "${exec_path}" == *"${suffix}" ]]; then
    printf '%s\n' "${exec_path%"${suffix}"}"
    return 0
  fi
  return 1
}

agentbar_write_launch_agent_plist() {
  local plist_path="$1"
  local executable_path="$2"
  local cache_dir="$3"
  local path_env="/opt/homebrew/bin:/usr/local/bin:${HOME}/.local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

  local esc_label esc_exec esc_out esc_err esc_path
  esc_label="$(agentbar_xml_escape "${AGENTBAR_LABEL}")"
  esc_exec="$(agentbar_xml_escape "${executable_path}")"
  esc_out="$(agentbar_xml_escape "${cache_dir}/helper.out.log")"
  esc_err="$(agentbar_xml_escape "${cache_dir}/helper.err.log")"
  esc_path="$(agentbar_xml_escape "${path_env}")"

  local tmp_plist="${plist_path}.tmp.$$"
  cat > "${tmp_plist}" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>${esc_label}</string>
  <key>ProgramArguments</key>
  <array>
    <string>${esc_exec}</string>
  </array>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <true/>
  <key>StandardOutPath</key>
  <string>${esc_out}</string>
  <key>StandardErrorPath</key>
  <string>${esc_err}</string>
  <key>EnvironmentVariables</key>
  <dict>
    <key>CODEX_TOUCHBAR_TARGET_APPS</key>
    <string>Codex,ChatGPT,com.openai.codex</string>
    <key>PATH</key>
    <string>${esc_path}</string>
  </dict>
</dict>
</plist>
PLIST

  if agentbar_has_command "${PLUTIL_BIN}"; then
    if ! "${PLUTIL_BIN}" -lint "${tmp_plist}" >/dev/null 2>&1; then
      echo "Generated LaunchAgent plist failed validation: ${plist_path}" >&2
      rm -f "${tmp_plist}"
      return 1
    fi
  fi

  mv "${tmp_plist}" "${plist_path}"
}

agentbar_binary_archs() {
  local binary_path="$1"
  if [[ ! -f "${binary_path}" ]]; then
    echo "missing"
    return 0
  fi
  if agentbar_has_command "${LIPO_BIN}"; then
    local archs
    archs="$("${LIPO_BIN}" -archs "${binary_path}" 2>/dev/null || true)"
    if [[ -n "${archs}" ]]; then
      printf '%s\n' "${archs}"
      return 0
    fi
  fi
  echo "unknown"
}

agentbar_bundle_version() {
  local app_dir="$1"
  local plist="${app_dir}/Contents/Info.plist"
  if [[ ! -f "${plist}" ]] || ! agentbar_has_command "${PLUTIL_BIN}"; then
    echo "unknown"
    return 0
  fi
  local short_ver build_ver
  short_ver="$("${PLUTIL_BIN}" -extract CFBundleShortVersionString raw "${plist}" 2>/dev/null || true)"
  build_ver="$("${PLUTIL_BIN}" -extract CFBundleVersion raw "${plist}" 2>/dev/null || true)"
  if [[ -n "${short_ver}" && -n "${build_ver}" ]]; then
    printf '%s (%s)\n' "${short_ver}" "${build_ver}"
  elif [[ -n "${short_ver}" ]]; then
    printf '%s\n' "${short_ver}"
  else
    echo "unknown"
  fi
}

agentbar_arch_compatible_with_host() {
  local binary_archs="$1"
  local host_arch="$2"
  local padded=" ${binary_archs} "

  if [[ "${host_arch}" == "arm64" ]]; then
    if [[ "${padded}" == *" arm64 "* ]]; then
      return 0
    fi
    if [[ "${padded}" == *" x86_64 "* ]]; then
      return 2
    fi
    return 1
  fi

  if [[ "${host_arch}" == "x86_64" ]]; then
    if [[ "${padded}" == *" x86_64 "* ]]; then
      return 0
    fi
    return 1
  fi

  if [[ "${padded}" == *" ${host_arch} "* ]]; then
    return 0
  fi
  return 1
}

agentbar_normalize_touchbar_mode() {
  local raw="${1:-}"
  case "${raw}" in
    auto)
      printf 'auto\n'
      ;;
    hold-option|holdOption)
      printf 'holdOption\n'
      ;;
    *)
      echo "Unsupported Touch Bar mode '${raw}'. Use 'auto' or 'hold-option'." >&2
      return 1
      ;;
  esac
}

agentbar_set_touchbar_display_mode() {
  local config_file="$1"
  local raw_mode="$2"
  local mode
  mode="$(agentbar_normalize_touchbar_mode "${raw_mode}")" || return 1

  local config_dir tmp_file
  config_dir="$(dirname "${config_file}")"
  mkdir -p "${config_dir}"

  if [[ ! -e "${config_file}" ]]; then
    tmp_file="${config_file}.tmp.$$"
    printf '{\n  "touchBarDisplayMode": "%s"\n}\n' "${mode}" > "${tmp_file}"
    mv "${tmp_file}" "${config_file}"
    return 0
  fi

  if ! command -v python3 >/dev/null 2>&1; then
    echo "python3 is required to safely update existing config file: ${config_file}" >&2
    return 1
  fi

  python3 - "${config_file}" "${mode}" <<'PY'
import json
import os
import sys
import tempfile

path, mode = sys.argv[1], sys.argv[2]
try:
    with open(path, "r", encoding="utf-8") as f:
        data = json.load(f)
except Exception as exc:
    sys.stderr.write(f"Refusing to overwrite invalid JSON config {path}: {exc}\n")
    sys.exit(1)

if not isinstance(data, dict):
    sys.stderr.write(f"Refusing to overwrite non-object JSON config {path}\n")
    sys.exit(1)

data["touchBarDisplayMode"] = mode
parent = os.path.dirname(os.path.abspath(path))
fd, tmp_path = tempfile.mkstemp(prefix=".config-", suffix=".tmp", dir=parent)
try:
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        json.dump(data, f, indent=2, ensure_ascii=False)
        f.write("\n")
    os.replace(tmp_path, path)
except Exception:
    try:
        os.unlink(tmp_path)
    except OSError:
        pass
    raise
PY
}

