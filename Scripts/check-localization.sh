#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
XCSTRINGS="${ROOT_DIR}/App/MiniHarness/Resources/Localizable.xcstrings"

if [[ ! -f "${XCSTRINGS}" ]]; then
    echo "FAIL: Missing ${XCSTRINGS}"
    exit 1
fi

echo "[1/2] Auditing Localizable.xcstrings for stale, untranslated, duplicate, or mismatched keys..."
python3 - "${XCSTRINGS}" <<'PY'
import json, re, sys

path = sys.argv[1]
duplicates = []
def detect_dups(pairs):
    seen = set()
    for k, _ in pairs:
        if k in seen:
            duplicates.append(k)
        seen.add(k)
    return dict(pairs)

with open(path, "r", encoding="utf-8") as f:
    data = json.load(f, object_pairs_hook=detect_dups)

strings = data.get("strings", {})
required_langs = ("en", "zh-Hans")
spec_re = re.compile(r"%(?:\d+\$)?(?:ll|l|h|hh|z|t|j)?[dDuUxXoOfeEgGcCsSpaAF@]")

stale = []
missing = []
bad_state = []
spec_mismatch = []

for key, entry in strings.items():
    if entry.get("extractionState") == "stale":
        stale.append(key)
        continue
    if entry.get("shouldTranslate") is False:
        continue
    locs = entry.get("localizations", {})
    key_specs = sorted(re.sub(r"%\d+\$", "%", s) for s in spec_re.findall(key))
    for lang in required_langs:
        if lang not in locs:
            missing.append((key, lang))
            continue
        unit = locs[lang].get("stringUnit")
        if not unit:
            missing.append((key, lang))
            continue
        state = unit.get("state")
        if state != "translated":
            bad_state.append((key, lang, state))
        val = unit.get("value", "")
        val_specs = sorted(re.sub(r"%\d+\$", "%", s) for s in spec_re.findall(val))
        if key_specs != val_specs:
            spec_mismatch.append((key, lang, key_specs, val_specs))

errors = 0
if duplicates:
    print(f"FAIL: {len(duplicates)} duplicate key(s): {duplicates[:10]}")
    errors += len(duplicates)
if stale:
    print(f"FAIL: {len(stale)} stale key(s) in Localizable.xcstrings (first 10): {stale[:10]}")
    errors += len(stale)
if missing:
    print(f"FAIL: {len(missing)} missing translation(s) (first 10): {missing[:10]}")
    errors += len(missing)
if bad_state:
    print(f"FAIL: {len(bad_state)} non-translated state(s) (first 10): {bad_state[:10]}")
    errors += len(bad_state)
if spec_mismatch:
    print(f"FAIL: {len(spec_mismatch)} format specifier mismatch(es) (first 10): {spec_mismatch[:10]}")
    errors += len(spec_mismatch)

if errors > 0:
    sys.exit(1)

print(f"OK: {len(strings)} string catalog entries verified (0 stale, 0 untranslated, 0 specifier mismatches).")
PY

echo "[2/2] Validating xcstringstool compilation..."
if command -v xcrun >/dev/null 2>&1; then
    XCSTRINGSTOOL="$(xcrun --find xcstringstool 2>/dev/null || true)"
    if [[ -n "${XCSTRINGSTOOL}" ]]; then
        TMP_OUT="$(mktemp -d)"
        trap 'rm -rf "${TMP_OUT}"' EXIT
        "${XCSTRINGSTOOL}" compile --dry-run --output-directory "${TMP_OUT}" "${XCSTRINGS}" >/dev/null
        echo "OK: xcstringstool compile dry-run succeeded."
    else
        echo "SKIP: xcstringstool not found in active toolchain."
    fi
fi
