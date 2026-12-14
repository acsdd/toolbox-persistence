-- version: 003
-- name: usage-budgets
-- PostgreSQL port: usage limits per scope and limit key, with atomic reservation and settlement.

CREATE TABLE IF NOT EXISTS agent.usagepolicies (
  policyid BIGSERIAL PRIMARY KEY,
  scope TEXT NOT NULL,
  limitkey TEXT NOT NULL,
  windowkind TEXT NOT NULL,
  maxrequests INTEGER NOT NULL,
  maxtokens BIGINT NOT NULL,
  maxcostmicros BIGINT,
  inputcostmicrospermillion BIGINT NOT NULL,
  outputcostmicrospermillion BIGINT NOT NULL,
  enabled BOOLEAN NOT NULL,
  metadata JSONB,
  createdutc TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updatedutc TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  CONSTRAINT uq_usagepolicies_scope_key UNIQUE (scope, limitkey),
  CONSTRAINT ck_usagepolicies_windowkind CHECK (windowkind IN ('minute', 'hour', 'day')),
  CONSTRAINT ck_usagepolicies_limits CHECK (maxrequests > 0 AND maxtokens > 0 AND inputcostmicrospermillion >= 0 AND outputcostmicrospermillion >= 0 AND (maxcostmicros IS NULL OR maxcostmicros > 0))
);

CREATE TABLE IF NOT EXISTS agent.usereservations (
  reservationid BIGSERIAL PRIMARY KEY,
  routeid TEXT NOT NULL,
  scope TEXT NOT NULL,
  limitkey TEXT NOT NULL,
  windowstartutc TIMESTAMPTZ NOT NULL,
  estimatedprompttokens BIGINT NOT NULL,
  estimatedcompletiontokens BIGINT NOT NULL,
  reservedtokens BIGINT NOT NULL,
  reservedcostmicros BIGINT NOT NULL,
  inputratemicrospermillion BIGINT NOT NULL,
  outputratemicrospermillion BIGINT NOT NULL,
  allowed BOOLEAN NOT NULL,
  reason TEXT NOT NULL,
  status TEXT NOT NULL,
  actualprompttokens BIGINT,
  actualcompletiontokens BIGINT,
  actualtotaltokens BIGINT,
  actualcostmicros BIGINT,
  routestatus TEXT,
  createdutc TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  settledutc TIMESTAMPTZ,
  CONSTRAINT ck_usereservations_status CHECK (status IN ('reserved', 'refused', 'settled')),
  CONSTRAINT ck_usereservations_tokens CHECK (estimatedprompttokens >= 0 AND estimatedcompletiontokens >= 0 AND reservedtokens >= 0 AND reservedcostmicros >= 0)
);

CREATE INDEX IF NOT EXISTS ix_usereservations_window
  ON agent.usereservations (scope, limitkey, windowstartutc, status);

CREATE INDEX IF NOT EXISTS ix_usereservations_route
  ON agent.usereservations (routeid, status);

-- ConfigureUsagePolicy: upsert into usagepolicies
CREATE OR REPLACE FUNCTION agent.configureusagepolicy(
  scope TEXT, limitkey TEXT, windowkind TEXT, maxrequests INTEGER, maxtokens BIGINT,
  maxcostmicros BIGINT DEFAULT NULL, inputcostmicrospermillion BIGINT DEFAULT NULL,
  outputcostmicrospermillion BIGINT DEFAULT NULL, enabled BOOLEAN DEFAULT NULL,
  metadata TEXT DEFAULT NULL
) RETURNS VOID AS $$
BEGIN
  IF EXISTS (SELECT 1 FROM agent.usagepolicies WHERE usagepolicies.scope = configureusagepolicy.scope AND usagepolicies.limitkey = configureusagepolicy.limitkey) THEN
    UPDATE agent.usagepolicies
    SET windowkind = configureusagepolicy.windowkind,
        maxrequests = configureusagepolicy.maxrequests,
        maxtokens = configureusagepolicy.maxtokens,
        maxcostmicros = configureusagepolicy.maxcostmicros,
        inputcostmicrospermillion = configureusagepolicy.inputcostmicrospermillion,
        outputcostmicrospermillion = configureusagepolicy.outputcostmicrospermillion,
        enabled = configureusagepolicy.enabled,
        metadata = CASE WHEN configureusagepolicy.metadata IS NOT NULL THEN configureusagepolicy.metadata::jsonb ELSE NULL END,
        updatedutc = NOW()
    WHERE usagepolicies.scope = configureusagepolicy.scope AND usagepolicies.limitkey = configureusagepolicy.limitkey;
  ELSE
    INSERT INTO agent.usagepolicies
      (scope, limitkey, windowkind, maxrequests, maxtokens, maxcostmicros,
       inputcostmicrospermillion, outputcostmicrospermillion, enabled, metadata)
    VALUES
      (configureusagepolicy.scope, configureusagepolicy.limitkey, configureusagepolicy.windowkind,
       configureusagepolicy.maxrequests, configureusagepolicy.maxtokens, configureusagepolicy.maxcostmicros,
       configureusagepolicy.inputcostmicrospermillion, configureusagepolicy.outputcostmicrospermillion,
       configureusagepolicy.enabled,
       CASE WHEN configureusagepolicy.metadata IS NOT NULL THEN configureusagepolicy.metadata::jsonb ELSE NULL END);
  END IF;
