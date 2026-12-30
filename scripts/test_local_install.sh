#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

ALL_SCRIPTS=(
  "${ROOT}/install.sh"
  "${ROOT}/uninstall.sh"
  "${ROOT}/scripts/lib_install_common.sh"
  "${ROOT}/scripts/build_touchbar_helper.sh"
  "${ROOT}/scripts/install_touchbar_helper.sh"
  "${ROOT}/scripts/start_touchbar_helper.sh"
  "${ROOT}/scripts/uninstall_touchbar_helper.sh"
  "${ROOT}/scripts/verify_touchbar_helper.sh"
  "${ROOT}/scripts/package_release.sh"
  "${ROOT}/packaging/install_release.sh"
)

TEST_ROOT=""
cleanup() {
  if [[ -n "${TEST_ROOT}" && -d "${TEST_ROOT}" ]]; then
    rm -rf "${TEST_ROOT}"
  fi
}
trap cleanup EXIT

TEST_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/agentbar-local-install-test.XXXXXX")"
MOCK_BIN="${TEST_ROOT}/mock-bin"
STATE_DIR="${TEST_ROOT}/state"
LOG_FILE="${STATE_DIR}/calls.log"
mkdir -p "${MOCK_BIN}" "${STATE_DIR}"

PASS=0
FAIL=0

pass() {
  PASS=$((PASS + 1))
  printf '[PASS] %s\n' "$1"
}

fail() {
  FAIL=$((FAIL + 1))
  printf '[FAIL] %s\n' "$1" >&2
}

assert_eq() {
  local expected="$1" actual="$2" msg="$3"
  if [[ "${expected}" == "${actual}" ]]; then
    pass "${msg}"
  else
    fail "${msg} (expected='${expected}', actual='${actual}')"
  fi
}

assert_contains() {
  local haystack="$1" needle="$2" msg="$3"
  if [[ "${haystack}" == *"${needle}"* ]]; then
    pass "${msg}"
  else
    fail "${msg} (missing '${needle}')"
  fi
}

assert_not_contains() {
  local haystack="$1" needle="$2" msg="$3"
  if [[ "${haystack}" != *"${needle}"* ]]; then
    pass "${msg}"
  else
    fail "${msg} (unexpectedly contained '${needle}')"
  fi
}

assert_file_exists() {
  local path="$1" msg="$2"
  if [[ -e "${path}" ]]; then
    pass "${msg}"
  else
    fail "${msg} (missing ${path})"
  fi
}

assert_file_absent() {
  local path="$1" msg="$2"
  if [[ ! -e "${path}" ]]; then
    pass "${msg}"
  else
    fail "${msg} (still exists: ${path})"
  fi
}

assert_rc() {
  local expected="$1" actual="$2" msg="$3"
  if [[ "${expected}" -eq "${actual}" ]]; then
    pass "${msg}"
  else
    fail "${msg} (expected rc=${expected}, actual rc=${actual})"
  fi
}

# Create mock macOS toolchain scripts.
cat > "${MOCK_BIN}/uname" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
case "${1:-}" in
  -s) echo "${MOCK_UNAME_S:-Darwin}" ;;
  -m) echo "${MOCK_UNAME_M:-arm64}" ;;
  *) /usr/bin/uname "$@" ;;
esac
MOCK

cat > "${MOCK_BIN}/sw_vers" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
if [[ "${1:-}" == "-productVersion" ]]; then
  echo "${MOCK_MACOS_VERSION:-14.5}"
else
  echo "ProductName: macOS"
  echo "ProductVersion: ${MOCK_MACOS_VERSION:-14.5}"
fi
MOCK

cat > "${MOCK_BIN}/sysctl" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
if [[ "${1:-}" == "-n" && "${2:-}" == "hw.optional.arm64" ]]; then
  echo "${MOCK_ROSETTA_ARM64:-0}"
elif [[ "${1:-}" == "-n" && "${2:-}" == "hw.ncpu" ]]; then
  echo "${MOCK_NCPU:-4}"
else
  echo "0"
fi
MOCK

cat > "${MOCK_BIN}/xcode-select" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
if [[ "${MOCK_CLT_MISSING:-0}" == "1" ]]; then
  exit 2
fi
echo "${MOCK_DEV_DIR:-${AGENTBAR_CLT_DIR:-/Library/Developer/CommandLineTools}}"
MOCK

cat > "${MOCK_BIN}/xcrun" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
if [[ "${1:-}" == "--sdk" && "${2:-}" == "macosx" && "${3:-}" == "--show-sdk-platform-path" ]]; then
  if [[ "${MOCK_NO_SWIFTPM:-0}" == "1" ]]; then
    exit 1
  fi
  echo "/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform"
  exit 0
fi
if [[ "${1:-}" == "--sdk" && "${2:-}" == "macosx" && "${3:-}" == "--show-sdk-path" ]]; then
  if [[ "${MOCK_SDK_MISSING:-0}" == "1" ]]; then
    exit 1
  fi
  echo "/Library/Developer/CommandLineTools/SDKs/MacOSX.sdk"
  exit 0
fi
exit 0
MOCK

cat > "${MOCK_BIN}/swift" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
echo "swift $*" >> "${MOCK_LOG_FILE}"
if [[ "${MOCK_BUILD_FAIL:-0}" == "1" ]]; then
  echo "simulated swift build failure" >&2
  exit 1
