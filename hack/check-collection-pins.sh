#!/usr/bin/env bash
# Fail when a tag pinned in requirements.yml no longer points at the
# commit recorded in the comment next to it.
#
# Requires mikefarah/yq (preinstalled on GitHub-hosted ubuntu runners).

set -euo pipefail
shopt -s inherit_errexit

cd "$(dirname "$0")/.."

pins=$(yq --exit-status \
  '.collections[] | [.name, .source, .version, (.version | line_comment)] | join(" ")' \
  requirements.yml)

err=0
while read -r name source tag want; do
  # An annotated tag lists its commit under the peeled ^{} name, last.
  got=$(git ls-remote "$source" "refs/tags/$tag" "refs/tags/$tag^{}" |
    awk 'END { print $1 }')
  if [ -z "$got" ] || [ "$got" != "$want" ]; then
    printf 'MISMATCH %s %s: recorded %s, upstream %s\n' \
      "$name" "$tag" "${want:-nothing}" "${got:-no such tag}" >&2
    err=1
  else
    printf 'OK %s %s = %s\n' "$name" "$tag" "$got"
  fi
done <<< "$pins"

exit "$err"
