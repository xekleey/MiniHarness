#!/usr/bin/env bash
set -euo pipefail

# Export a clean, history-free public release snapshot for MiniHarness (Private Dev -> Public Mirror).
#
# Guarantees:
# - Exports strictly from `git archive HEAD` (never includes untracked or gitignored local files).
# - Preserves any submodule gitlink commits if present.
# - Strips personal Apple `DEVELOPMENT_TEAM` signing IDs from `project.pbxproj`.
# - Runs fail-closed privacy checks + boundary/localization gates before committing.
# - Never pushes unless `--push` is explicitly passed.

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
MIRROR_DIR="${PUBLIC_MIRROR_DIR:-$ROOT_DIR/.build/public-release-mirror}"

VERSION=""
REMOTE_URL="${PUBLIC_REMOTE:-}"
BRANCH="${PUBLIC_BRANCH:-main}"
AUTHOR_NAME="${PUBLIC_AUTHOR_NAME:-}"
AUTHOR_EMAIL="${PUBLIC_AUTHOR_EMAIL:-}"
CREATE_TAG=false
DO_PUSH=false
RESET_HISTORY=false
COMMIT_MESSAGE=""

usage() {
    cat <<'EOF'
Usage:
  ./Scripts/export-public-release.sh \
    --version <vX.Y.Z> \
    --author-name <name> \
    --author-email <id+user@users.noreply.github.com> \
    [--remote <public-git-url>] \
    [--branch main] \
    [--message "release: v0.1.0"] \
    [--tag] \
    [--reset-history] \
    [--push]

Environment overrides:
  PUBLIC_REMOTE, PUBLIC_BRANCH, PUBLIC_AUTHOR_NAME, PUBLIC_AUTHOR_EMAIL, PUBLIC_MIRROR_DIR
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --version)       VERSION="${2:-}"; shift 2 ;;
        --remote)        REMOTE_URL="${2:-}"; shift 2 ;;
        --branch)        BRANCH="${2:-}"; shift 2 ;;
        --author-name)   AUTHOR_NAME="${2:-}"; shift 2 ;;
        --author-email)  AUTHOR_EMAIL="${2:-}"; shift 2 ;;
        --message)       COMMIT_MESSAGE="${2:-}"; shift 2 ;;
        --tag)           CREATE_TAG=true; shift ;;
        --reset-history) RESET_HISTORY=true; shift ;;
        --push)          DO_PUSH=true; shift ;;
        -h|--help)       usage; exit 0 ;;
        *)               echo "ERROR: Unknown argument: $1" >&2; usage; exit 1 ;;
    esac
done

if [[ -z "$VERSION" ]]; then
    echo "ERROR: --version is required (e.g. --version v0.1.0)." >&2
    usage
    exit 1
fi

if [[ -z "$AUTHOR_NAME" || -z "$AUTHOR_EMAIL" ]]; then
    echo "ERROR: --author-name and --author-email are required (use your GitHub noreply email)." >&2
    usage
    exit 1
fi

if [[ "$DO_PUSH" == true && -z "$REMOTE_URL" ]]; then
    echo "ERROR: --push requires --remote <public-git-url>." >&2
    exit 1
fi

if [[ -z "$COMMIT_MESSAGE" ]]; then
    COMMIT_MESSAGE="release: ${VERSION}"
fi

cd "$ROOT_DIR"

# 1. Require clean private working tree so public snapshot matches an exact commit
if [[ -n "$(git status --porcelain)" ]]; then
    echo "ERROR: Working tree has uncommitted changes. Commit or stash before exporting a public release." >&2
    git status -s >&2
    exit 1
fi

PRIVATE_EMAIL="$(git config user.email || true)"
SOURCE_SHA="$(git rev-parse --short HEAD)"

echo "==> Preparing clean public mirror in $MIRROR_DIR (source: $SOURCE_SHA)"
rm -rf "$MIRROR_DIR"
mkdir -p "$MIRROR_DIR"

# 2. Initialize mirror repo (either continuing existing public branch or fresh orphan history)
REMOTE_HAS_BRANCH=false
if [[ -n "$REMOTE_URL" && "$RESET_HISTORY" != true ]]; then
    if git ls-remote --exit-code --heads "$REMOTE_URL" "$BRANCH" >/dev/null 2>&1; then
        REMOTE_HAS_BRANCH=true
    fi
fi

if [[ "$REMOTE_HAS_BRANCH" == true ]]; then
    echo "==> Fetching existing public history from $REMOTE_URL ($BRANCH)"
    git clone --depth 1 --branch "$BRANCH" --single-branch "$REMOTE_URL" "$MIRROR_DIR"
    (
        cd "$MIRROR_DIR"
        # Wipe previous working tree files while keeping .git history
        git rm -rfq --ignore-unmatch .
    )
else
    echo "==> Creating fresh history-free repository (branch: $BRANCH)"
    git init -q -b "$BRANCH" "$MIRROR_DIR"
    if [[ -n "$REMOTE_URL" ]]; then
        git -C "$MIRROR_DIR" remote add origin "$REMOTE_URL"
    fi
fi

# 3. Export strictly tracked files from private HEAD via git archive
echo "==> Exporting tracked files from HEAD via git archive"
git archive --format=tar HEAD | tar -xf - -C "$MIRROR_DIR"

