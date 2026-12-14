-- version: 006
-- name: audit-history
-- PostgreSQL port: audit history for records that must be explainable after the fact.
-- DEGRADED FUNCTIONALITY: Temporal tables and LEDGER enforcement are dropped (no PostgreSQL equivalent).
-- ApprovalLedger and ReleaseEvidenceLedger are ported as regular append-only tables.
-- RecordApproval and RecordReleaseEvidence are replaced to also insert into the ledger tables.
-- The automatic history tracking for ContextItems and Tasks is dropped.

CREATE TABLE IF NOT EXISTS agent.approvalledger (
  entryid BIGSERIAL PRIMARY KEY,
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
  recordedutc TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  CONSTRAINT ck_approvalledger_decision CHECK (decision IN ('requested', 'approved', 'denied', 'expired'))
);

CREATE INDEX IF NOT EXISTS ix_approvalledger_scope_id
  ON agent.approvalledger (scope, approvalid, recordedutc);

CREATE TABLE IF NOT EXISTS agent.releaseevidenceledger (
  entryid BIGSERIAL PRIMARY KEY,
  scope TEXT NOT NULL,
  evidencekey TEXT NOT NULL,
  app TEXT NOT NULL,
  version TEXT NOT NULL,
  environment TEXT NOT NULL,
  contractdigest CHAR(64) NOT NULL,
  status TEXT NOT NULL,
  testsummary JSONB NOT NULL,
  compatibility JSONB NOT NULL,
  artifacthashes JSONB NOT NULL,
  metadata JSONB,
  recordedutc TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS ix_releaseevidenceledger_scope_key
  ON agent.releaseevidenceledger (scope, evidencekey, recordedutc);

-- RecordApproval: upsert into approvals and append to the ledger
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

  -- The ledger keeps what was submitted, even where the working table kept a final decision instead.
  INSERT INTO agent.approvalledger
    (scope, approvalid, taskkey, toolname, decision, requestedutc, decidedutc, decider, reason, metadata)
  VALUES
    (recordapproval.scope, recordapproval.approvalid, recordapproval.taskkey, recordapproval.toolname,
     recordapproval.decision, recordapproval.requestedutc, recordapproval.decidedutc, recordapproval.decider,
     recordapproval.reason,
     CASE WHEN recordapproval.metadata IS NOT NULL THEN recordapproval.metadata::jsonb ELSE NULL END);
END $$ LANGUAGE plpgsql;

-- RecordReleaseEvidence: upsert into releaseevidence and append to the ledger
CREATE OR REPLACE FUNCTION agent.recordreleaseevidence(
  evidencekey TEXT, scope TEXT, app TEXT, version TEXT, environment TEXT,
  contractdigest TEXT, status TEXT, testsummary TEXT, compatibility TEXT,
  artifacthashes TEXT, metadata TEXT DEFAULT NULL
) RETURNS BIGINT AS $$
DECLARE
  new_id BIGINT;
BEGIN
  IF EXISTS (SELECT 1 FROM agent.releaseevidence
             WHERE releaseevidence.scope = recordreleaseevidence.scope AND releaseevidence.evidencekey = recordreleaseevidence.evidencekey) THEN
    UPDATE agent.releaseevidence
    SET app = recordreleaseevidence.app,
        version = recordreleaseevidence.version,
        environment = recordreleaseevidence.environment,
        contractdigest = recordreleaseevidence.contractdigest,
        status = recordreleaseevidence.status,
        testsummary = recordreleaseevidence.testsummary::jsonb,
        compatibility = recordreleaseevidence.compatibility::jsonb,
        artifacthashes = recordreleaseevidence.artifacthashes::jsonb,
        metadata = CASE WHEN recordreleaseevidence.metadata IS NOT NULL THEN recordreleaseevidence.metadata::jsonb ELSE NULL END,
        updatedutc = NOW()
    WHERE releaseevidence.scope = recordreleaseevidence.scope AND releaseevidence.evidencekey = recordreleaseevidence.evidencekey;
  ELSE
    INSERT INTO agent.releaseevidence
      (scope, evidencekey, app, version, environment, contractdigest, status, testsummary, compatibility, artifacthashes, metadata)
    VALUES
      (recordreleaseevidence.scope, recordreleaseevidence.evidencekey, recordreleaseevidence.app, recordreleaseevidence.version,
       recordreleaseevidence.environment, recordreleaseevidence.contractdigest, recordreleaseevidence.status,
       recordreleaseevidence.testsummary::jsonb, recordreleaseevidence.compatibility::jsonb,
       recordreleaseevidence.artifacthashes::jsonb,
       CASE WHEN recordreleaseevidence.metadata IS NOT NULL THEN recordreleaseevidence.metadata::jsonb ELSE NULL END);
  END IF;

  -- The ledger keeps every recorded state, including versions that were overwritten in the working table.
  INSERT INTO agent.releaseevidenceledger
    (scope, evidencekey, app, version, environment, contractdigest, status, testsummary, compatibility, artifacthashes, metadata)
  VALUES
    (recordreleaseevidence.scope, recordreleaseevidence.evidencekey, recordreleaseevidence.app, recordreleaseevidence.version,
     recordreleaseevidence.environment, recordreleaseevidence.contractdigest, recordreleaseevidence.status,
     recordreleaseevidence.testsummary::jsonb, recordreleaseevidence.compatibility::jsonb,
     recordreleaseevidence.artifacthashes::jsonb,
     CASE WHEN recordreleaseevidence.metadata IS NOT NULL THEN recordreleaseevidence.metadata::jsonb ELSE NULL END);

  SELECT evidenceid INTO new_id
  FROM agent.releaseevidence
  WHERE releaseevidence.scope = recordreleaseevidence.scope AND releaseevidence.evidencekey = recordreleaseevidence.evidencekey;
  RETURN new_id;
END $$ LANGUAGE plpgsql;
