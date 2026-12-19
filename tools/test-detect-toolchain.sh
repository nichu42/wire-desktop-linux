#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
#
# Fixture tests for tools/detect-toolchain.sh. Runs in the Lint workflow
# so detector regressions surface in seconds instead of in a canary.
# Each case builds a minimal upstream-shaped directory (package.json,
# Node version file, lockfile placeholder) and asserts the detector's
# supported/package-manager/reason verdict.

set -euo pipefail

ROOT="$(cd -- "$(dirname -- "$0")/.." && pwd)"
DETECT="$ROOT/tools/detect-toolchain.sh"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

checks=0
failures=0

assert_eq() { # description expected actual
  checks=$((checks + 1))
  if [ "$2" != "$3" ]; then
    failures=$((failures + 1))
    printf 'FAIL %s: got %s, want %s\n' "$1" "$3" "$2" >&2
  fi
}

assert_contains() { # description needle haystack
  checks=$((checks + 1))
  case "$3" in
    *"$2"*) ;;
    *)
      failures=$((failures + 1))
      printf 'FAIL %s: %s does not contain %s\n' "$1" "$3" "$2" >&2
      ;;
  esac
}

new_case() { # name -> sets case_dir
  case_dir="$work/$1"
  mkdir -p "$case_dir"
}

write_pkg() { # dir packageManagerPin hasBuildPrepare(yes|no)
  local dir="$1" pm="$2" has_prepare="$3" scripts
  if [ "$has_prepare" = "yes" ]; then
    scripts='{"test":"true","build:prepare":"true"}'
  else
    scripts='{"test":"true"}'
  fi
  jq -n --arg pm "$pm" --argjson scripts "$scripts" \
    '{name: "fixture", version: "0.0.0", packageManager: $pm, scripts: $scripts}' \
    > "$dir/package.json"
}

field() { # jq filter json
  jq -r "$1" <<<"$2"
}

# npm on Node 26 (the >= 3.47 shape): supported.
new_case npm26
write_pkg "$case_dir" "npm@11.21.3" yes
printf '26.14.0\n' > "$case_dir/.nvmrc"
: > "$case_dir/package-lock.json"
json="$(bash "$DETECT" "$case_dir")"
assert_eq "npm26 supported" "true" "$(field .supported "$json")"
assert_eq "npm26 package_manager" "npm" "$(field .package_manager "$json")"
assert_eq "npm26 node_major" "26" "$(field .node_major "$json")"
assert_eq "npm26 node_version_file" ".nvmrc" "$(field .node_version_file "$json")"
assert_eq "npm26 inferred" "false" "$(field .inferred "$json")"

# Yarn Berry on Node 22 (the <= 3.46 shape): supported via corepack.
new_case yarn3-node22
write_pkg "$case_dir" "yarn@3.3.1" yes
printf '22.22.3\n' > "$case_dir/.node-version"
: > "$case_dir/yarn.lock"
json="$(bash "$DETECT" "$case_dir")"
assert_eq "yarn3-node22 supported" "true" "$(field .supported "$json")"
assert_eq "yarn3-node22 package_manager" "yarn" "$(field .package_manager "$json")"
assert_eq "yarn3-node22 node_major" "22" "$(field .node_major "$json")"

# Yarn Berry on Node 26 with the committed release the pipelines shim to:
# supported.
new_case yarn4-node26-committed
write_pkg "$case_dir" "yarn@4.5.0" yes
printf '26.14.0\n' > "$case_dir/.nvmrc"
: > "$case_dir/yarn.lock"
mkdir -p "$case_dir/.yarn/releases"
: > "$case_dir/.yarn/releases/yarn-4.5.0.cjs"
json="$(bash "$DETECT" "$case_dir")"
assert_eq "yarn4-node26-committed supported" "true" "$(field .supported "$json")"

