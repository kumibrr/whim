import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtemp, mkdir, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { resolveGlitchTipSymbolConfig, uploadGlitchTipSymbols } from './upload-glitchtip-symbols.mjs';

test('resolveGlitchTipSymbolConfig prefers GLITCHTIP_* variables and falls back to SENTRY_*', () => {
  const config = resolveGlitchTipSymbolConfig({
    GLITCHTIP_URL: 'https://glitchtip.example.com',
    SENTRY_URL: 'https://ignored.example.com',
    SENTRY_AUTH_TOKEN: 'secret-token',
    GLITCHTIP_ORG: 'whim-org',
    SENTRY_PROJECT: 'whim-ios',
  });
  assert.deepEqual(config, {
    url: 'https://glitchtip.example.com',
    authToken: 'secret-token',
    org: 'whim-org',
    project: 'whim-ios',
  });
});

test('resolveGlitchTipSymbolConfig fails clearly when required variables are missing', () => {
  assert.throws(
    () => resolveGlitchTipSymbolConfig({ GLITCHTIP_URL: 'https://glitchtip.example.com' }),
    /Missing GlitchTip symbol upload configuration: GLITCHTIP_AUTH_TOKEN/,
  );
});

test('uploadGlitchTipSymbols uploads dSYMs from archive using sentry-cli', async () => {
  const archive = await mkdtemp(join(tmpdir(), 'whim-dsym-test-'));
  try {
    await mkdir(join(archive, 'dSYMs', 'whim.app.dSYM'), { recursive: true });
    const calls = [];
    await uploadGlitchTipSymbols(archive, {
      env: {
        GLITCHTIP_URL: 'https://glitchtip.example.com',
        GLITCHTIP_AUTH_TOKEN: 'tok_123',
        GLITCHTIP_ORG: 'whim',
        GLITCHTIP_PROJECT: 'whim-app',
      },
      run: async (exe, args, options) => {
        calls.push({ exe, args, options });
      },
    });
    assert.equal(calls.length, 1);
    assert.equal(calls[0].exe, 'sentry-cli');
    assert.deepEqual(calls[0].args, ['debug-files', 'upload', '--include-sources', join(archive, 'dSYMs')]);
    assert.equal(calls[0].options.env.SENTRY_URL, 'https://glitchtip.example.com');
    assert.equal(calls[0].options.env.SENTRY_AUTH_TOKEN, 'tok_123');
    assert.equal(calls[0].options.env.SENTRY_ORG, 'whim');
    assert.equal(calls[0].options.env.SENTRY_PROJECT, 'whim-app');
  } finally {
    await rm(archive, { recursive: true, force: true });
  }
});

test('uploadGlitchTipSymbols fails when archive contains no .dSYM bundles', async () => {
  const archive = await mkdtemp(join(tmpdir(), 'whim-dsym-empty-'));
  try {
    await mkdir(join(archive, 'dSYMs'), { recursive: true });
    await assert.rejects(
      () => uploadGlitchTipSymbols(archive, {
        env: {
          GLITCHTIP_URL: 'https://glitchtip.example.com',
          GLITCHTIP_AUTH_TOKEN: 'tok_123',
          GLITCHTIP_ORG: 'whim',
          GLITCHTIP_PROJECT: 'whim-app',
        },
        run: async () => {},
      }),
      /No \.dSYM bundles found/,
    );
  } finally {
    await rm(archive, { recursive: true, force: true });
  }
});
