import assert from 'node:assert/strict'
import { execFileSync } from 'node:child_process'
import test from 'node:test'
import { createPersistence } from '../src/store.mjs'
import { createOutboxDispatcher } from '../src/outbox.mjs'

// Runs against the real local SQL Server through the PowerShell host.
// Opt in with TOOLBOX_SQL_INTEGRATION=1 so the default unit run never needs a database.
// TOOLBOX_SQL_SERVER and TOOLBOX_SQL_DATABASE point it at another instance or database (used by the rehearsal).
const SCOPE = 'test/persistence-smoke'
const SERVER = process.env.TOOLBOX_SQL_SERVER ?? 'localhost'
const DATABASE = process.env.TOOLBOX_SQL_DATABASE ?? 'ToolboxContext'
const enabled = process.env.TOOLBOX_SQL_INTEGRATION === '1'
const SHA = (character) => character.repeat(64)
const now = () => new Date().toISOString()

const SCOPED_TABLES = [
  'ContextItems', 'OutboxEvents', 'ToolExecutions', 'UsagePolicies', 'UsageReservations', 'RouteRequests',
  'Tasks', 'Approvals', 'ContractSnapshots', 'Assets', 'Configurations', 'QaFixtures', 'ReleaseEvidence', 'UsageDaily',
  'ApprovalLedger', 'ReleaseEvidenceLedger'
]

// Reads one value straight from the database, for things the store deliberately does not expose (history tables).
function scalar(sql) {
  const output = execFileSync('sqlcmd', ['-S', SERVER, '-d', DATABASE, '-E', '-C', '-b', '-h', '-1', '-W', '-Q', `SET NOCOUNT ON; ${sql}`], { encoding: 'utf8' })
  return output.trim()
}

async function purge(store) {
  const deletes = SCOPED_TABLES.map((table) => `DELETE FROM [agent].[${table}] WHERE [Scope] = N'${SCOPE}';`)
  deletes.push("DELETE FROM [agent].[TaskCheckpoints] WHERE [TaskKey] LIKE N'smoke-%';")
  deletes.push(`DELETE FROM [agent].[ContextEmbeddings] WHERE [ContextItemId] IN (SELECT [ContextItemId] FROM [agent].[ContextItems] WHERE [Scope] = N'${SCOPE}');`)
  await store.adapter.script(deletes.join('\n'))
}