# Yarn Berry on Node 26 without a committed release: corepack is gone in
# Node >= 25 and both pipelines need the exact release file, so the
# detector must say unsupported instead of claiming support.
new_case yarn4-node26-uncommitted
write_pkg "$case_dir" "yarn@4.5.0" yes
printf '26.14.0\n' > "$case_dir/.nvmrc"
: > "$case_dir/yarn.lock"
json="$(bash "$DETECT" "$case_dir")"
assert_eq "yarn4-node26-uncommitted supported" "false" "$(field .supported "$json")"
assert_contains "yarn4-node26-uncommitted reason" ".yarn/releases" \
  "$(field .reason "$json")"

# Yarn without a packageManager pin: the pipelines cannot know which
# Berry release to use (Flatpak looks up yarn-<pin>.cjs literally), so
# unsupported even on a corepack-era Node.
new_case yarn-unpinned-node22
write_pkg "$case_dir" "" yes
printf '22.22.3\n' > "$case_dir/.node-version"
: > "$case_dir/yarn.lock"
json="$(bash "$DETECT" "$case_dir")"
assert_eq "yarn-unpinned supported" "false" "$(field .supported "$json")"
assert_eq "yarn-unpinned inferred" "true" "$(field .inferred "$json")"
assert_contains "yarn-unpinned reason" "packageManager" \
  "$(field .reason "$json")"

# Yarn Classic: detected, but not handled automatically.
new_case yarn-classic
write_pkg "$case_dir" "yarn@1.22.22" yes
printf '22.22.3\n' > "$case_dir/.node-version"
: > "$case_dir/yarn.lock"
json="$(bash "$DETECT" "$case_dir")"
assert_eq "yarn-classic supported" "false" "$(field .supported "$json")"
assert_contains "yarn-classic reason" "Yarn Classic" \
  "$(field .reason "$json")"

# pnpm: detected by name, unsupported.
new_case pnpm
write_pkg "$case_dir" "pnpm@9.15.0" yes
printf '22.22.3\n' > "$case_dir/.node-version"
: > "$case_dir/pnpm-lock.yaml"
json="$(bash "$DETECT" "$case_dir")"
assert_eq "pnpm package_manager" "pnpm" "$(field .package_manager "$json")"
assert_eq "pnpm supported" "false" "$(field .supported "$json")"

# Bun inferred from its lockfile: detected, unsupported.
new_case bun
write_pkg "$case_dir" "" yes
printf '22.22.3\n' > "$case_dir/.node-version"
: > "$case_dir/bun.lockb"
json="$(bash "$DETECT" "$case_dir")"
assert_eq "bun package_manager" "bun" "$(field .package_manager "$json")"
assert_eq "bun supported" "false" "$(field .supported "$json")"

# No Node version file: the pipelines cannot pick a Node to install.
new_case no-node-file
write_pkg "$case_dir" "npm@11.21.3" yes
: > "$case_dir/package-lock.json"
json="$(bash "$DETECT" "$case_dir")"
assert_eq "no-node-file supported" "false" "$(field .supported "$json")"
assert_contains "no-node-file reason" "no .node-version or .nvmrc" \
  "$(field .reason "$json")"

# Missing build:prepare script: the pipelines call it directly.
new_case no-build-prepare
write_pkg "$case_dir" "npm@11.21.3" no
printf '26.14.0\n' > "$case_dir/.nvmrc"
: > "$case_dir/package-lock.json"
json="$(bash "$DETECT" "$case_dir")"
assert_eq "no-build-prepare supported" "false" "$(field .supported "$json")"
assert_contains "no-build-prepare reason" "build:prepare" \
  "$(field .reason "$json")"

# npm inferred from package-lock.json (no packageManager pin): the
# bundled npm of the detected Node is enough, so supported.
new_case npm-inferred
write_pkg "$case_dir" "" yes
printf '26.14.0\n' > "$case_dir/.nvmrc"
: > "$case_dir/package-lock.json"
json="$(bash "$DETECT" "$case_dir")"
assert_eq "npm-inferred supported" "true" "$(field .supported "$json")"
assert_eq "npm-inferred package_manager" "npm" "$(field .package_manager "$json")"
assert_eq "npm-inferred inferred" "true" "$(field .inferred "$json")"

printf 'detect-toolchain fixtures: %s checks, %s failures\n' "$checks" "$failures"
[ "$failures" -eq 0 ]
