import { spawn as nodeSpawn } from 'node:child_process'
import { fileURLToPath } from 'node:url'
import { join } from 'node:path'

const HOST_SCRIPT = fileURLToPath(new URL('../scripts/powershell-sql-host.ps1', import.meta.url))
const PROCEDURE_NAME = /^[A-Za-z_][A-Za-z0-9_.]{0,127}$/
const PARAMETER_NAME = /^@?[A-Za-z_][A-Za-z0-9_]{0,127}$/

export class PersistenceError extends Error {
  constructor(code, message, options = {}) {
    super(message)
    this.name = 'PersistenceError'
    this.code = code
    this.retryable = options.retryable ?? false
  }
}

export function normalizeSqlConfig(config = {}) {
  const server = String(config.server ?? 'localhost')
  const database = String(config.database ?? 'ToolboxContext')
  if (!/^[A-Za-z0-9_.:\\-]{1,128}$/.test(server)) throw new Error('Invalid SQL Server instance name')
  if (!/^[A-Za-z][A-Za-z0-9_$-]{0,127}$/.test(database)) throw new Error('Invalid SQL database name')
  const connectTimeoutSeconds = integerInRange(config.connectTimeoutSeconds, 2, 30, 5)
  const commandTimeoutSeconds = integerInRange(config.commandTimeoutSeconds, 2, 60, 20)
  const connectionString = [
    `Data Source=${server}`,
    `Initial Catalog=${database}`,
    'Integrated Security=SSPI',
    'Encrypt=True',
    'TrustServerCertificate=True',
    `Connect Timeout=${connectTimeoutSeconds}`,
    'Application Name=Toolbox Persistence'
  ].join(';')
  return {
    server,
    database,
    connectionString,
    connectTimeoutSeconds,
    commandTimeoutSeconds,
    powershellPath: String(config.powershellPath ?? 'powershell.exe'),
    hostScript: String(config.hostScript ?? HOST_SCRIPT)
  }
}

function integerInRange(value, min, max, fallback) {
  const parsed = Number(value ?? fallback)
  if (!Number.isInteger(parsed) || parsed < min || parsed > max) {
    throw new Error(`SQL timeout must be an integer from ${min} to ${max}`)
  }
  return parsed
}

