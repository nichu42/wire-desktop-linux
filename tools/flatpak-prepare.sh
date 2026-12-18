#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
#
# Prepare a reproducible Flatpak source build using the same dependency policy
# as the AppImage:
#   - resolve the upstream tag, commit and target Electron/builder/fuses
#   - detect the upstream toolchain (npm or Yarn Berry) and update its lockfile
#   - download the production config archive and pin its checksum
#   - generate the offline package/Electron sources for the detected manager
#   - render flatpak/<app-id>.yml from the template
#
# Usage:
#   tools/flatpak-prepare.sh [tag] [--electron supported|latest|upstream] \
#     [--builder latest|upstream] [--electron-version v] [--builder-version v] \
#     [--fuses-version v] [--runtime branch] [--node major] [--output path] \
#     [--release-tag v3.47.5383-r1]
#
# Environment:
#   ELECTRON_POLICY   Electron version policy (default: supported)
#   BUILDER_POLICY    electron-builder version policy (default: latest)
#   RUNTIME_VERSION   Freedesktop runtime/BaseApp branch (default: auto via flatpak-resolve.sh)
#   BASE_VERSION      Electron2 BaseApp branch (default: RUNTIME_VERSION)
#   NODE_VERSION      Node SDK extension major (default: auto via flatpak-resolve.sh)
#   OUTPUT            Rendered manifest path
#   RELEASE_TAG       GitHub release shown in the About screen (default: v<version>)

set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

tag_arg=""
ELECTRON_POLICY="${ELECTRON_POLICY:-supported}"
BUILDER_POLICY="${BUILDER_POLICY:-latest}"
TARGET_ELECTRON="${TARGET_ELECTRON:-}"
TARGET_BUILDER="${TARGET_BUILDER:-}"
TARGET_FUSES="${TARGET_FUSES:-}"
RUNTIME_VERSION="${RUNTIME_VERSION:-}"
BASE_VERSION="${BASE_VERSION:-}"
NODE_VERSION="${NODE_VERSION:-}"
OUTPUT="${OUTPUT:-}"
RELEASE_TAG="${RELEASE_TAG:-}"

while [ "$#" -gt 0 ]; do
  case "$1" in
    --tag) tag_arg="${2:-}"; shift 2 ;;
    --electron) ELECTRON_POLICY="${2:-}"; shift 2 ;;
    --builder) BUILDER_POLICY="${2:-}"; shift 2 ;;
    --electron-version) TARGET_ELECTRON="${2:-}"; shift 2 ;;
    --builder-version) TARGET_BUILDER="${2:-}"; shift 2 ;;
    --fuses-version) TARGET_FUSES="${2:-}"; shift 2 ;;
    --runtime) RUNTIME_VERSION="${2:-}"; shift 2 ;;
    --node) NODE_VERSION="${2:-}"; shift 2 ;;
    --output) OUTPUT="${2:-}"; shift 2 ;;
    --release-tag) RELEASE_TAG="${2:-}"; shift 2 ;;
    -h | --help)
      sed -n '3,23p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    -*)
      echo "flatpak-prepare: unknown argument: $1" >&2
      exit 2
      ;;
    *)
      if [ -z "$tag_arg" ]; then
        tag_arg="$1"
        shift
      else
        echo "flatpak-prepare: unexpected argument: $1" >&2
        exit 2
      fi
      ;;
  esac
done

TAG="${tag_arg:-${TAG:-}}"

if [ -z "$TAG" ]; then
  if ! command -v gh >/dev/null 2>&1; then
    echo "flatpak-prepare: pass a tag or install gh to resolve the latest windows/* tag" >&2
    exit 1
  fi
  TAG="$(gh api "repos/wireapp/wire-desktop/releases?per_page=50" \
    --jq '[.[] | select(.tag_name | startswith("windows/"))][0].tag_name')"
fi

if ! [[ "$TAG" =~ ^windows/([0-9]+\.[0-9]+\.[0-9]+)$ ]]; then
  echo "flatpak-prepare: invalid upstream tag: $TAG" >&2
  exit 1
fi
VERSION="${BASH_REMATCH[1]}"
BUILD="${VERSION##*.}"
RELEASE_TAG="${RELEASE_TAG:-v$VERSION}"

for cmd in curl git jq sha256sum node npm flatpak-node-generator; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "flatpak-prepare: missing required command: $cmd" >&2
    exit 1
  fi
done

