import { spawnSync } from 'node:child_process'

const DEFAULT_PSQL = 'C:/GIT/toolbox-apps/vendor/postgresql/bin/psql.exe'

export function normalizePostgresConfig(config = {}) {
  const host = String(config.host ?? '127.0.0.1')
  const port = Number(config.port ?? 5432)
  const database = String(config.database ?? 'toolboxcontext')
  const user = String(config.user ?? 'vrm')
  const psqlPath = String(config.psqlPath ?? DEFAULT_PSQL)

  if (!Number.isInteger(port) || port < 1 || port > 65535) {
    throw new Error('Invalid PostgreSQL port')
  }
  if (!/^[A-Za-z0-9_.-]{1,128}$/.test(database)) {
    throw new Error('Invalid database name')
  }

  return { host, port, database, user, psqlPath }
}

export function escapeSqlValue(value) {
  if (value === null || value === undefined) return 'NULL'
  if (typeof value === 'number') return String(value)
  if (typeof value === 'boolean') return value ? 'TRUE' : 'FALSE'
  return `'${String(value).replace(/'/g, "''")}'`
}

const PROCEDURE_NAME = /^[A-Za-z_][A-Za-z0-9_.]{0,127}$/

export function mapProcedureName(name) {
  const clean = String(name).replace(/[[\]]/g, '').toLowerCase()
  if (!PROCEDURE_NAME.test(clean)) {
    throw new Error('Invalid procedure name')
  }
  return clean
}

// RFC 4180 field reader: doubled quotes inside a quoted field stay literal quotes, delimiters
// and newlines inside quotes do not split records. psql --csv emits exactly this dialect.
export function parseCsvRecords(text) {
  const records = []
  let field = ''
  let record = []
  let inQuotes = false
  let started = false

  for (let i = 0; i < text.length; i++) {
    const char = text[i]
    if (inQuotes) {
      if (char === '"') {
        if (text[i + 1] === '"') { field += '"'; i++ } else { inQuotes = false }
      } else {
        field += char
      }
      continue
    }
    if (char === '"') { inQuotes = true; started = true }
    else if (char === ',') { record.push(field); field = ''; started = true }
    else if (char === '\r') { /* handled with the following newline */ }
    else if (char === '\n') { record.push(field); field = ''; records.push(record); record = []; started = false }
    else { field += char; started = true }
  }
  if (started || field !== '') { record.push(field); records.push(record) }
  return records.filter((row) => row.length > 1 || row[0] !== '')
}

export function encodeJsonRowQuery(sql) {
  return `SELECT row_to_json(q)::text AS j FROM (${sql}) q`
}

// \bind values are lexed psql-side, not server-side: the surrounding quotes strip, '' doubles
// to one quote, and backslash escapes are interpreted by psql itself (measured: \n becomes a
// real newline, an E'' prefix is not special and stays literal). A raw newline splits the bind
// line and the call silently no-ops, so control characters are escaped psql-side; a value
// carrying a control character outside the escapable set is inlined as a server-side literal
// instead of bound.
const BIND_UNESCAPABLE = /[\u0000-\u0008\u000B\u000C\u000E-\u001F]/

export function quoteBindArg(value) {
  return `'${String(value)
    .replace(/\\/g, '\\\\')
    .replace(/'/g, "''")
    .replace(/\n/g, '\\n')
    .replace(/\r/g, '\\r')
    .replace(/\t/g, '\\t')}'`
}

// \bind parameter values are strings and cannot carry SQL NULL (the token NULL binds as the
// string "NULL", and NULLIF($n,'') forces the text type onto typed signatures — both measured).
// Nulls therefore become bare NULL literals, which keep the function signature's type inference;
// placeholders renumber over the non-null values only. Values carrying control characters the
// psql-side lexer cannot represent are inlined as quoted literals (escapeSqlValue), still safe
// against injection through quote doubling.
export function buildBoundCall(funcName, parameters) {
  const values = Object.values(parameters)
  const placeholders = []
  const bindValues = []
  for (const value of values) {
    if (value === null || value === undefined) {
      placeholders.push('NULL')
    } else if (BIND_UNESCAPABLE.test(String(value))) {
      placeholders.push(escapeSqlValue(value))
    } else {
      placeholders.push(`$${bindValues.length + 1}`)
      bindValues.push(quoteBindArg(value))
    }
  }
  // The JSON wrapper must be inside the query text, because \bind applies to the whole query line.
  const query = encodeJsonRowQuery(`SELECT * FROM ${funcName}(${placeholders.join(', ')})`)
  const bind = bindValues.length > 0 ? ` \\bind ${bindValues.join(' ')} \\g\n` : ' \\g\n'
  return `${query}${bind}`
}

