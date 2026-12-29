#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PLUGIN_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

# shellcheck source=scripts/lib_install_common.sh
source "${SCRIPT_DIR}/lib_install_common.sh"

RAW_ARCH="${ARCH:-native}"
VERSION="${VERSION:-}"
DIST_DIR="${DIST_DIR:-${PLUGIN_DIR}/dist}"
CODESIGN_IDENTITY="${CODESIGN_IDENTITY:--}"

usage() {
  cat <<USAGE
Usage: $(basename "$0") [options]

Build and package a standalone macOS AgentBar release archive (.zip + .sha256).

Options:
  --arch <arch>                Target architecture: native, arm64, x86_64, universal
                               (default: native)
  --version <ver>              Release version (default: extracted from .codex-plugin/plugin.json)
  --dist-dir <dir>             Output directory (default: dist/)
  --sign-identity <identity>   codesign identity (default: "-" for ad-hoc)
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
    --arch)
      require_value "$@"
      RAW_ARCH="$2"
      shift 2
      ;;
    --arch=*)
      RAW_ARCH="${1#*=}"
      shift
      ;;
    --version)
      require_value "$@"
      VERSION="$2"
      shift 2
      ;;
    --version=*)
      VERSION="${1#*=}"
      shift
      ;;
    --dist-dir)
      require_value "$@"
      DIST_DIR="$2"
      shift 2
      ;;
    --dist-dir=*)
      DIST_DIR="${1#*=}"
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

if [[ -z "${VERSION}" ]]; then
  VERSION="$("${PLUTIL_BIN}" -extract version raw "${PLUGIN_DIR}/.codex-plugin/plugin.json")"
fi

TARGET_ARCH="$(agentbar_normalize_arch "${RAW_ARCH}")"
PACKAGE_NAME="CodexTouchBarUsage-v${VERSION}-${TARGET_ARCH}"
STAGE_DIR="${DIST_DIR}/stage/${PACKAGE_NAME}"
APP_DIR="${STAGE_DIR}/${AGENTBAR_APP_NAME}"
ZIP_PATH="${DIST_DIR}/${PACKAGE_NAME}.zip"

rm -rf "${DIST_DIR}/stage"
mkdir -p "${STAGE_DIR}"

BUILD_ARGS=(
  --app-dir "${APP_DIR}"
  --arch "${TARGET_ARCH}"
)
if [[ "${CODESIGN_IDENTITY}" == "none" ]]; then
  BUILD_ARGS+=(--no-sign)
else
  BUILD_ARGS+=(--sign-identity "${CODESIGN_IDENTITY}")
fi

"${PLUGIN_DIR}/scripts/build_touchbar_helper.sh" "${BUILD_ARGS[@]}"

cp "${PLUGIN_DIR}/packaging/install_release.sh" "${STAGE_DIR}/install.sh"
cp "${PLUGIN_DIR}/scripts/uninstall_touchbar_helper.sh" "${STAGE_DIR}/uninstall.sh"
cp "${PLUGIN_DIR}/packaging/README.txt" "${STAGE_DIR}/README.txt"
chmod +x "${STAGE_DIR}/install.sh" "${STAGE_DIR}/uninstall.sh"

rm -f "${ZIP_PATH}" "${ZIP_PATH}.sha256"
if agentbar_has_command "${XATTR_BIN}"; then
  "${XATTR_BIN}" -cr "${STAGE_DIR}" >/dev/null 2>&1 || true
fi

(
  cd "${DIST_DIR}/stage"
  "${ZIP_BIN}" -qry "${ZIP_PATH}" "${PACKAGE_NAME}"
)
(
  cd "${DIST_DIR}"
  "${SHASUM_BIN}" -a 256 "$(basename "${ZIP_PATH}")" > "$(basename "${ZIP_PATH}").sha256"
)

echo "Created ${ZIP_PATH}"
echo "Created ${ZIP_PATH}.sha256"
