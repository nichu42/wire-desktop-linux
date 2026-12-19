#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
#
# Detect the upstream toolchain contract (Node version file, package
# manager, lockfile) from a wire-desktop checkout, so the pipelines adapt
# when upstream migrates tooling (as it did for windows/3.47.5383:
# Node 22 + Yarn -> Node 26 + npm) instead of hardcoding one toolchain.
#
# Usage: tools/detect-toolchain.sh <upstream-dir>
#
# Prints one JSON object:
#   node_version_file       ".node-version", ".nvmrc", or "" if neither exists
#   node_version            version string from that file (leading "v" stripped)
#   node_major              numeric major, or "" if unparseable
#   package_manager         npm|yarn|pnpm|bun|unknown
#   package_manager_version pin from packageManager (+hash stripped), "" if inferred
#   inferred                true when packageManager was absent and the
#                           package manager was inferred from the lockfile
#   lockfile                expected lockfile basename for the package manager
#   supported               true when the pipelines can build this toolchain
#                           as-is (npm, or Yarn Berry with a packageManager
#                           pin -- on Node >= 25 also a committed
#                           .yarn/releases/yarn-<pin>.cjs, since corepack is
#                           gone there -- known Node file present, matching
#                           lockfile present, test/build:prepare scripts
#                           present)
#   reason                  why supported is false ("" when supported)
#
# Exit status is 0 whenever a JSON object was printed (callers branch on
# .supported); non-zero only when the directory has no readable package.json.

set -euo pipefail

dir="${1:-}"
if [ -z "$dir" ] || [ ! -f "$dir/package.json" ]; then
  echo "detect-toolchain: no package.json in '${dir:-<missing argument>}'" >&2
  exit 1
fi
if ! jq -e . "$dir/package.json" >/dev/null 2>&1; then
  echo "detect-toolchain: $dir/package.json is not valid JSON" >&2
  exit 1
fi

node_version_file=""
node_version=""
for f in .node-version .nvmrc; do
  if [ -f "$dir/$f" ]; then
    node_version_file="$f"
    node_version="$(tr -d '[:space:]' < "$dir/$f")"
    break
  fi
done
node_version="${node_version#v}"
node_major="${node_version%%.*}"
case "$node_major" in
  "" | *[!0-9]*) node_major="" ;;
esac

pm_field="$(jq -r '.packageManager // empty' "$dir/package.json")"
package_manager=""
package_manager_version=""
inferred=false
if [ -n "$pm_field" ]; then
  package_manager="${pm_field%%@*}"
  package_manager_version="${pm_field#*@}"
  package_manager_version="${package_manager_version%%+*}"
  case "$package_manager" in
    "" | *[!a-z]*) package_manager="unknown" ;;
  esac
else
  inferred=true
  if [ -f "$dir/package-lock.json" ]; then
    package_manager="npm"
  elif [ -f "$dir/yarn.lock" ]; then
    package_manager="yarn"
  elif [ -f "$dir/pnpm-lock.yaml" ]; then
    package_manager="pnpm"
  elif [ -f "$dir/bun.lockb" ] || [ -f "$dir/bun.lock" ]; then
    package_manager="bun"
  else
    package_manager="unknown"
  fi
fi

lockfile=""
case "$package_manager" in
  npm) lockfile="package-lock.json" ;;
  yarn) lockfile="yarn.lock" ;;
  pnpm) lockfile="pnpm-lock.yaml" ;;
  bun)
    if [ -f "$dir/bun.lock" ]; then
      lockfile="bun.lock"
    else
      lockfile="bun.lockb"
    fi
    ;;
esac

has_test_script="$(jq -r 'if (.scripts.test // "") != "" then "true" else "false" end' "$dir/package.json")"
has_build_prepare_script="$(jq -r 'if (.scripts["build:prepare"] // "") != "" then "true" else "false" end' "$dir/package.json")"

supported=true
reason=""
if [ -z "$node_version_file" ]; then
  supported=false
  reason="no .node-version or .nvmrc"
elif [ -z "$node_major" ]; then
  supported=false
  reason="unparseable Node version '${node_version}' in ${node_version_file}"
fi
case "$package_manager" in
  npm) ;;
  yarn)
    yarn_major="${package_manager_version%%.*}"
    case "$yarn_major" in
      "" | *[!0-9]*) yarn_major="" ;;
    esac
    if [ -z "$package_manager_version" ]; then
      # Both pipelines need the exact Berry release: the AppImage shims
      # .yarn/releases/yarn-<pin>.cjs on corepack-less Node, Flatpak
      # always runs that file. An unpinned Yarn (inferred from yarn.lock
      # alone) cannot be supported honestly.
      supported=false
      reason="Yarn without a packageManager version pin is not handled automatically; the pipelines need the exact Berry release"
    elif [ -n "$yarn_major" ] && [ "$yarn_major" -lt 2 ]; then
      supported=false
      reason="Yarn Classic (${package_manager_version}) is not supported; only npm and Yarn Berry are handled automatically"
    elif [ -n "$node_major" ] && [ "$node_major" -ge 25 ]; then
      # Corepack was removed in Node 25, so Berry can only come from the
      # release upstream commits. Without it the pipelines fail closed
      # later (AppImage override step / flatpak-prepare); say so here so
      # upstream-health can warn while this is still only on dev.
      if [ ! -f "$dir/.yarn/releases/yarn-${package_manager_version}.cjs" ]; then
        supported=false
        reason="Yarn Berry on Node ${node_major} is not supported without a committed .yarn/releases/yarn-${package_manager_version}.cjs (corepack was removed in Node 25)"
      fi
    fi
    ;;
  *)
    supported=false
    reason="package manager '${package_manager}' is not handled automatically (only npm and Yarn Berry are)"
    ;;
esac
if [ "$supported" = true ] && [ -n "$lockfile" ] && [ ! -f "$dir/$lockfile" ]; then
  supported=false
  reason="expected lockfile ${lockfile} is missing"
fi
if [ "$supported" = true ] && [ "$has_test_script" != true ]; then
  supported=false
  reason="package.json has no test script"
fi
if [ "$supported" = true ] && [ "$has_build_prepare_script" != true ]; then
  supported=false
  reason="package.json has no build:prepare script"
fi

jq -n \
  --arg node_version_file "$node_version_file" \
  --arg node_version "$node_version" \
  --arg node_major "$node_major" \
  --arg package_manager "$package_manager" \
  --arg package_manager_version "$package_manager_version" \
  --argjson inferred "$inferred" \
  --arg lockfile "$lockfile" \
  --argjson supported "$supported" \
  --arg reason "$reason" \
  '{
    node_version_file: $node_version_file,
    node_version: $node_version,
    node_major: $node_major,
    package_manager: $package_manager,
    package_manager_version: $package_manager_version,
    inferred: $inferred,
    lockfile: $lockfile,
    supported: $supported,
    reason: $reason
  }'
