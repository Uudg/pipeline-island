#!/bin/bash
# Check the release commit, publish its tag, and update the Homebrew cask.
# Usage: ./scripts/release.sh [--check] 1.0.1

set -euo pipefail

CHECK_ONLY=false
if [ "${1:-}" = "--check" ]; then
    CHECK_ONLY=true
    shift
fi

if [ "$#" -ne 1 ] || ! [[ "$1" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "usage: $0 [--check] <version>    e.g. $0 1.0.1" >&2
    exit 1
fi

VERSION="$1"
TAG="v$VERSION"
REPO="Uudg/pipeline-island"
TAP_REPO="Uudg/homebrew-tap"
CASK="Casks/pipeline-island.rb"
ARCHIVE="pipeline-island-$VERSION.tar.gz"

cd "$(dirname "$0")/.."

assert_clean_main() {
    if [ "$(git symbolic-ref --quiet --short HEAD || true)" != "main" ]; then
        echo "release requires a checkout of main" >&2
        exit 1
    fi
    if [ -n "$(git status --porcelain)" ]; then
        echo "working tree is dirty" >&2
        git status --short >&2
        exit 1
    fi
}

assert_clean_main
COMMIT=$(git rev-parse HEAD)
if git show-ref --verify --quiet "refs/tags/$TAG"; then
    echo "tag $TAG already exists locally" >&2
    exit 1
fi

PLIST=Resources/Info.plist
SOURCE_VERSION=$(git show "$COMMIT:$PLIST" | plutil -extract CFBundleShortVersionString raw -)
if [ "$SOURCE_VERSION" != "$VERSION" ]; then
    echo "commit $COMMIT has app version $SOURCE_VERSION, expected $VERSION" >&2
    exit 1
fi

echo "==> testing $COMMIT for $TAG"
make test
make spikes-offline
make CONFIG=release SCRATCH_PATH=.build SIGN_APP=0 app
BUNDLED_VERSION=$(plutil -extract CFBundleShortVersionString raw .build/release/PipelineIsland.app/Contents/Info.plist)
if [ "$BUNDLED_VERSION" != "$VERSION" ]; then
    echo "built app has version $BUNDLED_VERSION, expected $VERSION" >&2
    exit 1
fi

assert_clean_main
if [ "$(git rev-parse HEAD)" != "$COMMIT" ]; then
    echo "main changed during release checks" >&2
    exit 1
fi

if $CHECK_ONLY; then
    echo "$COMMIT passed release checks for $TAG"
    exit 0
fi

REMOTE_MAIN=$(git ls-remote --exit-code origin refs/heads/main | cut -f1)
if [ "$REMOTE_MAIN" != "$COMMIT" ]; then
    echo "tested commit $COMMIT must already be on origin/main" >&2
    exit 1
fi
REMOTE_TAG=$(git ls-remote --tags origin "refs/tags/$TAG")
if [ -n "$REMOTE_TAG" ]; then
    echo "tag $TAG already exists on origin" >&2
    exit 1
fi

echo "==> tagging $COMMIT as $TAG"
git tag -a "$TAG" "$COMMIT" -m "$TAG"
git push -q origin "refs/tags/$TAG"

echo "==> waiting for the release assets"
RELEASE_DIR=$(mktemp -d)
trap 'rm -rf "$RELEASE_DIR"' EXIT
for _ in $(seq 1 60); do
    if gh release download "$TAG" --repo "$REPO" --pattern "$ARCHIVE" \
        --pattern sha256.txt --dir "$RELEASE_DIR" --clobber >/dev/null 2>&1 \
        && [ -f "$RELEASE_DIR/$ARCHIVE" ] && [ -f "$RELEASE_DIR/sha256.txt" ]; then
        break
    fi
    sleep 10
done

if [ ! -f "$RELEASE_DIR/$ARCHIVE" ] || [ ! -f "$RELEASE_DIR/sha256.txt" ]; then
    echo "release assets never appeared. Check: gh run list --repo $REPO" >&2
    exit 1
fi
SHA=$(shasum -a 256 "$RELEASE_DIR/$ARCHIVE" | cut -d' ' -f1)
PUBLISHED_SHA=$(awk -v archive="$ARCHIVE" '$2 == archive { print $1 }' "$RELEASE_DIR/sha256.txt")
if [ "$SHA" != "$PUBLISHED_SHA" ]; then
    echo "published archive does not match its checksum" >&2
    exit 1
fi

echo "==> updating the cask"
TAP_DIR="$RELEASE_DIR/tap"
gh repo clone "$TAP_REPO" "$TAP_DIR" -- -q
cd "$TAP_DIR"

/usr/bin/sed -i '' \
    -e "s|^  version \".*\"|  version \"$VERSION\"|" \
    -e "s|^  sha256 \".*\"|  sha256 \"$SHA\"|" \
    -e 's|^  url ".*"|  url "https://github.com/Uudg/pipeline-island/releases/download/v#{version}/pipeline-island-#{version}.tar.gz"|' \
    -e 's|^  depends_on macos: .*|  depends_on macos: :sonoma|' \
    "$CASK"

if [ -n "$(git status --porcelain)" ]; then
    git add "$CASK"
    git commit -q -m "chore: update Pipeline Island to $VERSION"
    git push -q
fi

echo "$TAG is out. Users update with:"
echo "  brew upgrade --cask pipeline-island"
