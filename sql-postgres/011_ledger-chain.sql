-- version: 011
-- name: ledger-chain
-- PostgreSQL has no sys.sp_verify_database_ledger. Tamper evidence is rebuilt as an explicit
-- per-table hash chain: entryhash = sha256(prevhash || '|' || tablename || '|' || payload), where
-- payload is the row as jsonb minus the two hash columns. Computed inside the recording procedures
-- (012) so a writer cannot skip it; verified at read time by agent.verifyledger.
-- The backfill stamps only rows whose prevhash is still NULL: runMigrations re-applies every
-- migration on every init, and an unconditional backfill would silently re-stamp a tampered row's
-- payload on the next sweep, laundering exactly the evidence the chain exists to keep.

CREATE EXTENSION IF NOT EXISTS pgcrypto;

ALTER TABLE agent.approvalledger ADD COLUMN IF NOT EXISTS prevhash CHAR(64);
ALTER TABLE agent.approvalledger ADD COLUMN IF NOT EXISTS entryhash CHAR(64);
ALTER TABLE agent.releaseevidenceledger ADD COLUMN IF NOT EXISTS prevhash CHAR(64);
ALTER TABLE agent.releaseevidenceledger ADD COLUMN IF NOT EXISTS entryhash CHAR(64);

CREATE OR REPLACE FUNCTION agent.ledgerpayload(rowvalue ANYELEMENT)
RETURNS TEXT AS $$
BEGIN
  RETURN (to_jsonb(rowvalue) - 'prevhash' - 'entryhash')::text;
END $$ LANGUAGE plpgsql IMMUTABLE;

CREATE OR REPLACE FUNCTION agent.ledgerdigest(p_prev CHAR(64), p_table TEXT, p_payload TEXT)
RETURNS CHAR(64) AS $$
BEGIN
  RETURN encode(digest(coalesce(p_prev, repeat('0', 64)) || '|' || p_table || '|' || p_payload, 'sha256'), 'hex');
END $$ LANGUAGE plpgsql IMMUTABLE;

-- Two writers that read the same tail would otherwise fork the chain silently; a unique index turns
-- that fork into a constraint violation the caller sees. NULLs stay distinct (PostgreSQL default),
-- so unstamped rows do not collide until the backfill or a writer stamps them.
CREATE UNIQUE INDEX IF NOT EXISTS ux_approvalledger_prevhash ON agent.approvalledger (prevhash);
CREATE UNIQUE INDEX IF NOT EXISTS ux_releaseevidenceledger_prevhash ON agent.releaseevidenceledger (prevhash);

DO $$
DECLARE
  r RECORD;
  v_prev CHAR(64);
  v_hash CHAR(64);
BEGIN
  SELECT entryhash INTO v_prev FROM agent.approvalledger WHERE prevhash IS NOT NULL ORDER BY entryid DESC LIMIT 1;
  v_prev := coalesce(v_prev, repeat('0', 64));
  FOR r IN SELECT * FROM agent.approvalledger WHERE prevhash IS NULL ORDER BY entryid LOOP
    v_hash := agent.ledgerdigest(v_prev, 'approvalledger', agent.ledgerpayload(r));
    UPDATE agent.approvalledger SET prevhash = v_prev, entryhash = v_hash WHERE entryid = r.entryid;
    v_prev := v_hash;
  END LOOP;
END $$;

DO $$
DECLARE
  r RECORD;
  v_prev CHAR(64);
  v_hash CHAR(64);
BEGIN
  SELECT entryhash INTO v_prev FROM agent.releaseevidenceledger WHERE prevhash IS NOT NULL ORDER BY entryid DESC LIMIT 1;
  v_prev := coalesce(v_prev, repeat('0', 64));
  FOR r IN SELECT * FROM agent.releaseevidenceledger WHERE prevhash IS NULL ORDER BY entryid LOOP
    v_hash := agent.ledgerdigest(v_prev, 'releaseevidenceledger', agent.ledgerpayload(r));
    UPDATE agent.releaseevidenceledger SET prevhash = v_prev, entryhash = v_hash WHERE entryid = r.entryid;
    v_prev := v_hash;
  END LOOP;
END $$;

-- The predecessor is the row with the next-lower entryid (lag), so deleting a middle row is caught:
-- the survivor's stored entryhash was computed over the deleted row's hash while the recomputation
-- now sees the row before that. IS DISTINCT FROM makes an unstamped row report as broken instead of
-- passing the comparison. p_tablename is whitelisted before interpolation; the guard makes the
-- no-user-input property explicit rather than assumed.
CREATE OR REPLACE FUNCTION agent.verifyledger(p_tablename TEXT)
RETURNS TABLE (tablename TEXT, rowcount BIGINT, brokenat BIGINT, verified BOOLEAN) AS $$
DECLARE
  v_bad BIGINT;
  v_rows BIGINT;
BEGIN
  IF p_tablename NOT IN ('approvalledger','releaseevidenceledger') THEN
    RAISE EXCEPTION 'Unknown ledger table: %', p_tablename;
  END IF;
  EXECUTE 'SELECT count(*) FROM agent.' || p_tablename INTO v_rows;
  EXECUTE '
    SELECT min(entryid) FROM (
      SELECT cur.entryid AS entryid,
             cur.entryhash AS stored,
             agent.ledgerdigest(lag(cur.entryhash) OVER (ORDER BY cur.entryid),
                                ''' || p_tablename || ''',
                                agent.ledgerpayload(cur)) AS expected
      FROM agent.' || p_tablename || ' cur
    ) chain
    WHERE chain.stored IS DISTINCT FROM chain.expected'
  INTO v_bad;
  RETURN QUERY SELECT p_tablename, v_rows, v_bad, v_bad IS NULL;
END $$ LANGUAGE plpgsql;
