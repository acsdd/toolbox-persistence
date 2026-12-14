-- version: 007
-- name: semantic-memory
-- PostgreSQL port: vector storage for context items.
-- Embeddings are stored as JSONB arrays (the SQL Server vector(1024) type has no PostgreSQL
-- equivalent). SearchContextByVector lives in 010-vector-ranking.sql, which owns the function
-- and computes exact cosine similarity in SQL; this migration keeps only the storage table and
-- PutContextEmbedding. Ownership must stay in one migration: runMigrations re-applies every
-- migration on every init, so a shape change in a later migration would make the earlier
-- migration's CREATE OR REPLACE reject the new row type on the second sweep.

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

-- SearchContextByVector moved to 010-vector-ranking.sql (see the header note). The stub that
-- previously lived here is gone: it ranked by item.itemkey and computed no similarity, and
-- leaving it here would fight 010's row type on every re-apply sweep.
