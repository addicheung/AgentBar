#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=scripts/lib_install_common.sh
source "${SCRIPT_DIR}/lib_install_common.sh"

RAW_APP_DIR="${APP_DIR:-}"
CHECK_LAUNCH_AGENT=1
REQUIRE_RUNNING=1
ALLOW_UNSIGNED=0
RUN_CLI_PROBE=1

usage() {
  cat <<USAGE
Usage: $(basename "$0") [options]

Verify a local AgentBar (${AGENTBAR_APP_NAME}) installation across four layers:
  1. App bundle, Info.plist, architecture compatibility, and code signature
  2. LaunchAgent plist alignment and running process state
  3. Read-only CLI diagnostic probe (--harnesses-json)
  4. Presence of local AI client data directories (existence only; no secrets read)

Options:
  --app-dir <path>     Installed .app path or parent directory
  --no-launch-agent    Skip LaunchAgent plist and service checks
  --no-start           Alias for --allow-stopped
  --allow-stopped      Do not fail if the helper LaunchAgent/process is not running
  --allow-unsigned     Treat unsigned/invalid signature as warning instead of failure
  --no-cli-probe       Skip running --harnesses-json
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
      CHECK_LAUNCH_AGENT=0
      shift
      ;;
    --no-start|--allow-stopped)
      REQUIRE_RUNNING=0
      shift
      ;;
    --allow-unsigned)
      ALLOW_UNSIGNED=1
      shift
      ;;
    --no-cli-probe)
      RUN_CLI_PROBE=0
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
DOMAIN="gui/$(id -u)"
SERVICE="${DOMAIN}/${AGENTBAR_LABEL}"

if [[ -z "${RAW_APP_DIR}" && -f "${LAUNCH_AGENT}" ]]; then
  PLIST_EXEC="$(agentbar_read_plist_executable "${LAUNCH_AGENT}")"
  if [[ -n "${PLIST_EXEC}" ]]; then
    DETECTED_APP="$(agentbar_app_dir_from_executable "${PLIST_EXEC}" || true)"
    if [[ -n "${DETECTED_APP}" ]]; then
      RAW_APP_DIR="${DETECTED_APP}"
    fi
  fi
fi
if [[ -z "${RAW_APP_DIR}" ]]; then
  RAW_APP_DIR="${HOME}/Applications/${AGENTBAR_APP_NAME}"
fi

APP_DIR="$(agentbar_normalize_app_dir "${RAW_APP_DIR}")"
EXECUTABLE="${APP_DIR}/Contents/MacOS/${AGENTBAR_EXECUTABLE_NAME}"
INFO_PLIST="${APP_DIR}/Contents/Info.plist"
HOST_ARCH="$(agentbar_resolve_host_arch)"

PASS_COUNT=0
WARN_COUNT=0
FAIL_COUNT=0

log_pass() {
  PASS_COUNT=$((PASS_COUNT + 1))
  printf '[PASS] %s\n' "$1"
}

log_warn() {
  WARN_COUNT=$((WARN_COUNT + 1))
  printf '[WARN] %s\n' "$1"
}

log_fail() {
  FAIL_COUNT=$((FAIL_COUNT + 1))
  printf '[FAIL] %s\n' "$1"
}

log_info() {
  printf '[INFO] %s\n' "$1"
}

PROBE_OUT=""
PROBE_ERR=""
cleanup() {
  if [[ -n "${PROBE_OUT}" ]]; then
    rm -f "${PROBE_OUT}"
  fi
  if [[ -n "${PROBE_ERR}" ]]; then
    rm -f "${PROBE_ERR}"
  fi
}
trap cleanup EXIT

echo "Verifying AgentBar installation: ${APP_DIR} (host arch: ${HOST_ARCH})"

# 1. App bundle, Info.plist, architecture, and code signature.
if [[ -d "${APP_DIR}" ]]; then
  log_pass "App bundle exists: ${APP_DIR}"
else
  log_fail "App bundle not found: ${APP_DIR}"
fi

if [[ -x "${EXECUTABLE}" ]]; then
  log_pass "Helper executable is present and executable"
else
  log_fail "Helper executable missing or not executable: ${EXECUTABLE}"
fi

