-- version: 001
-- name: context-history
-- Executed as one batch through agent.ApplyMigration, so it must not contain GO separators.
-- Tables that already exist in the database are left untouched.
IF OBJECT_ID(N'agent.ContextItems', N'U') IS NULL
CREATE TABLE [agent].[ContextItems]
(
    [ContextItemId] bigint IDENTITY(1,1) NOT NULL CONSTRAINT [PK_ContextItems] PRIMARY KEY,
    [Scope] nvarchar(128) NOT NULL,
    [ItemKey] nvarchar(256) NOT NULL,
    [Category] nvarchar(64) NOT NULL,
    [Content] nvarchar(max) NOT NULL,
    [Metadata] nvarchar(max) NULL,
    [CreatedUtc] datetime2(3) NOT NULL CONSTRAINT [DF_ContextItems_CreatedUtc] DEFAULT SYSUTCDATETIME(),
    [UpdatedUtc] datetime2(3) NOT NULL CONSTRAINT [DF_ContextItems_UpdatedUtc] DEFAULT SYSUTCDATETIME(),
    CONSTRAINT [UQ_ContextItems_Scope_Key] UNIQUE ([Scope], [ItemKey]),
    CONSTRAINT [CK_ContextItems_Metadata_Json] CHECK ([Metadata] IS NULL OR ISJSON([Metadata]) = 1)
);
IF OBJECT_ID(N'agent.HistoryEvents', N'U') IS NULL
CREATE TABLE [agent].[HistoryEvents]
(
    [EventId] bigint IDENTITY(1,1) NOT NULL CONSTRAINT [PK_HistoryEvents] PRIMARY KEY,
    [Scope] nvarchar(128) NOT NULL,
    [Category] nvarchar(64) NOT NULL,
    [EventKey] nvarchar(256) NOT NULL,
    [Summary] nvarchar(1000) NOT NULL,
    [Details] nvarchar(max) NULL,
    [CreatedUtc] datetime2(3) NOT NULL CONSTRAINT [DF_HistoryEvents_CreatedUtc] DEFAULT SYSUTCDATETIME(),
    CONSTRAINT [UQ_HistoryEvents_Scope_EventKey] UNIQUE ([Scope], [EventKey]),
    CONSTRAINT [CK_HistoryEvents_Details_Json] CHECK ([Details] IS NULL OR ISJSON([Details]) = 1)
);
IF OBJECT_ID(N'agent.TaskCheckpoints', N'U') IS NULL
CREATE TABLE [agent].[TaskCheckpoints]
(
    [CheckpointId] bigint IDENTITY(1,1) NOT NULL CONSTRAINT [PK_TaskCheckpoints] PRIMARY KEY,
    [TaskKey] nvarchar(256) NOT NULL,
    [CheckpointKey] nvarchar(256) NOT NULL,
    [Status] nvarchar(32) NOT NULL,
    [Summary] nvarchar(2000) NOT NULL,
    [Details] nvarchar(max) NULL,
    [CreatedUtc] datetime2(3) NOT NULL CONSTRAINT [DF_TaskCheckpoints_CreatedUtc] DEFAULT SYSUTCDATETIME(),
    CONSTRAINT [UQ_TaskCheckpoints_Task_Key] UNIQUE ([TaskKey], [CheckpointKey]),
    CONSTRAINT [CK_TaskCheckpoints_Details_Json] CHECK ([Details] IS NULL OR ISJSON([Details]) = 1)
);
IF OBJECT_ID(N'agent.OutboxEvents', N'U') IS NULL
CREATE TABLE [agent].[OutboxEvents]
(
    [EventId] bigint IDENTITY(1,1) NOT NULL CONSTRAINT [PK_OutboxEvents] PRIMARY KEY,
    [Scope] nvarchar(128) NOT NULL,
    [EventKey] nvarchar(256) NOT NULL,
    [EventType] nvarchar(128) NOT NULL,
    [PayloadJson] nvarchar(max) NOT NULL,
    [Status] nvarchar(32) NOT NULL CONSTRAINT [DF_OutboxEvents_Status] DEFAULT N'pending',
    [Attempts] int NOT NULL CONSTRAINT [DF_OutboxEvents_Attempts] DEFAULT 0,
    [AvailableUtc] datetime2(3) NOT NULL CONSTRAINT [DF_OutboxEvents_AvailableUtc] DEFAULT SYSUTCDATETIME(),
    [LeaseUntilUtc] datetime2(3) NULL,
    [LeaseOwner] nvarchar(128) NULL,
    [LastErrorCode] nvarchar(64) NULL,
    [CreatedUtc] datetime2(3) NOT NULL CONSTRAINT [DF_OutboxEvents_CreatedUtc] DEFAULT SYSUTCDATETIME(),
    [CompletedUtc] datetime2(3) NULL,
    CONSTRAINT [UQ_OutboxEvents_Scope_Key] UNIQUE ([Scope], [EventKey]),
    CONSTRAINT [CK_OutboxEvents_Payload_Json] CHECK (ISJSON([PayloadJson]) = 1),
    CONSTRAINT [CK_OutboxEvents_Status] CHECK ([Status] IN (N'pending', N'processing', N'completed', N'dead_letter'))
);
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE [name] = N'IX_ContextItems_Scope_Category' AND [object_id] = OBJECT_ID(N'agent.ContextItems'))
    EXEC(N'CREATE INDEX [IX_ContextItems_Scope_Category] ON [agent].[ContextItems] ([Scope], [Category], [UpdatedUtc] DESC);');
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE [name] = N'IX_HistoryEvents_Scope_Created' AND [object_id] = OBJECT_ID(N'agent.HistoryEvents'))
    EXEC(N'CREATE INDEX [IX_HistoryEvents_Scope_Created] ON [agent].[HistoryEvents] ([Scope], [CreatedUtc] DESC);');