fi
archs=""
show_bin=0
pkg_path=""
cfg="release"
prev=""
for arg in "$@"; do
  if [[ "${prev}" == "--arch" ]]; then
    if [[ -n "${archs}" ]]; then
      archs="${archs} ${arg}"
    else
      archs="${arg}"
    fi
  elif [[ "${prev}" == "--package-path" ]]; then
    pkg_path="${arg}"
  elif [[ "${prev}" == "-c" ]]; then
    cfg="${arg}"
  fi
  if [[ "${arg}" == "--show-bin-path" ]]; then
    show_bin=1
  fi
  prev="${arg}"
done
bin_dir="${MOCK_STATE_DIR}/swiftpm-bin/${cfg}"
if [[ "${show_bin}" -eq 1 ]]; then
  echo "${bin_dir}"
  exit 0
fi
mkdir -p "${bin_dir}"
cat > "${bin_dir}/CodexTouchBarHelper" <<BIN
#!/usr/bin/env bash
# MOCK_ARCHS=${archs}
# MOCK_VERSION=${MOCK_BUILD_TAG:-new}
if [[ "\${1:-}" == "--harnesses-json" ]]; then
  if [[ "\${MOCK_CLI_FAIL:-0}" == "1" ]]; then
    echo "simulated cli failure" >&2
    exit 9
  fi
  printf '{"enabledHarnesses":["codex"],"refreshIntervalSeconds":30,"accessibilityTrusted":false,"harnesses":{}}\n'
  exit 0
fi
exit 0
BIN
chmod +x "${bin_dir}/CodexTouchBarHelper"
MOCK

cat > "${MOCK_BIN}/swiftc" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
echo "swiftc $*" >> "${MOCK_LOG_FILE}"
if [[ "${MOCK_BUILD_FAIL:-0}" == "1" ]]; then
  echo "simulated swiftc failure" >&2
  exit 1
fi
target=""
out=""
prev=""
for arg in "$@"; do
  if [[ "${prev}" == "-target" ]]; then
    target="${arg}"
  elif [[ "${prev}" == "-o" ]]; then
    out="${arg}"
  fi
  prev="${arg}"
done
arch="${target%%-*}"
mkdir -p "$(dirname "${out}")"
if [[ "${out}" == *.a ]]; then
  printf 'MOCK_LIB_ARCH=%s\n' "${arch}" > "${out}"
else
  cat > "${out}" <<BIN
#!/usr/bin/env bash
# MOCK_ARCHS=${arch}
# MOCK_VERSION=${MOCK_BUILD_TAG:-direct}
if [[ "\${1:-}" == "--harnesses-json" ]]; then
  printf '{"enabledHarnesses":["codex"],"refreshIntervalSeconds":30,"accessibilityTrusted":false,"harnesses":{}}\n'
  exit 0
fi
exit 0
BIN
  chmod +x "${out}"
fi
MOCK

cat > "${MOCK_BIN}/lipo" <<'MOCK'
#!/usr/bin/env python3
import os, re, stat, sys

def read_archs(path):
    with open(path, "r", encoding="utf-8", errors="ignore") as f:
        text = f.read(4096)
    m = re.search(r"MOCK_ARCHS=([^\n]+)", text)
    if m:
        return m.group(1).strip().split()
    return ["unknown"]

args = sys.argv[1:]
with open(os.environ["MOCK_LOG_FILE"], "a", encoding="utf-8") as log:
    log.write("lipo " + " ".join(args) + "\n")

if len(args) == 2 and args[0] == "-archs":
    print(" ".join(read_archs(args[1])))
elif len(args) >= 4 and args[0] == "-create" and args[1] == "-output":
    out = args[2]
    inputs = args[3:]
    archs = []
    for p in inputs:
        for a in read_archs(p):
            if a not in archs:
                archs.append(a)
    os.makedirs(os.path.dirname(out), exist_ok=True)
    with open(out, "w", encoding="utf-8") as f:
        f.write("#!/usr/bin/env bash\n")
        f.write(f"# MOCK_ARCHS={' '.join(archs)}\n")
        f.write("# MOCK_VERSION=universal-lipo\n")
        f.write('if [[ "${1:-}" == "--harnesses-json" ]]; then\n')
        f.write('  printf \'{"enabledHarnesses":["codex"],"harnesses":{}}\\n\'\n')
        f.write('  exit 0\n')
        f.write('fi\nexit 0\n')
    os.chmod(out, os.stat(out).st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)
else:
    sys.exit(1)
MOCK

cat > "${MOCK_BIN}/xattr" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
echo "xattr $*" >> "${MOCK_LOG_FILE}"
MOCK

cat > "${MOCK_BIN}/codesign" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
echo "codesign $*" >> "${MOCK_LOG_FILE}"
if [[ "${1:-}" == "--force" ]]; then
  identity=""
  app=""
  prev=""
  for arg in "$@"; do
    if [[ "${prev}" == "--sign" ]]; then
      identity="${arg}"
    fi
    prev="${arg}"
    app="${arg}"
  done
  printf '%s\n' "${identity}" > "${app}/Contents/.mock_codesign"
  exit 0
fi
if [[ "${1:-}" == "--verify" ]]; then
  if [[ "${MOCK_CODESIGN_FAIL_VERIFY:-0}" == "1" ]]; then
    exit 1
  fi
  app="${@: -1}"
  [[ -s "${app}/Contents/.mock_codesign" ]]
  exit $?
fi
exit 1
MOCK

