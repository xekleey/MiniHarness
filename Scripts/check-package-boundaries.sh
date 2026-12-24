#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PKG_DIR="$ROOT_DIR/MiniHarnessKit"
APP_SRC_DIR="$ROOT_DIR/App/MiniHarness"
PBXPROJ="$ROOT_DIR/App/MiniHarness.xcodeproj/project.pbxproj"

echo "[1/5] Checking MiniHarnessKit target dependency graph..."
DUMP_JSON="$(swift package --package-path "$PKG_DIR" dump-package)"
export DUMP_JSON
python3 -c '
import json
import os
import sys

pkg = json.loads(os.environ["DUMP_JSON"])
targets = {t["name"]: t for t in pkg.get("targets", [])}

expected = {
    "MiniRuntimeSPI": set(),
    "MiniAgentCore": {"MiniRuntimeSPI"},
    "MiniTerminalUI": {"MiniRuntimeSPI"},
    "MiniRuntimeTesting": {"MiniRuntimeSPI"},
}

errors = []
for name, allowed_deps in expected.items():
    if name not in targets:
        errors.append(f"Missing required target: {name}")
        continue
    actual_deps = set()
    for dep in targets[name].get("dependencies", []):
        if "byName" in dep:
            actual_deps.add(dep["byName"][0])
        elif "target" in dep:
            actual_deps.add(dep["target"][0])
        elif "product" in dep:
            actual_deps.add(dep["product"][0])
        else:
            actual_deps.add(str(dep))
    if actual_deps != allowed_deps:
        errors.append(
            f"Target \"{name}\" has dependencies {sorted(actual_deps)}, expected {sorted(allowed_deps)}"
        )

if errors:
    for err in errors:
        print(f"ERROR: {err}", file=sys.stderr)
    sys.exit(1)

print("OK: Target dependency graph matches MiniHarness architecture invariants.")
' <<< ""

echo "[2/5] Checking pure-Swift boundary rules (no ISH, Microterm, WebKit, UIKit, or test-lib leakage in SPI/AgentCore)..."
if grep -rnE '\b(ISHKernel|ISHShellExecutor|fakefs_|WebKitRuntimeHost|WebKitHTTPAssetPolicy|LoopbackSSRFGuard|HostPathSecurityPolicy|MicrotermRuntimeAdapter|MicrotermDualChannelTransport|MicrotermWasiFSHandler|MicrotermSparseDiskStore|MicrotermL2NetworkProxy|MicrotermGuestVFSBridge|mt_net_|import[[:space:]]+WebKit|import[[:space:]]+UIKit|import[[:space:]]+SwiftUI|import[[:space:]]+MiniRuntimeTesting)\b' \
    "$PKG_DIR/Sources/MiniRuntimeSPI" \
    "$PKG_DIR/Sources/MiniAgentCore"; then
    echo "ERROR: Forbidden platform, UI, runtime-specific, or test symbol leaked into MiniRuntimeSPI / MiniAgentCore." >&2
    exit 1
fi
echo "OK: Zero forbidden symbol leakage in MiniRuntimeSPI / MiniAgentCore."

echo "[3/5] Checking production App source has zero references to MiniRuntimeTesting..."
if grep -rnE '\b(MiniRuntimeTesting|InMemoryMockRuntime|RuntimeContractTestSuite)\b' "$APP_SRC_DIR"; then
    echo "ERROR: Production App sources must not import or reference MiniRuntimeTesting." >&2
    exit 1
fi
echo "OK: Production App sources are free of test-support imports."

echo "[4/5] Checking Xcode MiniHarness App target does not link MiniRuntimeTesting..."
export PBXPROJ
python3 -c '
import os
import re
import sys

with open(os.environ["PBXPROJ"], "r", encoding="utf-8") as f:
    text = f.read()

# Locate PBXNativeTarget block for MiniHarness (application target).
target_pattern = re.compile(
    r"([A-F0-9]+)\s*/\*\s*MiniHarness\s*\*/\s*=\s*\{\s*isa = PBXNativeTarget;(.*?)\n\t\t\};",
    re.S,
)
match = target_pattern.search(text)
if not match:
    print("ERROR: Could not locate MiniHarness PBXNativeTarget in project.pbxproj.", file=sys.stderr)
    sys.exit(1)

target_body = match.group(2)
if "MiniRuntimeTesting" in target_body:
    print("ERROR: MiniHarness App target packageProductDependencies must not include MiniRuntimeTesting.", file=sys.stderr)
    sys.exit(1)

# Locate its Frameworks build phase and verify MiniRuntimeTesting is absent there too.
fw_phase_match = re.search(r"([A-F0-9]+)\s*/\*\s*Frameworks\s*\*/", target_body)
if not fw_phase_match:
    print("ERROR: Could not locate Frameworks build phase for MiniHarness target.", file=sys.stderr)
    sys.exit(1)

fw_phase_id = fw_phase_match.group(1)
phase_pattern = re.compile(
    rf"{fw_phase_id}\s*/\*\s*Frameworks\s*\*/\s*=\s*\{{\s*isa = PBXFrameworksBuildPhase;(.*?)\n\t\t\}};",
    re.S,
)
phase_match = phase_pattern.search(text)
if not phase_match:
    print("ERROR: Could not parse Frameworks build phase block.", file=sys.stderr)
    sys.exit(1)

if "MiniRuntimeTesting" in phase_match.group(1):
    print("ERROR: MiniHarness App target Frameworks build phase must not link MiniRuntimeTesting.", file=sys.stderr)
    sys.exit(1)

print("OK: MiniHarness App target does not link MiniRuntimeTesting.")
' <<< ""

echo "[5/5] Checking App-internal runtime module isolation boundaries..."
if [ -d "$APP_SRC_DIR/RuntimeWebKitPolicy" ]; then
    if grep -rnE --include='*.swift' '\b(MicrotermRuntimeAdapter|MicrotermDualChannelTransport|MicrotermWasiFSHandler|MicrotermSparseDiskStore|MicrotermL2NetworkProxy|mt_net_)\b' \
        "$APP_SRC_DIR/RuntimeWebKitPolicy"; then
        echo "ERROR: RuntimeWebKitPolicy must remain pure policy with zero references to concrete runtime backends." >&2
        exit 1
    fi
fi
if [ -d "$APP_SRC_DIR/Platform" ]; then
    if grep -rnE --include='*.swift' '\b(MicrotermRuntimeAdapter|MicrotermL2NetworkProxy|mt_net_)\b' \
        "$APP_SRC_DIR/Platform"; then
        echo "ERROR: Platform layer must depend only on MiniRuntimeSPI and Runtime/ protocols, never concrete runtime adapters." >&2
        exit 1
    fi
fi
echo "OK: App-internal runtime isolation boundaries verified."
