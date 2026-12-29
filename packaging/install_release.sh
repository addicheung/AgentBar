#!/usr/bin/env bash
set -euo pipefail

# Standalone script: copied directly into Release zips by package_release.sh.
# Do NOT source scripts/lib_install_common.sh here.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AGENTBAR_LABEL="com.local.codex-touchbar-helper"
AGENTBAR_APP_NAME="CodexTouchBarHelper.app"
AGENTBAR_EXECUTABLE_NAME="CodexTouchBarHelper"
AGENTBAR_MIN_MACOS_MAJOR=12

UNAME_BIN="${AGENTBAR_UNAME:-uname}"
SW_VERS_BIN="${AGENTBAR_SW_VERS:-/usr/bin/sw_vers}"
SYSCTL_BIN="${AGENTBAR_SYSCTL:-/usr/sbin/sysctl}"
LIPO_BIN="${AGENTBAR_LIPO:-/usr/bin/lipo}"
CODESIGN_BIN="${AGENTBAR_CODESIGN:-/usr/bin/codesign}"
PLUTIL_BIN="${AGENTBAR_PLUTIL:-/usr/bin/plutil}"
DITTO_BIN="${AGENTBAR_DITTO:-/usr/bin/ditto}"
LAUNCHCTL_BIN="${AGENTBAR_LAUNCHCTL:-/bin/launchctl}"
PGREP_BIN="${AGENTBAR_PGREP:-/usr/bin/pgrep}"
PKILL_BIN="${AGENTBAR_PKILL:-/usr/bin/pkill}"
SLEEP_BIN="${AGENTBAR_SLEEP:-/bin/sleep}"
STAT_BIN="${AGENTBAR_STAT:-stat}"

SOURCE_APP="${SCRIPT_DIR}/${AGENTBAR_APP_NAME}"
RAW_APP_DIR="${APP_DIR:-${HOME}/Applications/${AGENTBAR_APP_NAME}}"
INSTALL_LAUNCH_AGENT=1
START_HELPER=1

usage() {
  cat <<USAGE
Usage: $(basename "$0") [options]

Install prebuilt AgentBar (${AGENTBAR_APP_NAME}) from this release directory.

Options:
  --app-dir <path>     Destination .app path or parent directory
                       (default: ~/Applications/${AGENTBAR_APP_NAME})
  --no-launch-agent    Install .app bundle only; do not register LaunchAgent
  --no-start           Register LaunchAgent (unless --no-launch-agent) without starting now
  -h, --help           Show this help message
USAGE
}

require_value() {
  if [[ $# -lt 2 || -z "$2" ]]; then
    echo "Option $1 requires a value." >&2
    exit 1
  fi
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --app-dir)
      require_value "$@"
      RAW_APP_DIR="$2"
      shift 2
      ;;
    --app-dir=*)
      RAW_APP_DIR="${1#*=}"
      shift
      ;;
    --no-launch-agent)
      INSTALL_LAUNCH_AGENT=0
      START_HELPER=0
      shift
      ;;
    --no-start)
      START_HELPER=0
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

