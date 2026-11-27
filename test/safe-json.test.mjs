import assert from 'node:assert/strict'
import test from 'node:test'
import { assertSafeText, hashText, safeMetadata, stableStringify } from '../src/safe-json.mjs'

test('safeMetadata keeps only bounded plain metadata', () => {
  const value = safeMetadata({
    tool: 'system_stats',
    durationMs: 12,
    nested: { status: 'ok', tags: ['local', 'fixture'] }
  })
  assert.deepEqual(value, {
    tool: 'system_stats',
    durationMs: 12,
    nested: { status: 'ok', tags: ['local', 'fixture'] }
  })
})

test('safeMetadata rejects secret-bearing keys before storage', () => {
  for (const key of ['apiKey', 'access_token', 'authorization', 'cookie', 'password', 'prompt', 'response', 'thoughtSignature']) {
    assert.throws(() => safeMetadata({ [key]: 'redacted' }), /unsafe key/i)
  }
  assert.doesNotThrow(() => safeMetadata({ promptTokens: 10, completionTokens: 4, totalTokens: 14 }))
})

test('safeMetadata rejects common secret values and personal email addresses', () => {
  for (const value of [
    'Bearer abc.def.ghi',
    'sk-abcdefghijklmnopqrstuvwxyz',
    'ghp_abcdefghijklmnopqrstuvwxyz123456',
    'https://user:password@example.test/path',
    'person@example.test'
  ]) {
    assert.throws(() => assertSafeText(value, 'summary'), /unsafe content/i)
  }
})

test('safeMetadata rejects unsupported values cycles and oversized payloads', () => {
  assert.throws(() => safeMetadata({ value: undefined }), /unsupported/i)
  assert.throws(() => safeMetadata({ value: Number.NaN }), /finite/i)
  const cyclic = {}
  cyclic.self = cyclic
  assert.throws(() => safeMetadata(cyclic), /cyclic|depth/i)
  assert.throws(() => safeMetadata({ value: 'x'.repeat(20_000) }), /large|length|limit/i)
})

test('stableStringify and hashText are deterministic and key-order independent', () => {
  assert.equal(stableStringify({ b: 2, a: 1 }), stableStringify({ a: 1, b: 2 }))
  assert.equal(hashText('same'), hashText('same'))
  assert.match(hashText('same'), /^[a-f0-9]{64}$/)
})