IF OBJECT_ID(N'agent.WriteOutbox', N'P') IS NULL
EXEC(N'CREATE PROCEDURE [agent].[WriteOutbox]
    @Scope nvarchar(128), @EventKey nvarchar(256), @EventType nvarchar(128), @PayloadJson nvarchar(max)
AS
BEGIN
    SET NOCOUNT ON;
    IF NOT EXISTS (SELECT 1 FROM [agent].[OutboxEvents] WHERE [Scope] = @Scope AND [EventKey] = @EventKey)
        INSERT INTO [agent].[OutboxEvents] ([Scope], [EventKey], [EventType], [PayloadJson])
        VALUES (@Scope, @EventKey, @EventType, @PayloadJson);
END');
IF OBJECT_ID(N'agent.UpsertContext', N'P') IS NULL
EXEC(N'CREATE PROCEDURE [agent].[UpsertContext]
    @Scope nvarchar(128), @ItemKey nvarchar(256), @Category nvarchar(64), @Content nvarchar(max), @Metadata nvarchar(max) = NULL,
    @Created bit = 0 OUTPUT
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    BEGIN TRANSACTION;
    DECLARE @id bigint;
    SELECT @id = [ContextItemId] FROM [agent].[ContextItems] WITH (UPDLOCK, HOLDLOCK)
    WHERE [Scope] = @Scope AND [ItemKey] = @ItemKey;
    IF @id IS NULL
    BEGIN
        INSERT INTO [agent].[ContextItems] ([Scope], [ItemKey], [Category], [Content], [Metadata])
        VALUES (@Scope, @ItemKey, @Category, @Content, @Metadata);
        SET @id = CONVERT(bigint, SCOPE_IDENTITY());
        SET @Created = 1;
    END
    ELSE
        UPDATE [agent].[ContextItems]
        SET [Category] = @Category, [Content] = @Content, [Metadata] = @Metadata, [UpdatedUtc] = SYSUTCDATETIME()
        WHERE [ContextItemId] = @id;
    COMMIT TRANSACTION;
END');
IF OBJECT_ID(N'agent.SearchContext', N'P') IS NULL
EXEC(N'CREATE PROCEDURE [agent].[SearchContext]
    @Scope nvarchar(128), @Query nvarchar(200), @Category nvarchar(64) = NULL, @Limit int = 20
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @pattern nvarchar(220) = N''%'' + REPLACE(REPLACE(REPLACE(@Query, N''~'', N''~~''), N''%'', N''~%''), N''_'', N''~_'') + N''%'';
    SELECT TOP (@Limit) [ContextItemId], [Scope], [ItemKey], [Category], [Content], [Metadata], [CreatedUtc], [UpdatedUtc],
        CASE WHEN [ItemKey] LIKE @pattern ESCAPE N''~'' THEN 4 WHEN [Content] LIKE @pattern ESCAPE N''~'' THEN 2 ELSE 1 END AS [Score]
    FROM [agent].[ContextItems]
    WHERE [Scope] = @Scope
      AND (@Category IS NULL OR [Category] = @Category)
      AND ([ItemKey] LIKE @pattern ESCAPE N''~'' OR [Content] LIKE @pattern ESCAPE N''~'')
    ORDER BY [Score] DESC, [UpdatedUtc] DESC, [ContextItemId] DESC;
END');
IF OBJECT_ID(N'agent.GetContext', N'P') IS NULL
EXEC(N'CREATE PROCEDURE [agent].[GetContext]
    @Scope nvarchar(128), @ItemKey nvarchar(256)
AS
BEGIN
    SET NOCOUNT ON;
    SELECT [ContextItemId], [Scope], [ItemKey], [Category], [Content], [Metadata], [CreatedUtc], [UpdatedUtc]
    FROM [agent].[ContextItems]
    WHERE [Scope] = @Scope AND [ItemKey] = @ItemKey;
END');
IF OBJECT_ID(N'agent.DeleteContext', N'P') IS NULL
EXEC(N'CREATE PROCEDURE [agent].[DeleteContext]
    @Scope nvarchar(128), @ItemKey nvarchar(256), @Deleted bit = 0 OUTPUT
AS
BEGIN
    SET NOCOUNT ON;
    IF EXISTS (SELECT 1 FROM [agent].[ContextItems] WHERE [Scope] = @Scope AND [ItemKey] = @ItemKey)
    BEGIN
        DELETE FROM [agent].[ContextItems] WHERE [Scope] = @Scope AND [ItemKey] = @ItemKey;
        SET @Deleted = 1;
    END
END');
