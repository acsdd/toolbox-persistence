-- version: 004
-- name: tasks-approvals-outbox
-- PostgreSQL port: tasks and approvals, and the queue procedures for the outbox table created in migration 001.

-- Add UpdatedUtc column to taskcheckpoints if it does not exist
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM information_schema.columns
                 WHERE table_schema = 'agent' AND table_name = 'taskcheckpoints' AND column_name = 'updatedutc') THEN
    ALTER TABLE agent.taskcheckpoints ADD COLUMN updatedutc TIMESTAMPTZ;
  END IF;
END $$;

CREATE TABLE IF NOT EXISTS agent.tasks (
  taskid BIGSERIAL PRIMARY KEY,
  scope TEXT NOT NULL,
  taskkey TEXT NOT NULL,
  title TEXT NOT NULL,
  status TEXT NOT NULL,
  metadata JSONB,
  createdutc TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updatedutc TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  CONSTRAINT uq_tasks_scope_key UNIQUE (scope, taskkey),
  CONSTRAINT ck_tasks_status CHECK (status IN ('pending', 'in_progress', 'blocked', 'completed', 'failed', 'cancelled'))
);

CREATE INDEX IF NOT EXISTS ix_tasks_taskkey
  ON agent.tasks (taskkey);

CREATE TABLE IF NOT EXISTS agent.approvals (
  approvalrowid BIGSERIAL PRIMARY KEY,
  scope TEXT NOT NULL,
  approvalid TEXT NOT NULL,
  taskkey TEXT,
  toolname TEXT NOT NULL,
  decision TEXT NOT NULL,
  requestedutc TIMESTAMPTZ NOT NULL,
  decidedutc TIMESTAMPTZ,
  decider TEXT,
  reason TEXT,
  metadata JSONB,
  createdutc TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updatedutc TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  CONSTRAINT uq_approvals_scope_id UNIQUE (scope, approvalid),
  CONSTRAINT ck_approvals_decision CHECK (decision IN ('requested', 'approved', 'denied', 'expired'))
);

CREATE INDEX IF NOT EXISTS ix_approvals_scope_requested
  ON agent.approvals (scope, toolname, requestedutc DESC);

CREATE INDEX IF NOT EXISTS ix_outboxevents_claim
  ON agent.outboxevents (status, availableutc);

-- StartTask: create or update a task, returns TRUE if newly created
CREATE OR REPLACE FUNCTION agent.starttask(
  taskkey TEXT, scope TEXT, title TEXT, metadata TEXT DEFAULT NULL
) RETURNS BOOLEAN AS $$
DECLARE
  v_id BIGINT;
  v_created BOOLEAN := FALSE;
BEGIN
  SELECT taskid INTO v_id
  FROM agent.tasks
  WHERE tasks.scope = starttask.scope AND tasks.taskkey = starttask.taskkey
  FOR UPDATE;

  IF v_id IS NULL THEN
    INSERT INTO agent.tasks (scope, taskkey, title, status, metadata)
    VALUES (starttask.scope, starttask.taskkey, starttask.title, 'pending',
            CASE WHEN starttask.metadata IS NOT NULL THEN starttask.metadata::jsonb ELSE NULL END);
    v_created := TRUE;
  ELSE
    UPDATE agent.tasks
    SET title = starttask.title,
        metadata = CASE WHEN starttask.metadata IS NOT NULL THEN starttask.metadata::jsonb ELSE NULL END,
        updatedutc = NOW()
    WHERE taskid = v_id;
  END IF;

  RETURN v_created;
END $$ LANGUAGE plpgsql;