cat > "${MOCK_BIN}/plutil" <<'MOCK'
#!/usr/bin/env python3
import json, plistlib, sys

args = sys.argv[1:]
if len(args) == 2 and args[0] == "-lint":
    path = args[1]
    try:
        with open(path, "rb") as f:
            data = f.read()
        if path.endswith(".plist"):
            plistlib.loads(data)
        else:
            try:
                plistlib.loads(data)
            except Exception:
                json.loads(data.decode("utf-8"))
        sys.exit(0)
    except Exception as e:
        sys.stderr.write(str(e) + "\n")
        sys.exit(1)

if len(args) == 4 and args[0] == "-extract" and args[2] == "raw":
    key_path, path = args[1], args[3]
    try:
        with open(path, "rb") as f:
            data = f.read()
        if path.endswith(".json"):
            obj = json.loads(data.decode("utf-8"))
        else:
            obj = plistlib.loads(data)
        cur = obj
        for part in key_path.split("."):
            if isinstance(cur, list):
                cur = cur[int(part)]
            else:
                cur = cur[part]
        print(cur)
        sys.exit(0)
    except Exception:
        sys.exit(1)

sys.exit(1)
MOCK

cat > "${MOCK_BIN}/ditto" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
cp -R "$1" "$2"
MOCK

cat > "${MOCK_BIN}/launchctl" <<'MOCK'
#!/usr/bin/env python3
import os, plistlib, sys

args = sys.argv[1:]
state_dir = os.environ["MOCK_STATE_DIR"]
loaded_file = os.path.join(state_dir, "loaded.txt")
running_file = os.path.join(state_dir, "running.txt")
with open(os.environ["MOCK_LOG_FILE"], "a", encoding="utf-8") as log:
    log.write("launchctl " + " ".join(args) + "\n")

def read_lines(path):
    if not os.path.exists(path):
        return []
    with open(path, "r", encoding="utf-8") as f:
        return [l.strip() for l in f if l.strip()]

def write_lines(path, lines):
    with open(path, "w", encoding="utf-8") as f:
        for l in lines:
            f.write(l + "\n")

cmd = args[0] if args else ""
if cmd == "bootstrap" and len(args) >= 3:
    plist = args[2]
    with open(plist, "rb") as f:
        obj = plistlib.loads(f.read())
    label = obj["Label"]
    exe = obj["ProgramArguments"][0]
    svc = f"{args[1]}/{label}"
    loaded = [l for l in read_lines(loaded_file) if not l.startswith(svc + "\t")]
    loaded.append(f"{svc}\t{exe}")
    write_lines(loaded_file, loaded)
    if os.environ.get("MOCK_LAUNCHCTL_START_FAIL", "0") != "1":
        running = read_lines(running_file)
        if exe not in running:
            running.append(exe)
            write_lines(running_file, running)
elif cmd == "bootout" and len(args) >= 3:
    plist = args[2]
    if os.path.exists(plist):
        with open(plist, "rb") as f:
            obj = plistlib.loads(f.read())
        label = obj["Label"]
        exe = obj["ProgramArguments"][0]
        svc = f"{args[1]}/{label}"
        write_lines(loaded_file, [l for l in read_lines(loaded_file) if not l.startswith(svc + "\t")])
        write_lines(running_file, [r for r in read_lines(running_file) if r != exe])
elif cmd == "enable":
    pass
elif cmd == "kickstart" and len(args) >= 2:
    svc = args[-1]
    for l in read_lines(loaded_file):
        parts = l.split("\t", 1)
        if parts[0] == svc and len(parts) == 2:
            exe = parts[1]
            if os.environ.get("MOCK_LAUNCHCTL_START_FAIL", "0") != "1":
                running = read_lines(running_file)
                if exe not in running:
                    running.append(exe)
                    write_lines(running_file, running)
elif cmd == "print" and len(args) >= 2:
    svc = args[1]
    for l in read_lines(loaded_file):
        if l.startswith(svc + "\t"):
            print("state = running")
            sys.exit(0)
    sys.exit(113)
MOCK

cat > "${MOCK_BIN}/pgrep" <<'MOCK'
#!/usr/bin/env python3
import os, re, sys

args = sys.argv[1:]
pattern = args[-1] if args else ""
running_file = os.path.join(os.environ["MOCK_STATE_DIR"], "running.txt")
if not os.path.exists(running_file):
    sys.exit(1)
with open(running_file, "r", encoding="utf-8") as f:
    lines = [l.strip() for l in f if l.strip()]
rx = re.compile(pattern)
matches = []
for idx, line in enumerate(lines, start=1001):
    if rx.fullmatch(line):
        matches.append(str(idx))
if matches:
    for m in matches:
        print(m)
    sys.exit(0)
sys.exit(1)
MOCK

cat > "${MOCK_BIN}/pkill" <<'MOCK'
#!/usr/bin/env python3
import os, re, sys

args = sys.argv[1:]
pattern = args[-1] if args else ""
with open(os.environ["MOCK_LOG_FILE"], "a", encoding="utf-8") as log:
    log.write("pkill " + " ".join(args) + "\n")
running_file = os.path.join(os.environ["MOCK_STATE_DIR"], "running.txt")
if not os.path.exists(running_file):
    sys.exit(1)
with open(running_file, "r", encoding="utf-8") as f:
    lines = [l.strip() for l in f if l.strip()]
