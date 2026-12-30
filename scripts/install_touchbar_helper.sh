#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=scripts/lib_install_common.sh
source "${SCRIPT_DIR}/lib_install_common.sh"

RAW_APP_DIR="${APP_DIR:-}"
RAW_ARCH="${ARCH:-native}"
CONFIGURATION="${CONFIGURATION:-release}"
CODESIGN_IDENTITY="${CODESIGN_IDENTITY:--}"
MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-12.0}"
INSTALL_LAUNCH_AGENT=1
START_HELPER=1
SKIP_VERIFY=0
VERIFY_ONLY=0
ALLOW_UNSIGNED=0
NO_CLI_PROBE=0
TOUCHBAR_MODE=""

usage() {
  cat <<USAGE
Usage: $(basename "$0") [options]

Build, sign, install, start, and verify AgentBar (${AGENTBAR_APP_NAME}) locally on macOS.

Options:
  --app-dir <path>             Destination .app path or parent directory
                               (default: ~/Applications/${AGENTBAR_APP_NAME})
  --arch <arch>                Target architecture: native, arm64, x86_64, universal
                               (default: native)
  -c, --configuration <cfg>    Swift build configuration: release or debug
                               (default: release)
  --sign-identity <identity>   codesign identity (default: "-" for ad-hoc)
  --no-sign                    Skip code signing (sets --allow-unsigned for verification)
  --deployment-target <ver>    Minimum macOS deployment target (default: 12.0)
  --touchbar-mode <mode>       Persist Touch Bar mode in config.json: auto or hold-option
  --hold-option                Shorthand for --touchbar-mode hold-option
  --no-launch-agent            Install .app bundle only; do not register LaunchAgent
  --no-start                   Register LaunchAgent (unless --no-launch-agent) without starting now
  --skip-verify                Skip post-install verification
  --verify-only                Verify existing installation without building or modifying files
  --allow-unsigned             With --verify-only, treat unsigned app as warning
  --no-cli-probe               Skip --harnesses-json during verification
  -h, --help                   Show this help message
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
    --arch)
      require_value "$@"
      RAW_ARCH="$2"
      shift 2
      ;;
    --arch=*)
      RAW_ARCH="${1#*=}"
      shift
      ;;
    -c|--configuration)
      require_value "$@"
      CONFIGURATION="$2"
      shift 2
      ;;
    --configuration=*)
      CONFIGURATION="${1#*=}"
      shift
      ;;
    --sign-identity)
      require_value "$@"
      CODESIGN_IDENTITY="$2"
      shift 2
      ;;
    --sign-identity=*)
      CODESIGN_IDENTITY="${1#*=}"
      shift
      ;;
    --no-sign)
      CODESIGN_IDENTITY="none"
      ALLOW_UNSIGNED=1
      shift
      ;;
    --deployment-target)
      require_value "$@"
      MACOSX_DEPLOYMENT_TARGET="$2"
      shift 2
      ;;
    --deployment-target=*)
      MACOSX_DEPLOYMENT_TARGET="${1#*=}"
      shift
      ;;
    --touchbar-mode)
      require_value "$@"
      TOUCHBAR_MODE="$(agentbar_normalize_touchbar_mode "$2")"
      shift 2
      ;;
    --touchbar-mode=*)
      TOUCHBAR_MODE="$(agentbar_normalize_touchbar_mode "${1#*=}")"
      shift
      ;;
    --hold-option)
      TOUCHBAR_MODE="holdOption"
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
    --skip-verify)
      SKIP_VERIFY=1
      shift
      ;;
    --verify-only)
      VERIFY_ONLY=1
      shift
      ;;
    --allow-unsigned)
      ALLOW_UNSIGNED=1
      shift
      ;;
    --no-cli-probe)
      NO_CLI_PROBE=1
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

if [[ "${VERIFY_ONLY}" -eq 1 ]]; then
  VERIFY_ARGS=()
  if [[ -n "${RAW_APP_DIR}" ]]; then
    VERIFY_ARGS+=(--app-dir "${RAW_APP_DIR}")
  fi
  if [[ "${INSTALL_LAUNCH_AGENT}" -eq 0 ]]; then
    VERIFY_ARGS+=(--no-launch-agent)
  fi
  if [[ "${START_HELPER}" -eq 0 ]]; then
    VERIFY_ARGS+=(--allow-stopped)
  fi
  if [[ "${ALLOW_UNSIGNED}" -eq 1 ]]; then
    VERIFY_ARGS+=(--allow-unsigned)
  fi
  if [[ "${NO_CLI_PROBE}" -eq 1 ]]; then
    VERIFY_ARGS+=(--no-cli-probe)
  fi
  exec "${SCRIPT_DIR}/verify_touchbar_helper.sh" "${VERIFY_ARGS[@]+"${VERIFY_ARGS[@]}"}"
