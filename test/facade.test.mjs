import test from 'node:test';
import assert from 'node:assert/strict';
import { createFacadeServer, REST_ROUTES } from '../src/facade/server.mjs';
import { TOOLS, TOOL_MAP } from '../src/facade/tools.mjs';

function fakeStore() {
  const calls = [];
  const rec = (name) => async (args) => {
    calls.push({ name, args });
    return { recorded: name, args };
  };
  return {
    calls,
    status: () => ({ ready: true, scope: 'test/scope', migrations: ['001'], transport: { available: true } }),
    putContext: rec('putContext'),
    searchContext: rec('searchContext'),
    getContext: rec('getContext'),
    deleteContext: rec('deleteContext'),
    putContextEmbedding: rec('putContextEmbedding'),
    searchContextByVector: rec('searchContextByVector'),
    startTask: rec('startTask'),
    checkpointTask: rec('checkpointTask'),
    recordApproval: rec('recordApproval'),
    enqueueOutbox: rec('enqueueOutbox'),
    claimOutbox: rec('claimOutbox'),
    completeOutbox: rec('completeOutbox'),
    failOutbox: rec('failOutbox'),
  };
}

const quietLog = { info() {}, warn() {}, error() {} };

async function withServer(store, fn) {
  const server = createFacadeServer({ store, log: quietLog });
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  const base = `http://127.0.0.1:${server.address().port}`;
  try {
    await fn(base);
  } finally {
    server.close();
  }
}

async function rpc(base, method, params) {
  const res = await fetch(`${base}/mcp`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ jsonrpc: '2.0', id: 1, method, ...(params ? { params } : {}) }),
  });
  return res.json();
}

test('facade catalog covers memory, ledger, outbox and status', () => {
  const names = TOOLS.map((t) => t.name);
  for (const expected of [
    'put_context', 'search_context', 'get_context', 'delete_context',
    'put_context_embedding', 'search_context_by_vector',
    'start_task', 'checkpoint_task', 'record_approval',
    'enqueue_outbox', 'claim_outbox', 'complete_outbox', 'fail_outbox',
    'facade_status',
  ]) {
    assert.ok(names.includes(expected), `missing tool ${expected}`);
  }
  assert.equal(Object.keys(TOOL_MAP).length, TOOLS.length);
});

test('initialize announces the facade identity', async () => {
  await withServer(fakeStore(), async (base) => {
    const res = await rpc(base, 'initialize');
    assert.equal(res.result.serverInfo.name, 'toolbox-persistence-facade');
    assert.ok(res.result.capabilities.tools);
  });
});

test('tools/list returns the catalog', async () => {
  await withServer(fakeStore(), async (base) => {
    const res = await rpc(base, 'tools/list');
    assert.equal(res.result.tools.length, TOOLS.length);
  });
});

test('tools/call put_context defaults the scope', async () => {
  const store = fakeStore();
  await withServer(store, async (base) => {
    const res = await rpc(base, 'tools/call', {
      name: 'put_context',
      arguments: { key: 'project/root', content: 'D:/Projects/toolbox' },
    });
    assert.equal(res.result.isError, undefined);
    const body = JSON.parse(res.result.content[0].text);
    assert.equal(body.recorded, 'putContext');
    assert.equal(store.calls.at(-1).args.scope, 'local/toolbox-facade');
    assert.equal(store.calls.at(-1).args.key, 'project/root');
  });
});

test('tools/call honors an explicit scope override', async () => {
  const store = fakeStore();
  await withServer(store, async (base) => {
    await rpc(base, 'tools/call', {
      name: 'search_context',
      arguments: { scope: 'junie/memory', query: 'x' },
    });
    assert.equal(store.calls.at(-1).args.scope, 'junie/memory');
  });
});

test('ledger tools pass arguments through untouched', async () => {
  const store = fakeStore();
  await withServer(store, async (base) => {
    await rpc(base, 'tools/call', {
      name: 'start_task',
      arguments: { taskKey: 'task/1', title: 'wire scheduler' },
    });
    assert.deepEqual(store.calls.at(-1).args, { taskKey: 'task/1', title: 'wire scheduler' });
  });
});

test('unknown tool returns -32601 with a known-tools hint', async () => {
  await withServer(fakeStore(), async (base) => {
    const res = await rpc(base, 'tools/call', { name: 'nope', arguments: {} });
    assert.equal(res.error.code, -32601);
    assert.match(res.error.message, /Known tools/);
  });
});

test('store failures surface as isError content, not a transport crash', async () => {
  const store = fakeStore();
  store.getContext = async () => { throw new Error('Persistence is not initialized'); };
  await withServer(store, async (base) => {
    const res = await rpc(base, 'tools/call', { name: 'get_context', arguments: { key: 'k' } });
    assert.equal(res.result.isError, true);
    assert.match(res.result.content[0].text, /Persistence is not initialized/);
  });
});

test('health and status endpoints respond', async () => {
  await withServer(fakeStore(), async (base) => {
    const health = await (await fetch(`${base}/health`)).json();
    assert.equal(health.ok, true);
    const status = await (await fetch(`${base}/api/status`)).json();
    assert.equal(status.ready, true);
  });
});

test('REST routes dispatch to the same handlers as MCP tools', async () => {
  const store = fakeStore();
  await withServer(store, async (base) => {
    const res = await fetch(`${base}/api/memory/search`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ query: 'root', limit: 3 }),
    });
    const body = await res.json();
    assert.equal(res.status, 200);
    assert.equal(body.ok, true);
    assert.equal(store.calls.at(-1).name, 'searchContext');
    assert.equal(store.calls.at(-1).args.scope, 'local/toolbox-facade');
  });
});

test('REST store failure returns 500 with the message', async () => {
  const store = fakeStore();
  store.startTask = async () => { throw new Error('boom'); };
  await withServer(store, async (base) => {
    const res = await fetch(`${base}/api/tasks/start`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ taskKey: 't' }),
    });
    assert.equal(res.status, 500);
    const body = await res.json();
    assert.equal(body.ok, false);
    assert.equal(body.error, 'boom');
  });
});

test('unknown routes return 404', async () => {
  await withServer(fakeStore(), async (base) => {
    const res = await fetch(`${base}/api/nothing`);
    assert.equal(res.status, 404);
  });
});

test('every REST route maps to a real tool', () => {
  for (const toolName of Object.values(REST_ROUTES)) {
    assert.ok(TOOL_MAP[toolName], `route maps to unknown tool ${toolName}`);
  }
});