END $$ LANGUAGE plpgsql;

-- ReserveUsage: atomic reservation check and insert
CREATE OR REPLACE FUNCTION agent.reserveusage(
  routeid TEXT, scope TEXT, limitkey TEXT, windowstartutc TIMESTAMPTZ,
  estimatedprompttokens BIGINT, estimatedcompletiontokens BIGINT
) RETURNS TABLE (allowed BOOLEAN, reason TEXT, reservedtokens BIGINT, reservedcostmicros BIGINT, remainingrequests INTEGER, remainingtokens BIGINT) AS $$
DECLARE
  v_windowkind TEXT;
  v_maxrequests INTEGER;
  v_maxtokens BIGINT;
  v_maxcostmicros BIGINT;
  v_inputrate BIGINT;
  v_outputrate BIGINT;
  v_enabled BOOLEAN;
  v_tokens BIGINT;
  v_reason TEXT;
  v_allowed BOOLEAN := FALSE;
  v_cost BIGINT := 0;
  v_usedrequests INTEGER := 0;
  v_usedtokens BIGINT := 0;
  v_usedcost BIGINT := 0;
  v_windowend TIMESTAMPTZ;
BEGIN
  v_tokens := estimatedprompttokens + estimatedcompletiontokens;
  v_reason := NULL;

  -- Lock the policy row so concurrent reservations for one limit are serialized.
  SELECT windowkind, maxrequests, maxtokens, maxcostmicros,
         inputcostmicrospermillion, outputcostmicrospermillion, enabled
  INTO v_windowkind, v_maxrequests, v_maxtokens, v_maxcostmicros,
       v_inputrate, v_outputrate, v_enabled
  FROM agent.usagepolicies
  WHERE usagepolicies.scope = reserveusage.scope AND usagepolicies.limitkey = reserveusage.limitkey
  FOR UPDATE;

  IF v_windowkind IS NULL THEN
    v_reason := 'POLICY_MISSING';
  ELSIF NOT v_enabled THEN
    v_reason := 'POLICY_DISABLED';
  ELSE
    -- Cost is rounded up per component so a reservation never undercounts.
    v_cost := ((estimatedprompttokens * v_inputrate + 999999) / 1000000) + ((estimatedcompletiontokens * v_outputrate + 999999) / 1000000);
    v_windowend := CASE v_windowkind
      WHEN 'minute' THEN reserveusage.windowstartutc + INTERVAL '1 minute'
      WHEN 'hour' THEN reserveusage.windowstartutc + INTERVAL '1 hour'
      ELSE reserveusage.windowstartutc + INTERVAL '1 day' END;

    -- Only reservations that were granted count against the window.
    -- Column references are fully qualified: bare names such as reservedtokens or windowstartutc
    -- would be ambiguous against the function parameter / RETURNS TABLE output of the same name.
    SELECT COUNT(*), COALESCE(SUM(usereservations.reservedtokens), 0)::BIGINT, COALESCE(SUM(usereservations.reservedcostmicros), 0)::BIGINT
    INTO v_usedrequests, v_usedtokens, v_usedcost
    FROM agent.usereservations
    WHERE usereservations.scope = reserveusage.scope AND usereservations.limitkey = reserveusage.limitkey
      AND usereservations.windowstartutc >= reserveusage.windowstartutc AND usereservations.windowstartutc < v_windowend
      AND usereservations.status IN ('reserved', 'settled');
    -- No FOR UPDATE here: PostgreSQL rejects row locks combined with aggregate functions, and
    -- serialization is already guaranteed by the policy-row lock taken above.

    IF v_usedrequests >= v_maxrequests THEN
      v_reason := 'REQUEST_LIMIT';
    ELSIF v_usedtokens + v_tokens > v_maxtokens THEN
      v_reason := 'TOKEN_LIMIT';
    ELSIF v_maxcostmicros IS NOT NULL AND v_usedcost + v_cost > v_maxcostmicros THEN
      v_reason := 'COST_LIMIT';
    ELSE
      v_allowed := TRUE;
    END IF;
  END IF;

  -- Every attempt is recorded; a refused attempt reserves nothing.
  INSERT INTO agent.usereservations
    (routeid, scope, limitkey, windowstartutc, estimatedprompttokens, estimatedcompletiontokens,
     reservedtokens, reservedcostmicros, inputratemicrospermillion, outputratemicrospermillion, allowed, reason, status)
  VALUES
    (reserveusage.routeid, reserveusage.scope, reserveusage.limitkey, reserveusage.windowstartutc,
     reserveusage.estimatedprompttokens, reserveusage.estimatedcompletiontokens,
     CASE WHEN v_allowed THEN v_tokens ELSE 0 END,
     CASE WHEN v_allowed THEN v_cost ELSE 0 END,
     COALESCE(v_inputrate, 0), COALESCE(v_outputrate, 0),
     v_allowed, v_reason, CASE WHEN v_allowed THEN 'reserved' ELSE 'refused' END);

  -- Remaining values are NULL when nothing was granted, so a refusal is never reported as headroom.
  RETURN QUERY SELECT
    v_allowed,
    v_reason,
    CASE WHEN v_allowed THEN v_tokens ELSE 0 END,
    CASE WHEN v_allowed THEN v_cost ELSE 0 END,
    CASE WHEN v_allowed THEN v_maxrequests - v_usedrequests - 1 END,
    CASE WHEN v_allowed THEN v_maxtokens - v_usedtokens - v_tokens END;
