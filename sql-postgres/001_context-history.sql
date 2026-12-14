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
  IF NOT EXISTS (SELECT 1 FROM agent.outboxevents WHERE scope = writeoutbox.scope AND eventkey = writeoutbox.eventkey) THEN
    INSERT INTO agent.outboxevents (scope, eventkey, eventtype, payloadjson)
    VALUES (scope, eventkey, eventtype, payloadjson::jsonb);
  END IF;
END $$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION agent.upsertcontext(
  scope TEXT, itemkey TEXT, category TEXT, content TEXT, metadata TEXT
) RETURNS TABLE (contextitemid BIGINT, created BOOLEAN) AS $$
DECLARE
  existing_id BIGINT;
BEGIN
  SELECT contextitemid INTO existing_id
  FROM agent.contextitems
  WHERE contextitems.scope = upsertcontext.scope AND contextitems.itemkey = upsertcontext.itemkey;
  
  IF existing_id IS NOT NULL THEN
    UPDATE agent.contextitems
    SET content = upsertcontext.content,
        metadata = CASE WHEN metadata IS NOT NULL THEN upsertcontext.metadata::jsonb ELSE NULL END,
        updatedutc = NOW()
    WHERE contextitemid = existing_id;
    RETURN QUERY SELECT existing_id, FALSE;
  ELSE
    INSERT INTO agent.contextitems (scope, itemkey, category, content, metadata)
    VALUES (scope, itemkey, category, content, CASE WHEN metadata IS NOT NULL THEN metadata::jsonb ELSE NULL END)
    RETURNING contextitems.contextitemid INTO existing_id;
    RETURN QUERY SELECT existing_id, TRUE;
  END IF;
END $$ LANGUAGE plpgsql;