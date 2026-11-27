import { createHash } from 'node:crypto'

const MAX_METADATA_BYTES = 16_384
const MAX_STRING_LENGTH = 8_000
const MAX_DEPTH = 8
const UNSAFE_KEYS = new Set([
  'accesstoken', 'apikey', 'authorization', 'body', 'cookie', 'credential', 'credentials',
  'headers', 'message', 'messages', 'oauth', 'password', 'passwd', 'prompt', 'prompttext',
  'refreshtoken', 'response', 'responsebody', 'secret', 'setcookie', 'thoughtsignature', 'token'
])
const TOKEN_COUNT_KEYS = new Set([
  'prompttokens', 'completiontokens', 'totaltokens', 'inputtokens', 'outputtokens', 'cachedtokens'
])
const SECRET_PATTERNS = [
  /\bBearer\s+[A-Za-z0-9._~+/=-]+/i,
  /\b(?:sk|rk)-[A-Za-z0-9_-]{16,}/,
  /\bgh[pousr]_[A-Za-z0-9]{20,}/,
  /\bgithub_pat_[A-Za-z0-9_]{20,}/,
  /\bxox[baprs]-[A-Za-z0-9-]{10,}/,
  /\bAKIA[0-9A-Z]{16}\b/,
  /\beyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\b/,
  /\bom-[A-Za-z0-9_-]{12,}/,
  /-----BEGIN (?:RSA |EC |OPENSSH )?PRIVATE KEY-----/,
  /[a-z][a-z0-9+.-]*:\/\/[^\s/@:]+:[^\s/@]+@/i,
  /\b[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}\b/i
]

function normalizeKey(key) {
  return key.replace(/[_-]/g, '').toLowerCase()
}

export function assertSafeText(value, label = 'text', options = {}) {
  if (typeof value !== 'string') throw new TypeError(`${label} must be a string`)
  const maxLength = options.maxLength ?? MAX_STRING_LENGTH
  const text = options.trim === false ? value : value.trim()
  if (!text) throw new Error(`${label} must not be empty`)
  if (text.length > maxLength) throw new Error(`${label} exceeds the ${maxLength}-character limit`)
  for (const pattern of SECRET_PATTERNS) {
    if (pattern.test(text)) throw new Error(`${label} contains unsafe content`)
  }
  return text
}

export function safeSummary(value, maxLength = 1_000) {
  return assertSafeText(String(value ?? '').replace(/\s+/g, ' '), 'summary', { maxLength })
}

export function safeMetadata(value) {
  const ancestors = new Set()
  let bytes = 0

  function visit(item, depth) {
    if (depth > MAX_DEPTH) throw new Error('metadata exceeds the supported depth')
    if (item === null || typeof item === 'boolean') return item
    if (typeof item === 'number') {
      if (!Number.isFinite(item)) throw new Error('metadata numbers must be finite')
      return item
    }
    if (typeof item === 'string') {
      const text = assertSafeText(item, 'metadata', { trim: false })
      if (!text) return ''
      bytes += Buffer.byteLength(text, 'utf8')
      if (bytes > MAX_METADATA_BYTES) throw new Error('metadata payload is too large')
      return text
    }
    if (typeof item !== 'object') throw new Error('metadata contains an unsupported value')
    if (ancestors.has(item)) throw new Error('metadata must not contain cyclic values')
    ancestors.add(item)
    try {
      if (Array.isArray(item)) {
        if (item.length > 100) throw new Error('metadata arrays must contain at most 100 items')
        return item.map((entry) => visit(entry, depth + 1))
      }
      const prototype = Object.getPrototypeOf(item)
      if (prototype !== Object.prototype && prototype !== null) {
        throw new Error('metadata must contain only plain objects')
      }
      const result = {}
      for (const [key, entry] of Object.entries(item)) {
        if (!/^[A-Za-z][A-Za-z0-9_.-]{0,63}$/.test(key)) throw new Error('metadata contains an invalid key')
        const normalized = normalizeKey(key)
        if (UNSAFE_KEYS.has(normalized) && !TOKEN_COUNT_KEYS.has(normalized)) {
          throw new Error(`metadata contains unsafe key ${key}`)
        }
        result[key] = visit(entry, depth + 1)
      }
      return result
    } finally {
      ancestors.delete(item)
    }
  }

  const sanitized = visit(value, 0)
  const serialized = JSON.stringify(sanitized)
  if (Buffer.byteLength(serialized, 'utf8') > MAX_METADATA_BYTES) throw new Error('metadata payload is too large')
  return sanitized
}

export function stableStringify(value) {
  if (value === null || typeof value !== 'object') return JSON.stringify(value)
  if (Array.isArray(value)) return `[${value.map((entry) => stableStringify(entry)).join(',')}]`
  return `{${Object.keys(value).sort().map((key) => `${JSON.stringify(key)}:${stableStringify(value[key])}`).join(',')}}`
}

export function hashText(value) {
  return createHash('sha256').update(String(value), 'utf8').digest('hex')
}
