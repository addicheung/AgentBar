#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=scripts/lib_install_common.sh
source "${SCRIPT_DIR}/lib_install_common.sh"

RAW_APP_DIR="${APP_DIR:-}"

usage() {
  cat <<USAGE
Usage: $(basename "$0") [options]

Start the installed AgentBar (${AGENTBAR_APP_NAME}) helper.

Options:
  --app-dir <path>   Installed .app path or parent directory
                     (defaults to LaunchAgent plist path, then ~/Applications/${AGENTBAR_APP_NAME})
  -h, --help         Show this help message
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

agentbar_require_macos

LAUNCH_AGENT="${HOME}/Library/LaunchAgents/${AGENTBAR_LABEL}.plist"
INSTALL_SCRIPT="${SCRIPT_DIR}/install_touchbar_helper.sh"
DOMAIN="gui/$(id -u)"
SERVICE="${DOMAIN}/${AGENTBAR_LABEL}"
PLIST_EXEC=""

if [[ -f "${LAUNCH_AGENT}" ]]; then
  PLIST_EXEC="$(agentbar_read_plist_executable "${LAUNCH_AGENT}")"
fi

if [[ -z "${RAW_APP_DIR}" && -n "${PLIST_EXEC}" ]]; then
  DETECTED_APP="$(agentbar_app_dir_from_executable "${PLIST_EXEC}" || true)"
  if [[ -n "${DETECTED_APP}" ]]; then
    RAW_APP_DIR="${DETECTED_APP}"
  fi
fi
if [[ -z "${RAW_APP_DIR}" ]]; then
  RAW_APP_DIR="${HOME}/Applications/${AGENTBAR_APP_NAME}"
fi

APP_DIR="$(agentbar_normalize_app_dir "${RAW_APP_DIR}")"
EXECUTABLE="${APP_DIR}/Contents/MacOS/${AGENTBAR_EXECUTABLE_NAME}"
ESCAPED_EXEC="$(agentbar_ere_escape "${EXECUTABLE}")"

if [[ ! -x "${EXECUTABLE}" ]]; then
  cat >&2 <<MSG
${AGENTBAR_EXECUTABLE_NAME} is not installed at:
  ${EXECUTABLE}

Install it first:
  ${INSTALL_SCRIPT}
MSG
  exit 1
fi

if [[ -f "${LAUNCH_AGENT}" && "${PLIST_EXEC}" == "${EXECUTABLE}" ]]; then
  "${LAUNCHCTL_BIN}" enable "${SERVICE}" >/dev/null 2>&1 || true
  if "${LAUNCHCTL_BIN}" print "${SERVICE}" >/dev/null 2>&1; then
    "${LAUNCHCTL_BIN}" kickstart -k "${SERVICE}" >/dev/null 2>&1 || true
  else
    "${LAUNCHCTL_BIN}" bootstrap "${DOMAIN}" "${LAUNCH_AGENT}" >/dev/null 2>&1 || true
    "${LAUNCHCTL_BIN}" kickstart -k "${SERVICE}" >/dev/null 2>&1 || true
  fi
fi

if ! "${PGREP_BIN}" -fx "${ESCAPED_EXEC}" >/dev/null 2>&1; then
  if agentbar_has_command "${OPEN_BIN}"; then
    "${OPEN_BIN}" -gja "${APP_DIR}" >/dev/null 2>&1 || "${EXECUTABLE}" >/dev/null 2>&1 &
  else
    "${EXECUTABLE}" >/dev/null 2>&1 &
  fi
fi

RUNNING_PID=""
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
  RUNNING_PID="$("${PGREP_BIN}" -fx "${ESCAPED_EXEC}" 2>/dev/null | head -n 1 || true)"
  if [[ -n "${RUNNING_PID}" ]]; then
    break
  fi
  "${SLEEP_BIN}" 0.1
done

if [[ -z "${RUNNING_PID}" ]]; then
  echo "${AGENTBAR_EXECUTABLE_NAME} start was requested, but no running process was detected for:" >&2
  echo "  ${EXECUTABLE}" >&2
  exit 2
fi

echo "${AGENTBAR_EXECUTABLE_NAME} is running (PID: ${RUNNING_PID})."
echo "App bundle: ${APP_DIR}"
echo "Focus any supported AI coding app (Codex, ChatGPT, WebCodex, Antigravity, Claude Code, OpenCode, DSH, or ZCode) to show the Touch Bar panel."
