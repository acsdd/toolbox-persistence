-- version: 010
-- name: vector-ranking
-- Replaces the unranked stub from 007 with exact cosine similarity over the JSONB embedding array.
-- Exact scan is the documented intent for the expected scale (sql/007:6). Revisit pgvector beyond
-- ~50k rows in one scope; it has no Windows binary for the vendored 16.16 engine.
-- The IN signature is unchanged from 007, but the RETURNS TABLE row type gains a similarity column,
-- and CREATE OR REPLACE refuses a changed OUT row type ("cannot change return type of existing
-- function"), so the old function drops by type signature first. Callers are positional.

DROP FUNCTION IF EXISTS agent.searchcontextbyvector(TEXT, TEXT, TEXT, INTEGER);

CREATE OR REPLACE FUNCTION agent.cosinesimilarity(leftv JSONB, rightv JSONB)
RETURNS REAL AS $$
DECLARE
  dot REAL := 0; norml REAL := 0; normr REAL := 0;
  lv REAL; rv REAL;
BEGIN
  IF jsonb_typeof(leftv) <> 'array' OR jsonb_typeof(rightv) <> 'array' THEN RETURN 0; END IF;
  FOR lv, rv IN
    SELECT (l.value)::REAL, (r.value)::REAL
    FROM jsonb_array_elements(leftv) WITH ORDINALITY AS l(value, ord)
    JOIN jsonb_array_elements(rightv) WITH ORDINALITY AS r(value, ord) ON l.ord = r.ord
  LOOP
    dot := dot + lv * rv;
    norml := norml + lv * lv;
    normr := normr + rv * rv;
  END LOOP;
  IF norml = 0 OR normr = 0 THEN RETURN 0; END IF;
  RETURN dot / (sqrt(norml) * sqrt(normr));
END $$ LANGUAGE plpgsql IMMUTABLE;

CREATE OR REPLACE FUNCTION agent.searchcontextbyvector(
  scope TEXT, model TEXT, embeddingjson TEXT, limit_count INTEGER
) RETURNS TABLE (itemkey TEXT, category TEXT, content TEXT, metadata JSONB,
                model_name TEXT, dimensions INTEGER, embedding JSONB, similarity REAL) AS $$
BEGIN
  IF jsonb_typeof(embeddingjson::jsonb) <> 'array' THEN
    RAISE EXCEPTION 'Embedding must be a JSON array of numbers.';
  END IF;

  RETURN QUERY
  SELECT item.itemkey, item.category, item.content, item.metadata,
         emb.model AS model_name, emb.dimensions, emb.embedding,
         agent.cosinesimilarity(emb.embedding, embeddingjson::jsonb) AS similarity
  FROM agent.contextembeddings AS emb
  INNER JOIN agent.contextitems AS item ON item.contextitemid = emb.contextitemid
  WHERE emb.scope = searchcontextbyvector.scope
    AND (searchcontextbyvector.model IS NULL OR emb.model = searchcontextbyvector.model)
  -- ORDER BY 8, not ORDER BY similarity: in a plpgsql RETURNS TABLE the output names are variables,
  -- and ORDER BY similarity is silently substituted with the constant (the 009 ruling; 8 is the
  -- similarity column's ordinal position).
  ORDER BY 8 DESC, item.itemkey
  LIMIT limit_count;
END $$ LANGUAGE plpgsql;
