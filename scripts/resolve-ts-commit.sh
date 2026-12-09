#!/bin/sh
# Resolve a TimescaleDB version or branch to the commit to build.
#
# A release version (2.26.0, 2.27.0-rc1) resolves only refs/tags/<version>.
# Any other name resolves only refs/heads/<name>. A fully qualified
# refs/heads/... or refs/tags/... is used as given. The ref must match
# exactly once, so a branch named like a tag, or a nested branch ending in
# the same name, never takes its place. Prints the full commit id.
set -eu

repo=https://github.com/timescale/timescaledb
name=${1:?usage: $0 <version|branch|refs/...>}

case "$name" in
  refs/heads/*|refs/tags/*) ref=$name ;;
  *)
    if printf '%s\n' "$name" | grep -Eqx '[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.]+)?'; then
      ref=refs/tags/$name
    else
      ref=refs/heads/$name
    fi
    ;;
esac

# An annotated tag lists its peeled commit as <ref>^{}, so ask for it too.
# ls-remote matches patterns by suffix and glob, so compare the full ref name.
out=$(git ls-remote "$repo" "$ref" "$ref^{}")
commit=$(printf '%s\n' "$out" | awk -v ref="$ref" '
  $2 == ref        { n++; sha = $1 }
  $2 == ref "^{}"  { p++; peeled = $1 }
  END {
    if (n != 1 || p > 1) exit 1
    print (p ? peeled : sha)
  }') || {
  echo "$ref: expected exactly one match in $repo" >&2
  exit 1
}

if ! printf '%s\n' "$commit" | grep -Eqx '[0-9a-f]{40}'; then
  echo "$ref: not a commit id: $commit" >&2
  exit 1
fi

echo "$commit"
