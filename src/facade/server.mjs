// Facade server: exposes the persistence store as MCP tools over /mcp and a
// REST task-ledger API under /api. Loopback-only; the start script binds 127.0.0.1.
import { createServer } from 'node:http';
import { TOOLS, TOOL_MAP } from './tools.mjs';

const PROTOCOL_VERSION = '2024-11-05';
const MAX_BODY = 4 * 1024 * 1024;

// REST paths reuse the MCP tool handlers so both surfaces stay in lockstep.
export const REST_ROUTES = {
  'POST /api/memory/put': 'put_context',
  'POST /api/memory/search': 'search_context',
  'POST /api/memory/get': 'get_context',
  'POST /api/memory/delete': 'delete_context',
  'POST /api/memory/embedding/put': 'put_context_embedding',
  'POST /api/memory/embedding/search': 'search_context_by_vector',
  'POST /api/tasks/start': 'start_task',
  'POST /api/tasks/checkpoint': 'checkpoint_task',
  'POST /api/approvals': 'record_approval',
  'POST /api/outbox/enqueue': 'enqueue_outbox',
  'POST /api/outbox/claim': 'claim_outbox',
  'POST /api/outbox/complete': 'complete_outbox',
  'POST /api/outbox/fail': 'fail_outbox',
};

function readJsonBody(req) {
  return new Promise((resolve, reject) => {
    let size = 0;
    const chunks = [];
    req.on('data', (chunk) => {
      size += chunk.length;
      if (size > MAX_BODY) {
        reject(Object.assign(new Error('Request body too large'), { statusCode: 413 }));
        req.destroy();
        return;
      }
      chunks.push(chunk);
    });
    req.on('end', () => {
      try {
        resolve(chunks.length ? JSON.parse(Buffer.concat(chunks).toString('utf8')) : {});
      } catch {
        reject(Object.assign(new Error('Invalid JSON body'), { statusCode: 400 }));
      }
    });
    req.on('error', reject);
  });
}

async function handleRpc(body, { store, name, version, ctx }) {
  const id = body?.id ?? null;
  const method = body?.method;
  const params = body?.params ?? {};
  const ok = (result) => ({ jsonrpc: '2.0', id, result });
  const fail = (code, message) => ({ jsonrpc: '2.0', id, error: { code, message } });

  switch (method) {
    case 'initialize':
      return ok({
        protocolVersion: PROTOCOL_VERSION,
        capabilities: { tools: {} },
        serverInfo: { name, version },
        instructions:
          'Toolbox persistence facade: context memory (text + vector search), task ledger, approvals and outbox. ' +
          'Memory tools accept an optional scope override; ledger tools use the facade default scope.',
      });
    case 'ping':
      return ok({});
    case 'tools/list':
      return ok({ tools: TOOLS });
    case 'tools/call': {
      const toolName = params?.name;
      const tool = TOOL_MAP[toolName];
      if (!tool) {
        return fail(-32601, `Unknown tool "${toolName}". Known tools: ${Object.keys(TOOL_MAP).join(', ')}`);
      }
      try {
        const result = await tool.run(store, params?.arguments ?? {}, ctx);
        return ok({ content: [{ type: 'text', text: JSON.stringify(result ?? null) }] });
      } catch (err) {
        return ok({ content: [{ type: 'text', text: `tool error: ${err.message}` }], isError: true });
      }
    }
    default:
      return fail(-32601, `Method not found: ${method}`);
  }
}

export function createFacadeServer(options = {}) {
  const {
    store,
    name = 'toolbox-persistence-facade',
    version = '0.1.0',
    defaultScope = process.env.FACADE_SCOPE || 'local/toolbox-facade',
    log = console,
  } = options;

  const ctx = { defaultScope };

  return createServer(async (req, res) => {
    const send = (status, payload) => {
      const json = JSON.stringify(payload);
      res.writeHead(status, { 'Content-Type': 'application/json', 'Content-Length': Buffer.byteLength(json) });
      res.end(json);
    };

    try {
      const url = new URL(req.url, `http://127.0.0.1`);
      const routeKey = `${req.method} ${url.pathname}`;

      if (req.method === 'GET' && (url.pathname === '/health' || url.pathname === '/')) {
        return send(200, { ok: true, name, version, endpoints: ['/mcp', '/api/status', '/health', ...Object.keys(REST_ROUTES)] });
      }
      if (req.method === 'GET' && url.pathname === '/api/status') {
        return send(200, store.status());
      }
      if (req.method === 'GET' && url.pathname === '/api/tools') {
        return send(200, TOOLS.map(({ name: n, description, inputSchema }) => ({ name: n, description, inputSchema })));
      }
      if (req.method === 'POST' && url.pathname === '/mcp') {
        const body = await readJsonBody(req);
        return send(200, await handleRpc(body, { store, name, version, ctx }));
      }
      if (REST_ROUTES[routeKey]) {
        const toolName = REST_ROUTES[routeKey];
        const tool = TOOL_MAP[toolName];
        const body = await readJsonBody(req);
        try {
          const result = await tool.run(store, body, ctx);
          return send(200, { ok: true, result: result ?? null });
        } catch (err) {
          log.warn(`[facade] ${routeKey} failed: ${err.message}`);
          return send(500, { ok: false, error: err.message });
        }
      }
      return send(404, { ok: false, error: `No route for ${routeKey}` });
    } catch (err) {
      const status = err.statusCode || 500;
      if (status >= 500) log.error(`[facade] ${req.method} ${req.url}: ${err.message}`);
      return send(status, { ok: false, error: err.message });
    }
  });
}