export function executeSql(config, sql, options = {}) {
  const exec = options.execImpl ?? spawnSync
  const jsonWrap = options.jsonWrap !== false
  const args = [
    '-h', config.host,
    '-p', String(config.port),
    '-U', config.user,
    '-d', config.database,
    '--csv',
    // Without ON_ERROR_STOP psql prints a SQL error, continues, and exits 0 — the stdin \bind
    // path would swallow every call error (cast failures, RAISE EXCEPTION) as an empty result.
    // With it psql exits 3 and executeSql throws from the nonzero status.
    '-v', 'ON_ERROR_STOP=1'
  ]
  // PGCLIENTENCODING must be pinned: without it psql on Windows reads stdin in the legacy
  // codepage and the server rejects non-ASCII bytes (measured: 0x97 on an em-dash), which
  // would also corrupt any user content carrying non-ASCII characters.
  const spawnOptions = { encoding: 'utf8', timeout: 30000, windowsHide: true, env: { ...process.env, PGCLIENTENCODING: 'UTF8' } }
  // \bind must follow its query on one psql input line, so bound calls go to stdin (-f -);
  // everything else fits -c.
  if (options.raw) {
    args.push('-f', '-')
    spawnOptions.input = sql
  } else {
    args.push('-c', jsonWrap ? encodeJsonRowQuery(sql) : sql)
  }

  const result = exec(config.psqlPath, args, spawnOptions)
  if (result.error) {
    throw new Error(`psql execution failed: ${result.error.message}`)
  }

  if (result.status !== 0) {
    throw new Error(`psql error (exit ${result.status}): ${result.stderr}`)
  }

  // DDL and multi-statement scripts are not sub-selectable; their result shape is not read.
  if (!jsonWrap && !options.raw) return { resultSets: [[]], output: {} }

  const records = parseCsvRecords(result.stdout.replace(/\r\n/g, '\n'))
  const data = records.slice(1)
    .filter((row) => !/^\(\d+ rows?\)$/.test(row[0] ?? ''))
    .filter((row) => (row[0] ?? '').trim() !== '')
  const rows = data.map((row) => JSON.parse(row[0]))
  // Ruling 1 output bridge: `output` mirrors the old SQL adapter contract and carries the
  // first row of the first result set as an object ({} when the query returned no rows).
  // Server-side JSON rows give native types: numbers stay numbers, booleans stay booleans,
  // JSONB columns arrive as nested objects.
  return { resultSets: [rows], output: rows.length > 0 ? rows[0] : {} }
}

export function createPostgresSqlAdapter(config = {}) {
  const settings = normalizePostgresConfig(config)
  const execImpl = config.execImpl
  let closed = false

  async function init() {
    if (closed) throw new Error('Adapter is closed')
    // Per-query spawn doesn't need initialization
  }

  async function call(name, parameters = {}) {
    if (closed) throw new Error('Adapter is closed')
    // SELECT * FROM expands RETURNS TABLE functions into their declared columns; scalar and
    // void functions still yield a single column named after the function.
    return executeSql(settings, buildBoundCall(mapProcedureName(name), parameters), {
      raw: true, execImpl
    })
  }

  async function script(sql) {
    if (closed) throw new Error('Adapter is closed')
    if (typeof sql !== 'string' || !sql.trim()) {
      throw new Error('SQL script must not be empty')
    }
    // DDL and DML run raw (not sub-selectable). A single-statement SELECT or WITH read —
    // runMigrations reads the checksum ledger through script() — wraps like call() so rows parse.
    const wrapped = /^\s*(SELECT|WITH)\b/i.test(sql) && !sql.slice(0, -1).includes(';')
    return executeSql(settings, sql, { jsonWrap: wrapped, execImpl })
  }

  async function close() {
    closed = true
  }

  function status() {
    return {
      available: !closed,
      transport: 'psql-per-query-jsonrows',
      host: settings.host,
      database: settings.database
    }
  }

  return { init, call, script, close, status }
}