-- CheckpointTask: upsert a checkpoint and update the task status
CREATE OR REPLACE FUNCTION agent.checkpointtask(
  taskkey TEXT, checkpointkey TEXT, status TEXT, summary TEXT, details TEXT DEFAULT NULL
) RETURNS VOID AS $$
BEGIN
  IF EXISTS (SELECT 1 FROM agent.taskcheckpoints
             WHERE taskcheckpoints.taskkey = checkpointtask.taskkey AND taskcheckpoints.checkpointkey = checkpointtask.checkpointkey) THEN
    UPDATE agent.taskcheckpoints
    SET status = checkpointtask.status,
        summary = checkpointtask.summary,
        details = CASE WHEN checkpointtask.details IS NOT NULL THEN checkpointtask.details::jsonb ELSE NULL END,
        updatedutc = NOW()
    WHERE taskcheckpoints.taskkey = checkpointtask.taskkey AND taskcheckpoints.checkpointkey = checkpointtask.checkpointkey;
  ELSE
    INSERT INTO agent.taskcheckpoints (taskkey, checkpointkey, status, summary, details)
    VALUES (checkpointtask.taskkey, checkpointtask.checkpointkey, checkpointtask.status, checkpointtask.summary,
            CASE WHEN checkpointtask.details IS NOT NULL THEN checkpointtask.details::jsonb ELSE NULL END);
  END IF;

  -- The latest checkpoint decides the task status; tasks are matched by key alone because checkpoints carry no scope.
  UPDATE agent.tasks SET status = checkpointtask.status, updatedutc = NOW() WHERE tasks.taskkey = checkpointtask.taskkey;
END $$ LANGUAGE plpgsql;

-- RecordApproval: upsert an approval (decided approvals are final)
-- Parameter order follows the store's positional call contract (commit 6c9e780):
-- ApprovalId, TaskKey, Scope, ToolName, Decision, RequestedUtc, DecidedUtc, Decider, Reason, Metadata.
-- The reorder changes the argument type sequence, so the pre-reorder overload must be dropped:
-- CREATE OR REPLACE would otherwise leave both overloads and make calls ambiguous.
DROP FUNCTION IF EXISTS agent.recordapproval(
  TEXT, TEXT, TEXT, TEXT, TIMESTAMPTZ, TEXT, TIMESTAMPTZ, TEXT, TEXT, TEXT
);
CREATE OR REPLACE FUNCTION agent.recordapproval(
  approvalid TEXT, taskkey TEXT, scope TEXT, toolname TEXT, decision TEXT,
  requestedutc TIMESTAMPTZ, decidedutc TIMESTAMPTZ DEFAULT NULL,
  decider TEXT DEFAULT NULL, reason TEXT DEFAULT NULL, metadata TEXT DEFAULT NULL
) RETURNS VOID AS $$
BEGIN
  IF EXISTS (SELECT 1 FROM agent.approvals
             WHERE approvals.scope = recordapproval.scope AND approvals.approvalid = recordapproval.approvalid) THEN
    UPDATE agent.approvals
    SET toolname = recordapproval.toolname,
        taskkey = COALESCE(recordapproval.taskkey, approvals.taskkey),
        -- A decided approval is final: a later request for the same id cannot reopen it.
        decision = CASE WHEN approvals.decision <> 'requested' AND recordapproval.decision = 'requested' THEN approvals.decision ELSE recordapproval.decision END,
        decidedutc = CASE WHEN approvals.decision <> 'requested' AND recordapproval.decision = 'requested' THEN approvals.decidedutc ELSE recordapproval.decidedutc END,
        decider = CASE WHEN approvals.decision <> 'requested' AND recordapproval.decision = 'requested' THEN approvals.decider ELSE recordapproval.decider END,
        reason = CASE WHEN approvals.decision <> 'requested' AND recordapproval.decision = 'requested' THEN approvals.reason ELSE recordapproval.reason END,
        metadata = CASE WHEN recordapproval.metadata IS NOT NULL THEN recordapproval.metadata::jsonb ELSE NULL END,
        updatedutc = NOW()
    WHERE approvals.scope = recordapproval.scope AND approvals.approvalid = recordapproval.approvalid;
  ELSE
    INSERT INTO agent.approvals
      (scope, approvalid, taskkey, toolname, decision, requestedutc, decidedutc, decider, reason, metadata)
    VALUES
      (recordapproval.scope, recordapproval.approvalid, recordapproval.taskkey, recordapproval.toolname,
       recordapproval.decision, recordapproval.requestedutc, recordapproval.decidedutc, recordapproval.decider,
       recordapproval.reason,
       CASE WHEN recordapproval.metadata IS NOT NULL THEN recordapproval.metadata::jsonb ELSE NULL END);
  END IF;
END $$ LANGUAGE plpgsql;