if [[ -f "${INFO_PLIST}" ]]; then
  if agentbar_has_command "${PLUTIL_BIN}" && ! "${PLUTIL_BIN}" -lint "${INFO_PLIST}" >/dev/null 2>&1; then
    log_fail "Info.plist failed plutil validation: ${INFO_PLIST}"
  else
    BUNDLE_VER="$(agentbar_bundle_version "${APP_DIR}")"
    BUNDLE_ID=""
    if agentbar_has_command "${PLUTIL_BIN}"; then
      BUNDLE_ID="$("${PLUTIL_BIN}" -extract CFBundleIdentifier raw "${INFO_PLIST}" 2>/dev/null || true)"
    fi
    if [[ -n "${BUNDLE_ID}" ]]; then
      log_pass "Info.plist valid (version: ${BUNDLE_VER}, id: ${BUNDLE_ID})"
    else
      log_pass "Info.plist valid (version: ${BUNDLE_VER})"
    fi
  fi
else
  log_fail "Info.plist missing: ${INFO_PLIST}"
fi

if [[ -f "${EXECUTABLE}" ]]; then
  BINARY_ARCHS="$(agentbar_binary_archs "${EXECUTABLE}")"
  if [[ "${BINARY_ARCHS}" == "unknown" || "${BINARY_ARCHS}" == "missing" ]]; then
    log_warn "Could not inspect binary architectures via ${LIPO_BIN} (${BINARY_ARCHS})"
  else
    compat_rc=0
    agentbar_arch_compatible_with_host "${BINARY_ARCHS}" "${HOST_ARCH}" || compat_rc=$?
    case "${compat_rc}" in
      0)
        log_pass "Binary architectures (${BINARY_ARCHS}) match host (${HOST_ARCH})"
        ;;
      2)
        log_warn "Binary architectures (${BINARY_ARCHS}) will run under Rosetta 2 on ${HOST_ARCH}"
        ;;
      *)
        log_fail "Binary architectures (${BINARY_ARCHS}) are incompatible with host (${HOST_ARCH})"
        ;;
    esac
  fi
fi

if [[ -d "${APP_DIR}" ]]; then
  if ! agentbar_has_command "${CODESIGN_BIN}"; then
    if [[ "${ALLOW_UNSIGNED}" -eq 1 ]]; then
      log_warn "codesign not found; signature verification skipped (--allow-unsigned)"
    else
      log_fail "codesign not found at ${CODESIGN_BIN}"
    fi
  elif "${CODESIGN_BIN}" --verify --deep --strict "${APP_DIR}" >/dev/null 2>&1; then
    log_pass "Code signature valid (codesign --verify --deep --strict)"
  else
    if [[ "${ALLOW_UNSIGNED}" -eq 1 ]]; then
      log_warn "App bundle is unsigned or failed signature check (--allow-unsigned)"
    else
      log_fail "App bundle failed code signature verification: ${APP_DIR}"
    fi
  fi
fi

# 2. LaunchAgent plist and running process.
if [[ "${CHECK_LAUNCH_AGENT}" -eq 1 ]]; then
  if [[ ! -f "${LAUNCH_AGENT}" ]]; then
    log_fail "LaunchAgent plist missing: ${LAUNCH_AGENT}"
  else
    if agentbar_has_command "${PLUTIL_BIN}" && ! "${PLUTIL_BIN}" -lint "${LAUNCH_AGENT}" >/dev/null 2>&1; then
      log_fail "LaunchAgent plist failed plutil validation: ${LAUNCH_AGENT}"
    else
      PLIST_EXEC="$(agentbar_read_plist_executable "${LAUNCH_AGENT}")"
      if [[ "${PLIST_EXEC}" == "${EXECUTABLE}" ]]; then
        log_pass "LaunchAgent plist matches installed executable"
      else
        log_fail "LaunchAgent executable mismatch (plist: '${PLIST_EXEC}', expected: '${EXECUTABLE}')"
      fi
    fi
  fi

  if [[ "${REQUIRE_RUNNING}" -eq 1 ]]; then
    if "${LAUNCHCTL_BIN}" print "${SERVICE}" >/dev/null 2>&1; then
      log_pass "LaunchAgent loaded: ${SERVICE}"
    else
      log_fail "LaunchAgent is not loaded: ${SERVICE}"
    fi

    ESCAPED_EXEC="$(agentbar_ere_escape "${EXECUTABLE}")"
    PIDS="$("${PGREP_BIN}" -fx "${ESCAPED_EXEC}" 2>/dev/null || true)"
    PID_COUNT=0
    if [[ -n "${PIDS}" ]]; then
      PID_COUNT="$(printf '%s\n' "${PIDS}" | wc -l | tr -d '[:space:]')"
    fi
    if [[ "${PID_COUNT}" -eq 1 ]]; then
      log_pass "Helper process running (PID: ${PIDS})"
    elif [[ "${PID_COUNT}" -gt 1 ]]; then
      log_warn "Multiple helper processes running (${PID_COUNT} PIDs: $(printf '%s' "${PIDS}" | tr '\n' ' '))"
    else
      log_fail "Helper process is not running for: ${EXECUTABLE}"
    fi
  else
    log_info "Skipping running-state checks (--allow-stopped / --no-start)"
  fi
