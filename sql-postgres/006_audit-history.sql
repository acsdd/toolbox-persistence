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
