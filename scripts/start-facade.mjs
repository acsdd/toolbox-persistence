// Start the toolbox-persistence facade (HTTP + MCP on loopback).
// Env: FACADE_PORT (8200), FACADE_SCOPE (local/toolbox-facade), FACADE_APP, FACADE_VERSION.
// The store uses the vendored PostgreSQL defaults (127.0.0.1:5432, database toolboxcontext,
// user vrm, vendored psql); the postgres-adapter option keys (FACADE-style sql overrides:
// host/port/database/user/psqlPath) can be added later if a non-default engine is wanted.
// If SQL is unreachable at boot the facade still serves (status reports ready:false)
// and retries store.init() every 30s until it succeeds.
import { createPersistence } from '../src/store.mjs';
import { createFacadeServer } from '../src/facade/server.mjs';

const log = console;
const port = Number(process.env.FACADE_PORT || 8200);

const store = createPersistence({
  app: process.env.FACADE_APP || 'toolbox-facade',
  version: process.env.FACADE_VERSION || '0.1.0',
  scope: process.env.FACADE_SCOPE || 'local/toolbox-facade',
});

let retryTimer = null;
try {
  await store.init();
  log.info(`[facade] store ready (migrations: ${store.status().migrations.join(', ') || 'none'})`);
} catch (err) {
  log.error(`[facade] store init failed: ${err.message}; serving degraded, retrying every 30s`);
  retryTimer = setInterval(async () => {
    try {
      await store.init();
      log.info('[facade] store ready after retry');
      clearInterval(retryTimer);
      retryTimer = null;
    } catch (retryErr) {
      log.error(`[facade] init retry failed: ${retryErr.message}`);
    }
  }, 30_000);
}

const server = createFacadeServer({ store, log });
server.listen(port, '127.0.0.1', () => {
  log.info(`[facade] listening on http://127.0.0.1:${port} — /mcp (tools), /api/* (REST ledger), /health`);
});

const shutdown = async (signal) => {
  log.info(`[facade] ${signal}, shutting down`);
  if (retryTimer) clearInterval(retryTimer);
  server.close();
  await store.close().catch(() => {});
  process.exit(0);
};
process.on('SIGINT', () => shutdown('SIGINT'));
process.on('SIGTERM', () => shutdown('SIGTERM'));