-- version: 004
-- name: tasks-approvals-outbox
-- Tasks and approvals, and the queue procedures for the outbox table created in migration 001.
-- One batch, no GO separators: the migration runner submits the whole file through sp_executesql.
IF COL_LENGTH(N'agent.TaskCheckpoints', N'UpdatedUtc') IS NULL
    ALTER TABLE [agent].[TaskCheckpoints] ADD [UpdatedUtc] datetime2(3) NULL;
IF OBJECT_ID(N'agent.Tasks', N'U') IS NULL
CREATE TABLE [agent].[Tasks]
(
    [TaskId] bigint IDENTITY(1,1) NOT NULL CONSTRAINT [PK_Tasks] PRIMARY KEY,
    [Scope] nvarchar(128) NOT NULL,
    [TaskKey] nvarchar(256) NOT NULL,
    [Title] nvarchar(500) NOT NULL,
    [Status] nvarchar(32) NOT NULL,
    [Metadata] nvarchar(max) NULL,
    [CreatedUtc] datetime2(3) NOT NULL CONSTRAINT [DF_Tasks_CreatedUtc] DEFAULT SYSUTCDATETIME(),
    [UpdatedUtc] datetime2(3) NOT NULL CONSTRAINT [DF_Tasks_UpdatedUtc] DEFAULT SYSUTCDATETIME(),
    CONSTRAINT [UQ_Tasks_Scope_Key] UNIQUE ([Scope], [TaskKey]),
    CONSTRAINT [CK_Tasks_Status] CHECK ([Status] IN (N'pending', N'in_progress', N'blocked', N'completed', N'failed', N'cancelled')),
    CONSTRAINT [CK_Tasks_Metadata_Json] CHECK ([Metadata] IS NULL OR ISJSON([Metadata]) = 1)
);
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE [name] = N'IX_Tasks_TaskKey' AND [object_id] = OBJECT_ID(N'agent.Tasks'))
    EXEC(N'CREATE INDEX [IX_Tasks_TaskKey] ON [agent].[Tasks] ([TaskKey]);');
IF OBJECT_ID(N'agent.Approvals', N'U') IS NULL
CREATE TABLE [agent].[Approvals]
(
    [ApprovalRowId] bigint IDENTITY(1,1) NOT NULL CONSTRAINT [PK_Approvals] PRIMARY KEY,
    [Scope] nvarchar(128) NOT NULL,
    [ApprovalId] nvarchar(256) NOT NULL,
    [TaskKey] nvarchar(256) NULL,
    [ToolName] nvarchar(256) NOT NULL,
    [Decision] nvarchar(16) NOT NULL,
    [RequestedUtc] datetime2(3) NOT NULL,
    [DecidedUtc] datetime2(3) NULL,
    [Decider] nvarchar(128) NULL,
    [Reason] nvarchar(1000) NULL,
    [Metadata] nvarchar(max) NULL,
    [CreatedUtc] datetime2(3) NOT NULL CONSTRAINT [DF_Approvals_CreatedUtc] DEFAULT SYSUTCDATETIME(),
    [UpdatedUtc] datetime2(3) NOT NULL CONSTRAINT [DF_Approvals_UpdatedUtc] DEFAULT SYSUTCDATETIME(),
    CONSTRAINT [UQ_Approvals_Scope_Id] UNIQUE ([Scope], [ApprovalId]),
    CONSTRAINT [CK_Approvals_Decision] CHECK ([Decision] IN (N'requested', N'approved', N'denied', N'expired')),
    CONSTRAINT [CK_Approvals_Metadata_Json] CHECK ([Metadata] IS NULL OR ISJSON([Metadata]) = 1)
);
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE [name] = N'IX_Approvals_Scope_Requested' AND [object_id] = OBJECT_ID(N'agent.Approvals'))
    EXEC(N'CREATE INDEX [IX_Approvals_Scope_Requested] ON [agent].[Approvals] ([Scope], [ToolName], [RequestedUtc] DESC);');
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE [name] = N'IX_OutboxEvents_Claim' AND [object_id] = OBJECT_ID(N'agent.OutboxEvents'))
    EXEC(N'CREATE INDEX [IX_OutboxEvents_Claim] ON [agent].[OutboxEvents] ([Status], [AvailableUtc]) INCLUDE ([LeaseUntilUtc]);');