fi

agentbar_require_macos

if [[ "${INSTALL_LAUNCH_AGENT}" -eq 1 && "$(id -u)" -eq 0 && "${AGENTBAR_ALLOW_ROOT:-0}" != "1" ]]; then
  echo "Refusing to install a per-user LaunchAgent as root." >&2
  echo "Rerun without sudo, or pass --no-launch-agent for a bundle-only install." >&2
  exit 5
fi

if [[ -z "${RAW_APP_DIR}" ]]; then
  RAW_APP_DIR="${HOME}/Applications/${AGENTBAR_APP_NAME}"
fi

APP_DIR="$(agentbar_normalize_app_dir "${RAW_APP_DIR}")"
TARGET_ARCH="$(agentbar_normalize_arch "${RAW_ARCH}")"
EXECUTABLE="${APP_DIR}/Contents/MacOS/${AGENTBAR_EXECUTABLE_NAME}"
LAUNCH_AGENT_DIR="${HOME}/Library/LaunchAgents"
LAUNCH_AGENT="${LAUNCH_AGENT_DIR}/${AGENTBAR_LABEL}.plist"
CACHE_DIR="${HOME}/.codex/touchbar-usage"
DOMAIN="gui/$(id -u)"
SERVICE="${DOMAIN}/${AGENTBAR_LABEL}"

agentbar_check_writable_parent "${APP_DIR}"

STAGE_ROOT=""
cleanup() {
  if [[ -n "${STAGE_ROOT}" && -d "${STAGE_ROOT}" ]]; then
    rm -rf "${STAGE_ROOT}"
  fi
}
trap cleanup EXIT

