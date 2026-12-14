-- version: 001
-- name: context-history
-- PostgreSQL port of the T-SQL context history migration

CREATE SCHEMA IF NOT EXISTS agent;

CREATE TABLE IF NOT EXISTS agent.contextitems (
  contextitemid BIGSERIAL PRIMARY KEY,
  scope TEXT NOT NULL,
  itemkey TEXT NOT NULL,
  category TEXT NOT NULL,
  content TEXT NOT NULL,
  metadata JSONB,
  createdutc TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updatedutc TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  CONSTRAINT uq_contextitems_scope_key UNIQUE (scope, itemkey)
);

CREATE INDEX IF NOT EXISTS ix_contextitems_scope_category 
  ON agent.contextitems (scope, category, updatedutc DESC);

CREATE TABLE IF NOT EXISTS agent.historyevents (
  eventid BIGSERIAL PRIMARY KEY,
  scope TEXT NOT NULL,
  category TEXT NOT NULL,
  eventkey TEXT NOT NULL,
  summary TEXT NOT NULL,
  details JSONB,
  createdutc TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  CONSTRAINT uq_historyevents_scope_eventkey UNIQUE (scope, eventkey)
);

CREATE INDEX IF NOT EXISTS ix_historyevents_scope_created 
  ON agent.historyevents (scope, createdutc DESC);

CREATE TABLE IF NOT EXISTS agent.taskcheckpoints (
  checkpointid BIGSERIAL PRIMARY KEY,
  taskkey TEXT NOT NULL,
  checkpointkey TEXT NOT NULL,
  status TEXT NOT NULL,
  summary TEXT NOT NULL,
  details JSONB,
  createdutc TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  CONSTRAINT uq_taskcheckpoints_task_key UNIQUE (taskkey, checkpointkey)
);

CREATE TABLE IF NOT EXISTS agent.outboxevents (
  eventid BIGSERIAL PRIMARY KEY,
  scope TEXT NOT NULL,
  eventkey TEXT NOT NULL,
  eventtype TEXT NOT NULL,
  payloadjson JSONB NOT NULL,
  status TEXT NOT NULL DEFAULT 'pending',
  attempts INTEGER NOT NULL DEFAULT 0,
  availableutc TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  leaseuntilutc TIMESTAMPTZ,
  leaseowner TEXT,
  lasterrorcode TEXT,
  createdutc TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  completedutc TIMESTAMPTZ,
  CONSTRAINT uq_outboxevents_scope_key UNIQUE (scope, eventkey),
  CONSTRAINT ck_outboxevents_status CHECK (status IN ('pending', 'processing', 'completed', 'dead_letter'))
);

CREATE OR REPLACE FUNCTION agent.writeoutbox(
  scope TEXT, eventkey TEXT, eventtype TEXT, payloadjson TEXT
) RETURNS VOID AS $$
BEGIN
  INSERT INTO agent.outboxevents (scope, eventkey, eventtype, payloadjson)
  VALUES (writeoutbox.scope, writeoutbox.eventkey, writeoutbox.eventtype, writeoutbox.payloadjson::jsonb)
  ON CONFLICT ON CONSTRAINT uq_outboxevents_scope_key DO NOTHING;
END $$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION agent.upsertcontext(
  scope TEXT, itemkey TEXT, category TEXT, content TEXT, metadata TEXT
) RETURNS TABLE (contextitemid BIGINT, created BOOLEAN) AS $$
BEGIN
  RETURN QUERY
  INSERT INTO agent.contextitems (scope, itemkey, category, content, metadata)
  VALUES (upsertcontext.scope, upsertcontext.itemkey, upsertcontext.category, upsertcontext.content, upsertcontext.metadata::jsonb)
  ON CONFLICT ON CONSTRAINT uq_contextitems_scope_key DO UPDATE SET
    category = EXCLUDED.category,
    content = EXCLUDED.content,
    metadata = EXCLUDED.metadata,
    updatedutc = NOW()
  RETURNING agent.contextitems.contextitemid, (xmax = 0) AS created;
END $$ LANGUAGE plpgsql;