export function createPowerShellSqlAdapter(config = {}, options = {}) {
  const settings = normalizeSqlConfig(config)
  const spawnImpl = options.spawnImpl ?? nodeSpawn
  const startupTimeoutMs = options.startupTimeoutMs ?? 10_000
  const requestTimeoutMs = options.requestTimeoutMs ?? (settings.commandTimeoutSeconds + 5) * 1_000
  let child = null
  let closed = false
  let poisoned = false
  let starting = null
  let sequence = 0
  let buffer = ''
  let stderrBytes = 0
  const pending = new Map()
  let queue = Promise.resolve()

  function failPending(code, message) {
    for (const entry of pending.values()) {
      clearTimeout(entry.timer)
      entry.reject(new PersistenceError(code, message, { retryable: true }))
    }
    pending.clear()
  }

  function stopHost() {
    if (!child) return
    try { child.kill() } catch { /* process already exited */ }
    child = null
  }

  function poison(code, message) {
    poisoned = true
    failPending(code, message)
    stopHost()
  }

  function handleLine(line) {
    if (!line.trim()) return
    let message
    try { message = JSON.parse(line) } catch { return }
    if (message.event === 'ready') {
      const ready = starting
      starting = null
      ready?.resolve()
      return
    }
    const entry = pending.get(message.id)
    if (!entry) return
    pending.delete(message.id)
    clearTimeout(entry.timer)
    if (message.ok === true) {
      entry.resolve({ resultSets: message.resultSets ?? [], output: message.output ?? {} })
    } else {
      const number = Number.isInteger(message.error?.number) ? message.error.number : 0
      const code = number > 0 ? `SQL_${number}` : 'SQL_ERROR'
      entry.reject(new PersistenceError(code, `SQL Server operation failed (${code})`, { retryable: number <= 0 || number === -2 }))
    }
  }

  function launch() {
    if (closed) throw new PersistenceError('SQL_CLOSED', 'Persistence is closed')
    if (poisoned) throw new PersistenceError('SQL_RESTART_REQUIRED', 'SQL host requires a restart after a transport failure', { retryable: true })
    buffer = ''
    stderrBytes = 0
    try {
      child = spawnImpl(settings.powershellPath, [
        '-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass',
        '-File', settings.hostScript,
        '-ConnectionString', settings.connectionString,
        '-CommandTimeoutSeconds', String(settings.commandTimeoutSeconds)
      ], {
        windowsHide: true,
        stdio: ['pipe', 'pipe', 'pipe'],
        env: { ...process.env }
      })
    } catch {
      poison('SQL_START_FAILED', 'SQL host could not be started')
      throw new PersistenceError('SQL_START_FAILED', 'SQL host could not be started', { retryable: true })
    }
    child.on('error', () => poison('SQL_START_FAILED', 'SQL host could not be started'))
    child.on('exit', () => {
      if (!closed) poison('SQL_HOST_EXITED', 'SQL host exited unexpectedly')
      child = null
    })
    child.stdout.on('data', (chunk) => {
      buffer += chunk.toString()
      while (buffer.includes('\n')) {
        const index = buffer.indexOf('\n')
        handleLine(buffer.slice(0, index))
        buffer = buffer.slice(index + 1)
      }
    })
    child.stderr.on('data', (chunk) => { stderrBytes = Math.min(64_384, stderrBytes + chunk.length) })
    let resolveReady
    let rejectReady
    const ready = new Promise((resolve, reject) => {
      resolveReady = resolve
      rejectReady = reject
      const timer = setTimeout(() => {
        if (starting) reject(new PersistenceError('SQL_START_TIMEOUT', 'SQL host startup timed out', { retryable: true }))
      }, startupTimeoutMs)
      resolveReady = () => { clearTimeout(timer); resolve() }
      rejectReady = (error) => { clearTimeout(timer); reject(error) }
    })
    starting = { promise: ready, resolve: resolveReady, reject: rejectReady }
    return ready
  }

  async function init() {
    if (closed) throw new PersistenceError('SQL_CLOSED', 'Persistence is closed')
    if (child) return
    poisoned = false
    try {
      await launch()
    } catch (error) {
      stopHost()
      throw error
    }
  }

  function execute(request) {
    if (poisoned) throw new PersistenceError('SQL_RESTART_REQUIRED', 'SQL host requires a restart after a transport failure', { retryable: true })
    if (!child || closed) {
      throw new PersistenceError('SQL_UNAVAILABLE', 'SQL host is unavailable', { retryable: true })
    }
    return new Promise((resolve, reject) => {
      const id = ++sequence
      const timer = setTimeout(() => poison('SQL_TIMEOUT', 'SQL operation timed out'), requestTimeoutMs)
      pending.set(id, { resolve, reject, timer })
      try {
        const payload = `${JSON.stringify({ id, ...request })}\n`
        child.stdin.write(payload, (error) => {
          if (error) poison('SQL_WRITE_FAILED', 'SQL host input failed')
        })
      } catch {
        poison('SQL_WRITE_FAILED', 'SQL host input failed')
      }
    })
  }

  function call(name, parameters = {}) {
    let request
    try {
      if (!PROCEDURE_NAME.test(name)) throw new Error('invalid procedure')
      if (!parameters || typeof parameters !== 'object' || Array.isArray(parameters)) throw new Error('invalid parameters')
      for (const key of Object.keys(parameters)) {
        if (!PARAMETER_NAME.test(key)) throw new Error('invalid parameter')
      }
      request = { kind: 'procedure', name, parameters }
    } catch {
      return Promise.reject(new Error('Invalid SQL procedure or parameter identifier'))
    }
    const operation = queue.then(() => execute(request))
    queue = operation.catch(() => {})
    return operation
  }

  function script(sql) {
    if (typeof sql !== 'string' || !sql.trim()) return Promise.reject(new Error('SQL script must not be empty'))
    const operation = queue.then(() => execute({ kind: 'script', sql }))
    queue = operation.catch(() => {})
    return operation
  }

  async function close() {
    if (closed) return
    closed = true
    failPending('SQL_CLOSED', 'Persistence is closed')
    if (child) {
      try { child.stdin.end('{"kind":"close"}\n') } catch { /* ignore */ }
    }
    stopHost()
  }

  return {
    init,
    call,
    script,
    close,
    status: () => ({
      available: Boolean(child) && !poisoned && !closed,
      transport: 'powershell-system-data-sqlclient',
      server: settings.server,
      database: settings.database,
      stderrBytes
    })
  }
}