has_command() {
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

xml_escape() {
  local value="$1"
  value="${value//&/&amp;}"
  value="${value//</&lt;}"
  value="${value//>/&gt;}"
  value="${value//\"/&quot;}"
  value="${value//\'/&apos;}"
  printf '%s' "${value}"
}

ere_escape() {
  printf '%s' "$1" | sed -e 's/[][\\.^$*+?(){}|]/\\&/g'
}

normalize_and_validate_app_dir() {
  local raw="$1"
  local home_trimmed="${HOME}"
  while [[ "${home_trimmed}" != "/" && "${home_trimmed}" == */ ]]; do
    home_trimmed="${home_trimmed%/}"
  done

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

  while [[ "${raw}" != "/" && "${raw}" == */ ]]; do
    raw="${raw%/}"
  done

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

  if [[ -z "${raw}" || "${raw}" != *.app || "${raw}" == ".app" || "${raw}" == "/.app" ]]; then
    echo "Refusing unsafe app directory: ${raw}" >&2
    return 1
  fi
  if [[ "${raw}" == "/" || "${raw}" == "${home_trimmed}" || "${raw}" == "/Applications" || "${raw}" == "${home_trimmed}/Applications" ]]; then
    echo "Refusing unsafe app directory: ${raw}" >&2
    return 1
  fi
  case "/${raw}/" in
    */../*)
      echo "Refusing app directory containing parent traversal (..): ${raw}" >&2
      return 1
      ;;
  esac

  printf '%s\n' "${raw}"
}

require_macos() {
  local os_name os_version major
  os_name="$("${UNAME_BIN}" -s 2>/dev/null || echo unknown)"
  if [[ "${os_name}" != "Darwin" ]]; then
    echo "AgentBar requires macOS (detected OS: ${os_name})." >&2
    exit 4
  fi
  if ! has_command "${SW_VERS_BIN}"; then
    echo "Could not verify macOS version: ${SW_VERS_BIN} not found." >&2
    exit 4
  fi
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

resolve_host_arch() {
  local machine arm64_cap
  machine="$("${UNAME_BIN}" -m 2>/dev/null || echo unknown)"
  if [[ "${machine}" == "arm64" ]]; then
    printf 'arm64\n'
    return 0
  fi
  if [[ "${machine}" == "x86_64" ]] && has_command "${SYSCTL_BIN}"; then
    arm64_cap="$("${SYSCTL_BIN}" -n hw.optional.arm64 2>/dev/null || echo 0)"
    if [[ "${arm64_cap}" == "1" ]]; then
      printf 'arm64\n'
      return 0
    fi
  fi
  printf '%s\n' "${machine}"
}

file_size() {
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

require_macos

if [[ "${INSTALL_LAUNCH_AGENT}" -eq 1 && "$(id -u)" -eq 0 && "${AGENTBAR_ALLOW_ROOT:-0}" != "1" ]]; then
  echo "Refusing to install a per-user LaunchAgent as root." >&2
  echo "Rerun without sudo, or pass --no-launch-agent for a bundle-only install." >&2
  exit 5
fi

if [[ ! -x "${SOURCE_APP}/Contents/MacOS/${AGENTBAR_EXECUTABLE_NAME}" ]]; then
  echo "${AGENTBAR_APP_NAME} is missing from the release folder." >&2
  exit 1
fi

HOST_ARCH="$(resolve_host_arch)"
SOURCE_ARCHS="unknown"
if has_command "${LIPO_BIN}"; then
  SOURCE_ARCHS="$("${LIPO_BIN}" -archs "${SOURCE_APP}/Contents/MacOS/${AGENTBAR_EXECUTABLE_NAME}" 2>/dev/null || echo unknown)"
fi
if [[ "${SOURCE_ARCHS}" != "unknown" ]]; then
  PADDED_ARCHS=" ${SOURCE_ARCHS} "
  if [[ "${HOST_ARCH}" == "arm64" ]]; then
    if [[ "${PADDED_ARCHS}" != *" arm64 "* ]]; then
      if [[ "${PADDED_ARCHS}" == *" x86_64 "* ]]; then
        echo "Warning: release binary (${SOURCE_ARCHS}) is x86_64-only and will run under Rosetta 2 on Apple Silicon." >&2
      else
        echo "Release binary architectures (${SOURCE_ARCHS}) are incompatible with host (${HOST_ARCH})." >&2
        exit 1
      fi
    fi
  elif [[ "${PADDED_ARCHS}" != *" ${HOST_ARCH} "* ]]; then
    echo "Release binary architectures (${SOURCE_ARCHS}) are incompatible with host (${HOST_ARCH})." >&2
    exit 1
  fi
fi

APP_DIR="$(normalize_and_validate_app_dir "${RAW_APP_DIR}")"
EXECUTABLE="${APP_DIR}/Contents/MacOS/${AGENTBAR_EXECUTABLE_NAME}"
LAUNCH_AGENT_DIR="${HOME}/Library/LaunchAgents"
LAUNCH_AGENT="${LAUNCH_AGENT_DIR}/${AGENTBAR_LABEL}.plist"
CACHE_DIR="${HOME}/.codex/touchbar-usage"
DOMAIN="gui/$(id -u)"
SERVICE="${DOMAIN}/${AGENTBAR_LABEL}"

PARENT_CHECK="$(dirname "${APP_DIR}")"
while [[ ! -e "${PARENT_CHECK}" && "${PARENT_CHECK}" != "/" ]]; do
  PARENT_CHECK="$(dirname "${PARENT_CHECK}")"
done
if [[ ! -d "${PARENT_CHECK}" || ! -w "${PARENT_CHECK}" ]]; then
  echo "Install destination parent is not writable: ${PARENT_CHECK}" >&2
  echo "Try: ./install.sh --app-dir ~/Applications/${AGENTBAR_APP_NAME}" >&2
  exit 5
fi

wait_for_helper() {
  local escaped_exec
  escaped_exec="$(ere_escape "${EXECUTABLE}")"
  local attempt
  for attempt in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30; do
    if "${PGREP_BIN}" -fx "${escaped_exec}" >/dev/null 2>&1; then
      return 0
    fi
    "${SLEEP_BIN}" 0.1
  done
  return 1
}

wait_for_stop() {
  local escaped_exec="$1"
  local attempt
  for attempt in 1 2 3 4 5 6 7 8 9 10; do
    if ! "${PGREP_BIN}" -fx "${escaped_exec}" >/dev/null 2>&1; then
      return 0
    fi
    "${SLEEP_BIN}" 0.1
  done
  return 0
}

mkdir -p "$(dirname "${APP_DIR}")" "${CACHE_DIR}"

for log_file in "${CACHE_DIR}/helper.out.log" "${CACHE_DIR}/helper.err.log"; do
  if [[ -f "${log_file}" ]]; then
    size="$(file_size "${log_file}")"
    case "${size}" in
      ""|*[!0-9]*) continue ;;
    esac
    if [[ "${size}" -gt 2097152 ]]; then
      mv "${log_file}" "${log_file}.old"
    fi
  fi
done

PREV_EXECUTABLE=""
if [[ -f "${LAUNCH_AGENT}" ]] && has_command "${PLUTIL_BIN}"; then
  PREV_EXECUTABLE="$("${PLUTIL_BIN}" -extract ProgramArguments.0 raw "${LAUNCH_AGENT}" 2>/dev/null || true)"
fi

if [[ "${INSTALL_LAUNCH_AGENT}" -eq 1 && -f "${LAUNCH_AGENT}" ]]; then
  "${LAUNCHCTL_BIN}" bootout "${DOMAIN}" "${LAUNCH_AGENT}" >/dev/null 2>&1 || true
fi

ESCAPED_EXEC="$(ere_escape "${EXECUTABLE}")"
"${PKILL_BIN}" -fx "${ESCAPED_EXEC}" >/dev/null 2>&1 || true
wait_for_stop "${ESCAPED_EXEC}"

if [[ -n "${PREV_EXECUTABLE}" && "${PREV_EXECUTABLE}" != "${EXECUTABLE}" ]]; then
  ESCAPED_PREV="$(ere_escape "${PREV_EXECUTABLE}")"
  "${PKILL_BIN}" -fx "${ESCAPED_PREV}" >/dev/null 2>&1 || true
  wait_for_stop "${ESCAPED_PREV}"
fi

# Atomic replacement: preserve previous app bundle if copy/move fails.
NEW_APP="${APP_DIR}.new.$$"
BAK_APP="${APP_DIR}.bak.$$"
rm -rf "${NEW_APP}" "${BAK_APP}"
if has_command "${DITTO_BIN}"; then
  "${DITTO_BIN}" "${SOURCE_APP}" "${NEW_APP}"
else
  cp -R "${SOURCE_APP}" "${NEW_APP}"
fi

if [[ -e "${APP_DIR}" ]]; then
  mv "${APP_DIR}" "${BAK_APP}"
fi
if ! mv "${NEW_APP}" "${APP_DIR}"; then
  if [[ -e "${BAK_APP}" ]]; then
    mv "${BAK_APP}" "${APP_DIR}" >/dev/null 2>&1 || true
  fi
  rm -rf "${NEW_APP}"
  echo "Failed to install ${APP_DIR}" >&2
  exit 1
fi
rm -rf "${BAK_APP}"

if has_command "${CODESIGN_BIN}"; then
  if ! "${CODESIGN_BIN}" --verify --deep --strict "${APP_DIR}" >/dev/null 2>&1; then
    echo "Warning: code signature verification failed for ${APP_DIR}. You may need to approve it in System Settings -> Privacy & Security." >&2
  fi
fi

if [[ "${INSTALL_LAUNCH_AGENT}" -eq 1 ]]; then
  mkdir -p "${LAUNCH_AGENT_DIR}"
  PATH_ENV="/opt/homebrew/bin:/usr/local/bin:${HOME}/.local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
  ESC_LABEL="$(xml_escape "${AGENTBAR_LABEL}")"
  ESC_EXEC="$(xml_escape "${EXECUTABLE}")"
  ESC_OUT="$(xml_escape "${CACHE_DIR}/helper.out.log")"
  ESC_ERR="$(xml_escape "${CACHE_DIR}/helper.err.log")"
  ESC_PATH="$(xml_escape "${PATH_ENV}")"

  TMP_PLIST="${LAUNCH_AGENT}.tmp.$$"
  cat > "${TMP_PLIST}" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>${ESC_LABEL}</string>
  <key>ProgramArguments</key>
  <array>
    <string>${ESC_EXEC}</string>
  </array>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <true/>
  <key>StandardOutPath</key>
  <string>${ESC_OUT}</string>
  <key>StandardErrorPath</key>
  <string>${ESC_ERR}</string>
  <key>EnvironmentVariables</key>
  <dict>
    <key>CODEX_TOUCHBAR_TARGET_APPS</key>
    <string>Codex,ChatGPT,com.openai.codex</string>
    <key>PATH</key>
    <string>${ESC_PATH}</string>
  </dict>
</dict>
</plist>
PLIST

  if has_command "${PLUTIL_BIN}" && ! "${PLUTIL_BIN}" -lint "${TMP_PLIST}" >/dev/null 2>&1; then
    echo "Generated LaunchAgent plist failed validation: ${LAUNCH_AGENT}" >&2
    rm -f "${TMP_PLIST}"
    exit 1
  fi
  mv "${TMP_PLIST}" "${LAUNCH_AGENT}"

  if [[ "${START_HELPER}" -eq 1 ]]; then
    "${LAUNCHCTL_BIN}" bootstrap "${DOMAIN}" "${LAUNCH_AGENT}" >/dev/null 2>&1 || true
    "${LAUNCHCTL_BIN}" enable "${SERVICE}" >/dev/null 2>&1 || true
    "${LAUNCHCTL_BIN}" kickstart -k "${SERVICE}" >/dev/null 2>&1 || true

    if ! wait_for_helper; then
      echo "${AGENTBAR_EXECUTABLE_NAME} was installed but LaunchAgent could not start it." >&2
      echo "Inspect with: launchctl print ${SERVICE}" >&2
      exit 2
    fi
  fi
fi

if [[ ! -s "${HOME}/.codex/auth.json" ]]; then
  echo "Warning: Codex CLI credentials (~/.codex/auth.json) were not found. Official Codex quota data cannot refresh." >&2
  echo "Run: codex login --device-auth" >&2
fi

echo "Installed ${AGENTBAR_EXECUTABLE_NAME} to ${APP_DIR} (arch: ${SOURCE_ARCHS})"
echo "Focus any supported AI coding app (Codex, ChatGPT, WebCodex, Antigravity, Claude Code, OpenCode, DSH, or ZCode) to show the Touch Bar panel."
