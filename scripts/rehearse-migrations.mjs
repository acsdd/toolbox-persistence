// Rehearses the migrations on an empty database, by default on the local SQLEXPRESS instance,
// so a migration is proven on a second SQL Server edition before it is applied to ToolboxContext.
//
// Usage (from this folder):
//   node scripts/rehearse-migrations.mjs [--server .\SQLEXPRESS] [--database ToolboxRehearsal_20261127] [--keep]
//
// The database is created here and dropped at the end unless --keep is given.
// A database that already exists is never used and never dropped.

import { spawnSync } from 'node:child_process'
import { fileURLToPath } from 'node:url'
import { join } from 'node:path'
import { createPersistence } from '../src/store.mjs'

// Arguments and the database name are checked before anything touches a server.
let options
try {
  options = parseArguments(process.argv.slice(2))
  const database = options.database ?? `ToolboxRehearsal_${stamp()}`
  // The name is placed in SQL text, so it is restricted to plain identifier characters.
  if (!/^[A-Za-z][A-Za-z0-9_]{0,63}$/.test(database)) throw new Error('Database name must start with a letter and use only letters, digits and underscores.')
} catch (error) {
  console.error(`Rehearsal failed: ${error.message}`)
  process.exit(1)
}

const server = options.server ?? '.\\SQLEXPRESS'
const database = options.database ?? `ToolboxRehearsal_${stamp()}`
const scriptFolder = fileURLToPath(new URL('.', import.meta.url))

function parseArguments(values) {
  const parsed = {}
  for (let index = 0; index < values.length; index += 1) {
    const value = values[index]
    if (value === '--keep') parsed.keep = true
    else if (value === '--server' || value === '--database') parsed[value.slice(2)] = values[++index]
    else throw new Error(`Unknown argument: ${value}`)
  }
  return parsed
}

function stamp() {
  return new Date().toISOString().replace(/[^0-9]/g, '').slice(0, 14)
}

function sqlcmd(databaseName, arguments_, stdio = 'inherit') {
  const result = spawnSync('sqlcmd', ['-S', server, '-d', databaseName, '-E', '-C', '-b', ...arguments_], { stdio })
  if (result.error) throw new Error(`sqlcmd could not be started: ${result.error.message}`)
  if (result.status !== 0) throw new Error(`sqlcmd failed with exit code ${result.status}`)
  return result.stdout ? result.stdout.toString().trim() : ''
}

function databaseExists() {
  const count = sqlcmd('master', ['-h', '-1', '-W', '-Q', `SET NOCOUNT ON; SELECT COUNT(*) FROM [sys].[databases] WHERE [name] = N'${database}';`], ['ignore', 'pipe', 'inherit'])
  return count !== '0'
}

let created = false
let exitCode = 1
try {
  if (databaseExists()) throw new Error(`Database ${database} already exists on ${server}; choose another name.`)
  sqlcmd('master', ['-Q', `CREATE DATABASE [${database}];`])
  created = true
  console.log(`Created ${database} on ${server}`)

  // An empty database, the real runner: this is the migration rehearsal.
  const store = createPersistence({
    sql: { server, database }, app: 'toolbox-rehearsal', version: '0.0.0', scope: 'rehearsal/boot', migrate: true
  })
  try {
    await store.init()
    const migrations = store.status().migrations
    if (migrations.length === 0) throw new Error('The runner applied no migrations.')
    console.log(`Applied ${migrations.length} migration(s): ${migrations.join(', ')}`)
  } finally {
    await store.close()
  }

  sqlcmd(database, ['-i', join(scriptFolder, 'enable-ledger-verification.sql')])
  console.log('Ledger verification enabled and checked on the rehearsal database')

  console.log('Running the integration test against the rehearsal database...')
  const test = spawnSync(process.execPath, ['--test', 'test/integration.test.mjs'], {
    cwd: join(scriptFolder, '..'),
    stdio: 'inherit',
    env: {
      ...process.env,
      TOOLBOX_SQL_INTEGRATION: '1',
      TOOLBOX_SQL_SERVER: server,
      TOOLBOX_SQL_DATABASE: database
    }
  })
  if (test.error) throw new Error(`The test could not be started: ${test.error.message}`)
  if (test.status !== 0) throw new Error(`The integration test failed with exit code ${test.status}.`)
  console.log('Integration test passed on the rehearsal database')
  exitCode = 0
} catch (error) {
  console.error(`Rehearsal failed: ${error.message}`)
} finally {
  if (created) {
    if (options.keep) {
      console.log(`Kept ${database} (--keep). Drop it with: DROP DATABASE [${database}];`)
    } else {
      try {
        // Other connections are cut so the drop cannot be blocked by a leftover session.
        sqlcmd('master', ['-Q', `ALTER DATABASE [${database}] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE [${database}];`])
        console.log(`Dropped ${database}`)
      } catch (error) {
        console.error(`Could not drop ${database}: ${error.message}`)
        exitCode = 1
      }
    }
  }
}
process.exit(exitCode)
