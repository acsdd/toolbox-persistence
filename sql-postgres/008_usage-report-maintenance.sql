-- version: 008
-- name: usage-report-maintenance
-- PostgreSQL port: usage and cost reporting, and the maintenance procedure that keeps the telemetry tables bounded.
-- RunMaintenance removes telemetry only: finished reservations, finished outbox events, old tool executions and
-- route requests, and embeddings whose context item is gone. It never removes a business record, an unsettled
-- reservation, or a ledger row.

CREATE OR REPLACE VIEW agent.usagereport AS
SELECT reservation.scope,
       reservation.limitkey,
       policy.windowkind,
       policy.maxrequests,
       policy.maxtokens,
       policy.maxcostmicros,
       policy.enabled,
       COUNT(*) AS attempts,
       COALESCE(SUM(CASE WHEN reservation.allowed THEN 1 ELSE 0 END), 0) AS grantedrequests,
       COALESCE(SUM(CASE WHEN NOT reservation.allowed THEN 1 ELSE 0 END), 0) AS refusedrequests,
       COALESCE(SUM(CASE WHEN reservation.reason = 'REQUEST_LIMIT' THEN 1 ELSE 0 END), 0) AS requestlimitrefusals,
       COALESCE(SUM(CASE WHEN reservation.reason = 'TOKEN_LIMIT' THEN 1 ELSE 0 END), 0) AS tokenlimitrefusals,
       COALESCE(SUM(CASE WHEN reservation.reason = 'COST_LIMIT' THEN 1 ELSE 0 END), 0) AS costlimitrefusals,
       COALESCE(SUM(reservation.reservedtokens), 0) AS reservedtokens,
       -- A reservation that was never settled is counted at its estimate.
       COALESCE(SUM(COALESCE(reservation.actualtotaltokens, reservation.reservedtokens)), 0) AS reportedtokens,
       COALESCE(SUM(reservation.reservedcostmicros), 0) AS reservedcostmicros,
       COALESCE(SUM(COALESCE(reservation.actualcostmicros, reservation.reservedcostmicros)), 0) AS effectivecostmicros,
       COALESCE(SUM(CASE WHEN reservation.status = 'reserved' THEN 1 ELSE 0 END), 0) AS unsettledrequests,
       MAX(reservation.createdutc) AS lastattemptutc
FROM agent.usereservations AS reservation
LEFT JOIN agent.usagepolicies AS policy
    ON policy.scope = reservation.scope AND policy.limitkey = reservation.limitkey
GROUP BY reservation.scope, reservation.limitkey, policy.windowkind, policy.maxrequests,
         policy.maxtokens, policy.maxcostmicros, policy.enabled;

-- GetUsageReport: query the usage report view
CREATE OR REPLACE FUNCTION agent.getusagereport(
  p_limitkey TEXT DEFAULT NULL
) RETURNS TABLE (scope TEXT, limitkey TEXT, windowkind TEXT, maxrequests INTEGER, maxtokens BIGINT,
                maxcostmicros BIGINT, enabled BOOLEAN, attempts BIGINT, grantedrequests BIGINT,
                refusedrequests BIGINT, requestlimitrefusals BIGINT, tokenlimitrefusals BIGINT,
                costlimitrefusals BIGINT, reservedtokens BIGINT, reportedtokens BIGINT,
                reservedcostmicros BIGINT, effectivecostmicros BIGINT, unsettledrequests BIGINT,
                lastattemptutc TIMESTAMPTZ) AS $$
BEGIN
  -- The view exposes SUM(BIGINT) aggregates as NUMERIC, so the affected columns need explicit
  -- ::BIGINT casts to match the RETURNS TABLE declaration. Columns are listed explicitly and
  -- qualified (SELECT ur.* would silently pass NUMERIC through and fail at RETURN QUERY).
  RETURN QUERY
  SELECT ur.scope, ur.limitkey, ur.windowkind, ur.maxrequests, ur.maxtokens, ur.maxcostmicros,
         ur.enabled, ur.attempts, ur.grantedrequests, ur.refusedrequests, ur.requestlimitrefusals,
         ur.tokenlimitrefusals, ur.costlimitrefusals,
         ur.reservedtokens::BIGINT, ur.reportedtokens::BIGINT, ur.reservedcostmicros::BIGINT,
         ur.effectivecostmicros::BIGINT,
         ur.unsettledrequests, ur.lastattemptutc
  FROM agent.usagereport AS ur
  WHERE p_limitkey IS NULL OR ur.limitkey = p_limitkey
  ORDER BY ur.scope, ur.limitkey;
END $$ LANGUAGE plpgsql;

CREATE TABLE IF NOT EXISTS agent.usedaily (
  useday DATE NOT NULL,
  scope TEXT NOT NULL,
  limitkey TEXT NOT NULL,
  attempts INTEGER NOT NULL,
  grantedrequests INTEGER NOT NULL,
  refusedrequests INTEGER NOT NULL,
  reservedtokens BIGINT NOT NULL,
  reportedtokens BIGINT NOT NULL,
  reservedcostmicros BIGINT NOT NULL,
  effectivecostmicros BIGINT NOT NULL,
  refundedmicros BIGINT NOT NULL,
  updatedutc TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  CONSTRAINT pk_usedaily PRIMARY KEY (useday, scope, limitkey)
);

