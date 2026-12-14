// Restores a plain SQL dump produced by db-backup.mjs into an existing database.
// The target database must exist and be empty of the dump's objects — restores into a
// database that already holds them fail closed (psql runs with ON_ERROR_STOP=1).
// Output prints the restored file and target database only; connection settings never
// reach stdout.
import { spawnSync } from 'node:child_process'
import fs from 'node:fs'
import path from 'node:path'
import { fileURLToPath, pathToFileURL } from 'node:url'
import { normalizePostgresConfig } from '../src/postgres-adapter.mjs'

function parseArgs(argv) {
  const args = {}
  for (let i = 0; i < argv.length; i += 1) {
    if (argv[i] === '--file') args.file = argv[++i]
    else if (argv[i] === '--database') args.database = argv[++i]
  }
  if (!args.file) throw new Error('Usage: node tools/db-restore.mjs --file PATH [--database NAME]')
  return args
}

export function runRestore({ file, database } = {}) {
  const dumpFile = path.resolve(file)
  if (!fs.existsSync(dumpFile)) throw new Error(`Dump file not found: ${dumpFile}`)
  const config = normalizePostgresConfig(database ? { database } : {})
  const restore = spawnSync(config.psqlPath, [
    '-h', String(config.host), '-p', String(config.port), '-U', String(config.user),
    '-d', config.database, '-v', 'ON_ERROR_STOP=1', '-f', dumpFile
  ], {
    encoding: 'utf8', timeout: 600000, windowsHide: true,
    env: { ...process.env, PGCLIENTENCODING: 'UTF8' }
  })
  if (restore.error) throw new Error(`psql failed to start: ${restore.error.message}`)
  if (restore.status !== 0) throw new Error(`psql exited ${restore.status}: ${restore.stderr}`)
  return { file: dumpFile, database: config.database }
}

async function main() {
  const { file, database } = runRestore(parseArgs(process.argv.slice(2)))
  console.log(`restored ${path.basename(file)} into ${database}`)
}

if (import.meta.url === pathToFileURL(process.argv[1]).href) {
  main().catch((error) => {
    console.error(error.message)
    process.exitCode = 1
  })
}
