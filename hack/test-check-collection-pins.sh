#!/usr/bin/env bash
# Tests for hack/check-collection-pins.sh.
#
# Points it at a throwaway local repository, so no network is needed.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

tmpdir=$(mktemp -d)
trap 'rm -rf "$tmpdir"' EXIT

mkdir "$tmpdir/hack"
cp "$SCRIPT_DIR/check-collection-pins.sh" "$tmpdir/hack/"

repo="$tmpdir/upstream"
git_repo() {
  git -C "$repo" -c user.name=test -c user.email=test@example.com \
    -c commit.gpgsign=false -c tag.gpgsign=false "$@"
}
git init --quiet "$repo"
git_repo commit --quiet --allow-empty --message one
git_repo tag light
git_repo tag --annotate annotated --message annotated
commit=$(git_repo rev-parse HEAD)
tag_object=$(git_repo rev-parse annotated)

fail() {
  echo "TEST FAIL: $*" >&2
  exit 1
}

# run_case <description> <expected exit code> <version line of the entry>
run_case() {
  local description="$1" want="$2" version="$3"
  echo "-- $description --"
  cat > "$tmpdir/requirements.yml" <<EOF
collections:
  - name: test.pinned
    source: $repo
    type: git
    version: $version
  - name: test.last
    source: $repo
    type: git
    version: light # $commit
EOF
  local rc=0 output
  output=$("$tmpdir/hack/check-collection-pins.sh" 2>&1) || rc=$?
  if [ "$rc" -ne "$want" ]; then
    fail "$description: exit $rc, expected $want: $output"
  fi
  if [ "$want" -ne 0 ] && [[ "$output" != *"MISMATCH test.pinned"* ]]; then
    fail "$description: rejected for the wrong reason: $output"
  fi
}

run_case "lightweight tag at its commit" 0 "light # $commit"
run_case "annotated tag at its commit" 0 "annotated # $commit"
run_case "tag object recorded instead of the commit" 1 "annotated # $tag_object"
run_case "no commit recorded" 1 "light"
run_case "no such tag" 1 "missing # $commit"

git_repo commit --quiet --allow-empty --message two
git_repo tag --force light HEAD >/dev/null
moved=$(git_repo rev-parse HEAD)
git_repo tag stays "$commit"
echo "-- moved tag --"
cat > "$tmpdir/requirements.yml" <<EOF
collections:
  - name: test.moved
    source: $repo
    type: git
    version: light # $commit
  - name: test.last
    source: $repo
    type: git
    version: stays # $commit
EOF
rc=0
output=$("$tmpdir/hack/check-collection-pins.sh" 2>&1) || rc=$?
if [ "$rc" -ne 1 ] || [[ "$output" != *"MISMATCH test.moved"*"upstream $moved"* ]]; then
  fail "moved tag: exit $rc: $output"
fi

echo "OK: all check-collection-pins tests passed"