-- RunMaintenance: roll up finished reservations into usedaily, then remove old telemetry
CREATE OR REPLACE FUNCTION agent.runmaintenance(
  usageretentiondays INTEGER DEFAULT 90, telemetryretentiondays INTEGER DEFAULT 180,
  outboxretentiondays INTEGER DEFAULT 30
) RETURNS BIGINT AS $$
DECLARE
  v_now TIMESTAMPTZ := NOW();
  v_purged BIGINT := 0;
  v_usagecutoff TIMESTAMPTZ;
  v_telemetrycutoff TIMESTAMPTZ;
  v_outboxcutoff TIMESTAMPTZ;
  v_rowcount INTEGER;
BEGIN
  IF usageretentiondays < 0 OR telemetryretentiondays < 0 OR outboxretentiondays < 0 THEN
    RAISE EXCEPTION 'Retention must not be negative.';
  END IF;

  v_usagecutoff := v_now - make_interval(days => usageretentiondays);
  v_telemetrycutoff := v_now - make_interval(days => telemetryretentiondays);
  v_outboxcutoff := v_now - make_interval(days => outboxretentiondays);

  -- Roll up the reservations that are about to be removed, so reporting keeps their totals.
  INSERT INTO agent.usedaily (useday, scope, limitkey, attempts, grantedrequests, refusedrequests,
                              reservedtokens, reportedtokens, reservedcostmicros, effectivecostmicros,
                              refundedmicros, updatedutc)
  SELECT (windowstartutc)::DATE AS useday, scope, limitkey,
         COUNT(*)::INTEGER AS attempts,
         SUM(CASE WHEN allowed THEN 1 ELSE 0 END)::INTEGER AS grantedrequests,
         SUM(CASE WHEN NOT allowed THEN 1 ELSE 0 END)::INTEGER AS refusedrequests,
         SUM(reservedtokens)::BIGINT AS reservedtokens,
         SUM(COALESCE(actualtotaltokens, reservedtokens))::BIGINT AS reportedtokens,
         SUM(reservedcostmicros)::BIGINT AS reservedcostmicros,
         SUM(COALESCE(actualcostmicros, reservedcostmicros))::BIGINT AS effectivecostmicros,
         SUM(CASE WHEN status = 'settled' THEN reservedcostmicros - actualcostmicros ELSE 0 END)::BIGINT AS refundedmicros,
         v_now AS updatedutc
  FROM agent.usereservations
  WHERE createdutc < v_usagecutoff AND status IN ('settled', 'refused')
  GROUP BY (windowstartutc)::DATE, scope, limitkey
  ON CONFLICT (useday, scope, limitkey) DO UPDATE SET
    attempts = agent.usedaily.attempts + excluded.attempts,
    grantedrequests = agent.usedaily.grantedrequests + excluded.grantedrequests,
    refusedrequests = agent.usedaily.refusedrequests + excluded.refusedrequests,
    reservedtokens = agent.usedaily.reservedtokens + excluded.reservedtokens,
    reportedtokens = agent.usedaily.reportedtokens + excluded.reportedtokens,
    reservedcostmicros = agent.usedaily.reservedcostmicros + excluded.reservedcostmicros,
    effectivecostmicros = agent.usedaily.effectivecostmicros + excluded.effectivecostmicros,
    refundedmicros = agent.usedaily.refundedmicros + excluded.refundedmicros,
    updatedutc = v_now;

  DELETE FROM agent.usereservations
  WHERE createdutc < v_usagecutoff AND status IN ('settled', 'refused');
  GET DIAGNOSTICS v_rowcount = ROW_COUNT;
  v_purged := v_purged + v_rowcount;

  DELETE FROM agent.outboxevents
  WHERE status IN ('completed', 'dead_letter') AND COALESCE(completedutc, createdutc) < v_outboxcutoff;
  GET DIAGNOSTICS v_rowcount = ROW_COUNT;
  v_purged := v_purged + v_rowcount;

  DELETE FROM agent.toolexecutions WHERE recordedutc < v_telemetrycutoff;
  GET DIAGNOSTICS v_rowcount = ROW_COUNT;
  v_purged := v_purged + v_rowcount;

  DELETE FROM agent.routerequests WHERE recordedutc < v_telemetrycutoff;
  GET DIAGNOSTICS v_rowcount = ROW_COUNT;
  v_purged := v_purged + v_rowcount;

  DELETE FROM agent.contextembeddings
  WHERE NOT EXISTS (SELECT 1 FROM agent.contextitems WHERE contextitems.contextitemid = contextembeddings.contextitemid);
  GET DIAGNOSTICS v_rowcount = ROW_COUNT;
  v_purged := v_purged + v_rowcount;

  RETURN v_purged;
END $$ LANGUAGE plpgsql;