if [ -z "$RUNTIME_VERSION" ] || [ "$RUNTIME_VERSION" = "latest" ] || [ -z "$NODE_VERSION" ] || [ "$NODE_VERSION" = "latest" ]; then
  resolve_args=()
  if [ -n "$RUNTIME_VERSION" ]; then
    resolve_args+=(--runtime "$RUNTIME_VERSION")
  fi
  if [ -n "$NODE_VERSION" ]; then
    resolve_args+=(--node "$NODE_VERSION")
  fi
  flatpak_env="$(bash "$ROOT/tools/flatpak-resolve.sh" "${resolve_args[@]}")"
  if [ -z "$RUNTIME_VERSION" ] || [ "$RUNTIME_VERSION" = "latest" ]; then
    RUNTIME_VERSION="$(jq -r '.runtime' <<<"$flatpak_env")"
  fi
  if [ -z "$NODE_VERSION" ] || [ "$NODE_VERSION" = "latest" ]; then
    NODE_VERSION="$(jq -r '.node' <<<"$flatpak_env")"
  fi
fi
BASE_VERSION="${BASE_VERSION:-$RUNTIME_VERSION}"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

git clone --quiet --depth 1 --branch "$TAG" \
  https://github.com/wireapp/wire-desktop.git "$tmp/upstream"
commit="$(git -C "$tmp/upstream" rev-parse HEAD)"

deps="$(bash "$ROOT/tools/resolve-deps.sh" \
  --package-json "$tmp/upstream/package.json" \
  --electron "$ELECTRON_POLICY" \
  --builder "$BUILDER_POLICY")"

upstream_electron="$(jq -r '.upstream_electron' <<<"$deps")"
upstream_builder="$(jq -r '.upstream_builder' <<<"$deps")"
electron="${TARGET_ELECTRON:-$(jq -r '.electron' <<<"$deps")}"
builder="${TARGET_BUILDER:-$(jq -r '.builder' <<<"$deps")}"
fuses="${TARGET_FUSES:-$(jq -r '.fuses' <<<"$deps")}"
eol_escape=false
if [ "${electron%%.*}" != "${upstream_electron%%.*}" ]; then
  eol_escape=true
fi

# Detect the upstream toolchain instead of assuming one package manager:
# upstream has used Yarn Berry (<= 3.46) and npm (>= 3.47), and may swap
# again. Unknown toolchains fail closed here; upstream-health flags the
# drift on dev before it reaches a release tag.
toolchain="$(bash "$ROOT/tools/detect-toolchain.sh" "$tmp/upstream")"
package_manager="$(jq -r '.package_manager' <<<"$toolchain")"
package_manager_version="$(jq -r '.package_manager_version' <<<"$toolchain")"
lockfile="$(jq -r '.lockfile' <<<"$toolchain")"
if [ "$(jq -r '.supported' <<<"$toolchain")" != true ]; then
  echo "flatpak-prepare: upstream $TAG toolchain is not handled automatically: $(jq -r '.reason' <<<"$toolchain")" >&2
  exit 1
fi

case "$package_manager" in
  npm)
    # flatpak-node-generator's npm mode requires a lockfile generated
    # without a populated node_modules tree, so update it lockfile-only.
    (
      cd "$tmp/upstream"
      npm pkg set \
        "devDependencies.electron=$electron" \
        "devDependencies.electron-builder=$builder" \
        "devDependencies.@electron/fuses=$fuses"
      npm install --package-lock-only --ignore-scripts --no-audit --no-fund
    )
    ;;
  yarn)
    yarn_bin=".yarn/releases/yarn-${package_manager_version}.cjs"
    if [ ! -f "$tmp/upstream/$yarn_bin" ]; then
      echo "flatpak-prepare: upstream has no $yarn_bin" >&2
      exit 1
    fi
    (
      cd "$tmp/upstream"
      node "$yarn_bin" up --mode=update-lockfile \
        "electron@$electron" "electron-builder@$builder" "@electron/fuses@$fuses"
    )
    ;;
  *)
    echo "flatpak-prepare: unsupported package manager: $package_manager" >&2
    exit 1
    ;;
esac

if ! jq -e \
  --arg e "$electron" \
  --arg b "$builder" \
  --arg f "$fuses" \
  '.devDependencies.electron == $e and .devDependencies["electron-builder"] == $b and .devDependencies["@electron/fuses"] == $f' \
  "$tmp/upstream/package.json" >/dev/null; then
  echo "flatpak-prepare: lockfile update did not record expected devDependencies" >&2
  exit 1
