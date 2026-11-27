import assert from 'node:assert/strict'
import { EventEmitter } from 'node:events'
import test from 'node:test'
import { createPowerShellSqlAdapter } from '../src/sql-adapter.mjs'

function fakeHost() {
  const child = new EventEmitter()
  child.stdin = { write() {}, end() {} }
  child.stdout = new EventEmitter()
  child.stderr = new EventEmitter()
  child.kill = () => true
  const requests = []
  child.stdin.write = (line) => requests.push(JSON.parse(line))
  const spawn = () => {
    queueMicrotask(() => child.stdout.emit('data', Buffer.from('{"event":"ready"}\n')))
    return child
  }
  return { child, requests, spawn }
}

test('SQL adapter serializes parameterized procedure calls and returns rows and output', async () => {
  const host = fakeHost()
  const adapter = createPowerShellSqlAdapter({}, { spawnImpl: host.spawn, requestTimeoutMs: 100 })
  await adapter.init()
  const pending = adapter.call('agent.UpsertContext', { Scope: 'project/test', Content: '{"fact":"local"}' })
  await new Promise(setImmediate)
  const request = host.requests.at(-1)
  host.child.stdout.emit('data', Buffer.from(JSON.stringify({
    id: request.id,
    ok: true,
    resultSets: [[{ ContextItemId: 7 }]],
    output: { Created: false }
  }) + '\n'))
  assert.deepEqual(await pending, { resultSets: [[{ ContextItemId: 7 }]], output: { Created: false } })
  assert.equal(request.kind, 'procedure')
  assert.equal(request.name, 'agent.UpsertContext')
  assert.deepEqual(request.parameters, { Scope: 'project/test', Content: '{"fact":"local"}' })
  await adapter.close()
})

test('SQL adapter rejects identifiers that could change command structure', async () => {
  const host = fakeHost()
  const adapter = createPowerShellSqlAdapter({}, { spawnImpl: host.spawn })
  await adapter.init()
  await assert.rejects(adapter.call('agent.UpsertContext; DROP TABLE agent.ContextItems', {}), /invalid.*procedure/i)
  await assert.rejects(adapter.call('agent.UpsertContext', { 'Scope; DROP TABLE x': 'bad' }), /invalid.*parameter/i)
  await adapter.close()
})

test('SQL adapter returns only a safe SQL error code', async () => {
  const host = fakeHost()
  const adapter = createPowerShellSqlAdapter({}, { spawnImpl: host.spawn, requestTimeoutMs: 100 })
  await adapter.init()
  const pending = adapter.call('agent.GetContext', { Scope: 'project/test' })
  await new Promise(setImmediate)
  const request = host.requests.at(-1)
  host.child.stdout.emit('data', Buffer.from(JSON.stringify({
    id: request.id,
    ok: false,
    error: { code: 'SQL_18456', number: 18456 }
  }) + '\n'))
  await assert.rejects(pending, (error) => error.code === 'SQL_18456' && !/password|login failed/i.test(error.message))
  await adapter.close()
})

test('SQL adapter times out safely and poisons the failed host', async () => {
  const host = fakeHost()
  const adapter = createPowerShellSqlAdapter({}, { spawnImpl: host.spawn, requestTimeoutMs: 10 })
  await adapter.init()
  await assert.rejects(adapter.call('agent.GetContext', { Scope: 'project/test' }), /timed out/i)
  await assert.rejects(adapter.call('agent.GetContext', { Scope: 'project/test' }), /restart/i)
  await adapter.close()
})
