#!/usr/bin/env bash
# Tests RequestPool <version>, then with PUBLISH=1 tags it, pushes the tag and
# publishes the GitHub release. Without PUBLISH it is a dry run: nothing is
# tagged or pushed.

set -euo pipefail

if [ "$#" -ne 1 ]; then
    echo "usage: [PUBLISH=1] $0 <major.minor.patch>" >&2
    exit 64
fi

version="$1"
publish="${PUBLISH:-}"

cd "$(dirname "$0")/.."

fail() {
    echo "release: $*" >&2
    exit 1
}

echo "==> Checking preconditions for $version"
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "$version isn't major.minor.patch"
[ "$(git symbolic-ref --quiet --short HEAD)" = main ] || fail "not on main"
[ -z "$(git status --porcelain)" ] || fail "worktree isn't clean"
git fetch --quiet origin main
[ "$(git rev-parse HEAD)" = "$(git rev-parse origin/main)" ] || fail "HEAD isn't origin/main"
! git rev-parse --quiet --verify "refs/tags/$version" >/dev/null || fail "tag $version exists locally"
remote_tag="$(git ls-remote --tags origin "refs/tags/$version")"
[ -z "$remote_tag" ] || fail "tag $version exists on origin"
if [ -n "$publish" ]; then
    command -v gh >/dev/null || fail "PUBLISH needs the gh CLI"
    ! gh release view "$version" >/dev/null 2>&1 || fail "release $version exists"
fi

echo "==> Testing"
make test

if [ -z "$publish" ]; then
    echo "==> Dry run passed. Nothing was tagged or pushed."
    exit 0
fi

echo "==> Tagging $version"
if [ -n "${GITHUB_ACTIONS:-}" ]; then
    git config user.name "github-actions[bot]"
    git config user.email "41898282+github-actions[bot]@users.noreply.github.com"
fi
git tag -a "$version" -m "RequestPool $version"

echo "==> Publishing $version"
git push origin "refs/tags/$version"
gh release create "$version" --verify-tag --title "$version" --generate-notes

echo "==> Released $version"
