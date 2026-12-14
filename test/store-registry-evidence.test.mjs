import assert from 'node:assert/strict'
import test from 'node:test'
import { createPersistence } from '../src/store.mjs'

function fakeAdapter() {
  const calls = []
  return {
    calls,
    async init() {}, async close() {}, async script() {},
    async call(name, parameters) {
      calls.push({ name, parameters })
      // PostgreSQL reports lowercase columns; a scalar function's single column is named after it.
      return { resultSets: [[{ recordcontractsnapshot: 1, confighash: 'b'.repeat(64), evidencekey: parameters.EvidenceKey ?? null }]], output: {} }
    },
    status: () => ({ available: true })
  }
}

async function ready(adapter) {
  const store = createPersistence({ adapter, migrate: false, app: 'router', version: '1.0.0', scope: 'project/toolbox' })
  await store.init()
  return store
}

test('contract snapshots and drift metadata are durable without tool bodies', async () => {
  const adapter = fakeAdapter()
  const store = await ready(adapter)
  const result = await store.recordContractSnapshot({
    component: 'router/mcp-contract', contractVersion: 1, toolCount: 42, digest: 'a'.repeat(64), status: 'drift',
    drift: { missing: ['memory_get'], unexpected: [], annotationMismatch: ['system_stats'] },
    metadata: { source: 'startup' }
  })
  assert.equal(result.snapshotId, 1)
  const parameters = adapter.calls.at(-1).parameters
  assert.equal(parameters.Status, 'drift')
  assert.equal(JSON.parse(parameters.Drift).missing[0], 'memory_get')
  assert.equal('Description' in parameters, false)
  await store.close()
})

test('asset registry stores hashes sizes and relative paths only', async () => {
  const adapter = fakeAdapter()
  const store = await ready(adapter)
  await store.recordAsset({
    assetKey: 'router/portable', kind: 'executable', name: 'Toolbox-Router.zip', version: '1.0.0',
    sha256: 'c'.repeat(64), sizeBytes: 1234, relativePath: 'dist/portable/Toolbox-Router.zip', metadata: { arch: 'x64' }
  })
  const parameters = adapter.calls.at(-1).parameters
  assert.equal(parameters.Sha256, 'c'.repeat(64))
  assert.equal(parameters.RelativePath, 'dist/portable/Toolbox-Router.zip')
  await store.close()
  await assert.rejects(store.recordAsset({ assetKey: 'bad', kind: 'file', name: 'x', relativePath: '../secret.txt' }), /relative path/i)
})

test('configuration registry rejects credentials and returns deterministic hashes', async () => {
  const adapter = fakeAdapter()
  const store = await ready(adapter)
  const first = await store.putConfiguration({ configKey: 'runtime/sql', category: 'runtime', value: { enabled: true, database: 'ToolboxContext' } })
  const second = await store.putConfiguration({ configKey: 'runtime/sql', category: 'runtime', value: { database: 'ToolboxContext', enabled: true } })
  assert.equal(first.configHash, second.configHash)
  await assert.rejects(store.putConfiguration({ configKey: 'runtime/sql', category: 'runtime', value: { apiKey: 'secret' } }), /unsafe/i)
  await store.close()
})

test('QA fixture registry stores synthetic metadata and content hashes rather than payload bodies', async () => {
  const adapter = fakeAdapter()
  const store = await ready(adapter)
  await store.registerQaFixture({
    fixtureKey: 'router/system-stats', name: 'system_stats tool loop', version: '1.0.0', kind: 'router-flow',
    payloadSha256: 'd'.repeat(64), expectedSha256: 'e'.repeat(64), active: true, metadata: { synthetic: true }
  })
  const parameters = adapter.calls.at(-1).parameters
  assert.equal(parameters.PayloadSha256, 'd'.repeat(64))
  assert.equal('Payload' in parameters, false)
  assert.equal('Expected' in parameters, false)
  await assert.rejects(store.registerQaFixture({
    fixtureKey: 'bad', name: 'bad', payloadSha256: 'd'.repeat(64), expectedSha256: 'e'.repeat(64), metadata: { synthetic: false }
  }), /synthetic/i)
  await store.close()
})

test('release evidence binds test summaries compatibility checks and artifact hashes', async () => {
  const adapter = fakeAdapter()
  const store = await ready(adapter)
  const result = await store.recordReleaseEvidence({
    evidenceKey: 'router/1.0.0/local', app: 'router', version: '1.0.0', environment: 'local-windows',
    contractDigest: 'f'.repeat(64), status: 'verified',
    testSummary: { total: 132, passed: 132, skipped: 0 },
    compatibility: [{ component: 'powershell-system-data-sqlclient', minimum: 'Windows 10', status: 'verified' }],
    artifactHashes: { 'Toolbox-Router.zip': 'a'.repeat(64) }
  })
  assert.equal(result.evidenceKey, 'router/1.0.0/local')
  const parameters = adapter.calls.at(-1).parameters
  assert.equal(JSON.parse(parameters.TestSummary).passed, 132)
  assert.equal(JSON.parse(parameters.Compatibility)[0].status, 'verified')
  assert.equal(JSON.parse(parameters.ArtifactHashes)['Toolbox-Router.zip'], 'a'.repeat(64))
  await store.close()
})
