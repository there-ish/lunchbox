#!/bin/bash
# For the laptop: a Lunchbox release (DESIGN.md §4 "lunchbox"): the tests, a tarball of this commit (no
# tests or spike), a v<version> tag and a GitHub release with the tarball as its asset. Its URL and
# sha256 go into a manifest spec, for tools/make-manifest.sh.
#
#   tools/make-release.sh [--spec <spec.json>] [--no-publish]
#
# The version is the VERSION file's. --no-publish only builds dist/lunchbox-<version>.tar.gz.
set -euo pipefail
cd "$(dirname "$0")/.."
die() { echo "make-release: $*" >&2; exit 1; }

spec='' publish=1
while (( $# )); do
  case $1 in
    --spec) spec=$2; shift 2 ;;
    --no-publish) publish=''; shift ;;
    *) die "unknown option $1" ;;
  esac
done
v=$(cat VERSION)
[[ $v =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "VERSION ($v) isn't x.y.z"
[[ -z $(git status --porcelain) ]] || die "commit everything first: a release is exactly one commit"
if [[ -n $publish ]]; then
  ! git rev-parse -q --verify "refs/tags/v$v" >/dev/null || die "v$v is released already: bump VERSION"
  command -v gh >/dev/null || die "needs gh (GitHub's command line), signed in"
fi
[[ -z $spec || -f $spec ]] || die "no file $spec"

tests/run.sh >/dev/null || die "the tests fail"
mkdir -p dist
out=dist/lunchbox-$v.tar.gz
git archive --format=tar.gz --prefix="lunchbox-$v/" HEAD -- . ':!tests' ':!spike' ':!dist' > "$out"
[[ $(tar -xzOf "$out" "lunchbox-$v/VERSION") == "$v" ]] || die "the tarball's VERSION isn't $v"
sha=$(sha256sum "$out" | cut -d' ' -f1)
url=https://github.com/there-ish/lunchbox/releases/download/v$v/lunchbox-$v.tar.gz
echo "built $out (sha256 $sha)"

if [[ -n $publish ]]; then
  git tag -a "v$v" -m "Lunchbox $v"
  git push -q origin "refs/tags/v$v"   # not just v$v: a branch can share the name
  gh release create "v$v" "$out" --title "Lunchbox $v" --notes "Lunchbox $v. Boxes take it when a signed manifest points at it." >/dev/null
  # What a box downloads must be what was built.
  curl -fsSL "$url" | sha256sum | grep -q "^$sha " || die "the published asset doesn't match the tarball"
  echo "published $url"
fi
if [[ -n $spec ]]; then
  jq --arg v "$v" --arg u "$url" --arg s "$sha" '.lunchbox = {version: $v, url: $u, sha256: $s}' "$spec" > "$spec.new"
  mv "$spec.new" "$spec"
  echo "$spec now pins Lunchbox $v"
fi