rx = re.compile(pattern)
remaining = [line for line in lines if not rx.fullmatch(line)]
if len(remaining) == len(lines):
    sys.exit(1)
with open(running_file, "w", encoding="utf-8") as f:
    for l in remaining:
        f.write(l + "\n")
sys.exit(0)
MOCK

cat > "${MOCK_BIN}/open" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
echo "open $*" >> "${MOCK_LOG_FILE}"
app="${@: -1}"
exe="${app}/Contents/MacOS/CodexTouchBarHelper"
if [[ -x "${exe}" ]]; then
  printf '%s\n' "${exe}" >> "${MOCK_STATE_DIR}/running.txt"
fi
MOCK

cat > "${MOCK_BIN}/sleep" <<'MOCK'
#!/usr/bin/env bash
exit 0
MOCK

cat > "${MOCK_BIN}/zip" <<'MOCK'
#!/usr/bin/env python3
import os, sys, zipfile

args = sys.argv[1:]
# Expected: -qry <zip_path> <folder_name>
zip_path = args[-2]
folder = args[-1]
with zipfile.ZipFile(zip_path, "w", zipfile.ZIP_DEFLATED) as zf:
    for root, dirs, files in os.walk(folder):
        for name in sorted(files):
            full = os.path.join(root, name)
            info = zipfile.ZipInfo.from_file(full, full)
            with open(full, "rb") as f:
                zf.writestr(info, f.read())
MOCK

cat > "${MOCK_BIN}/shasum" <<'MOCK'
#!/usr/bin/env python3
import hashlib, sys

target = sys.argv[-1]
h = hashlib.sha256()
with open(target, "rb") as f:
    for chunk in iter(lambda: f.read(65536), b""):
        h.update(chunk)
print(f"{h.hexdigest()}  {target}")
MOCK

chmod +x "${MOCK_BIN}/"*

export AGENTBAR_UNAME="${MOCK_BIN}/uname"
export AGENTBAR_SW_VERS="${MOCK_BIN}/sw_vers"
export AGENTBAR_SYSCTL="${MOCK_BIN}/sysctl"
export AGENTBAR_XCODE_SELECT="${MOCK_BIN}/xcode-select"
export AGENTBAR_XCRUN="${MOCK_BIN}/xcrun"
export AGENTBAR_SWIFT="${MOCK_BIN}/swift"
export AGENTBAR_SWIFTC="${MOCK_BIN}/swiftc"
export AGENTBAR_LIPO="${MOCK_BIN}/lipo"
export AGENTBAR_CODESIGN="${MOCK_BIN}/codesign"
export AGENTBAR_XATTR="${MOCK_BIN}/xattr"
export AGENTBAR_PLUTIL="${MOCK_BIN}/plutil"
export AGENTBAR_DITTO="${MOCK_BIN}/ditto"
export AGENTBAR_LAUNCHCTL="${MOCK_BIN}/launchctl"
export AGENTBAR_PGREP="${MOCK_BIN}/pgrep"
export AGENTBAR_PKILL="${MOCK_BIN}/pkill"
export AGENTBAR_OPEN="${MOCK_BIN}/open"
export AGENTBAR_SLEEP="${MOCK_BIN}/sleep"
export AGENTBAR_ZIP="${MOCK_BIN}/zip"
export AGENTBAR_SHASUM="${MOCK_BIN}/shasum"
export AGENTBAR_CLT_DIR="${TEST_ROOT}/clt"
export MOCK_STATE_DIR="${STATE_DIR}"
export MOCK_LOG_FILE="${LOG_FILE}"

reset_state() {
  rm -rf "${STATE_DIR:?}/"*
  mkdir -p "${STATE_DIR}"
  : > "${LOG_FILE}"
}

make_home() {
  local name="$1"
  local h="${TEST_ROOT}/home-${name}"
  rm -rf "${h}"
  mkdir -p "${h}/.codex"
  printf '{"tokens":{"access_token":"SUPER_SECRET_SENTINEL_12345"}}\n' > "${h}/.codex/auth.json"
  printf '%s\n' "${h}"
}

# Static checks: bash -n syntax and no Bash 4+ constructs.
for script in "${ALL_SCRIPTS[@]}"; do
  if bash -n "${script}"; then
    pass "bash -n passed: ${script#"${ROOT}/"}"
  else
    fail "bash -n failed: ${script#"${ROOT}/"}"
  fi
done

if grep -En 'declare[[:space:]]+-A|\bmapfile\b|\breadarray\b|local[[:space:]]+-n|\$\{[A-Za-z_][A-Za-z0-9_]*,,\}|\$\{[A-Za-z_][A-Za-z0-9_]*\^\^\}|\|&|;;&|;&|\$\{[A-Za-z_][A-Za-z0-9_]*\[-1\]\}' "${ALL_SCRIPTS[@]}"; then
  fail "Found Bash 4+ syntax in scripts"
else
  pass "No Bash 4+ syntax found (Bash 3.2 compatible)"
fi

# Verify standalone release scripts do not source lib_install_common.sh.
if grep -En '^[[:space:]]*(source|\.)[[:space:]].*lib_install_common\.sh' "${ROOT}/scripts/uninstall_touchbar_helper.sh" "${ROOT}/packaging/install_release.sh"; then
  fail "Standalone release script must not source lib_install_common.sh"
else
  pass "Standalone release scripts are self-contained"
fi