END $$ LANGUAGE plpgsql;

-- SettleUsage: settle a reserved usage and compute refund
CREATE OR REPLACE FUNCTION agent.settleusage(
  routeid TEXT, prompttokens BIGINT, completiontokens BIGINT, totaltokens BIGINT, status TEXT
) RETURNS TABLE (settled BOOLEAN, refundmicros BIGINT) AS $$
DECLARE
  v_id BIGINT;
  v_reservedcost BIGINT;
  v_inputrate BIGINT;
  v_outputrate BIGINT;
  v_actual BIGINT;
  v_refund BIGINT := 0;
  v_settled BOOLEAN := FALSE;
BEGIN
  SELECT reservationid, reservedcostmicros, inputratemicrospermillion, outputratemicrospermillion
  INTO v_id, v_reservedcost, v_inputrate, v_outputrate
  FROM agent.usereservations
  WHERE usereservations.routeid = settleusage.routeid AND usereservations.status = 'reserved'
  ORDER BY createdutc DESC, reservationid DESC
  LIMIT 1
  FOR UPDATE;

  IF v_id IS NOT NULL THEN
    v_actual := ((prompttokens * v_inputrate + 999999) / 1000000) + ((completiontokens * v_outputrate + 999999) / 1000000);
    IF v_actual < v_reservedcost THEN
      v_refund := v_reservedcost - v_actual;
    END IF;
    UPDATE agent.usereservations
    SET status = 'settled',
        actualprompttokens = prompttokens,
        actualcompletiontokens = completiontokens,
        actualtotaltokens = totaltokens,
        actualcostmicros = v_actual,
        routestatus = settleusage.status,
        settledutc = NOW()
    WHERE reservationid = v_id;
    v_settled := TRUE;
  END IF;

  RETURN QUERY SELECT v_settled, v_refund;
END $$ LANGUAGE plpgsql;
