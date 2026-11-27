-- version: 007
-- name: semantic-memory
-- Vector storage and similarity search for context items, so semantic memory needs no separate vector database.
-- Nothing in the Toolbox produces embeddings yet: callers supply the vector from any model with up to 1024 dimensions.
-- The store pads shorter vectors with zeros, which leaves cosine similarity unchanged.
-- Search is exact: every stored vector of the scope is compared. That is fast for thousands of rows per scope and
-- is not an approximate nearest-neighbour index.
-- One batch, no GO separators: the migration runner submits the whole file through sp_executesql.

-- No foreign key to ContextItems on purpose: context items are deleted directly, and maintenance removes orphaned embeddings.
IF OBJECT_ID(N'agent.ContextEmbeddings', N'U') IS NULL
CREATE TABLE [agent].[ContextEmbeddings]
(
    [ContextItemId] bigint NOT NULL CONSTRAINT [PK_ContextEmbeddings] PRIMARY KEY,
    [Scope] nvarchar(128) NOT NULL,
    [Model] nvarchar(128) NOT NULL,
    [Dimensions] int NOT NULL,
    [Embedding] vector(1024) NOT NULL,
    [CreatedUtc] datetime2(3) NOT NULL CONSTRAINT [DF_ContextEmbeddings_CreatedUtc] DEFAULT SYSUTCDATETIME(),
    [UpdatedUtc] datetime2(3) NOT NULL CONSTRAINT [DF_ContextEmbeddings_UpdatedUtc] DEFAULT SYSUTCDATETIME(),
    CONSTRAINT [CK_ContextEmbeddings_Dimensions] CHECK ([Dimensions] > 0 AND [Dimensions] <= 1024)
);
IF NOT EXISTS (SELECT 1 FROM [sys].[indexes] WHERE [name] = N'IX_ContextEmbeddings_Scope_Model' AND [object_id] = OBJECT_ID(N'agent.ContextEmbeddings'))
    EXEC(N'CREATE INDEX [IX_ContextEmbeddings_Scope_Model] ON [agent].[ContextEmbeddings] ([Scope], [Model]);');
IF OBJECT_ID(N'agent.PutContextEmbedding', N'P') IS NULL
EXEC(N'CREATE PROCEDURE [agent].[PutContextEmbedding]
    @Scope nvarchar(128), @ItemKey nvarchar(256), @Model nvarchar(128), @EmbeddingJson nvarchar(max), @Dimensions int
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    DECLARE @id bigint, @vector vector(1024);
    SELECT @id = [ContextItemId] FROM [agent].[ContextItems]
    WHERE [Scope] = @Scope AND [ItemKey] = @ItemKey;
    IF @id IS NULL
        THROW 51001, N''Unknown context item: the embedding has nothing to describe.'', 1;
    BEGIN TRY
        SET @vector = CONVERT(vector(1024), @EmbeddingJson);
    END TRY
    BEGIN CATCH
        THROW 51005, N''Embedding must be a JSON array of exactly 1024 numbers.'', 1;
    END CATCH;
    BEGIN TRANSACTION;
    IF EXISTS (SELECT 1 FROM [agent].[ContextEmbeddings] WITH (UPDLOCK, HOLDLOCK) WHERE [ContextItemId] = @id)
        UPDATE [agent].[ContextEmbeddings]
        SET [Model] = @Model, [Dimensions] = @Dimensions, [Embedding] = @vector, [UpdatedUtc] = SYSUTCDATETIME()
        WHERE [ContextItemId] = @id;
    ELSE
        INSERT INTO [agent].[ContextEmbeddings] ([ContextItemId], [Scope], [Model], [Dimensions], [Embedding])
        VALUES (@id, @Scope, @Model, @Dimensions, @vector);
    COMMIT TRANSACTION;
END');
IF OBJECT_ID(N'agent.SearchContextByVector', N'P') IS NULL
EXEC(N'CREATE PROCEDURE [agent].[SearchContextByVector]
    @Scope nvarchar(128), @EmbeddingJson nvarchar(max), @Limit int, @Model nvarchar(128) = NULL
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @vector vector(1024);
    BEGIN TRY
        SET @vector = CONVERT(vector(1024), @EmbeddingJson);
    END TRY
    BEGIN CATCH
        THROW 51005, N''Embedding must be a JSON array of exactly 1024 numbers.'', 1;
    END CATCH;
    -- One vector per context item, so only its newest embedding is searched. Similar models should be filtered by @Model:
    -- vectors from different models are not comparable.
    SELECT TOP (@Limit)
        [item].[ItemKey], [item].[Category], [item].[Content], [item].[Metadata],
        [embedding].[Model], [embedding].[Dimensions],
        CONVERT(float, 1 - VECTOR_DISTANCE(''cosine'', [embedding].[Embedding], @vector)) AS [Similarity]
    FROM [agent].[ContextEmbeddings] AS [embedding]
    INNER JOIN [agent].[ContextItems] AS [item] ON [item].[ContextItemId] = [embedding].[ContextItemId]
    WHERE [embedding].[Scope] = @Scope
      AND (@Model IS NULL OR [embedding].[Model] = @Model)
    ORDER BY VECTOR_DISTANCE(''cosine'', [embedding].[Embedding], @vector), [item].[ItemKey];
END');
