#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
#
# Resolve the detected-toolchain fragment of the workflows' semantic
# fingerprints from an upstream release tag, without a full checkout:
# fetch the tag's package.json (already downloaded by the caller), its
# Node version file content, and placeholder lockfiles into a marker
# directory, then run tools/detect-toolchain.sh on it.
#
# Usage: tools/resolve-toolchain.sh <package.json> <tag> <version>
#   e.g. tools/resolve-toolchain.sh "$tmp_pkg" windows/3.47.5383 3.47.5383
#
# Prints exactly one JSON object on stdout (the toolchain_inputs fragment
# both resolve jobs hash into their fingerprints); diagnostics go to
# stderr. Requires gh (authenticated) and jq. Exits non-zero on any
# fetch/detection failure.

set -euo pipefail

if [ "$#" -ne 3 ]; then
  echo "usage: $0 <package.json> <upstream-tag> <version>" >&2
  exit 1
fi
pkg="$1"
tag="$2"
version="$3"
if [ ! -f "$pkg" ]; then
  echo "resolve-toolchain: no such file: $pkg" >&2
  exit 1
fi

marker_dir="$(mktemp -d)"
trap 'rm -rf "$marker_dir"' EXIT
cp "$pkg" "$marker_dir/package.json"

tree_paths="$(gh api "repos/wireapp/wire-desktop/git/trees/windows%2F${version}" \
  --jq '.tree[].path')"
for f in .node-version .nvmrc; do
  if grep -qx "$f" <<<"$tree_paths"; then
    gh api "repos/wireapp/wire-desktop/contents/$f?ref=$tag" \
      --jq '.content' | base64 -d > "$marker_dir/$f"
  fi
done
for f in package-lock.json yarn.lock pnpm-lock.yaml bun.lock bun.lockb; do
  if grep -qx "$f" <<<"$tree_paths"; then
    : > "$marker_dir/$f"
  fi
done

toolchain="$(bash "$(dirname "$0")/detect-toolchain.sh" "$marker_dir")"
jq -c '{package_manager, package_manager_version,
  node_version_file, node_version, lockfile, inferred}' <<<"$toolchain"
