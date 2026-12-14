-- version: 012
-- name: ledger-chain-writes
-- Replaces the ledger INSERT in agent.recordapproval / agent.recordreleaseevidence so each appended
-- row carries prevhash + entryhash. A writer cannot skip the chain without going around these
-- functions. Working-table upserts are copied unchanged from sql-postgres/006_audit-history.sql.
-- Insert-then-stamp rather than compute-then-insert: ledgerpayload reads the real row back, so the
-- payload the writer hashed and the payload the verifier recomputes are the same object, entryid and
-- recordedutc included. Both statements run in one transaction, so no reader sees an unstamped row.

CREATE OR REPLACE FUNCTION agent.recordapproval(
  approvalid TEXT, taskkey TEXT, scope TEXT, toolname TEXT, decision TEXT,
  requestedutc TIMESTAMPTZ, decidedutc TIMESTAMPTZ DEFAULT NULL,
  decider TEXT DEFAULT NULL, reason TEXT DEFAULT NULL, metadata TEXT DEFAULT NULL
) RETURNS VOID AS $$
DECLARE
  v_prev CHAR(64);
  v_row agent.approvalledger%ROWTYPE;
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

  SELECT entryhash INTO v_prev FROM agent.approvalledger ORDER BY entryid DESC LIMIT 1;
  v_prev := coalesce(v_prev, repeat('0', 64));

  -- The ledger keeps what was submitted, even where the working table kept a final decision instead.
  INSERT INTO agent.approvalledger
    (scope, approvalid, taskkey, toolname, decision, requestedutc, decidedutc, decider, reason, metadata)
  VALUES
    (recordapproval.scope, recordapproval.approvalid, recordapproval.taskkey, recordapproval.toolname,
     recordapproval.decision, recordapproval.requestedutc, recordapproval.decidedutc, recordapproval.decider,
     recordapproval.reason,
     CASE WHEN recordapproval.metadata IS NOT NULL THEN recordapproval.metadata::jsonb ELSE NULL END)
  RETURNING * INTO v_row;

  UPDATE agent.approvalledger
     SET prevhash = v_prev,
         entryhash = agent.ledgerdigest(v_prev, 'approvalledger', agent.ledgerpayload(v_row))
   WHERE entryid = v_row.entryid;
END $$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION agent.recordreleaseevidence(
  evidencekey TEXT, scope TEXT, app TEXT, version TEXT, environment TEXT,
  contractdigest TEXT, status TEXT, testsummary TEXT, compatibility TEXT,
  artifacthashes TEXT, metadata TEXT DEFAULT NULL
) RETURNS BIGINT AS $$
DECLARE
  new_id BIGINT;
  v_prev CHAR(64);
  v_row agent.releaseevidenceledger%ROWTYPE;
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

  SELECT entryhash INTO v_prev FROM agent.releaseevidenceledger ORDER BY entryid DESC LIMIT 1;
  v_prev := coalesce(v_prev, repeat('0', 64));

  -- The ledger keeps every recorded state, including versions that were overwritten in the working table.
  INSERT INTO agent.releaseevidenceledger
    (scope, evidencekey, app, version, environment, contractdigest, status, testsummary, compatibility, artifacthashes, metadata)
  VALUES
    (recordreleaseevidence.scope, recordreleaseevidence.evidencekey, recordreleaseevidence.app, recordreleaseevidence.version,
     recordreleaseevidence.environment, recordreleaseevidence.contractdigest, recordreleaseevidence.status,
     recordreleaseevidence.testsummary::jsonb, recordreleaseevidence.compatibility::jsonb,
     recordreleaseevidence.artifacthashes::jsonb,
     CASE WHEN recordreleaseevidence.metadata IS NOT NULL THEN recordreleaseevidence.metadata::jsonb ELSE NULL END)
  RETURNING * INTO v_row;

  UPDATE agent.releaseevidenceledger
     SET prevhash = v_prev,
         entryhash = agent.ledgerdigest(v_prev, 'releaseevidenceledger', agent.ledgerpayload(v_row))
   WHERE entryid = v_row.entryid;

  SELECT evidenceid INTO new_id
  FROM agent.releaseevidence
  WHERE releaseevidence.scope = recordreleaseevidence.scope AND releaseevidence.evidencekey = recordreleaseevidence.evidencekey;
  RETURN new_id;
END $$ LANGUAGE plpgsql;