# 1. --help on every executable script exits 0.
for script in \
  "${ROOT}/install.sh" \
  "${ROOT}/uninstall.sh" \
  "${ROOT}/scripts/build_touchbar_helper.sh" \
  "${ROOT}/scripts/install_touchbar_helper.sh" \
  "${ROOT}/scripts/start_touchbar_helper.sh" \
  "${ROOT}/scripts/uninstall_touchbar_helper.sh" \
  "${ROOT}/scripts/verify_touchbar_helper.sh" \
  "${ROOT}/scripts/package_release.sh" \
  "${ROOT}/packaging/install_release.sh"; do
  if "${script}" --help >/dev/null; then
    pass "--help exited 0: ${script#"${ROOT}/"}"
  else
    fail "--help failed: ${script#"${ROOT}/"}"
  fi
done

# 2. Non-macOS host fails preflight with exit 4.
reset_state
H="$(make_home linux)"
rc=0
HOME="${H}" MOCK_UNAME_S=Linux "${ROOT}/install.sh" >/dev/null 2>&1 || rc=$?
assert_rc 4 "${rc}" "Non-macOS host fails preflight with exit 4"

# 3. macOS 11.7 fails preflight with exit 4.
reset_state
H="$(make_home mac11)"
rc=0
HOME="${H}" MOCK_MACOS_VERSION=11.7 "${ROOT}/install.sh" >/dev/null 2>&1 || rc=$?
assert_rc 4 "${rc}" "macOS 11.7 fails preflight with exit 4"

# 4. Missing Xcode CLT fails preflight with exit 3 and mentions xcode-select --install.
reset_state
H="$(make_home noclt)"
rc=0
out="$(HOME="${H}" MOCK_CLT_MISSING=1 "${ROOT}/install.sh" 2>&1)" || rc=$?
assert_rc 3 "${rc}" "Missing Xcode CLT fails preflight with exit 3"
assert_contains "${out}" "xcode-select --install" "Missing Xcode CLT mentions xcode-select --install"

# 5. Apple Silicon (arm64) full ./install.sh (SwiftPM) + secret redaction check.
reset_state
H="$(make_home arm64)"
out="$(HOME="${H}" MOCK_UNAME_M=arm64 "${ROOT}/install.sh" 2>&1)"
APP="${H}/Applications/CodexTouchBarHelper.app"
PLIST="${H}/Library/LaunchAgents/com.local.codex-touchbar-helper.plist"
assert_file_exists "${APP}/Contents/MacOS/CodexTouchBarHelper" "arm64 install creates executable"
assert_file_exists "${APP}/Contents/Info.plist" "arm64 install copies Info.plist"
assert_file_exists "${PLIST}" "arm64 install writes LaunchAgent plist"
assert_contains "$(cat "${LOG_FILE}")" "xattr -cr" "arm64 install strips xattrs"
assert_contains "$(cat "${LOG_FILE}")" "codesign --force --deep --sign -" "arm64 install runs ad-hoc codesign"
assert_contains "$(cat "${LOG_FILE}")" "codesign --verify --deep --strict" "arm64 install verifies codesign"
assert_contains "$(cat "${PLIST}")" "/opt/homebrew/bin" "LaunchAgent plist includes /opt/homebrew/bin in PATH"
assert_contains "${out}" "Read-only CLI probe (--harnesses-json) succeeded" "arm64 install runs read-only CLI probe"
assert_not_contains "${out}" "SUPER_SECRET_SENTINEL_12345" "auth.json secret sentinel never appears in output"
"${MOCK_BIN}/plutil" -lint "${PLIST}" >/dev/null && pass "arm64 LaunchAgent plist passes plutil -lint"

# 6. Intel Mac (x86_64) full ./install.sh.
reset_state
H="$(make_home intel)"
out="$(HOME="${H}" MOCK_UNAME_M=x86_64 MOCK_ROSETTA_ARM64=0 "${ROOT}/install.sh" 2>&1)"
assert_contains "$(cat "${LOG_FILE}")" "--arch x86_64" "Intel host builds with --arch x86_64"
assert_contains "${out}" "Binary architectures (x86_64) match host (x86_64)" "Intel host verifies x86_64 binary"

# 7. Rosetta 2 detection (uname -m=x86_64, hw.optional.arm64=1 -> arm64).
reset_state
H="$(make_home rosetta)"
out="$(HOME="${H}" MOCK_UNAME_M=x86_64 MOCK_ROSETTA_ARM64=1 "${ROOT}/install.sh" 2>&1)"
assert_contains "$(cat "${LOG_FILE}")" "--arch arm64" "Rosetta 2 host resolves native arch to arm64"
assert_contains "${out}" "Binary architectures (arm64) match host (arm64)" "Rosetta 2 host verifies arm64 binary"

# 8a. universal build via SwiftPM.
reset_state
H="$(make_home univ-spm)"
out="$(HOME="${H}" MOCK_UNAME_M=arm64 "${ROOT}/install.sh" --arch universal 2>&1)"
assert_contains "$(cat "${LOG_FILE}")" "--arch arm64 --arch x86_64" "universal SwiftPM build passes both arches"
assert_eq "arm64 x86_64" "$("${MOCK_BIN}/lipo" -archs "${H}/Applications/CodexTouchBarHelper.app/Contents/MacOS/CodexTouchBarHelper")" "universal SwiftPM output contains both arches"