fi

cp "$tmp/upstream/package.json" "$ROOT/flatpak/package.json"
cp "$tmp/upstream/$lockfile" "$ROOT/flatpak/$lockfile"
lockfile_sha256="$(sha256sum "$ROOT/flatpak/$lockfile" | cut -d' ' -f1)"

config_spec="$(jq -r '.dependencies["wire-web-config-production"] // empty' "$tmp/upstream/app-config/package.json")"
if [ -z "$config_spec" ]; then
  echo "flatpak-prepare: app-config/package.json has no wire-web-config-production pin" >&2
  exit 1
fi
config_repo="${config_spec%%#*}"
config_ref="${config_spec##*#}"
if [ -z "$config_ref" ] || [ "$config_ref" = "$config_spec" ]; then
  echo "flatpak-prepare: could not parse production config pin: $config_spec" >&2
  exit 1
fi
# `archive/<ref>.tar.gz` resolves tags, branches and commit SHAs alike; the
# `refs/tags/` form breaks if upstream ever pins a commit.
config_url="${config_repo}/archive/${config_ref}.tar.gz"
curl -fsSL "$config_url" -o "$tmp/config.tar.gz"
config_sha256="$(sha256sum "$tmp/config.tar.gz" | cut -d' ' -f1)"

flatpak-node-generator "$package_manager" --no-playwright-browsers \
  "$ROOT/flatpak/$lockfile" -o "$ROOT/flatpak/generated-sources.json"

render_args=(
  --tag "$TAG"
  --commit "$commit"
  --version "$VERSION"
  --release-tag "$RELEASE_TAG"
  --build "$BUILD"
  --electron "$electron"
  --package-manager "$package_manager"
  --package-manager-version "$package_manager_version"
  --runtime "$RUNTIME_VERSION"
  --base "$BASE_VERSION"
  --node "$NODE_VERSION"
  --date "$(date -u +%F)"
  --config-url "$config_url"
  --config-sha256 "$config_sha256"
)
if [ -n "$OUTPUT" ]; then
  render_args+=(--output "$OUTPUT")
fi

node "$ROOT/tools/flatpak-render-manifest.mjs" "${render_args[@]}"

jq -n \
  --arg app_id "io.github.nichu42.wire-desktop-linux" \
  --arg tag "$TAG" \
  --arg commit "$commit" \
  --arg version "$VERSION" \
  --arg release_tag "$RELEASE_TAG" \
  --arg build "$BUILD" \
  --arg electron "$electron" \
  --arg upstream_electron "$upstream_electron" \
  --arg builder "$builder" \
  --arg upstream_builder "$upstream_builder" \
  --arg fuses "$fuses" \
  --argjson eol_escape "$eol_escape" \
  --arg electron_policy "$ELECTRON_POLICY" \
  --arg builder_policy "$BUILDER_POLICY" \
  --arg lockfile_sha256 "$lockfile_sha256" \
  --arg package_manager "$package_manager" \
  --arg package_manager_version "$package_manager_version" \
  --arg runtime "$RUNTIME_VERSION" \
  --arg base "$BASE_VERSION" \
  --arg node "$NODE_VERSION" \
  --arg config_ref "$config_ref" \
  --arg config_url "$config_url" \
  --arg config_sha256 "$config_sha256" \
  --arg date "$(date -u +%F)" \
  '{
    schema: 1,
    app_id: $app_id,
    upstream_tag: $tag,
    upstream_commit: $commit,
    version: $version,
    release_tag: $release_tag,
    build: $build,
    electron: $electron,
    upstream_electron: $upstream_electron,
    builder: $builder,
    upstream_builder: $upstream_builder,
    fuses: $fuses,
    eol_escape: $eol_escape,
    electron_policy: $electron_policy,
    builder_policy: $builder_policy,
    lockfile_sha256: $lockfile_sha256,
    package_manager: $package_manager,
    package_manager_version: $package_manager_version,
    runtime: $runtime,
    base: $base,
    node: $node,
    config_ref: $config_ref,
    config_url: $config_url,
    config_sha256: $config_sha256,
    prepared_at: $date
  }' > flatpak/prepared.json

echo "flatpak-prepare: prepared Wire $VERSION ($RELEASE_TAG, Electron $electron, builder $builder, config $config_ref)"
