import { spawnSync } from 'node:child_process'
import { join } from 'node:path'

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

export function parseCsvOutput(output, columns = []) {
  if (!output.trim()) return []

  const lines = output.trim().split('\n')
  return lines.map(line => {
    const values = []
    let current = ''
    let inQuotes = false

    for (let i = 0; i < line.length; i++) {
      const char = line[i]
      if (char === '"') {
        inQuotes = !inQuotes
      } else if (char === '|' && !inQuotes) {
        values.push(current)
        current = ''
      } else {
        current += char
      }
    }
    values.push(current)

    if (columns.length === 0) return values
    const row = {}
    columns.forEach((col, idx) => {
      row[col] = values[idx] || null
    })
    return row
  })
}

export function executeSql(config, sql) {
  const args = [
    '-h', config.host,
    '-p', String(config.port),
    '-U', config.user,
    '-d', config.database,
    '--csv', '-t', '-A', '-F', '|',
    '-c', sql
  ]

  const result = spawnSync(config.psqlPath, args, {
    encoding: 'utf8',
    timeout: 30000,
    windowsHide: true
  })

  if (result.error) {
    throw new Error(`psql execution failed: ${result.error.message}`)
  }

  if (result.status !== 0) {
    throw new Error(`psql error (exit ${result.status}): ${result.stderr}`)
  }

  const rows = parseCsvOutput(result.stdout)
  return { resultSets: [rows], output: {} }
}