# 8b. universal build via direct swiftc fallback + lipo -create.
reset_state
H="$(make_home univ-direct)"
HOME="${H}" MOCK_UNAME_M=arm64 MOCK_NO_SWIFTPM=1 "${ROOT}/scripts/build_touchbar_helper.sh" --arch universal --app-dir "${H}/Apps/Custom.app" >/dev/null
calls="$(cat "${LOG_FILE}")"
assert_contains "${calls}" "arm64-apple-macosx12.0" "direct universal builds arm64 slice"
assert_contains "${calls}" "x86_64-apple-macosx12.0" "direct universal builds x86_64 slice"
assert_contains "${calls}" "lipo -create" "direct universal merges slices with lipo -create"
assert_eq "arm64 x86_64" "$("${MOCK_BIN}/lipo" -archs "${H}/Apps/Custom.app/Contents/MacOS/CodexTouchBarHelper")" "direct universal output contains both arches"

# 9. Custom --sign-identity and --no-sign modes.
reset_state
H="$(make_home sign)"
HOME="${H}" "${ROOT}/install.sh" --sign-identity "Developer ID Application: Test" >/dev/null 2>&1
assert_contains "$(cat "${LOG_FILE}")" "--sign Developer ID Application: Test" "custom --sign-identity forwarded to codesign"
reset_state
H="$(make_home nosign)"
out="$(HOME="${H}" "${ROOT}/install.sh" --no-sign 2>&1)"
assert_contains "${out}" "skipping code signing" "--no-sign emits warning"
assert_not_contains "$(cat "${LOG_FILE}")" "codesign --force" "--no-sign skips codesign --force"

# 10. Custom --app-dir with spaces & '&', plus switching install paths stops old executable.
reset_state
H="$(make_home custom)"
CUSTOM_DIR_1="${H}/Custom & Apps"
CUSTOM_APP_1="${CUSTOM_DIR_1}/CodexTouchBarHelper.app"
CUSTOM_APP_2="${H}/Second Location/AgentBar.app"
HOME="${H}" "${ROOT}/install.sh" --app-dir "${CUSTOM_DIR_1}" >/dev/null 2>&1
PLIST="${H}/Library/LaunchAgents/com.local.codex-touchbar-helper.plist"
assert_file_exists "${CUSTOM_APP_1}/Contents/MacOS/CodexTouchBarHelper" "custom dir auto-appends CodexTouchBarHelper.app"
assert_contains "$(cat "${PLIST}")" "Custom &amp; Apps/CodexTouchBarHelper.app" "LaunchAgent plist XML-escapes '&'"
"${MOCK_BIN}/plutil" -lint "${PLIST}" >/dev/null && pass "custom dir LaunchAgent plist passes plutil -lint"

HOME="${H}" "${ROOT}/install.sh" --app-dir "${CUSTOM_APP_2}" >/dev/null 2>&1
assert_contains "$(cat "${LOG_FILE}")" "pkill -fx" "switching install path stops old executable"
assert_eq "${CUSTOM_APP_2}/Contents/MacOS/CodexTouchBarHelper" "$("${MOCK_BIN}/plutil" -extract ProgramArguments.0 raw "${PLIST}")" "LaunchAgent updated to second custom path"

# 11. Atomic replacement safety: failed build preserves existing working app.
reset_state
H="$(make_home atomic)"
HOME="${H}" MOCK_BUILD_TAG="v1-working" "${ROOT}/install.sh" >/dev/null 2>&1
APP="${H}/Applications/CodexTouchBarHelper.app"
rc=0
HOME="${H}" MOCK_BUILD_FAIL=1 MOCK_NO_SWIFTPM=1 "${ROOT}/install.sh" >/dev/null 2>&1 || rc=$?
if [[ "${rc}" -ne 0 ]]; then
  pass "failed build causes install.sh to exit non-zero"
else
  fail "failed build should exit non-zero"
fi
assert_contains "$(cat "${APP}/Contents/MacOS/CodexTouchBarHelper")" "MOCK_VERSION=v1-working" "failed build preserves previous working app bundle"

# 12. --no-launch-agent and --no-start modes + matching verification.
reset_state
H="$(make_home nola)"
HOME="${H}" "${ROOT}/install.sh" --no-launch-agent >/dev/null 2>&1
assert_file_exists "${H}/Applications/CodexTouchBarHelper.app/Contents/MacOS/CodexTouchBarHelper" "--no-launch-agent installs app"
assert_file_absent "${H}/Library/LaunchAgents/com.local.codex-touchbar-helper.plist" "--no-launch-agent skips plist creation"

reset_state
H="$(make_home nostart)"
HOME="${H}" "${ROOT}/install.sh" --no-start >/dev/null 2>&1
assert_file_exists "${H}/Library/LaunchAgents/com.local.codex-touchbar-helper.plist" "--no-start writes plist"
assert_eq "" "$(cat "${STATE_DIR}/running.txt" 2>/dev/null || true)" "--no-start does not launch helper"

# 13. --verify-only failure detection (arch mismatch, plist mismatch, bad signature).
reset_state
H="$(make_home verifyfail)"
HOME="${H}" MOCK_UNAME_M=arm64 "${ROOT}/install.sh" >/dev/null 2>&1
rc=0
out="$(HOME="${H}" MOCK_UNAME_M=x86_64 MOCK_ROSETTA_ARM64=0 "${ROOT}/install.sh" --verify-only 2>&1)" || rc=$?
assert_rc 1 "${rc}" "verify-only fails when arm64 binary is checked on Intel host"
assert_contains "${out}" "incompatible with host (x86_64)" "verify-only reports arch mismatch"