# 4. Sanitize personal Apple signing team ID in Xcode project
PBXPROJ="$MIRROR_DIR/App/MiniHarness.xcodeproj/project.pbxproj"
if [[ -f "$PBXPROJ" ]]; then
    echo "==> Scrubbing personal DEVELOPMENT_TEAM from project.pbxproj"
    python3 - "$PBXPROJ" <<'PY'
import re, sys

path = sys.argv[1]
with open(path, "r", encoding="utf-8") as f:
    text = f.read()

cleaned, count = re.subn(
    r'(DEVELOPMENT_TEAM\s*=\s*)"?[A-Za-z0-9]+"?;',
    r'\1"";',
    text,
)
with open(path, "w", encoding="utf-8") as f:
    f.write(cleaned)
print(f"    Cleared {count} DEVELOPMENT_TEAM entries.")
PY
fi

# 5. Stage exported files and restore exact submodule gitlinks (mode 160000)
echo "==> Staging snapshot and restoring exact submodule gitlink pointers"
(
    cd "$MIRROR_DIR"
    git add -A
    # Restore every 160000 submodule entry from private HEAD
    while IFS=$'\t' read -r meta sub_path; do
        [[ -z "$meta" ]] && continue
        sub_sha="$(awk '{print $3}' <<< "$meta")"
        # Remove empty directory placeholder created by git archive before registering gitlink
        if [[ -d "$sub_path" ]]; then
            rmdir "$sub_path" 2>/dev/null || true
        fi
        git update-index --add --cacheinfo "160000,${sub_sha},${sub_path}"
        echo "    gitlink ${sub_path} -> ${sub_sha}"
    done < <(git -C "$ROOT_DIR" ls-tree -r HEAD | awk '$1 == "160000"')
)

# 6. Fail-closed privacy audit on exported snapshot
echo "==> Running fail-closed privacy audit on exported snapshot"
(
    cd "$MIRROR_DIR"

    # 6a. Ensure no non-empty DEVELOPMENT_TEAM remains
    if grep -En 'DEVELOPMENT_TEAM\s*=\s*"?[A-Za-z0-9]+' App/MiniHarness.xcodeproj/project.pbxproj; then
        echo "ERROR: Non-empty DEVELOPMENT_TEAM detected in exported project.pbxproj!" >&2
        exit 1
    fi

    # 6b. Ensure private git email did not leak into any tracked file
    if [[ -n "$PRIVATE_EMAIL" && "$PRIVATE_EMAIL" != "$AUTHOR_EMAIL" ]]; then
        if git grep -Fq "$PRIVATE_EMAIL"; then
            echo "ERROR: Private git email leaked into exported files!" >&2
            exit 1
        fi
    fi

    # 6c. Ensure no local macOS user home path leaked (excluding synthetic test literal and this script)
    if git grep -En '/Users/[A-Za-z0-9._-]+' -- . \
        ':!MiniHarnessKit/Tests/MiniAgentCoreTests/PolicyEngineTests.swift' \
        ':!Scripts/export-public-release.sh'; then
        echo "ERROR: Hardcoded local macOS user home path detected in exported files!" >&2
        exit 1
    fi

    echo "    Privacy audit passed."
)

# 7. Run repository quality gates inside the exported snapshot
echo "==> Running boundary & localization quality gates on exported snapshot"
(
    cd "$MIRROR_DIR"
    ./Scripts/check-package-boundaries.sh
    ./Scripts/check-localization.sh
)

# 8. Create clean release commit (and optional tag) with public author identity
echo "==> Creating clean release commit: $COMMIT_MESSAGE"
(
    cd "$MIRROR_DIR"
    if git diff --cached --quiet; then
        echo "No file changes relative to public $BRANCH; nothing to commit."
    else
        GIT_AUTHOR_NAME="$AUTHOR_NAME" \
        GIT_AUTHOR_EMAIL="$AUTHOR_EMAIL" \
        GIT_COMMITTER_NAME="$AUTHOR_NAME" \
        GIT_COMMITTER_EMAIL="$AUTHOR_EMAIL" \
        git commit -q -m "$COMMIT_MESSAGE"
    fi

    if [[ "$CREATE_TAG" == true ]]; then
        GIT_COMMITTER_NAME="$AUTHOR_NAME" \
        GIT_COMMITTER_EMAIL="$AUTHOR_EMAIL" \
        git tag -f -a "$VERSION" -m "MiniHarness ${VERSION}"
    fi

    echo ""
    echo "==> Exported Public Mirror Summary"
    git log -n 3 --format='  %h  %an <%ae>  %ad  %s' --date=short
)

# 9. Optional push (explicit opt-in only)
if [[ "$DO_PUSH" == true ]]; then
    echo "==> Pushing $BRANCH to $REMOTE_URL"
    if [[ "$RESET_HISTORY" == true ]]; then
        git -C "$MIRROR_DIR" push --force origin "$BRANCH"
    else
        git -C "$MIRROR_DIR" push origin "$BRANCH"
    fi
    if [[ "$CREATE_TAG" == true ]]; then
        git -C "$MIRROR_DIR" push --force origin "refs/tags/$VERSION"
    fi
    echo "==> Public release $VERSION pushed successfully."
else
    echo ""
    echo "Dry-run complete (nothing was pushed)."
    echo "Inspect the exported repository at:"
    echo "  $MIRROR_DIR"
    echo "When ready to publish, re-run with --remote <public-repo-url> --tag --push."
fi
