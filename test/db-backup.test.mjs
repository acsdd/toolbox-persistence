import assert from 'node:assert/strict'
import test from 'node:test'
import { buildDumpArgs, rotationPlan } from '../tools/db-backup.mjs'

test('dump args target the configured database in custom format', () => {
  const args = buildDumpArgs({ host: '127.0.0.1', port: 5432, user: 'vrm', database: 'toolboxcontext' })
  assert.deepEqual(args, ['-h', '127.0.0.1', '-p', '5432', '-U', 'vrm', '-d', 'toolboxcontext',
    '--format=plain', '--no-owner', '--no-privileges', '--file'])
})

test('rotation keeps the newest N dumps and never deletes the one just written', () => {
  const files = ['a-20261210.sql', 'a-20261211.sql', 'a-20261212.sql', 'a-20261213.sql']
  assert.deepEqual(rotationPlan(files, 2), ['a-20261210.sql', 'a-20261211.sql'])
  assert.deepEqual(rotationPlan(files, 0), [])
})
