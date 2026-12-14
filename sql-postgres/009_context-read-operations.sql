-- version: 009
-- name: context-read-operations
-- Port of agent.GetContext / SearchContext / DeleteContext, which the Postgres migration set omitted.
-- Integration-time hand-applied versions of these functions use different argument names
-- (inscope, initemkey, incategory, limit_count); CREATE OR REPLACE cannot rename parameters on a
-- live signature, so each canonical function first drops the old one by type signature. Callers
-- go through the adapter positionally, so the rename is invisible to them.

DROP FUNCTION IF EXISTS agent.getcontext(TEXT, TEXT);
CREATE OR REPLACE FUNCTION agent.getcontext(p_scope TEXT, p_itemkey TEXT)
RETURNS TABLE (contextitemid BIGINT, scope TEXT, itemkey TEXT, category TEXT, content TEXT,
               metadata JSONB, createdutc TIMESTAMPTZ, updatedutc TIMESTAMPTZ) AS $$
BEGIN
  RETURN QUERY
  SELECT item.contextitemid, item.scope, item.itemkey, item.category, item.content,
         item.metadata, item.createdutc, item.updatedutc
  FROM agent.contextitems AS item
  WHERE item.scope = p_scope AND item.itemkey = p_itemkey;
END $$ LANGUAGE plpgsql;

DROP FUNCTION IF EXISTS agent.searchcontext(TEXT, TEXT, TEXT, INTEGER);
CREATE OR REPLACE FUNCTION agent.searchcontext(
  p_scope TEXT, p_query TEXT, p_category TEXT, p_limit INTEGER
) RETURNS TABLE (contextitemid BIGINT, scope TEXT, itemkey TEXT, category TEXT, content TEXT,
                 metadata JSONB, createdutc TIMESTAMPTZ, updatedutc TIMESTAMPTZ, score INTEGER) AS $$
DECLARE
  v_pattern TEXT := '%' || replace(replace(replace(coalesce(p_query, ''), '~', '~~'), '%', '~%'), '_', '~_') || '%';
BEGIN
  RETURN QUERY
  SELECT item.contextitemid, item.scope, item.itemkey, item.category, item.content,
         item.metadata, item.createdutc, item.updatedutc,
         CASE WHEN item.itemkey LIKE v_pattern ESCAPE '~' THEN 4
              WHEN item.content LIKE v_pattern ESCAPE '~' THEN 2 ELSE 1 END AS score
  FROM agent.contextitems AS item
  WHERE item.scope = p_scope
    AND (p_category IS NULL OR item.category = p_category)
    AND (item.itemkey LIKE v_pattern ESCAPE '~' OR item.content LIKE v_pattern ESCAPE '~')
  -- ORDER BY 9, not ORDER BY score: in a plpgsql RETURNS TABLE the output names are variables,
  -- and ORDER BY score is silently substituted with the constant (measured: the plan's
  -- verbatim SQL returned rows in table order). 9 is the score column's ordinal position.
  ORDER BY 9 DESC, item.updatedutc DESC, item.contextitemid DESC
  LIMIT p_limit;
END $$ LANGUAGE plpgsql;

DROP FUNCTION IF EXISTS agent.deletecontext(TEXT, TEXT);
CREATE OR REPLACE FUNCTION agent.deletecontext(p_scope TEXT, p_itemkey TEXT)
RETURNS TABLE (deleted BOOLEAN) AS $$
BEGIN
  RETURN QUERY
  WITH removed AS (
    DELETE FROM agent.contextitems
    WHERE contextitems.scope = p_scope AND contextitems.itemkey = p_itemkey
    RETURNING 1
  )
  SELECT EXISTS (SELECT 1 FROM removed);
END $$ LANGUAGE plpgsql;
