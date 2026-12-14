// E2E verification against a running facade (default http://127.0.0.1:8200).
// Proves: health, MCP handshake, tool catalog, REST routing, and — when the
// store is ready — a full memory/task/outbox round-trip through the PostgreSQL store.
const PORT = Number(process.env.FACADE_PORT || 8200);
const BASE = `http://127.0.0.1:${PORT}`;
let failures = 0;
let skipped = 0;

function check(label, ok, detail = '') {
  console.log(`${ok ? 'PASS' : 'FAIL'}  ${label}${detail ? ` — ${detail}` : ''}`);
  if (!ok) failures++;
}
function skip(label, detail = '') {
  console.log(`SKIP  ${label}${detail ? ` — ${detail}` : ''}`);
  skipped++;
}

async function rpc(method, params) {
  const res = await fetch(`${BASE}/mcp`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ jsonrpc: '2.0', id: Date.now() % 100000, method, ...(params ? { params } : {}) }),
  });
  return res.json();
}
async function rest(path, body) {
  const res = await fetch(`${BASE}${path}`, {
    method: body === undefined ? 'GET' : 'POST',
    headers: { 'Content-Type': 'application/json' },
    ...(body === undefined ? {} : { body: JSON.stringify(body) }),
  });
  return { status: res.status, body: await res.json().catch(() => null) };
}
const uniq = `verify-${Date.now()}`;

// 1. health + identity
const health = await rest('/health');
check('facade health', health.status === 200 && health.body?.ok === true);
const init = await rpc('initialize');
check('initialize', init.result?.serverInfo?.name === 'toolbox-persistence-facade', init.result?.serverInfo?.name);

// 2. tool catalog over MCP and REST
const list = await rpc('tools/list');
const toolNames = list.result?.tools?.map((t) => t.name) ?? [];
const expected = ['put_context', 'search_context', 'get_context', 'delete_context', 'put_context_embedding',
  'search_context_by_vector', 'start_task', 'checkpoint_task', 'record_approval', 'enqueue_outbox',
  'claim_outbox', 'complete_outbox', 'fail_outbox', 'verify_ledger', 'facade_status'];
check('tool catalog complete', expected.every((n) => toolNames.includes(n)), `${toolNames.length} tools`);
const toolsRest = await rest('/api/tools');
check('REST /api/tools mirrors catalog', toolsRest.status === 200 && toolsRest.body?.length === expected.length);

// 3. status
const status = await rpc('tools/call', { name: 'facade_status', arguments: {} });
let statusJson = null;
try { statusJson = JSON.parse(status.result?.content?.[0]?.text ?? '{}'); } catch { /* not JSON */ }
const ready = statusJson?.ready === true;
check('facade_status callable', statusJson !== null, `ready=${ready} scope=${statusJson?.scope ?? '?'}`);

// 4. unknown tool -> helpful error
const bad = await rpc('tools/call', { name: 'nosuch_tool', arguments: {} });
check('unknown tool rejected with hint', bad.error?.message?.includes('Known tools'), bad.error?.message?.slice(0, 80));

if (!ready) {
  skip('SQL round-trips (put/search/get/delete, tasks, approvals, outbox)', 'store not ready — start SQL and retry');
} else {
  // 5. memory round-trip through MCP
  const scope = `verify/${uniq}`;
  await rpc('tools/call', { name: 'put_context', arguments: { scope, key: 'note/one', category: 'note', content: `facade verify ${uniq}` } });
  const search = await rpc('tools/call', { name: 'search_context', arguments: { scope, query: uniq, limit: 5 } });
  let searchJson = null;
  try { searchJson = JSON.parse(search.result?.content?.[0]?.text ?? '[]'); } catch { /* */ }
  check('memory put+search round-trip', Array.isArray(searchJson) ? searchJson.length > 0 : (searchJson?.length ?? 0) > 0, JSON.stringify(searchJson).slice(0, 100));
  const get = await rpc('tools/call', { name: 'get_context', arguments: { scope, key: 'note/one' } });
  let getJson = null;
  try { getJson = JSON.parse(get.result?.content?.[0]?.text ?? 'null'); } catch { /* */ }
  check('get_context returns item', getJson !== null && getJson !== undefined, JSON.stringify(getJson).slice(0, 100));
  const del = await rpc('tools/call', { name: 'delete_context', arguments: { scope, key: 'note/one' } });
  check('delete_context ok', !del.result?.isError, JSON.stringify(del.result?.content?.[0]?.text ?? '').slice(0, 100));

  // 6. task ledger through REST
  const start = await rest('/api/tasks/start', { taskKey: `task/${uniq}`, title: 'facade verify task' });
  check('REST start_task', start.status === 200 && start.body?.ok === true, JSON.stringify(start.body).slice(0, 120));
  const cp = await rest('/api/tasks/checkpoint', { taskKey: `task/${uniq}`, checkpointKey: `cp/1`, status: 'completed', summary: 'verified' });
  check('REST checkpoint_task', cp.status === 200 && cp.body?.ok === true);
  const appr = await rest('/api/approvals', {
    approvalId: `appr/${uniq}`, tool: 'facade_verify', decision: 'requested',
    requestedUtc: new Date().toISOString(),
  });
  check('REST record_approval', appr.status === 200 && appr.body?.ok === true, JSON.stringify(appr.body).slice(0, 120));

  // 7. outbox lease cycle through MCP
  const enq = await rpc('tools/call', { name: 'enqueue_outbox', arguments: { eventKey: `evt/${uniq}`, eventType: 'verify', payload: { n: 1 } } });
  check('enqueue_outbox ok', !enq.result?.isError);
  const owner = `verifier-${Date.now() % 100000}`;
  const claim = await rpc('tools/call', { name: 'claim_outbox', arguments: { owner, batchSize: 50 } });
  let claimJson = null;
  try { claimJson = JSON.parse(claim.result?.content?.[0]?.text ?? '[]'); } catch { /* */ }
  const claimed = Array.isArray(claimJson) ? claimJson : (claimJson?.events ?? claimJson?.rows ?? []);
  const mine = claimed.find?.((e) => JSON.stringify(e).includes(uniq));
  check('claim_outbox sees event', Boolean(mine), `${Array.isArray(claimed) ? claimed.length : '?'} claimed`);
  if (mine?.eventid ?? mine?.eventId ?? mine?.EventId) {
    const eventId = mine.eventid ?? mine.eventId ?? mine.EventId;
    const done = await rpc('tools/call', { name: 'complete_outbox', arguments: { eventId, owner } });
    check('complete_outbox ok', !done.result?.isError);
  } else {
    skip('complete_outbox', 'claimed event id not found in claim payload');
  }
}

console.log(failures ? `\n${failures} check(s) FAILED` : `\nall checks passed${skipped ? ` (${skipped} skipped)` : ''}`);
process.exit(failures ? 1 : 0);