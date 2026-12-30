#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PLUGIN_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
PACKAGE_DIR="${PLUGIN_DIR}/helper/CodexTouchBarHelper"

# shellcheck source=scripts/lib_install_common.sh
source "${SCRIPT_DIR}/lib_install_common.sh"

RAW_APP_DIR="${APP_DIR:-${HOME}/Applications/${AGENTBAR_APP_NAME}}"
RAW_ARCH="${ARCH:-native}"
CONFIGURATION="${CONFIGURATION:-release}"
CODESIGN_IDENTITY="${CODESIGN_IDENTITY:--}"
MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-12.0}"
CLANG_MODULE_CACHE_PATH="${CLANG_MODULE_CACHE_PATH:-${TMPDIR:-/tmp}/codex-touchbar-clang-cache}"

usage() {
  cat <<USAGE
Usage: $(basename "$0") [options]

Build and sign ${AGENTBAR_APP_NAME} from source on macOS.

Options:
  --app-dir <path>             Destination .app path or parent directory
                               (default: ~/Applications/${AGENTBAR_APP_NAME})
  --arch <arch>                Target architecture: native, arm64, x86_64, universal
                               (default: native)
  -c, --configuration <cfg>    Swift build configuration: release or debug
                               (default: release)
  --sign-identity <identity>   codesign identity (default: "-" for ad-hoc)
  --no-sign                    Skip code signing
  --deployment-target <ver>    Minimum macOS deployment target (default: 12.0)
  -h, --help                   Show this help message

Environment variables:
  APP_DIR, ARCH, CONFIGURATION, CODESIGN_IDENTITY, MACOSX_DEPLOYMENT_TARGET,
  CLANG_MODULE_CACHE_PATH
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

export CLANG_MODULE_CACHE_PATH MACOSX_DEPLOYMENT_TARGET

case "${CONFIGURATION}" in
  release|debug) ;;
  *)
    echo "Unsupported configuration '${CONFIGURATION}'. Use 'release' or 'debug'." >&2
    exit 1
    ;;
esac

agentbar_require_macos
agentbar_require_swift_toolchain

APP_DIR="$(agentbar_normalize_app_dir "${RAW_APP_DIR}")"
TARGET_ARCH="$(agentbar_normalize_arch "${RAW_ARCH}")"
agentbar_check_writable_parent "${APP_DIR}"

STAGE_ROOT=""
cleanup() {
  if [[ -n "${STAGE_ROOT}" && -d "${STAGE_ROOT}" ]]; then
    rm -rf "${STAGE_ROOT}"
  fi
}
trap cleanup EXIT

