-- version: 005
-- name: reservation-reason-fix
-- PostgreSQL port: follow-up to migration 003. A granted reservation left its reason unset,
-- which the NOT NULL column rejected. The ReserveUsage function is replaced here with the fix.

-- Make QaFixtures.Metadata nullable (was NOT NULL in migration 002)
ALTER TABLE agent.qafixtures ALTER COLUMN metadata DROP NOT NULL;

-- Replace ReserveUsage with the fixed version (reason defaults to 'RESERVED')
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
  v_reason TEXT := 'RESERVED';
  v_allowed BOOLEAN := FALSE;
  v_cost BIGINT := 0;
  v_usedrequests INTEGER := 0;
  v_usedtokens BIGINT := 0;
  v_usedcost BIGINT := 0;
  v_windowend TIMESTAMPTZ;
BEGIN
  v_tokens := estimatedprompttokens + estimatedcompletiontokens;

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