test('real SQL Server store supports every operation', { skip: !enabled, timeout: 240_000 }, async (t) => {
  const store = createPersistence({ scope: SCOPE, app: 'toolbox-smoke', version: '0.0.0', logger: { warn() {}, error() {} }, sql: { server: SERVER, database: DATABASE } })
  t.after(async () => { await purge(store).catch(() => {}); await store.close() })
  await store.init()
  await purge(store)
  assert.ok(store.status().migrations.length >= 2, 'migrations are recorded')

  const context = await store.putContext({ key: 'smoke-fact', content: 'The smoke test owns this row', category: 'fact' })
  assert.equal(context.created, true)
  assert.equal((await store.putContext({ key: 'smoke-fact', content: 'Updated row' })).created, false)
  assert.equal((await store.getContext({ key: 'smoke-fact' })).Content, 'Updated row')
  assert.ok((await store.searchContext({ query: 'Updated' })).some((row) => row.ItemKey === 'smoke-fact'))
  assert.deepEqual(await store.deleteContext({ key: 'smoke-fact' }), { deleted: true })
  assert.deepEqual(await store.deleteContext({ key: 'smoke-fact' }), { deleted: false })

  const execution = await store.recordToolExecution({
    executionId: 'smoke-exec-1', tool: 'system_stats', startedUtc: now(), durationMs: 12, resultBytes: 300,
    argumentsSha256: SHA('b'), metadata: { synthetic: true }
  })
  assert.equal(execution.persisted, true)
  assert.equal(execution.executionId, 'smoke-exec-1')
  assert.equal(execution.errorCode, undefined)

  await store.configureUsagePolicy({ limitKey: 'smoke-single', window: 'hour', maxRequests: 1, maxTokens: 1_000, metadata: { synthetic: true } })
  await store.configureUsagePolicy({
    limitKey: 'smoke-budget', window: 'hour', maxRequests: 100, maxTokens: 1_000_000, maxCostMicros: 2_000_000,
    inputCostMicrosPerMillion: 1_000_000, outputCostMicrosPerMillion: 1_000_000
  })
  await store.configureUsagePolicy({
    limitKey: 'smoke-cost', window: 'hour', maxRequests: 100, maxTokens: 1_000_000, maxCostMicros: 1_000,
    inputCostMicrosPerMillion: 1_000_000, outputCostMicrosPerMillion: 0, enabled: false
  })
  const windowStart = now().slice(0, 13) + ':00:00.000Z'
  const first = await store.reserveUsage({
    routeId: 'smoke-route-1', limitKey: 'smoke-single', windowStartUtc: windowStart, estimatedPromptTokens: 50, estimatedCompletionTokens: 50
  })
  assert.equal(first.allowed, true)
  assert.equal(first.reason, 'RESERVED')
  assert.equal(first.reservedTokens, 100)
  const denied = await store.reserveUsage({
    routeId: 'smoke-route-2', limitKey: 'smoke-single', windowStartUtc: windowStart, estimatedPromptTokens: 10, estimatedCompletionTokens: 10
  })
  assert.equal(denied.allowed, false)
  assert.equal(denied.reason, 'REQUEST_LIMIT')
  assert.equal(denied.reservedTokens, 0)

  const budget = await store.reserveUsage({
    routeId: 'smoke-route-3', limitKey: 'smoke-budget', windowStartUtc: windowStart, estimatedPromptTokens: 1_000_000, estimatedCompletionTokens: 0
  })
  assert.equal(budget.allowed, true)
  assert.equal(budget.reservedCostMicros, 1_000_000)
  const settled = await store.settleUsage({ routeId: 'smoke-route-3', promptTokens: 400_000, completionTokens: 0, status: 'ok' })
  assert.equal(settled.settled, true)
  assert.equal(settled.refundMicros, 600_000)
  assert.deepEqual(
    await store.settleUsage({ routeId: 'smoke-route-3', promptTokens: 400_000, completionTokens: 0, status: 'ok' }),
    { settled: false, refundMicros: 0 }
  )

  const missing = await store.reserveUsage({
    routeId: 'smoke-route-5', limitKey: 'smoke-missing', windowStartUtc: windowStart, estimatedPromptTokens: 10, estimatedCompletionTokens: 0
  })
  assert.equal(missing.allowed, false)
  assert.equal(missing.reason, 'POLICY_MISSING')
  assert.equal(missing.remainingRequests, null)
  const disabled = await store.reserveUsage({
    routeId: 'smoke-route-6', limitKey: 'smoke-cost', windowStartUtc: windowStart, estimatedPromptTokens: 10, estimatedCompletionTokens: 0
  })
  assert.equal(disabled.reason, 'POLICY_DISABLED')
  await store.configureUsagePolicy({
    limitKey: 'smoke-cost', window: 'hour', maxRequests: 100, maxTokens: 1_000_000, maxCostMicros: 1_000,
    inputCostMicrosPerMillion: 1_000_000, outputCostMicrosPerMillion: 0
  })
  const overCost = await store.reserveUsage({
    routeId: 'smoke-route-7', limitKey: 'smoke-cost', windowStartUtc: windowStart, estimatedPromptTokens: 2_000, estimatedCompletionTokens: 0
  })
  assert.equal(overCost.allowed, false)
  assert.equal(overCost.reason, 'COST_LIMIT')
  assert.equal(overCost.reservedCostMicros, 0)
  // A refused attempt is not counted, so a request inside the budget still fits.
  const withinCost = await store.reserveUsage({
    routeId: 'smoke-route-8', limitKey: 'smoke-cost', windowStartUtc: windowStart, estimatedPromptTokens: 1_000, estimatedCompletionTokens: 0
  })
  assert.equal(withinCost.allowed, true)
  assert.equal(withinCost.reservedCostMicros, 1_000)
  assert.equal(withinCost.remainingRequests, 99)
  assert.equal(withinCost.remainingTokens, 999_000)

  assert.deepEqual(
    await store.recordRouteRequest({
      routeId: 'smoke-route-4', publicModel: 'fixture/model', upstreamModel: 'fixture/model', startedUtc: now(),
      promptTokens: 10, completionTokens: 5, attempts: [{ httpStatus: 200, durationMs: 5 }], metadata: { synthetic: true }
    }),
    { persisted: true, routeId: 'smoke-route-4' }
  )

  assert.deepEqual(await store.startTask({ taskKey: 'smoke-task', title: 'Smoke task' }), { taskKey: 'smoke-task', created: true })
  assert.deepEqual(await store.startTask({ taskKey: 'smoke-task', title: 'Smoke task' }), { taskKey: 'smoke-task', created: false })
  assert.deepEqual(
    await store.checkpointTask({ taskKey: 'smoke-task', checkpointKey: 'done', status: 'completed', summary: 'Finished' }),
    { taskKey: 'smoke-task', checkpointKey: 'done' }
  )

  assert.deepEqual(
    await store.recordApproval({ approvalId: 'smoke-approval', taskKey: 'smoke-task', tool: 'system_stats', requestedUtc: now() }),
    { approvalId: 'smoke-approval', recorded: true }
  )
  assert.equal(
    (await store.recordApproval({
      approvalId: 'smoke-approval', tool: 'system_stats', decision: 'approved', requestedUtc: now(),
      decidedUtc: now(), decider: 'user'
    })).recorded,
    true
  )

  const snapshot = await store.recordContractSnapshot({
    component: 'toolbox-mcp', toolCount: 37, digest: SHA('c'), status: 'valid', metadata: { synthetic: true }
  })
  assert.equal(snapshot.recorded, true)
  assert.ok(Number.isSafeInteger(snapshot.snapshotId) && snapshot.snapshotId > 0)

  assert.deepEqual(
    await store.recordAsset({ assetKey: 'smoke-asset', kind: 'document', name: 'smoke.txt', version: '1', sha256: SHA('d'), sizeBytes: 12, relativePath: 'docs/smoke.txt' }),
    { assetKey: 'smoke-asset', recorded: true }
  )
  assert.deepEqual(
    await store.recordAsset({ assetKey: 'smoke-asset', kind: 'document', name: 'smoke.txt', version: '2', sha256: SHA('e'), relativePath: 'docs/smoke.txt' }),
    { assetKey: 'smoke-asset', recorded: true }
  )

  const configuration = await store.putConfiguration({ configKey: 'smoke-config', value: { retentionDays: 30 } })
  assert.equal(configuration.configKey, 'smoke-config')
  assert.match(configuration.configHash, /^[a-f0-9]{64}$/)
  await store.putConfiguration({ configKey: 'smoke-config', value: { retentionDays: 7 } })

  assert.deepEqual(
    await store.registerQaFixture({ fixtureKey: 'smoke-fixture', name: 'Smoke fixture', kind: 'router-flow', payloadSha256: SHA('f'), expectedSha256: SHA('0'), metadata: { synthetic: true } }),
    { fixtureKey: 'smoke-fixture', registered: true }
  )

  const evidence = await store.recordReleaseEvidence({
    evidenceKey: 'smoke-evidence', environment: 'local', contractDigest: SHA('1'), testSummary: { passed: 34 }, compatibility: [], artifactHashes: {}
  })
  assert.equal(evidence.recorded, true)
  assert.ok(Number.isSafeInteger(evidence.evidenceId) && evidence.evidenceId > 0)

  const queued = await store.enqueueOutbox({ eventKey: 'smoke-event-complete', eventType: 'smoke/complete', payload: { synthetic: true } })
  assert.equal(queued.enqueued, true)
  assert.ok(Number.isSafeInteger(queued.eventId) && queued.eventId > 0)
  assert.equal((await store.enqueueOutbox({ eventKey: 'smoke-event-complete', eventType: 'smoke/complete', payload: { synthetic: true } })).eventId, queued.eventId)

  const claimed = (await store.claimOutbox({ owner: 'smoke-worker' })).filter((event) => event.EventKey === 'smoke-event-complete')
  assert.equal(claimed.length, 1)
  assert.equal(claimed[0].EventId, queued.eventId)
  assert.equal(claimed[0].Attempts, 1)
  assert.equal(claimed[0].EventType, 'smoke/complete')
  assert.deepEqual(await store.completeOutbox({ eventId: queued.eventId, owner: 'smoke-worker' }), { eventId: queued.eventId, completed: true })
  assert.equal((await store.claimOutbox({ owner: 'smoke-worker' })).some((event) => event.EventKey === 'smoke-event-complete'), false)

  await store.enqueueOutbox({ eventKey: 'smoke-event-dead', eventType: 'smoke/dead', payload: { synthetic: true } })
  const dead = (await store.claimOutbox({ owner: 'smoke-worker' })).find((event) => event.EventKey === 'smoke-event-dead')
  assert.ok(dead)
  assert.deepEqual(await store.failOutbox({ eventId: dead.EventId, owner: 'smoke-worker', errorCode: 'SMOKE_FAILURE', deadLetter: true }), { eventId: dead.EventId, failed: true, deadLetter: true })
  assert.equal((await store.claimOutbox({ owner: 'smoke-worker' })).some((event) => event.EventKey === 'smoke-event-dead'), false)

  await store.enqueueOutbox({ eventKey: 'smoke-event-retry', eventType: 'smoke/retry', payload: { synthetic: true } })
  const retry = (await store.claimOutbox({ owner: 'smoke-worker' })).find((event) => event.EventKey === 'smoke-event-retry')
  assert.ok(retry)
  await store.failOutbox({ eventId: retry.EventId, owner: 'smoke-worker', errorCode: 'SMOKE_RETRY' })
  await new Promise((resolve) => setTimeout(resolve, 2_500))
  const retried = (await store.claimOutbox({ owner: 'smoke-worker' })).find((event) => event.EventKey === 'smoke-event-retry')
  assert.ok(retried, 'a failed event becomes claimable again after the retry delay')
  assert.equal(retried.Attempts, 2)
  assert.equal(retried.LastErrorCode, 'SMOKE_RETRY')
  await store.failOutbox({ eventId: retry.EventId, owner: 'smoke-worker', errorCode: 'SMOKE_RETRY', deadLetter: true })

  await store.enqueueOutbox({ eventKey: 'smoke-event-dispatched', eventType: 'smoke/dispatched', payload: { synthetic: true } })
  const handled = []
  const dispatcher = createOutboxDispatcher({ store, owner: 'smoke-dispatcher', handler: async (event) => { handled.push(event.EventKey) }, logger: { warn() {} } })
  dispatcher.start()
  for (let attempt = 0; attempt < 100 && handled.length === 0; attempt++) await new Promise((resolve) => setTimeout(resolve, 50))
  await dispatcher.close()
  assert.deepEqual(handled, ['smoke-event-dispatched'])
  assert.equal((await store.claimOutbox({ owner: 'smoke-worker' })).some((event) => event.EventKey === 'smoke-event-dispatched'), false)

  // Audit history: every context change is versioned, and approvals and evidence are appended to a tamper-evident ledger.
  assert.equal(
    scalar("SELECT COUNT(*) FROM [sys].[tables] WHERE [temporal_type] = 2 AND [name] IN (N'ContextItems', N'Tasks');"),
    '2', 'context and tasks are system-versioned'
  )
  // History accumulates across runs, so these checks read the latest versions rather than a total count.
  assert.deepEqual(
    scalar(`SELECT TOP (2) [Content] FROM [agent].[ContextItemsHistory] WHERE [Scope] = N'${SCOPE}' AND [ItemKey] = N'smoke-fact' ORDER BY [ValidFrom] DESC;`).split(/\r?\n/).reverse(),
    ['The smoke test owns this row', 'Updated row'],
    'the state before the update and the state before the delete are kept as versions'
  )
  assert.equal(
    scalar(`SELECT COUNT(*) FROM [agent].[ContextItemsHistory] WHERE [Scope] = N'${SCOPE}' AND [ItemKey] = N'smoke-fact' AND [ValidTo] >= '9999-12-31';`),
    '0', 'a version is only closed once the row changed'
  )
  assert.ok(Number(scalar(`SELECT COUNT(*) FROM [agent].[TasksHistory] WHERE [Scope] = N'${SCOPE}';`)) >= 1, 'task status changes are kept as versions')
  assert.equal(
    scalar("SELECT COUNT(*) FROM [sys].[tables] WHERE [ledger_type] = 2 AND [name] IN (N'ApprovalLedger', N'ReleaseEvidenceLedger');"),
    '2', 'the approval and release evidence ledgers are ledger tables'
  )
  assert.deepEqual(
    scalar(`SELECT TOP (2) [ledger_operation_type_desc] FROM [agent].[ApprovalLedger_Ledger] WHERE [Scope] = N'${SCOPE}' AND [ApprovalId] = N'smoke-approval' ORDER BY [ledger_transaction_id] DESC;`).split(/\r?\n/).reverse(),
    ['INSERT', 'INSERT'],
    'the requested and the approved state are both in the ledger'
  )
  assert.deepEqual(
    scalar(`SELECT [Decision] FROM [agent].[ApprovalLedger] WHERE [Scope] = N'${SCOPE}' AND [ApprovalId] = N'smoke-approval' ORDER BY [EntryId];`).split(/\r?\n/),
    ['requested', 'approved']
  )
  assert.equal(
    scalar(`SELECT COUNT(*) FROM [agent].[ReleaseEvidenceLedger] WHERE [Scope] = N'${SCOPE}' AND [EvidenceKey] = N'smoke-evidence';`),
    '1', 'recorded release evidence is in the ledger'
  )
  // Verifying the ledger needs a database option that migrations cannot set, so the test says which script to run.
  assert.equal(
    scalar('SELECT CONVERT(varchar(10), [snapshot_isolation_state]) FROM [sys].[databases] WHERE [database_id] = DB_ID();'),
    '1', 'ledger verification needs ALLOW_SNAPSHOT_ISOLATION: run scripts/enable-ledger-verification.sql'
  )
  assert.match(
    scalar(`SET NOCOUNT ON; CREATE TABLE #digest ([digest] nvarchar(max)); INSERT INTO #digest EXEC sys.sp_generate_database_ledger_digest;
      DECLARE @digests nvarchar(max); SELECT @digests = N'[' + STRING_AGG([digest], N',') + N']' FROM #digest;
      EXEC sys.sp_verify_database_ledger @digests = @digests;`),
    /successfully verified/,
    'the ledger verifies as untampered'
  )

  // Semantic memory: exact nearest search over stored vectors for this scope only.
  await store.putContext({ key: 'smoke-vector-a', content: 'Vector A' })
  await store.putContext({ key: 'smoke-vector-b', content: 'Vector B' })
  await store.putContextEmbedding({ key: 'smoke-vector-a', model: 'smoke-model', embedding: [1, 0, 0] })
  await store.putContextEmbedding({ key: 'smoke-vector-b', model: 'smoke-model', embedding: [0, 1, 0] })
  const similar = await store.searchContextByVector({ embedding: [1, 0, 0], limit: 5 })
  assert.deepEqual(similar.map((row) => row.ItemKey), ['smoke-vector-a', 'smoke-vector-b'])
  assert.ok(Math.abs(similar[0].Similarity - 1) < 1e-6 && Math.abs(similar[1].Similarity) < 1e-6, 'ranked by cosine similarity')
  assert.equal((await store.searchContextByVector({ embedding: [1, 0, 0], limit: 5, model: 'smoke-model' })).length, 2)
  assert.deepEqual(await store.searchContextByVector({ embedding: [1, 0, 0], limit: 5, model: 'other-model' }), [], 'vectors of other models are excluded')
  await assert.rejects(
    store.putContextEmbedding({ key: 'smoke-missing', model: 'smoke-model', embedding: [1] }),
    (error) => error.code === 'SQL_51001',
    'an embedding for an unknown context item is refused'
  )

  // Reporting reads the live reservations, so it needs no extra capture.
  const report = await store.getUsageReport({ limitKey: 'smoke-single' })
  assert.equal(report.length, 1)
  assert.equal(report[0].LimitKey, 'smoke-single')
  assert.equal(report[0].GrantedRequests, 1)
  assert.equal(report[0].RefusedRequests, 1)
  assert.equal(report[0].MaxRequests, 1)

  // Maintenance rolls finished usage up per day, then removes only finished rows; unfinished work and business records stay.
  await store.deleteContext({ key: 'smoke-vector-b' })
  const maintenance = await store.runMaintenance({ usageRetentionDays: 0, telemetryRetentionDays: 0, outboxRetentionDays: 0 })
  assert.ok(maintenance.purgedRows > 0)
  const daily = (limitKey) => scalar(
    `SELECT CONCAT([GrantedRequests], '/', [RefusedRequests], '/', [RefundedMicros], '/', [EffectiveCostMicros]) FROM [agent].[UsageDaily] WHERE [Scope] = N'${SCOPE}' AND [LimitKey] = N'${limitKey}';`
  )
  assert.equal(daily('smoke-single'), '0/1/0/0', 'only the refused attempt was finished; the granted one is still unsettled')
  assert.equal(daily('smoke-budget'), '1/0/600000/400000', 'a settled reservation rolls up with its refund and actual cost')
  assert.equal(daily('smoke-cost'), '0/2/0/0')
  assert.equal(daily('smoke-missing'), '0/1/0/0', 'a refused attempt for a policy that does not exist is still usage history')
  assert.equal(scalar(`SELECT COUNT(*) FROM [agent].[UsageDaily] WHERE [Scope] = N'${SCOPE}';`), '4')
  assert.equal(
    scalar(`SELECT COUNT(*) FROM [agent].[UsageReservations] WHERE [Scope] = N'${SCOPE}' AND [Status] IN (N'settled', N'refused');`),
    '0', 'finished reservations are removed after the rollup'
  )
  assert.equal(
    scalar(`SELECT COUNT(*) FROM [agent].[UsageReservations] WHERE [Scope] = N'${SCOPE}' AND [Status] = N'reserved';`),
    '2', 'the two granted reservations that were never settled are kept'
  )
  assert.equal(scalar(`SELECT COUNT(*) FROM [agent].[Approvals] WHERE [Scope] = N'${SCOPE}';`), '1', 'business records are never pruned')
  assert.equal(
    scalar('SELECT COUNT(*) FROM [agent].[ContextEmbeddings] AS [e] WHERE NOT EXISTS (SELECT 1 FROM [agent].[ContextItems] AS [c] WHERE [c].[ContextItemId] = [e].[ContextItemId]);'),
    '0', 'embeddings of deleted context items are removed'
  )
  assert.equal(scalar(`SELECT COUNT(*) FROM [agent].[ContextEmbeddings] AS [e] JOIN [agent].[ContextItems] AS [c] ON [c].[ContextItemId] = [e].[ContextItemId] WHERE [c].[Scope] = N'${SCOPE}';`), '1')
})
