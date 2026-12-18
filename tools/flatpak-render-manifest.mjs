#!/usr/bin/env node
// SPDX-License-Identifier: GPL-3.0-or-later
//
// Render the Flatpak manifest template with the current upstream release,
// Electron and production-config values. The rendered file is a build input,
// not something that should be committed.
//
// Usage:
//   node tools/flatpak-render-manifest.mjs \
//     --tag windows/3.47.5383 --commit <sha> --version 3.47.5383 --build 5383 \
//     --electron 43.10.1 --package-manager npm --config-url <url> \
//     --config-sha256 <sha> \
//     --runtime 26.08 --base 26.08 --node 26 [--date YYYY-MM-DD] \
//     [--release-tag v3.47.5383-r1] \
//     [--output flatpak/io.github.nichu42.wire-desktop-linux.yml]

import fs from 'node:fs';
import path from 'node:path';

const root = process.cwd();
const appId = 'io.github.nichu42.wire-desktop-linux';
const templatePath = path.join(root, 'flatpak', `${appId}.yml.in`);

const args = process.argv.slice(2);
const options = {};
for (let index = 0; index < args.length; index += 1) {
  const key = args[index];
  if (!key.startsWith('--')) {
    throw new Error(`Unexpected argument: ${key}`);
  }
  const value = args[index + 1];
  if (value === undefined || value.startsWith('--')) {
    throw new Error(`Missing value for ${key}`);
  }
  options[key.slice(2)] = value;
  index += 1;
}

const required = ['tag', 'commit', 'version', 'build', 'electron', 'package-manager', 'config-url', 'config-sha256', 'runtime', 'base', 'node'];
for (const key of required) {
  if (!options[key]) {
    throw new Error(`Missing required option --${key}`);
  }
}

// Shown in the in-app About screen; defaults to the plain version so local
// builds without a GitHub release still render something sensible.
if (!options['release-tag']) {
  options['release-tag'] = `v${options.version}`;
}

// Package-manager-specific manifest blocks. Upstream has used Yarn Berry
// (<= 3.46) and npm (>= 3.47); select by the detected toolchain instead of
// hardcoding one. Unsupported managers must be rejected by the caller
// (tools/detect-toolchain.sh / flatpak-prepare.sh) before rendering.
const packageManager = options['package-manager'];
const packageManagerVersion = options['package-manager-version'] || '';
if (!['npm', 'yarn'].includes(packageManager)) {
  throw new Error(`Unsupported --package-manager: ${packageManager} (expected npm or yarn)`);
}
if (packageManager === 'yarn' && !packageManagerVersion) {
  throw new Error('Missing --package-manager-version for yarn builds');
}
const yarnBin = `.yarn/releases/yarn-${packageManagerVersion}.cjs`;
const pmBlocks = {
  npm: {
    lockfile: 'package-lock.json',
    env: [
      '        npm_config_cache: /run/build/wire-desktop/flatpak-node/npm-cache',
      "        npm_config_offline: 'true'",
    ].join('\n'),
    install: [
      '      - npm ci --offline --ignore-scripts --no-audit --no-fund',
      '      - node node_modules/electron/install.js',
    ].join('\n'),
    build: [
      '      - npm run build:prepare',
      '      - ./node_modules/.bin/electron-builder --linux --dir --x64 --config tools/electron-builder-flatpak.config.cjs',
    ].join('\n'),
  },
  yarn: {
    lockfile: 'yarn.lock',
    env: [
      '        YARN_GLOBAL_FOLDER: /run/build/wire-desktop/flatpak-node/yarn-berry',
      "        YARN_ENABLE_GLOBAL_CACHE: '0'",
      "        YARN_ENABLE_INLINE_BUILDS: '1'",
      "        YARN_ENABLE_TELEMETRY: '0'",
      "        YARN_ENABLE_NETWORK: '0'",
      "        npm_config_offline: 'true'",
    ].join('\n'),
    install: [
      `      - node ${yarnBin} plugin import /run/build/wire-desktop/flatpak-node/flatpak-yarn.js`,
      `      - node ${yarnBin} convertToZip ${yarnBin}`,
      `      - node ${yarnBin} install --immutable --mode=skip-build`,
      '      - node node_modules/electron/install.js',
    ].join('\n'),
    build: [
      `      - node ${yarnBin} build:prepare`,
      `      - node ${yarnBin} electron-builder --linux --dir --x64 --config tools/electron-builder-flatpak.config.cjs`,
    ].join('\n'),
  },
};
const pm = pmBlocks[packageManager];

const values = {
  RUNTIME_VERSION: options.runtime,
  BASE_VERSION: options.base,
  NODE_VERSION: options.node,
  UPSTREAM_TAG: options.tag,
  UPSTREAM_COMMIT: options.commit,
  APP_VERSION: options.version,
  RELEASE_TAG: options['release-tag'],
  BUILD_NUMBER: options.build,
  BUILD_DATE: options.date || new Date().toISOString().slice(0, 10),
  ELECTRON_VERSION: options.electron,
  CONFIG_URL: options['config-url'],
  CONFIG_SHA256: options['config-sha256'],
  LOCKFILE: pm.lockfile,
  PM_ENV: pm.env,
  INSTALL_COMMANDS: pm.install,
  BUILD_COMMANDS: pm.build,
};

let manifest = fs.readFileSync(templatePath, 'utf8');
for (const [key, value] of Object.entries(values)) {
  manifest = manifest.replaceAll(`@${key}@`, value);
}

const unresolved = manifest.match(/@[A-Z0-9_]+@/g);
if (unresolved) {
  throw new Error(`Unresolved manifest placeholders: ${unresolved.join(', ')}`);
}

const outputPath = path.resolve(
  root,
  options.output || path.join('flatpak', `${appId}.yml`),
);
fs.writeFileSync(outputPath, manifest);
console.log(`flatpak-render-manifest: wrote ${path.relative(root, outputPath)}`);