-- EnqueueOutbox: insert or find an outbox event, returns eventid
CREATE OR REPLACE FUNCTION agent.enqueueoutbox(
  scope TEXT, eventkey TEXT, eventtype TEXT, payloadjson TEXT,
  availableutc TIMESTAMPTZ DEFAULT NULL
) RETURNS BIGINT AS $$
DECLARE
  v_eventid BIGINT;
BEGIN
  SELECT eventid INTO v_eventid
  FROM agent.outboxevents
  WHERE outboxevents.scope = enqueueoutbox.scope AND outboxevents.eventkey = enqueueoutbox.eventkey
  FOR UPDATE;

  IF v_eventid IS NULL THEN
    INSERT INTO agent.outboxevents (scope, eventkey, eventtype, payloadjson, availableutc)
    VALUES (enqueueoutbox.scope, enqueueoutbox.eventkey, enqueueoutbox.eventtype,
            enqueueoutbox.payloadjson::jsonb, COALESCE(enqueueoutbox.availableutc, NOW()))
    RETURNING eventid INTO v_eventid;
  END IF;

  RETURN v_eventid;
END $$ LANGUAGE plpgsql;

-- ClaimOutbox: claim pending/expired outbox events for processing
CREATE OR REPLACE FUNCTION agent.claimoutbox(
  owner TEXT, batchsize INTEGER
) RETURNS TABLE (eventid BIGINT, scope TEXT, eventkey TEXT, eventtype TEXT, payloadjson JSONB,
                attempts INTEGER, lasterrorcode TEXT, leaseuntilutc TIMESTAMPTZ) AS $$
BEGIN
  RETURN QUERY
  -- Column references are qualified: bare eventid and leaseuntilutc would be ambiguous
  -- against the RETURNS TABLE output columns of the same name.
  WITH claimable AS (
    SELECT outboxevents.eventid
    FROM agent.outboxevents
    WHERE (outboxevents.status = 'pending' AND outboxevents.availableutc <= NOW())
       OR (outboxevents.status = 'processing' AND outboxevents.leaseuntilutc <= NOW())
    ORDER BY outboxevents.availableutc, outboxevents.eventid
    LIMIT batchsize
    FOR UPDATE SKIP LOCKED
  )
  UPDATE agent.outboxevents e
  SET status = 'processing',
      leaseowner = claimoutbox.owner,
      leaseuntilutc = NOW() + INTERVAL '60 seconds',
      attempts = e.attempts + 1
  FROM claimable
  WHERE e.eventid = claimable.eventid
  RETURNING e.eventid, e.scope, e.eventkey, e.eventtype, e.payloadjson,
            e.attempts, e.lasterrorcode, e.leaseuntilutc;
END $$ LANGUAGE plpgsql;

-- CompleteOutbox: mark an outbox event as completed
CREATE OR REPLACE FUNCTION agent.completeoutbox(
  eventid BIGINT, owner TEXT
) RETURNS VOID AS $$
BEGIN
  UPDATE agent.outboxevents
  SET status = 'completed',
      completedutc = NOW(),
      leaseowner = NULL,
      leaseuntilutc = NULL
  WHERE outboxevents.eventid = completeoutbox.eventid
    AND outboxevents.status = 'processing'
    AND outboxevents.leaseowner = completeoutbox.owner;
END $$ LANGUAGE plpgsql;

-- FailOutbox: mark an outbox event as failed with backoff or dead letter
CREATE OR REPLACE FUNCTION agent.failoutbox(
  eventid BIGINT, owner TEXT, errorcode TEXT, deadletter BOOLEAN
) RETURNS VOID AS $$
BEGIN
  UPDATE agent.outboxevents
  SET lasterrorcode = failoutbox.errorcode,
      status = CASE WHEN deadletter THEN 'dead_letter' ELSE 'pending' END,
      -- Linear backoff: 2 seconds per attempt so far.
      availableutc = CASE WHEN deadletter THEN availableutc ELSE NOW() + make_interval(secs => 2 * attempts) END,
      leaseowner = NULL,
      leaseuntilutc = NULL
  WHERE outboxevents.eventid = failoutbox.eventid
    AND outboxevents.status = 'processing'
    AND outboxevents.leaseowner = failoutbox.owner;
END $$ LANGUAGE plpgsql;
