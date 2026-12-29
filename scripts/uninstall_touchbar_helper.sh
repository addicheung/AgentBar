#!/usr/bin/env bash
set -euo pipefail

# Standalone script: copied directly into Release zips by package_release.sh.
# Do NOT source scripts/lib_install_common.sh here.

AGENTBAR_LABEL="com.local.codex-touchbar-helper"
AGENTBAR_APP_NAME="CodexTouchBarHelper.app"
AGENTBAR_EXECUTABLE_NAME="CodexTouchBarHelper"

LAUNCHCTL_BIN="${AGENTBAR_LAUNCHCTL:-/bin/launchctl}"
PKILL_BIN="${AGENTBAR_PKILL:-/usr/bin/pkill}"
PLUTIL_BIN="${AGENTBAR_PLUTIL:-/usr/bin/plutil}"

RAW_APP_DIR="${APP_DIR:-}"

usage() {
  cat <<USAGE
Usage: $(basename "$0") [options]

Uninstall AgentBar (${AGENTBAR_APP_NAME}) and its LaunchAgent.
User data under ~/.codex and ~/.codex/touchbar-usage is never removed.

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

LAUNCH_AGENT="${HOME}/Library/LaunchAgents/${AGENTBAR_LABEL}.plist"
PLIST_EXEC=""
if [[ -f "${LAUNCH_AGENT}" ]] && has_command "${PLUTIL_BIN}"; then
  PLIST_EXEC="$("${PLUTIL_BIN}" -extract ProgramArguments.0 raw "${LAUNCH_AGENT}" 2>/dev/null || true)"
fi

if [[ -z "${RAW_APP_DIR}" && -n "${PLIST_EXEC}" ]]; then
  suffix="/Contents/MacOS/${AGENTBAR_EXECUTABLE_NAME}"
  if [[ "${PLIST_EXEC}" == *"${suffix}" ]]; then
    RAW_APP_DIR="${PLIST_EXEC%"${suffix}"}"
  fi
fi
if [[ -z "${RAW_APP_DIR}" ]]; then
  RAW_APP_DIR="${HOME}/Applications/${AGENTBAR_APP_NAME}"
fi

APP_DIR="$(normalize_and_validate_app_dir "${RAW_APP_DIR}")"
EXECUTABLE="${APP_DIR}/Contents/MacOS/${AGENTBAR_EXECUTABLE_NAME}"

if [[ -f "${LAUNCH_AGENT}" ]]; then
  "${LAUNCHCTL_BIN}" bootout "gui/$(id -u)" "${LAUNCH_AGENT}" >/dev/null 2>&1 || true
  rm -f "${LAUNCH_AGENT}"
  echo "Removed ${LAUNCH_AGENT}"
fi

ESCAPED_EXEC="$(ere_escape "${EXECUTABLE}")"
"${PKILL_BIN}" -fx "${ESCAPED_EXEC}" >/dev/null 2>&1 || true

if [[ -n "${PLIST_EXEC}" && "${PLIST_EXEC}" != "${EXECUTABLE}" ]]; then
  ESCAPED_PLIST_EXEC="$(ere_escape "${PLIST_EXEC}")"
  "${PKILL_BIN}" -fx "${ESCAPED_PLIST_EXEC}" >/dev/null 2>&1 || true
fi

if [[ -d "${APP_DIR}" ]]; then
  rm -rf "${APP_DIR}"
  echo "Removed ${APP_DIR}"
fi

echo "${AGENTBAR_EXECUTABLE_NAME} uninstalled (user data under ~/.codex was preserved)."