build_direct_slice() {
  local slice_arch="$1"
  local slice_dir="$2"
  local sdk_path="$3"
  local build_jobs="$4"
  local target_triple="${slice_arch}-apple-macosx${MACOSX_DEPLOYMENT_TARGET}"
  local swift_flags=(-Onone)
  if [[ "${CONFIGURATION}" == "release" ]]; then
    swift_flags=(-O)
  fi

  rm -rf "${slice_dir}"
  mkdir -p "${slice_dir}"

  echo "Compiling CodexTouchBarCore (${slice_arch}, -j ${build_jobs})..." >&2
  "${SWIFTC_BIN}" \
    -j "${build_jobs}" \
    "${swift_flags[@]+"${swift_flags[@]}"}" \
    -sdk "${sdk_path}" \
    -target "${target_triple}" \
    -parse-as-library \
    -emit-library \
    -static \
    -emit-module \
    -module-name CodexTouchBarCore \
    "${PACKAGE_DIR}"/Sources/CodexTouchBarCore/*.swift \
    -emit-module-path "${slice_dir}/CodexTouchBarCore.swiftmodule" \
    -o "${slice_dir}/libCodexTouchBarCore.a"

  echo "Compiling CodexTouchBarHelper (${slice_arch}, -j ${build_jobs})..." >&2
  "${SWIFTC_BIN}" \
    -j "${build_jobs}" \
    "${swift_flags[@]+"${swift_flags[@]}"}" \
    -sdk "${sdk_path}" \
    -target "${target_triple}" \
    -I "${slice_dir}" \
    -L "${slice_dir}" \
    -lCodexTouchBarCore -lsqlite3 \
    "${PACKAGE_DIR}"/Sources/CodexTouchBarHelper/*.swift \
    -o "${slice_dir}/${AGENTBAR_EXECUTABLE_NAME}"
}

BUILD_JOBS="$(agentbar_build_jobs)"
BINARY=""
SWIFTPM_ARCH_ARGS=()
if [[ "${TARGET_ARCH}" == "universal" ]]; then
  SWIFTPM_ARCH_ARGS=(--arch arm64 --arch x86_64)
else
  SWIFTPM_ARCH_ARGS=(--arch "${TARGET_ARCH}")
fi

USE_DIRECT_SWIFTC=0
if [[ "${AGENTBAR_FORCE_DIRECT_SWIFTC:-0}" == "1" ]]; then
  echo "AGENTBAR_FORCE_DIRECT_SWIFTC=1; using direct swiftc build (${TARGET_ARCH}, -j ${BUILD_JOBS})." >&2
  USE_DIRECT_SWIFTC=1
elif ! "${XCRUN_BIN}" --sdk macosx --show-sdk-platform-path >/dev/null 2>&1; then
  echo "Xcode Command Line Tools detected (no full Xcode platform); using direct swiftc build (${TARGET_ARCH}, -j ${BUILD_JOBS})." >&2
  USE_DIRECT_SWIFTC=1
elif "${SWIFT_BIN}" build -c "${CONFIGURATION}" "${SWIFTPM_ARCH_ARGS[@]+"${SWIFTPM_ARCH_ARGS[@]}"}" --package-path "${PACKAGE_DIR}"; then
  BIN_DIR="$("${SWIFT_BIN}" build -c "${CONFIGURATION}" "${SWIFTPM_ARCH_ARGS[@]+"${SWIFTPM_ARCH_ARGS[@]}"}" --package-path "${PACKAGE_DIR}" --show-bin-path)"
  BINARY="${BIN_DIR}/${AGENTBAR_EXECUTABLE_NAME}"
else
  echo "SwiftPM build failed; falling back to direct swiftc build (${TARGET_ARCH}, -j ${BUILD_JOBS})." >&2
  USE_DIRECT_SWIFTC=1
fi

if [[ "${USE_DIRECT_SWIFTC}" -eq 1 ]]; then
  SDK_PATH="$("${XCRUN_BIN}" --sdk macosx --show-sdk-path)"
  DIRECT_BUILD_DIR="${PACKAGE_DIR}/.build/direct-${CONFIGURATION}-${TARGET_ARCH}"
  rm -rf "${DIRECT_BUILD_DIR}"
  mkdir -p "${DIRECT_BUILD_DIR}"

  if [[ "${TARGET_ARCH}" == "universal" ]]; then
    if ! agentbar_has_command "${LIPO_BIN}"; then
      echo "lipo tool not found at ${LIPO_BIN}; required for universal builds." >&2
      exit 1
    fi
    build_direct_slice "arm64" "${DIRECT_BUILD_DIR}/arm64" "${SDK_PATH}" "${BUILD_JOBS}"
    build_direct_slice "x86_64" "${DIRECT_BUILD_DIR}/x86_64" "${SDK_PATH}" "${BUILD_JOBS}"
    "${LIPO_BIN}" -create \
      -output "${DIRECT_BUILD_DIR}/${AGENTBAR_EXECUTABLE_NAME}" \
      "${DIRECT_BUILD_DIR}/arm64/${AGENTBAR_EXECUTABLE_NAME}" \
      "${DIRECT_BUILD_DIR}/x86_64/${AGENTBAR_EXECUTABLE_NAME}"
    BINARY="${DIRECT_BUILD_DIR}/${AGENTBAR_EXECUTABLE_NAME}"
  else
    build_direct_slice "${TARGET_ARCH}" "${DIRECT_BUILD_DIR}" "${SDK_PATH}" "${BUILD_JOBS}"
    BINARY="${DIRECT_BUILD_DIR}/${AGENTBAR_EXECUTABLE_NAME}"
  fi
fi

if [[ ! -x "${BINARY}" ]]; then
  echo "Missing built helper binary: ${BINARY}" >&2
  exit 1
fi

STAGE_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/agentbar-build.XXXXXX")"
STAGE_APP="${STAGE_ROOT}/${AGENTBAR_APP_NAME}"
mkdir -p "${STAGE_APP}/Contents/MacOS"
cp "${BINARY}" "${STAGE_APP}/Contents/MacOS/${AGENTBAR_EXECUTABLE_NAME}"
cp "${PACKAGE_DIR}/AppBundle/Info.plist" "${STAGE_APP}/Contents/Info.plist"
chmod +x "${STAGE_APP}/Contents/MacOS/${AGENTBAR_EXECUTABLE_NAME}"

if [[ "${CODESIGN_IDENTITY}" != "none" ]]; then
  echo "Signing ${AGENTBAR_APP_NAME}..." >&2
fi
agentbar_sign_app_bundle "${STAGE_APP}" "${CODESIGN_IDENTITY}"
agentbar_atomic_replace_app "${STAGE_APP}" "${APP_DIR}"

BUILT_ARCHS="$(agentbar_binary_archs "${APP_DIR}/Contents/MacOS/${AGENTBAR_EXECUTABLE_NAME}")"
BUILT_VERSION="$(agentbar_bundle_version "${APP_DIR}")"
SIGN_LABEL="${CODESIGN_IDENTITY}"
if [[ "${SIGN_LABEL}" == "-" ]]; then
  SIGN_LABEL="ad-hoc (-)"
fi

echo "Built ${APP_DIR} (version: ${BUILT_VERSION}, arch: ${BUILT_ARCHS}, sign: ${SIGN_LABEL})"