IF OBJECT_ID(N'agent.StartTask', N'P') IS NULL
EXEC(N'CREATE PROCEDURE [agent].[StartTask]
    @TaskKey nvarchar(256), @Scope nvarchar(128), @Title nvarchar(500), @Metadata nvarchar(max) = NULL,
    @Created bit = 0 OUTPUT
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    BEGIN TRANSACTION;
    DECLARE @id bigint;
    SELECT @id = [TaskId] FROM [agent].[Tasks] WITH (UPDLOCK, HOLDLOCK) WHERE [Scope] = @Scope AND [TaskKey] = @TaskKey;
    IF @id IS NULL
    BEGIN
        INSERT INTO [agent].[Tasks] ([Scope], [TaskKey], [Title], [Status], [Metadata])
        VALUES (@Scope, @TaskKey, @Title, N''pending'', @Metadata);
        SET @Created = 1;
    END
    ELSE
        UPDATE [agent].[Tasks] SET [Title] = @Title, [Metadata] = @Metadata, [UpdatedUtc] = SYSUTCDATETIME()
        WHERE [TaskId] = @id;
    COMMIT TRANSACTION;
END');
IF OBJECT_ID(N'agent.CheckpointTask', N'P') IS NULL
EXEC(N'CREATE PROCEDURE [agent].[CheckpointTask]
    @TaskKey nvarchar(256), @CheckpointKey nvarchar(256), @Status nvarchar(32), @Summary nvarchar(2000), @Details nvarchar(max) = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    BEGIN TRANSACTION;
    IF EXISTS (SELECT 1 FROM [agent].[TaskCheckpoints] WITH (UPDLOCK, HOLDLOCK) WHERE [TaskKey] = @TaskKey AND [CheckpointKey] = @CheckpointKey)
        UPDATE [agent].[TaskCheckpoints]
        SET [Status] = @Status, [Summary] = @Summary, [Details] = @Details, [UpdatedUtc] = SYSUTCDATETIME()
        WHERE [TaskKey] = @TaskKey AND [CheckpointKey] = @CheckpointKey;
    ELSE
        INSERT INTO [agent].[TaskCheckpoints] ([TaskKey], [CheckpointKey], [Status], [Summary], [Details])
        VALUES (@TaskKey, @CheckpointKey, @Status, @Summary, @Details);
    -- The latest checkpoint decides the task status; tasks are matched by key alone because checkpoints carry no scope.
    UPDATE [agent].[Tasks] SET [Status] = @Status, [UpdatedUtc] = SYSUTCDATETIME() WHERE [TaskKey] = @TaskKey;
    COMMIT TRANSACTION;
END');
IF OBJECT_ID(N'agent.RecordApproval', N'P') IS NULL
EXEC(N'CREATE PROCEDURE [agent].[RecordApproval]
    @ApprovalId nvarchar(256), @TaskKey nvarchar(256) = NULL, @Scope nvarchar(128), @ToolName nvarchar(256), @Decision nvarchar(16),
    @RequestedUtc datetime2(3), @DecidedUtc datetime2(3) = NULL, @Decider nvarchar(128) = NULL, @Reason nvarchar(1000) = NULL,
    @Metadata nvarchar(max) = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    BEGIN TRANSACTION;
    IF EXISTS (SELECT 1 FROM [agent].[Approvals] WITH (UPDLOCK, HOLDLOCK) WHERE [Scope] = @Scope AND [ApprovalId] = @ApprovalId)
        UPDATE [approval]
        SET [ToolName] = @ToolName, [TaskKey] = ISNULL(@TaskKey, [approval].[TaskKey]),
            -- A decided approval is final: a later request for the same id cannot reopen it.
            [Decision] = CASE WHEN [approval].[Decision] <> N''requested'' AND @Decision = N''requested'' THEN [approval].[Decision] ELSE @Decision END,
            [DecidedUtc] = CASE WHEN [approval].[Decision] <> N''requested'' AND @Decision = N''requested'' THEN [approval].[DecidedUtc] ELSE @DecidedUtc END,
            [Decider] = CASE WHEN [approval].[Decision] <> N''requested'' AND @Decision = N''requested'' THEN [approval].[Decider] ELSE @Decider END,
            [Reason] = CASE WHEN [approval].[Decision] <> N''requested'' AND @Decision = N''requested'' THEN [approval].[Reason] ELSE @Reason END,
            [Metadata] = @Metadata, [UpdatedUtc] = SYSUTCDATETIME()
        FROM [agent].[Approvals] AS [approval]
        WHERE [approval].[Scope] = @Scope AND [approval].[ApprovalId] = @ApprovalId;
    ELSE
        INSERT INTO [agent].[Approvals]
            ([Scope], [ApprovalId], [TaskKey], [ToolName], [Decision], [RequestedUtc], [DecidedUtc], [Decider], [Reason], [Metadata])
        VALUES (@Scope, @ApprovalId, @TaskKey, @ToolName, @Decision, @RequestedUtc, @DecidedUtc, @Decider, @Reason, @Metadata);
    COMMIT TRANSACTION;
END');
IF OBJECT_ID(N'agent.EnqueueOutbox', N'P') IS NULL
EXEC(N'CREATE PROCEDURE [agent].[EnqueueOutbox]
    @Scope nvarchar(128), @EventKey nvarchar(256), @EventType nvarchar(128), @PayloadJson nvarchar(max),
    @AvailableUtc datetime2(3) = NULL, @EventId bigint = NULL OUTPUT
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    BEGIN TRANSACTION;
    SELECT @EventId = [EventId] FROM [agent].[OutboxEvents] WITH (UPDLOCK, HOLDLOCK)
    WHERE [Scope] = @Scope AND [EventKey] = @EventKey;
    IF @EventId IS NULL
    BEGIN
        INSERT INTO [agent].[OutboxEvents] ([Scope], [EventKey], [EventType], [PayloadJson], [AvailableUtc])
        VALUES (@Scope, @EventKey, @EventType, @PayloadJson, ISNULL(@AvailableUtc, SYSUTCDATETIME()));
        SET @EventId = CONVERT(bigint, SCOPE_IDENTITY());
    END
    COMMIT TRANSACTION;
END');
IF OBJECT_ID(N'agent.ClaimOutbox', N'P') IS NULL
EXEC(N'CREATE PROCEDURE [agent].[ClaimOutbox]
    @Owner nvarchar(128), @BatchSize int
AS
BEGIN
    SET NOCOUNT ON;
    -- Expired leases are handed out again. READPAST lets several workers claim different events at once.
    WITH [claimable] AS
    (
        SELECT TOP (@BatchSize) [EventId]
        FROM [agent].[OutboxEvents] WITH (UPDLOCK, READPAST, ROWLOCK)
        WHERE ([Status] = N''pending'' AND [AvailableUtc] <= SYSUTCDATETIME())
           OR ([Status] = N''processing'' AND [LeaseUntilUtc] <= SYSUTCDATETIME())
        ORDER BY [AvailableUtc], [EventId]
    )
    UPDATE [event]
    SET [Status] = N''processing'', [LeaseOwner] = @Owner, [LeaseUntilUtc] = DATEADD(second, 60, SYSUTCDATETIME()),
        [Attempts] = [event].[Attempts] + 1
    OUTPUT [inserted].[EventId], [inserted].[Scope], [inserted].[EventKey], [inserted].[EventType], [inserted].[PayloadJson],
           [inserted].[Attempts], [inserted].[LastErrorCode], [inserted].[LeaseUntilUtc]
    FROM [agent].[OutboxEvents] AS [event]
    INNER JOIN [claimable] ON [claimable].[EventId] = [event].[EventId];
END');
IF OBJECT_ID(N'agent.CompleteOutbox', N'P') IS NULL
EXEC(N'CREATE PROCEDURE [agent].[CompleteOutbox]
    @EventId bigint, @Owner nvarchar(128)
AS
BEGIN
    SET NOCOUNT ON;
    UPDATE [agent].[OutboxEvents]
    SET [Status] = N''completed'', [CompletedUtc] = SYSUTCDATETIME(), [LeaseOwner] = NULL, [LeaseUntilUtc] = NULL
    WHERE [EventId] = @EventId AND [Status] = N''processing'' AND [LeaseOwner] = @Owner;
END');
IF OBJECT_ID(N'agent.FailOutbox', N'P') IS NULL
EXEC(N'CREATE PROCEDURE [agent].[FailOutbox]
    @EventId bigint, @Owner nvarchar(128), @ErrorCode nvarchar(64), @DeadLetter bit
AS
BEGIN
    SET NOCOUNT ON;
    UPDATE [agent].[OutboxEvents]
    SET [LastErrorCode] = @ErrorCode,
        [Status] = CASE WHEN @DeadLetter = 1 THEN N''dead_letter'' ELSE N''pending'' END,
        -- Linear backoff: 2 seconds per attempt so far.
        [AvailableUtc] = CASE WHEN @DeadLetter = 1 THEN [AvailableUtc] ELSE DATEADD(second, 2 * [Attempts], SYSUTCDATETIME()) END,
        [LeaseOwner] = NULL, [LeaseUntilUtc] = NULL
    WHERE [EventId] = @EventId AND [Status] = N''processing'' AND [LeaseOwner] = @Owner;
END');
