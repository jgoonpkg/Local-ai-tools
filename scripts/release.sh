#!/usr/bin/env bash
# Checks, builds and packages the Mac app on this Mac. Needs: Xcode 26+, ruff, pyright, swiftlint
#   scripts/release.sh            build only, nothing is uploaded
#   scripts/release.sh --publish  also create the GitHub release and its tag (needs gh)
# The version comes from macos/build_app.sh.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

stop() { echo "Not released: $*" >&2; exit 1; }

publish=0
case "${1:-}" in
    "") ;;
    --publish) publish=1 ;;
    *) echo "usage: $0 [--publish]" >&2; exit 2 ;;
esac

version=$(grep -A1 CFBundleShortVersionString macos/build_app.sh | sed -n 's|.*<string>\(.*\)</string>.*|\1|p')
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || stop "couldn't read the version from macos/build_app.sh."
tag="v$version"

# Checked before the slow build.
if [[ $publish -eq 1 ]]; then
    gh auth status >/dev/null 2>&1 || stop "GitHub isn't connected. Run: gh auth login"
    code=0
    git ls-remote --exit-code --tags origin "refs/tags/$tag" >/dev/null || code=$?
    [[ $code -ne 0 ]] || stop "$tag already exists. Raise the version in macos/build_app.sh first."
    [[ $code -eq 2 ]] || stop "couldn't reach GitHub to look for $tag."
    [[ "$(git branch --show-current)" == main ]] || stop "switch to main first."
    [[ -z "$(git status --porcelain)" ]] || stop "there are uncommitted changes."
    git fetch --quiet origin main
    [[ "$(git rev-parse HEAD)" == "$(git rev-parse origin/main)" ]] || stop "main differs from GitHub. Pull or push first."
fi
commit=$(git rev-parse HEAD)

echo "==> Checking"
bash scripts/verify.sh
echo "==> Building $tag"
bash macos/build_app.sh

app=macos/LocalAI.app
out=macos/.build
staging=$(mktemp -d)
trap 'rm -rf "$staging"' EXIT
cp -R "$app" "$staging/"
ln -s /Applications "$staging/Applications"
hdiutil create -quiet -volname "Local AI" -srcfolder "$staging" -ov -format UDZO "$out/LocalAI-macOS.dmg"
files=("$out/LocalAI-macOS.dmg")

if [[ $publish -eq 0 ]]; then
    printf 'Built, not published: %s\n' "${files[@]}"
    exit 0
fi
gh release create "$tag" "${files[@]}" --target "$commit" --title "$tag" --generate-notes
