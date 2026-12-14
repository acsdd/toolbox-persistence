-- version: 007
-- name: semantic-memory
-- PostgreSQL port: vector storage and similarity search for context items.
-- DEGRADED FUNCTIONALITY: The SQL Server vector(1024) type has no PostgreSQL equivalent.
-- Embeddings are stored as JSONB arrays. SearchContextByVector returns all embeddings for the scope
-- without computing cosine similarity in SQL; application code can compute similarity if needed.

CREATE TABLE IF NOT EXISTS agent.contextembeddings (
  contextitemid BIGINT PRIMARY KEY,
  scope TEXT NOT NULL,
  model TEXT NOT NULL,
  dimensions INTEGER NOT NULL,
  embedding JSONB NOT NULL,
  createdutc TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updatedutc TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  CONSTRAINT ck_contextembeddings_dimensions CHECK (dimensions > 0 AND dimensions <= 1024)
);

CREATE INDEX IF NOT EXISTS ix_contextembeddings_scope_model
  ON agent.contextembeddings (scope, model);

-- PutContextEmbedding: upsert an embedding for a context item
CREATE OR REPLACE FUNCTION agent.putcontextembedding(
  scope TEXT, itemkey TEXT, model TEXT, embeddingjson TEXT, dimensions INTEGER
) RETURNS VOID AS $$
DECLARE
  v_id BIGINT;
BEGIN
  SELECT contextitemid INTO v_id
  FROM agent.contextitems
  WHERE contextitems.scope = putcontextembedding.scope AND contextitems.itemkey = putcontextembedding.itemkey;

  IF v_id IS NULL THEN
    RAISE EXCEPTION 'Unknown context item: the embedding has nothing to describe.';
  END IF;

  -- Validate that the embedding JSON is a valid array
  BEGIN
    IF jsonb_typeof(embeddingjson::jsonb) <> 'array' THEN
      RAISE EXCEPTION 'Embedding must be a JSON array of numbers.';
    END IF;
  EXCEPTION
    WHEN OTHERS THEN
      IF SQLERRM LIKE '%invalid input syntax%' THEN
        RAISE EXCEPTION 'Embedding must be a JSON array of exactly 1024 numbers.';
      END IF;
      RAISE;
  END;

  IF EXISTS (SELECT 1 FROM agent.contextembeddings WHERE contextembeddings.contextitemid = v_id) THEN
    UPDATE agent.contextembeddings
    SET model = putcontextembedding.model,
        dimensions = putcontextembedding.dimensions,
        embedding = embeddingjson::jsonb,
        updatedutc = NOW()
    WHERE contextembeddings.contextitemid = v_id;
  ELSE
    INSERT INTO agent.contextembeddings (contextitemid, scope, model, dimensions, embedding)
    VALUES (v_id, putcontextembedding.scope, putcontextembedding.model, putcontextembedding.dimensions, embeddingjson::jsonb);
  END IF;
END $$ LANGUAGE plpgsql;

-- SearchContextByVector: return all embeddings for the scope (no cosine similarity in SQL)
-- DEGRADED: Returns all matching rows without similarity ordering. Application code should
-- compute cosine similarity if ranking is needed.
-- Parameter order follows the store's positional call contract (commit 6c9e780):
-- Scope, Model, EmbeddingJson, Limit. (The 4th parameter keeps the name limit_count because
-- LIMIT is a reserved keyword; the store passes it positionally.)
-- The reorder changes the argument type sequence, so the pre-reorder overload must be dropped:
-- CREATE OR REPLACE would otherwise leave both overloads and make calls ambiguous.
DROP FUNCTION IF EXISTS agent.searchcontextbyvector(TEXT, TEXT, INTEGER, TEXT);
CREATE OR REPLACE FUNCTION agent.searchcontextbyvector(
  scope TEXT, model TEXT, embeddingjson TEXT, limit_count INTEGER
) RETURNS TABLE (itemkey TEXT, category TEXT, content TEXT, metadata JSONB,
                model_name TEXT, dimensions INTEGER, embedding JSONB) AS $$
BEGIN
  -- Validate that the embedding JSON is valid
  BEGIN
    IF jsonb_typeof(embeddingjson::jsonb) <> 'array' THEN
      RAISE EXCEPTION 'Embedding must be a JSON array of numbers.';
    END IF;
  EXCEPTION
    WHEN OTHERS THEN
      IF SQLERRM LIKE '%invalid input syntax%' THEN
        RAISE EXCEPTION 'Embedding must be a JSON array of exactly 1024 numbers.';
      END IF;
      RAISE;
  END;

  RETURN QUERY
  SELECT item.itemkey, item.category, item.content, item.metadata,
         embedding.model AS model_name, embedding.dimensions, embedding.embedding
  FROM agent.contextembeddings AS embedding
  INNER JOIN agent.contextitems AS item ON item.contextitemid = embedding.contextitemid
  WHERE embedding.scope = searchcontextbyvector.scope
    AND (searchcontextbyvector.model IS NULL OR embedding.model = searchcontextbyvector.model)
  ORDER BY item.itemkey
  LIMIT limit_count;
END $$ LANGUAGE plpgsql;