rc=0
out="$(HOME="${H}" MOCK_CODESIGN_FAIL_VERIFY=1 "${ROOT}/scripts/verify_touchbar_helper.sh" 2>&1)" || rc=$?
assert_rc 1 "${rc}" "verify fails when codesign verification fails"
assert_contains "${out}" "failed code signature verification" "verify reports signature failure"

# Stale LaunchAgent mismatch.
HOME="${H}" "${ROOT}/scripts/build_touchbar_helper.sh" --app-dir "${H}/Other/CodexTouchBarHelper.app" >/dev/null 2>&1
rc=0
out="$(HOME="${H}" "${ROOT}/scripts/verify_touchbar_helper.sh" --app-dir "${H}/Other/CodexTouchBarHelper.app" 2>&1)" || rc=$?
assert_rc 1 "${rc}" "verify fails on LaunchAgent executable mismatch"
assert_contains "${out}" "LaunchAgent executable mismatch" "verify reports LaunchAgent mismatch"

# 14. start_touchbar_helper.sh auto-detects custom APP_DIR from LaunchAgent plist.
reset_state
H="$(make_home start)"
CUSTOM_APP="${H}/My Tools/CodexTouchBarHelper.app"
HOME="${H}" "${ROOT}/install.sh" --app-dir "${CUSTOM_APP}" --no-start >/dev/null 2>&1
out="$(HOME="${H}" "${ROOT}/scripts/start_touchbar_helper.sh" 2>&1)"
assert_contains "${out}" "App bundle: ${CUSTOM_APP}" "start script auto-detects custom app path from LaunchAgent"
assert_contains "${out}" "is running" "start script confirms running helper"

# 15. Root ./uninstall.sh auto-detects custom APP_DIR and preserves ~/.codex data.
mkdir -p "${H}/.codex/touchbar-usage"
printf '{"keep":true}\n' > "${H}/.codex/touchbar-usage/config.json"
HOME="${H}" "${ROOT}/uninstall.sh" >/dev/null 2>&1
assert_file_absent "${CUSTOM_APP}" "uninstall removes custom app bundle"
assert_file_absent "${H}/Library/LaunchAgents/com.local.codex-touchbar-helper.plist" "uninstall removes LaunchAgent plist"
assert_file_exists "${H}/.codex/auth.json" "uninstall preserves ~/.codex/auth.json"
assert_file_exists "${H}/.codex/touchbar-usage/config.json" "uninstall preserves ~/.codex/touchbar-usage/config.json"

# 16. package_release.sh --arch universal & --arch x86_64, then standalone install/uninstall outside repo.
reset_state
DIST="${TEST_ROOT}/dist"
HOME="${TEST_ROOT}/home-pkg"
mkdir -p "${HOME}"
HOME="${HOME}" "${ROOT}/scripts/package_release.sh" --arch universal --dist-dir "${DIST}" >/dev/null
HOME="${HOME}" "${ROOT}/scripts/package_release.sh" --arch x86_64 --dist-dir "${DIST}" >/dev/null
UNIV_ZIP="$(find "${DIST}" -maxdepth 1 -name 'CodexTouchBarUsage-v*-universal.zip' | head -n 1)"
X86_ZIP="$(find "${DIST}" -maxdepth 1 -name 'CodexTouchBarUsage-v*-x86_64.zip' | head -n 1)"
assert_file_exists "${UNIV_ZIP}" "package_release creates universal zip"
assert_file_exists "${UNIV_ZIP}.sha256" "package_release creates universal .sha256"
assert_file_exists "${X86_ZIP}" "package_release creates x86_64 zip"

EXTRACT_DIR="${TEST_ROOT}/standalone-extract"
mkdir -p "${EXTRACT_DIR}"
python3 - "${UNIV_ZIP}" "${EXTRACT_DIR}" <<'PY'
import os, sys, zipfile
zip_path, dest = sys.argv[1], sys.argv[2]
with zipfile.ZipFile(zip_path, "r") as zf:
    for info in zf.infolist():
        target = zf.extract(info, dest)
        mode = (info.external_attr >> 16) & 0o777
        if mode:
            os.chmod(target, mode)
PY
PKG_FOLDER="$(find "${EXTRACT_DIR}" -mindepth 1 -maxdepth 1 -type d | head -n 1)"
STANDALONE_HOME="$(make_home standalone)"
RELEASE_APP="${STANDALONE_HOME}/Release Apps/CodexTouchBarHelper.app"
HOME="${STANDALONE_HOME}" "${PKG_FOLDER}/install.sh" --app-dir "${RELEASE_APP}" >/dev/null 2>&1
assert_file_exists "${RELEASE_APP}/Contents/MacOS/CodexTouchBarHelper" "standalone release install.sh works outside repo"
assert_file_exists "${STANDALONE_HOME}/Library/LaunchAgents/com.local.codex-touchbar-helper.plist" "standalone release install.sh registers LaunchAgent"
HOME="${STANDALONE_HOME}" "${PKG_FOLDER}/uninstall.sh" >/dev/null 2>&1
assert_file_absent "${RELEASE_APP}" "standalone release uninstall.sh removes custom app bundle"
assert_file_exists "${STANDALONE_HOME}/.codex/auth.json" "standalone release uninstall.sh preserves ~/.codex/auth.json"

