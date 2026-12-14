// Dumps the memory-plane database to plain SQL outside the repo, rotates old dumps.
// Global constraint: spawnSync only, no dependencies. Output prints the destination path and
// byte size only — connection settings and anything from .env never reach stdout.
import { spawnSync } from 'node:child_process'
import fs from 'node:fs'
import path from 'node:path'
import { fileURLToPath, pathToFileURL } from 'node:url'
import { normalizePostgresConfig } from '../src/postgres-adapter.mjs'

const DEFAULT_DEST = 'C:/!Projects/Backups/toolbox-db'
const DEFAULT_KEEP = 7
const DUMP_NAME = /^toolboxcontext-\d{8}T\d{6}Z\.sql$/

export function buildDumpArgs({ host, port, user, database }) {
  return ['-h', String(host), '-p', String(port), '-U', String(user), '-d', String(database),
    '--format=plain', '--no-owner', '--no-privileges', '--file']
}

// Filenames embed YYYYMMDDTHHMMSSZ, so ascending name order is chronological order — the
// newest file is kept, everything older than the newest `keep` is deleted. keep <= 0
// disables rotation entirely (delete nothing).
export function rotationPlan(files, keep) {
  if (!keep || keep <= 0) return []
  const sorted = [...files].sort()
  return sorted.slice(0, Math.max(0, sorted.length - keep))
}

function dumpStamp() {
  return new Date().toISOString().replace(/[-:]/g, '').replace(/\..+$/, '')
}

function parseArgs(argv) {
  const args = { dest: DEFAULT_DEST, keep: DEFAULT_KEEP }
  for (let i = 0; i < argv.length; i += 1) {
    if (argv[i] === '--dest') args.dest = argv[++i]
    else if (argv[i] === '--keep') args.keep = Number(argv[++i])
  }
  if (!args.dest || typeof args.keep !== 'number' || Number.isNaN(args.keep)) {
    throw new Error('Usage: node tools/db-backup.mjs [--dest DIR] [--keep N]')
  }
  return args
}

export function runBackup({ dest, keep } = {}) {
  const config = normalizePostgresConfig()
  const pgDumpPath = path.join(path.dirname(config.psqlPath), 'pg_dump.exe')
  if (!fs.existsSync(pgDumpPath)) throw new Error(`pg_dump not found at ${pgDumpPath}`)
  fs.mkdirSync(dest, { recursive: true })

  const dumpPath = path.join(dest, `${config.database}-${dumpStamp()}.sql`)
  const dump = spawnSync(pgDumpPath, [...buildDumpArgs(config), dumpPath], {
    encoding: 'utf8', timeout: 600000, windowsHide: true,
    env: { ...process.env, PGCLIENTENCODING: 'UTF8' }
  })
  if (dump.error) throw new Error(`pg_dump failed to start: ${dump.error.message}`)
  if (dump.status !== 0) throw new Error(`pg_dump exited ${dump.status}: ${dump.stderr}`)

  const bytes = fs.statSync(dumpPath).size
  fs.writeFileSync(path.join(dest, 'latest.txt'), `${path.basename(dumpPath)}\n`)

  const existing = fs.readdirSync(dest).filter((name) => DUMP_NAME.test(name))
  for (const victim of rotationPlan(existing, keep)) {
    fs.unlinkSync(path.join(dest, victim))
  }
  return { dumpPath, bytes }
}

async function main() {
  const { dumpPath, bytes } = runBackup(parseArgs(process.argv.slice(2)))
  console.log(dumpPath)
  console.log(`${bytes} bytes`)
}

if (import.meta.url === pathToFileURL(process.argv[1]).href) {
  main().catch((error) => {
    console.error(error.message)
    process.exitCode = 1
  })
}
