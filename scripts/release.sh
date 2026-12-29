#!/usr/bin/env bash
set -euo pipefail

fail() {
    printf 'release: %s\n' "$1" >&2
    exit 1
}

[[ $# == 2 ]] || fail 'usage: scripts/release.sh vX.Y.Z "codename"'
tag=$1
codename=$2
[[ $tag =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail 'expected a tag like v0.3.0'
[[ $codename =~ [^[:space:]] && $codename != *$'\n'* && $codename != *$'\r'* ]] ||
    fail 'provide a nonempty, single-line codename'

cd "$(dirname "$0")/.."
[[ $(git branch --show-current) == main ]] || fail 'switch to main after merging the release PR'
head=$(git rev-parse HEAD)
changes=$(git status --porcelain)
[[ -z $changes ]] || fail 'commit or stash local changes first'
if git show-ref --verify --quiet "refs/tags/$tag"; then
    fail "$tag already exists locally"
fi

version=${tag#v}
grep -Fq ".version = \"$version\"" build.zig.zon ||
    fail "build.zig.zon must declare $version"
awk -v tag="$tag" '$1 == "##" && $2 == tag { found = 1 } END { exit !found }' CHANGELOG.md ||
    fail "missing $tag heading in CHANGELOG.md"

refs=$(git ls-remote --refs origin refs/heads/main "refs/tags/$tag")
[[ $refs != *"refs/tags/$tag"* ]] || fail "$tag already exists on origin"
[[ $refs == "$head"$'\trefs/heads/main' ]] || fail 'local main must match main on origin'

result=$(gh run list --workflow ci.yml --branch main --commit "$head" --event push \
    --limit 1 --json conclusion --jq '.[0].conclusion // "pending or missing"')
[[ $result == success ]] || fail "main CI for $head must pass (currently $result)"

git tag -a "$tag" -m "stakrr $tag - $codename" "$head"
printf 'Created annotated tag %s locally. Publish with:\n  git push origin refs/tags/%s\n' "$tag" "$tag"