# 17. --hold-option and --touchbar-mode config persistence & safety.
reset_state
H="$(make_home holdopt)"
AUTH_BEFORE="$(cat "${H}/.codex/auth.json")"
out="$(HOME="${H}" "${ROOT}/install.sh" --hold-option 2>&1)"
CFG="${H}/.codex/touchbar-usage/config.json"
assert_file_exists "${CFG}" "--hold-option creates config.json"
assert_eq "holdOption" "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["touchBarDisplayMode"])' "${CFG}")" "--hold-option persists touchBarDisplayMode=holdOption"
assert_contains "${out}" "Hold-Option mode" "--hold-option prints Hold-Option guidance"
assert_not_contains "${out}" "SUPER_SECRET_SENTINEL_12345" "--hold-option never exposes auth.json secret"

# Preserve existing keys when switching mode back to auto.
python3 - "${CFG}" <<'PY'
import json, sys
path = sys.argv[1]
data = json.load(open(path))
data["customKeep"] = {"answer": 42}
json.dump(data, open(path, "w"))
PY
HOME="${H}" "${ROOT}/install.sh" --touchbar-mode auto >/dev/null 2>&1
assert_eq "auto" "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["touchBarDisplayMode"])' "${CFG}")" "--touchbar-mode auto persists touchBarDisplayMode=auto"
assert_eq "42" "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["customKeep"]["answer"])' "${CFG}")" "--touchbar-mode preserves existing config keys"
assert_eq "${AUTH_BEFORE}" "$(cat "${H}/.codex/auth.json")" "--hold-option/--touchbar-mode never modifies auth.json"

# Reject invalid mode early.
rc=0
HOME="${H}" "${ROOT}/install.sh" --touchbar-mode invalid-mode >/dev/null 2>&1 || rc=$?
if [[ "${rc}" -ne 0 ]]; then
  pass "invalid --touchbar-mode exits non-zero"
else
  fail "invalid --touchbar-mode should exit non-zero"
fi

# Reject malformed JSON without overwriting.
printf '{broken-json\n' > "${CFG}"
rc=0
HOME="${H}" "${ROOT}/install.sh" --hold-option >/dev/null 2>&1 || rc=$?
if [[ "${rc}" -ne 0 ]]; then
  pass "malformed config.json causes --hold-option install to exit non-zero"
else
  fail "malformed config.json should cause --hold-option install to exit non-zero"
fi
assert_eq "{broken-json" "$(cat "${CFG}")" "malformed config.json is preserved untouched"

# 18. Direct swiftc build passes -j <ncpu> and honors AGENTBAR_FORCE_DIRECT_SWIFTC=1.
reset_state
H="$(make_home direct-j)"
out="$(HOME="${H}" MOCK_UNAME_M=x86_64 MOCK_ROSETTA_ARM64=0 MOCK_NCPU=6 AGENTBAR_FORCE_DIRECT_SWIFTC=1 \
  "${ROOT}/scripts/build_touchbar_helper.sh" --arch native --app-dir "${H}/Apps/Direct.app" 2>&1)"
calls="$(cat "${LOG_FILE}")"
assert_contains "${calls}" "swiftc -j 6" "direct swiftc build passes -j hw.ncpu"
assert_contains "${out}" "Compiling CodexTouchBarCore" "direct swiftc prints Core progress"
assert_contains "${out}" "Compiling CodexTouchBarHelper" "direct swiftc prints Helper progress"
assert_not_contains "${calls}" "swift build" "AGENTBAR_FORCE_DIRECT_SWIFTC=1 bypasses SwiftPM"

# Also check CLT-only message when platform path is unavailable.
reset_state
out="$(HOME="${H}" MOCK_UNAME_M=x86_64 MOCK_ROSETTA_ARM64=0 MOCK_NO_SWIFTPM=1 \
  "${ROOT}/scripts/build_touchbar_helper.sh" --arch native --app-dir "${H}/Apps/CLT.app" 2>&1)"
assert_contains "${out}" "Xcode Command Line Tools detected" "CLT-only toolchain prints clear direct build message"
assert_contains "$(cat "${LOG_FILE}")" "swiftc -j 4" "CLT-only direct swiftc defaults to mock hw.ncpu=4"

# 19. Stale CLT module.modulemap alongside bridging.modulemap fails preflight with exit 3 and fix command.
reset_state
STALE_CLT="${TEST_ROOT}/stale-clt"
mkdir -p "${STALE_CLT}/usr/include/swift"
: > "${STALE_CLT}/usr/include/swift/module.modulemap"
: > "${STALE_CLT}/usr/include/swift/bridging.modulemap"
rc=0
out="$(HOME="${H}" AGENTBAR_CLT_DIR="${STALE_CLT}" MOCK_DEV_DIR="${STALE_CLT}" \
  "${ROOT}/scripts/build_touchbar_helper.sh" --app-dir "${H}/Apps/Stale.app" 2>&1)" || rc=$?
assert_rc 3 "${rc}" "stale CLT module map conflict fails preflight with exit 3"
assert_contains "${out}" "SwiftBridging" "stale CLT conflict mentions SwiftBridging"
assert_contains "${out}" "sudo rm /Library/Developer/CommandLineTools/usr/include/swift/module.modulemap" "stale CLT conflict prints exact fix command"

printf '\nTest summary: %d passed, %d failed\n' "${PASS}" "${FAIL}"
if [[ "${FAIL}" -gt 0 ]]; then
  exit 1
fi
exit 0