wait_for_helper() {
  local escaped_exec
  escaped_exec="$(agentbar_ere_escape "${EXECUTABLE}")"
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

# Build and sign in a temporary staging directory first so an existing working
# app bundle is untouched if compilation or signing fails.
STAGE_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/agentbar-install.XXXXXX")"
STAGE_APP="${STAGE_ROOT}/${AGENTBAR_APP_NAME}"

BUILD_ARGS=(
  --app-dir "${STAGE_APP}"
  --arch "${TARGET_ARCH}"
  --configuration "${CONFIGURATION}"
  --deployment-target "${MACOSX_DEPLOYMENT_TARGET}"
)
if [[ "${CODESIGN_IDENTITY}" == "none" ]]; then
  BUILD_ARGS+=(--no-sign)
else
  BUILD_ARGS+=(--sign-identity "${CODESIGN_IDENTITY}")
fi

"${SCRIPT_DIR}/build_touchbar_helper.sh" "${BUILD_ARGS[@]}"

PREV_EXECUTABLE="$(agentbar_read_plist_executable "${LAUNCH_AGENT}")"

if [[ "${INSTALL_LAUNCH_AGENT}" -eq 1 && -f "${LAUNCH_AGENT}" ]]; then
  "${LAUNCHCTL_BIN}" bootout "${DOMAIN}" "${LAUNCH_AGENT}" >/dev/null 2>&1 || true
fi

ESCAPED_EXEC="$(agentbar_ere_escape "${EXECUTABLE}")"
"${PKILL_BIN}" -fx "${ESCAPED_EXEC}" >/dev/null 2>&1 || true
wait_for_stop "${ESCAPED_EXEC}"

if [[ -n "${PREV_EXECUTABLE}" && "${PREV_EXECUTABLE}" != "${EXECUTABLE}" ]]; then
  ESCAPED_PREV="$(agentbar_ere_escape "${PREV_EXECUTABLE}")"
  "${PKILL_BIN}" -fx "${ESCAPED_PREV}" >/dev/null 2>&1 || true
  wait_for_stop "${ESCAPED_PREV}"
fi

agentbar_atomic_replace_app "${STAGE_APP}" "${APP_DIR}"

mkdir -p "${CACHE_DIR}"
agentbar_rotate_logs "${CACHE_DIR}"

if [[ -n "${TOUCHBAR_MODE}" ]]; then
  agentbar_set_touchbar_display_mode "${CACHE_DIR}/config.json" "${TOUCHBAR_MODE}"
fi

LAUNCH_AGENT_STATUS="skipped (--no-launch-agent)"
if [[ "${INSTALL_LAUNCH_AGENT}" -eq 1 ]]; then
  mkdir -p "${LAUNCH_AGENT_DIR}"
  agentbar_write_launch_agent_plist "${LAUNCH_AGENT}" "${EXECUTABLE}" "${CACHE_DIR}"
  if [[ "${START_HELPER}" -eq 1 ]]; then
    "${LAUNCHCTL_BIN}" bootstrap "${DOMAIN}" "${LAUNCH_AGENT}" >/dev/null 2>&1 || true
    "${LAUNCHCTL_BIN}" enable "${SERVICE}" >/dev/null 2>&1 || true
    "${LAUNCHCTL_BIN}" kickstart -k "${SERVICE}" >/dev/null 2>&1 || true

    if ! wait_for_helper; then
      echo "${AGENTBAR_EXECUTABLE_NAME} was installed but LaunchAgent could not start it." >&2
      echo "Inspect with: launchctl print ${SERVICE}" >&2
      exit 2
    fi
    LAUNCH_AGENT_STATUS="installed and running (${SERVICE})"
  else
    LAUNCH_AGENT_STATUS="installed, not started (--no-start)"
  fi
fi

if [[ "${SKIP_VERIFY}" -eq 0 ]]; then
  VERIFY_ARGS=(--app-dir "${APP_DIR}")
  if [[ "${INSTALL_LAUNCH_AGENT}" -eq 0 ]]; then
    VERIFY_ARGS+=(--no-launch-agent)
  fi
  if [[ "${START_HELPER}" -eq 0 ]]; then
    VERIFY_ARGS+=(--allow-stopped)
  fi
  if [[ "${ALLOW_UNSIGNED}" -eq 1 ]]; then
    VERIFY_ARGS+=(--allow-unsigned)
  fi
  if [[ "${NO_CLI_PROBE}" -eq 1 ]]; then
    VERIFY_ARGS+=(--no-cli-probe)
  fi
  "${SCRIPT_DIR}/verify_touchbar_helper.sh" "${VERIFY_ARGS[@]}"
fi

INSTALLED_VERSION="$(agentbar_bundle_version "${APP_DIR}")"
INSTALLED_ARCHS="$(agentbar_binary_archs "${EXECUTABLE}")"

DISPLAY_MODE_LABEL="unchanged / existing config (default: auto)"
if [[ -n "${TOUCHBAR_MODE}" ]]; then
  DISPLAY_MODE_LABEL="${TOUCHBAR_MODE}"
fi

if [[ ! -s "${HOME}/.codex/auth.json" ]]; then
  echo "Warning: Codex CLI credentials (~/.codex/auth.json) were not found. Official Codex quota data cannot refresh." >&2
  echo "Run: codex login --device-auth" >&2
fi

cat <<MSG

Installed AgentBar (${AGENTBAR_EXECUTABLE_NAME}).
  App bundle:   ${APP_DIR}
  Version:      ${INSTALLED_VERSION}
  Arch:         ${INSTALLED_ARCHS}
  Touch Bar:    ${DISPLAY_MODE_LABEL}
  LaunchAgent:  ${LAUNCH_AGENT_STATUS}

The helper automatically follows Codex, ChatGPT, WebCodex, Antigravity,
Claude Code, OpenCode, DSH, and ZCode. Use the macOS menu bar icon to inspect
status, lock a harness, switch Touch Bar mode, or refresh immediately.

Logs:
  ${CACHE_DIR}/helper.out.log
  ${CACHE_DIR}/helper.err.log

Uninstall:
  ./uninstall.sh
MSG

if [[ "${TOUCHBAR_MODE}" == "holdOption" ]]; then
  cat <<MSG

Note (Hold-Option mode):
  Hold Option (⌥) alone to reveal AgentBar on the Touch Bar; release to hide
  immediately. Option detection and conflict suppression (Fn F-keys,
  Cmd/Ctrl/Shift combos, Option+<key>, Option+Click, Option+Scroll) work out of
  the box with zero permissions — Input Monitoring / Accessibility is optional.
  If macOS hides custom Touch Bars, ensure:
    System Settings -> Keyboard -> Touch Bar Settings -> "Touch Bar shows: App Controls"
MSG
fi

if [[ "${CODESIGN_IDENTITY}" == "-" ]]; then
  cat <<MSG

Note (ad-hoc signature):
  After updating, if ZCode pre-send live model following stops working, remove
  the old entry and re-enable ${APP_DIR} under
  System Settings -> Privacy & Security -> Accessibility.
MSG
fi