else
  log_info "Skipping LaunchAgent checks (--no-launch-agent)"
fi

# 3. Read-only CLI diagnostic probe (never forces token refresh or prints secrets).
validate_json_file() {
  local json_file="$1"
  if [[ ! -s "${json_file}" ]]; then
    return 1
  fi
  if agentbar_has_command "${PLUTIL_BIN}"; then
    if "${PLUTIL_BIN}" -lint "${json_file}" >/dev/null 2>&1; then
      return 0
    fi
  fi
  if command -v python3 >/dev/null 2>&1; then
    if python3 -c 'import json,sys; json.load(open(sys.argv[1],"r",encoding="utf-8"))' "${json_file}" >/dev/null 2>&1; then
      return 0
    fi
    return 1
  fi
  # Minimal structural check when neither plutil JSON lint nor python3 is available.
  local trimmed
  trimmed="$(tr -d '[:space:]' < "${json_file}")"
  case "${trimmed}" in
    \{*\}|\[*\]) return 0 ;;
    *) return 1 ;;
  esac
}

if [[ "${RUN_CLI_PROBE}" -eq 1 ]]; then
  if [[ -x "${EXECUTABLE}" ]]; then
    PROBE_OUT="$(mktemp "${TMPDIR:-/tmp}/agentbar-probe-out.XXXXXX")"
    PROBE_ERR="$(mktemp "${TMPDIR:-/tmp}/agentbar-probe-err.XXXXXX")"
    if "${EXECUTABLE}" --harnesses-json >"${PROBE_OUT}" 2>"${PROBE_ERR}"; then
      if validate_json_file "${PROBE_OUT}"; then
        log_pass "Read-only CLI probe (--harnesses-json) succeeded"
      else
        log_fail "Read-only CLI probe (--harnesses-json) returned invalid or empty JSON"
      fi
    else
      probe_rc=$?
      log_fail "Read-only CLI probe (--harnesses-json) exited with code ${probe_rc}"
    fi
  else
    log_fail "Cannot run CLI probe: executable not found"
  fi
else
  log_info "Skipping read-only CLI probe (--no-cli-probe)"
fi

# 4. Local AI client data presence (existence only; never read credential files).
report_presence() {
  local label="$1"
  local target_path="$2"
  local kind="$3"
  if [[ "${kind}" == "file" ]]; then
    if [[ -s "${target_path}" ]]; then
      log_info "Client data (${label}): found (${target_path})"
    elif [[ -e "${target_path}" ]]; then
      log_info "Client data (${label}): empty (${target_path})"
    else
      log_info "Client data (${label}): not found (${target_path})"
    fi
  else
    if [[ -d "${target_path}" ]]; then
      log_info "Client data (${label}): found (${target_path})"
    else
      log_info "Client data (${label}): not found (${target_path})"
    fi
  fi
}

report_presence "Codex auth" "${HOME}/.codex/auth.json" "file"
report_presence "Codex sessions" "${HOME}/.codex/sessions" "dir"
report_presence "Antigravity brain" "${HOME}/.gemini/antigravity/brain" "dir"
report_presence "Claude Code" "${HOME}/.claude" "dir"
report_presence "OpenCode" "${HOME}/.local/share/opencode" "dir"
report_presence "DeepSeek Harness" "${HOME}/.dsh" "dir"
report_presence "ZCode" "${HOME}/.zcode" "dir"

printf '\nVerification summary: %d passed, %d warnings, %d failed\n' "${PASS_COUNT}" "${WARN_COUNT}" "${FAIL_COUNT}"
if [[ "${FAIL_COUNT}" -gt 0 ]]; then
  exit 1
fi
exit 0
