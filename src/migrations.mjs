import { createHash } from 'node:crypto'
import { readFile, readdir } from 'node:fs/promises'
import { join } from 'node:path'
import { fileURLToPath } from 'node:url'
import { assertSafeText } from './safe-json.mjs'

export const SQL_DIRECTORY = fileURLToPath(new URL('../sql', import.meta.url))

const BOOTSTRAP_SQL = `
IF SCHEMA_ID(N'agent') IS NULL EXEC(N'CREATE SCHEMA [agent] AUTHORIZATION [dbo];');
IF OBJECT_ID(N'agent.SchemaMigrations', N'U') IS NULL
CREATE TABLE [agent].[SchemaMigrations]
(
    [MigrationVersion] int NOT NULL CONSTRAINT [PK_SchemaMigrations] PRIMARY KEY,
    [Name] nvarchar(128) NOT NULL,
    [Checksum] char(64) NOT NULL,
    [AppliedBy] nvarchar(128) NOT NULL,
    [DurationMs] int NOT NULL,
    [AppliedUtc] datetime2(3) NOT NULL CONSTRAINT [DF_SchemaMigrations_AppliedUtc] DEFAULT SYSUTCDATETIME()
);
IF OBJECT_ID(N'agent.ApplyMigration', N'P') IS NULL
EXEC(N'CREATE PROCEDURE [agent].[ApplyMigration]
    @Version int, @Name nvarchar(128), @Checksum char(64), @Sql nvarchar(max), @AppliedBy nvarchar(128)
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    BEGIN TRY
        BEGIN TRANSACTION;
        IF EXISTS (SELECT 1 FROM [agent].[SchemaMigrations] WHERE [MigrationVersion] = @Version AND [Checksum] <> @Checksum)
            THROW 51001, N''Migration checksum mismatch'', 1;
        IF NOT EXISTS (SELECT 1 FROM [agent].[SchemaMigrations] WHERE [MigrationVersion] = @Version)
            INSERT INTO [agent].[SchemaMigrations] ([MigrationVersion], [Name], [Checksum], [AppliedBy], [DurationMs])
            VALUES (@Version, @Name, @Checksum, @AppliedBy, 0);
        EXEC sys.sp_executesql @Sql;
        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF XACT_STATE() <> 0 ROLLBACK TRANSACTION;
        THROW;
    END CATCH
END');
`

export async function loadMigrations(directory = SQL_DIRECTORY) {
  const files = (await readdir(directory)).filter((name) => /^\d{3}_[a-z0-9-]+\.sql$/.test(name)).sort()
  if (files.length === 0) throw new Error('No SQL migrations were found')
  const migrations = []
  const versions = new Set()
  for (const file of files) {
    const source = await readFile(join(directory, file), 'utf8')
    const versionMatch = source.match(/^-- version:\s*(\d{1,4})\s*$/m)
    const nameMatch = source.match(/^-- name:\s*([a-z0-9-]{1,128})\s*$/m)
    if (!versionMatch || !nameMatch) throw new Error(`Migration ${file} is missing required metadata`)
    const version = Number(versionMatch[1])
    if (!Number.isInteger(version) || version < 1 || version > 9_999) throw new Error(`Migration ${file} has an invalid version`)
    if (versions.has(version)) throw new Error(`Duplicate migration version ${version}`)
    versions.add(version)
    const sql = source.replace(/^-- version:.*$/m, '').replace(/^-- name:.*$/m, '').trim()
    if (!sql) throw new Error(`Migration ${file} has no SQL body`)
    migrations.push({
      version,
      name: nameMatch[1],
      file,
      sql,
      checksum: createHash('sha256').update(sql, 'utf8').digest('hex')
    })
  }
  return migrations
}

export async function runMigrations(adapter, options = {}) {
  const migrations = await loadMigrations(options.directory)
  const applied = options.applied instanceof Map ? options.applied : new Map()
  for (const migration of migrations) {
    const key = String(migration.version).padStart(3, '0')
    if (applied.has(key) && applied.get(key) !== migration.checksum) {
      throw new Error(`Migration ${migration.file} checksum mismatch`)
    }
  }
  const appliedBy = assertSafeText(options.appliedBy ?? 'toolbox', 'migration actor', { maxLength: 128 })
  await adapter.script(BOOTSTRAP_SQL)
  for (const migration of migrations) {
    const started = Date.now()
    await adapter.call('agent.ApplyMigration', {
      Version: migration.version,
      Name: migration.name,
      Checksum: migration.checksum,
      Sql: migration.sql,
      AppliedBy: appliedBy
    })
    migration.durationMs = Date.now() - started
  }
  return migrations
}
