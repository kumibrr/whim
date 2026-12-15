import { readdir } from 'node:fs/promises';
import { join, resolve } from 'node:path';
import { pathToFileURL } from 'node:url';
import { runCommand } from './prepare-release-version.mjs';

export function resolveGlitchTipSymbolConfig(env = process.env) {
  const url = (env.GLITCHTIP_URL || env.SENTRY_URL || '').trim();
  const authToken = (env.GLITCHTIP_AUTH_TOKEN || env.SENTRY_AUTH_TOKEN || '').trim();
  const org = (env.GLITCHTIP_ORG || env.SENTRY_ORG || '').trim();
  const project = (env.GLITCHTIP_PROJECT || env.SENTRY_PROJECT || '').trim();

  const missing = [];
  if (!url) missing.push('GLITCHTIP_URL (or SENTRY_URL)');
  if (!authToken) missing.push('GLITCHTIP_AUTH_TOKEN (or SENTRY_AUTH_TOKEN)');
  if (!org) missing.push('GLITCHTIP_ORG (or SENTRY_ORG)');
  if (!project) missing.push('GLITCHTIP_PROJECT (or SENTRY_PROJECT)');

  if (missing.length > 0) {
    throw new Error(`Missing GlitchTip symbol upload configuration: ${missing.join(', ')}.`);
  }

  return { url, authToken, org, project };
}

export async function uploadGlitchTipSymbols(
  archivePath,
  { env = process.env, run = runCommand, listDir = readdir } = {},
) {
  if (!archivePath) throw new Error('Missing archive path for GlitchTip symbol upload.');
  const config = resolveGlitchTipSymbolConfig(env);
  const dsymsPath = join(archivePath, 'dSYMs');

  let entries;
  try {
    entries = await listDir(dsymsPath);
  } catch (error) {
    throw new Error(`Missing dSYMs directory at ${dsymsPath}: ${error.message}`);
  }
  const dsyms = entries.filter((name) => name.endsWith('.dSYM'));
  if (dsyms.length === 0) {
    throw new Error(`No .dSYM bundles found in ${dsymsPath}.`);
  }

  const cli = (env.SENTRY_CLI_PATH || 'sentry-cli').trim();
  await run(cli, ['debug-files', 'upload', '--include-sources', dsymsPath], {
    env: {
      ...env,
      SENTRY_URL: config.url,
      SENTRY_AUTH_TOKEN: config.authToken,
      SENTRY_ORG: config.org,
      SENTRY_PROJECT: config.project,
    },
  });
}

if (process.argv[1] && import.meta.url === pathToFileURL(resolve(process.argv[1])).href) {
  try {
    await uploadGlitchTipSymbols(process.argv[2] ?? process.env.CI_ARCHIVE_PATH);
    console.log('GlitchTip dSYM symbol upload succeeded.');
  } catch (error) {
    console.error(error.message);
    process.exitCode = 1;
  }
}
