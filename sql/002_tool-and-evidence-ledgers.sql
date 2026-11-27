-- version: 002
-- name: tool-and-evidence-ledgers
-- Tool executions, route requests, contract snapshots, assets, configuration, QA fixtures and release evidence.
-- One batch, no GO separators: the migration runner submits the whole file through sp_executesql.
IF OBJECT_ID(N'agent.ToolExecutions', N'U') IS NULL
CREATE TABLE [agent].[ToolExecutions]
(
    [ExecutionId] nvarchar(256) NOT NULL,
    [Scope] nvarchar(128) NOT NULL,
    [ToolName] nvarchar(256) NOT NULL,
    [Source] nvarchar(16) NOT NULL,
    [Status] nvarchar(16) NOT NULL,
    [StartedUtc] datetime2(3) NOT NULL,
    [DurationMs] int NOT NULL,
    [ResultBytes] bigint NOT NULL,
    [ArgumentsSha256] char(64) NULL,
    [ErrorCode] nvarchar(64) NULL,
    [Metadata] nvarchar(max) NULL,
    [RecordedUtc] datetime2(3) NOT NULL CONSTRAINT [DF_ToolExecutions_RecordedUtc] DEFAULT SYSUTCDATETIME(),
    CONSTRAINT [PK_ToolExecutions] PRIMARY KEY ([Scope], [ExecutionId]),
    CONSTRAINT [CK_ToolExecutions_Metadata_Json] CHECK ([Metadata] IS NULL OR ISJSON([Metadata]) = 1)
);
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE [name] = N'IX_ToolExecutions_Scope_Started' AND [object_id] = OBJECT_ID(N'agent.ToolExecutions'))
    EXEC(N'CREATE INDEX [IX_ToolExecutions_Scope_Started] ON [agent].[ToolExecutions] ([Scope], [StartedUtc] DESC);');
IF OBJECT_ID(N'agent.RouteRequests', N'U') IS NULL
CREATE TABLE [agent].[RouteRequests]
(
    [RequestId] bigint IDENTITY(1,1) NOT NULL CONSTRAINT [PK_RouteRequests] PRIMARY KEY,
    [RouteId] nvarchar(256) NOT NULL,
    [Scope] nvarchar(128) NOT NULL,
    [PublicModel] nvarchar(256) NOT NULL,
    [UpstreamModel] nvarchar(256) NOT NULL,
    [Stream] bit NOT NULL,
    [Status] nvarchar(32) NOT NULL,
    [FailureCode] nvarchar(64) NULL,
    [StartedUtc] datetime2(3) NOT NULL,
    [DurationMs] int NOT NULL,
    [PromptTokens] bigint NOT NULL,
    [CompletionTokens] bigint NOT NULL,
    [TotalTokens] bigint NOT NULL,
    [ModelRounds] int NOT NULL,
    [ToolCalls] int NOT NULL,
    [ApprovalRequiredCount] int NOT NULL,
    [Attempts] nvarchar(max) NULL,
    [Metadata] nvarchar(max) NULL,
    [RecordedUtc] datetime2(3) NOT NULL CONSTRAINT [DF_RouteRequests_RecordedUtc] DEFAULT SYSUTCDATETIME(),
    CONSTRAINT [CK_RouteRequests_Attempts_Json] CHECK ([Attempts] IS NULL OR ISJSON([Attempts]) = 1),
    CONSTRAINT [CK_RouteRequests_Metadata_Json] CHECK ([Metadata] IS NULL OR ISJSON([Metadata]) = 1)
);
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE [name] = N'IX_RouteRequests_Scope_Started' AND [object_id] = OBJECT_ID(N'agent.RouteRequests'))
    EXEC(N'CREATE INDEX [IX_RouteRequests_Scope_Started] ON [agent].[RouteRequests] ([Scope], [StartedUtc] DESC);');
IF OBJECT_ID(N'agent.ContractSnapshots', N'U') IS NULL
CREATE TABLE [agent].[ContractSnapshots]
(
    [SnapshotId] bigint IDENTITY(1,1) NOT NULL CONSTRAINT [PK_ContractSnapshots] PRIMARY KEY,
    [Scope] nvarchar(128) NOT NULL,
    [Component] nvarchar(256) NOT NULL,
    [ContractVersion] int NOT NULL,
    [ToolCount] int NOT NULL,
    [Digest] char(64) NULL,
    [Status] nvarchar(16) NOT NULL,
    [Drift] nvarchar(max) NULL,
    [Metadata] nvarchar(max) NULL,
    [CreatedUtc] datetime2(3) NOT NULL CONSTRAINT [DF_ContractSnapshots_CreatedUtc] DEFAULT SYSUTCDATETIME(),
    CONSTRAINT [CK_ContractSnapshots_Drift_Json] CHECK ([Drift] IS NULL OR ISJSON([Drift]) = 1),
    CONSTRAINT [CK_ContractSnapshots_Metadata_Json] CHECK ([Metadata] IS NULL OR ISJSON([Metadata]) = 1)
);
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE [name] = N'IX_ContractSnapshots_Scope_Component' AND [object_id] = OBJECT_ID(N'agent.ContractSnapshots'))
    EXEC(N'CREATE INDEX [IX_ContractSnapshots_Scope_Component] ON [agent].[ContractSnapshots] ([Scope], [Component], [CreatedUtc] DESC);');
IF OBJECT_ID(N'agent.Assets', N'U') IS NULL
CREATE TABLE [agent].[Assets]
(
    [AssetId] bigint IDENTITY(1,1) NOT NULL CONSTRAINT [PK_Assets] PRIMARY KEY,
    [Scope] nvarchar(128) NOT NULL,
    [AssetKey] nvarchar(256) NOT NULL,
    [Kind] nvarchar(32) NOT NULL,
    [Name] nvarchar(256) NOT NULL,
    [Version] nvarchar(64) NOT NULL,
    [Sha256] char(64) NOT NULL,
    [SizeBytes] bigint NOT NULL,
    [RelativePath] nvarchar(512) NULL,
    [Metadata] nvarchar(max) NULL,
    [CreatedUtc] datetime2(3) NOT NULL CONSTRAINT [DF_Assets_CreatedUtc] DEFAULT SYSUTCDATETIME(),
    [UpdatedUtc] datetime2(3) NOT NULL CONSTRAINT [DF_Assets_UpdatedUtc] DEFAULT SYSUTCDATETIME(),
    CONSTRAINT [UQ_Assets_Scope_Key] UNIQUE ([Scope], [AssetKey]),
    CONSTRAINT [CK_Assets_Metadata_Json] CHECK ([Metadata] IS NULL OR ISJSON([Metadata]) = 1)
);
IF OBJECT_ID(N'agent.Configurations', N'U') IS NULL
CREATE TABLE [agent].[Configurations]
(
    [ConfigId] bigint IDENTITY(1,1) NOT NULL CONSTRAINT [PK_Configurations] PRIMARY KEY,
    [Scope] nvarchar(128) NOT NULL,
    [ConfigKey] nvarchar(256) NOT NULL,
    [Category] nvarchar(32) NOT NULL,
    [ValueJson] nvarchar(max) NOT NULL,
    [SchemaVersion] int NOT NULL,
    [ConfigHash] char(64) NOT NULL,
    [CreatedUtc] datetime2(3) NOT NULL CONSTRAINT [DF_Configurations_CreatedUtc] DEFAULT SYSUTCDATETIME(),
    [UpdatedUtc] datetime2(3) NOT NULL CONSTRAINT [DF_Configurations_UpdatedUtc] DEFAULT SYSUTCDATETIME(),
    CONSTRAINT [UQ_Configurations_Scope_Key] UNIQUE ([Scope], [ConfigKey]),
    CONSTRAINT [CK_Configurations_Value_Json] CHECK (ISJSON([ValueJson]) = 1)
);
IF OBJECT_ID(N'agent.QaFixtures', N'U') IS NULL
CREATE TABLE [agent].[QaFixtures]
(
    [FixtureId] bigint IDENTITY(1,1) NOT NULL CONSTRAINT [PK_QaFixtures] PRIMARY KEY,
    [Scope] nvarchar(128) NOT NULL,
    [FixtureKey] nvarchar(256) NOT NULL,
    [Name] nvarchar(256) NOT NULL,
    [Version] nvarchar(64) NOT NULL,
    [Kind] nvarchar(32) NOT NULL,
    [PayloadSha256] char(64) NOT NULL,
    [ExpectedSha256] char(64) NOT NULL,
    [Active] bit NOT NULL,
    [Metadata] nvarchar(max) NOT NULL,
    [CreatedUtc] datetime2(3) NOT NULL CONSTRAINT [DF_QaFixtures_CreatedUtc] DEFAULT SYSUTCDATETIME(),
    [UpdatedUtc] datetime2(3) NOT NULL CONSTRAINT [DF_QaFixtures_UpdatedUtc] DEFAULT SYSUTCDATETIME(),
    CONSTRAINT [UQ_QaFixtures_Scope_Key] UNIQUE ([Scope], [FixtureKey]),
    CONSTRAINT [CK_QaFixtures_Metadata_Json] CHECK (ISJSON([Metadata]) = 1)
);
IF OBJECT_ID(N'agent.ReleaseEvidence', N'U') IS NULL
CREATE TABLE [agent].[ReleaseEvidence]
(
    [EvidenceId] bigint IDENTITY(1,1) NOT NULL CONSTRAINT [PK_ReleaseEvidence] PRIMARY KEY,
    [Scope] nvarchar(128) NOT NULL,
    [EvidenceKey] nvarchar(256) NOT NULL,
    [App] nvarchar(256) NOT NULL,
    [Version] nvarchar(64) NOT NULL,
    [Environment] nvarchar(128) NOT NULL,
    [ContractDigest] char(64) NOT NULL,
    [Status] nvarchar(16) NOT NULL,
    [TestSummary] nvarchar(max) NOT NULL,
    [Compatibility] nvarchar(max) NOT NULL,
    [ArtifactHashes] nvarchar(max) NOT NULL,
    [Metadata] nvarchar(max) NULL,
    [CreatedUtc] datetime2(3) NOT NULL CONSTRAINT [DF_ReleaseEvidence_CreatedUtc] DEFAULT SYSUTCDATETIME(),
    [UpdatedUtc] datetime2(3) NOT NULL CONSTRAINT [DF_ReleaseEvidence_UpdatedUtc] DEFAULT SYSUTCDATETIME(),
    CONSTRAINT [UQ_ReleaseEvidence_Scope_Key] UNIQUE ([Scope], [EvidenceKey]),
    CONSTRAINT [CK_ReleaseEvidence_TestSummary_Json] CHECK (ISJSON([TestSummary]) = 1),
    CONSTRAINT [CK_ReleaseEvidence_Compatibility_Json] CHECK (ISJSON([Compatibility]) = 1),
    CONSTRAINT [CK_ReleaseEvidence_ArtifactHashes_Json] CHECK (ISJSON([ArtifactHashes]) = 1),
    CONSTRAINT [CK_ReleaseEvidence_Metadata_Json] CHECK ([Metadata] IS NULL OR ISJSON([Metadata]) = 1)
);
IF OBJECT_ID(N'agent.RecordToolExecution', N'P') IS NULL
EXEC(N'CREATE PROCEDURE [agent].[RecordToolExecution]
    @ExecutionId nvarchar(256), @Scope nvarchar(128), @ToolName nvarchar(256), @Source nvarchar(16), @Status nvarchar(16),
    @StartedUtc datetime2(3), @DurationMs int, @ResultBytes bigint, @ArgumentsSha256 char(64) = NULL,
    @ErrorCode nvarchar(64) = NULL, @Metadata nvarchar(max) = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    IF EXISTS (SELECT 1 FROM [agent].[ToolExecutions] WHERE [Scope] = @Scope AND [ExecutionId] = @ExecutionId)
        UPDATE [agent].[ToolExecutions]
        SET [ToolName] = @ToolName, [Source] = @Source, [Status] = @Status, [StartedUtc] = @StartedUtc,
            [DurationMs] = @DurationMs, [ResultBytes] = @ResultBytes, [ArgumentsSha256] = @ArgumentsSha256,
            [ErrorCode] = @ErrorCode, [Metadata] = @Metadata, [RecordedUtc] = SYSUTCDATETIME()
        WHERE [Scope] = @Scope AND [ExecutionId] = @ExecutionId;
    ELSE
        INSERT INTO [agent].[ToolExecutions]
            ([ExecutionId], [Scope], [ToolName], [Source], [Status], [StartedUtc], [DurationMs], [ResultBytes], [ArgumentsSha256], [ErrorCode], [Metadata])
        VALUES (@ExecutionId, @Scope, @ToolName, @Source, @Status, @StartedUtc, @DurationMs, @ResultBytes, @ArgumentsSha256, @ErrorCode, @Metadata);
    SELECT [ExecutionId] FROM [agent].[ToolExecutions] WHERE [Scope] = @Scope AND [ExecutionId] = @ExecutionId;
END');
IF OBJECT_ID(N'agent.RecordRouteRequest', N'P') IS NULL
EXEC(N'CREATE PROCEDURE [agent].[RecordRouteRequest]
    @RouteId nvarchar(256), @Scope nvarchar(128), @PublicModel nvarchar(256), @UpstreamModel nvarchar(256), @Stream bit,
    @Status nvarchar(32), @FailureCode nvarchar(64) = NULL, @StartedUtc datetime2(3), @DurationMs int,
    @PromptTokens bigint, @CompletionTokens bigint, @TotalTokens bigint, @ModelRounds int, @ToolCalls int,
    @ApprovalRequiredCount int, @Attempts nvarchar(max) = NULL, @Metadata nvarchar(max) = NULL
AS
BEGIN
    SET NOCOUNT ON;
    INSERT INTO [agent].[RouteRequests]
        ([RouteId], [Scope], [PublicModel], [UpstreamModel], [Stream], [Status], [FailureCode], [StartedUtc], [DurationMs],
         [PromptTokens], [CompletionTokens], [TotalTokens], [ModelRounds], [ToolCalls], [ApprovalRequiredCount], [Attempts], [Metadata])
    VALUES (@RouteId, @Scope, @PublicModel, @UpstreamModel, @Stream, @Status, @FailureCode, @StartedUtc, @DurationMs,
            @PromptTokens, @CompletionTokens, @TotalTokens, @ModelRounds, @ToolCalls, @ApprovalRequiredCount, @Attempts, @Metadata);
END');
IF OBJECT_ID(N'agent.RecordContractSnapshot', N'P') IS NULL
EXEC(N'CREATE PROCEDURE [agent].[RecordContractSnapshot]
    @Scope nvarchar(128), @Component nvarchar(256), @ContractVersion int, @ToolCount int, @Digest char(64) = NULL,
    @Status nvarchar(16), @Drift nvarchar(max) = NULL, @Metadata nvarchar(max) = NULL
AS
BEGIN
    SET NOCOUNT ON;
    INSERT INTO [agent].[ContractSnapshots] ([Scope], [Component], [ContractVersion], [ToolCount], [Digest], [Status], [Drift], [Metadata])
    VALUES (@Scope, @Component, @ContractVersion, @ToolCount, @Digest, @Status, @Drift, @Metadata);
    SELECT CONVERT(bigint, SCOPE_IDENTITY()) AS [SnapshotId];
END');
IF OBJECT_ID(N'agent.RecordAsset', N'P') IS NULL
EXEC(N'CREATE PROCEDURE [agent].[RecordAsset]
    @Scope nvarchar(128), @AssetKey nvarchar(256), @Kind nvarchar(32), @Name nvarchar(256), @Version nvarchar(64),
    @Sha256 char(64), @SizeBytes bigint, @RelativePath nvarchar(512) = NULL, @Metadata nvarchar(max) = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    IF EXISTS (SELECT 1 FROM [agent].[Assets] WHERE [Scope] = @Scope AND [AssetKey] = @AssetKey)
        UPDATE [agent].[Assets]
        SET [Kind] = @Kind, [Name] = @Name, [Version] = @Version, [Sha256] = @Sha256, [SizeBytes] = @SizeBytes,
            [RelativePath] = @RelativePath, [Metadata] = @Metadata, [UpdatedUtc] = SYSUTCDATETIME()
        WHERE [Scope] = @Scope AND [AssetKey] = @AssetKey;
    ELSE
        INSERT INTO [agent].[Assets] ([Scope], [AssetKey], [Kind], [Name], [Version], [Sha256], [SizeBytes], [RelativePath], [Metadata])
        VALUES (@Scope, @AssetKey, @Kind, @Name, @Version, @Sha256, @SizeBytes, @RelativePath, @Metadata);
END');
IF OBJECT_ID(N'agent.PutConfiguration', N'P') IS NULL
EXEC(N'CREATE PROCEDURE [agent].[PutConfiguration]
    @Scope nvarchar(128), @ConfigKey nvarchar(256), @Category nvarchar(32), @ValueJson nvarchar(max),
    @SchemaVersion int, @ConfigHash char(64)
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    IF EXISTS (SELECT 1 FROM [agent].[Configurations] WHERE [Scope] = @Scope AND [ConfigKey] = @ConfigKey)
        UPDATE [agent].[Configurations]
        SET [Category] = @Category, [ValueJson] = @ValueJson, [SchemaVersion] = @SchemaVersion, [ConfigHash] = @ConfigHash, [UpdatedUtc] = SYSUTCDATETIME()
        WHERE [Scope] = @Scope AND [ConfigKey] = @ConfigKey;
    ELSE
        INSERT INTO [agent].[Configurations] ([Scope], [ConfigKey], [Category], [ValueJson], [SchemaVersion], [ConfigHash])
        VALUES (@Scope, @ConfigKey, @Category, @ValueJson, @SchemaVersion, @ConfigHash);
END');
IF OBJECT_ID(N'agent.RegisterQaFixture', N'P') IS NULL
EXEC(N'CREATE PROCEDURE [agent].[RegisterQaFixture]
    @Scope nvarchar(128), @FixtureKey nvarchar(256), @Name nvarchar(256), @Version nvarchar(64), @Kind nvarchar(32),
    @PayloadSha256 char(64), @ExpectedSha256 char(64), @Active bit, @Metadata nvarchar(max)
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    IF EXISTS (SELECT 1 FROM [agent].[QaFixtures] WHERE [Scope] = @Scope AND [FixtureKey] = @FixtureKey)
        UPDATE [agent].[QaFixtures]
        SET [Name] = @Name, [Version] = @Version, [Kind] = @Kind, [PayloadSha256] = @PayloadSha256,
            [ExpectedSha256] = @ExpectedSha256, [Active] = @Active, [Metadata] = @Metadata, [UpdatedUtc] = SYSUTCDATETIME()
        WHERE [Scope] = @Scope AND [FixtureKey] = @FixtureKey;
    ELSE
        INSERT INTO [agent].[QaFixtures] ([Scope], [FixtureKey], [Name], [Version], [Kind], [PayloadSha256], [ExpectedSha256], [Active], [Metadata])
        VALUES (@Scope, @FixtureKey, @Name, @Version, @Kind, @PayloadSha256, @ExpectedSha256, @Active, @Metadata);
END');
IF OBJECT_ID(N'agent.RecordReleaseEvidence', N'P') IS NULL
EXEC(N'CREATE PROCEDURE [agent].[RecordReleaseEvidence]
    @EvidenceKey nvarchar(256), @Scope nvarchar(128), @App nvarchar(256), @Version nvarchar(64), @Environment nvarchar(128),
    @ContractDigest char(64), @Status nvarchar(16), @TestSummary nvarchar(max), @Compatibility nvarchar(max),
    @ArtifactHashes nvarchar(max), @Metadata nvarchar(max) = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    IF EXISTS (SELECT 1 FROM [agent].[ReleaseEvidence] WHERE [Scope] = @Scope AND [EvidenceKey] = @EvidenceKey)
        UPDATE [agent].[ReleaseEvidence]
        SET [App] = @App, [Version] = @Version, [Environment] = @Environment, [ContractDigest] = @ContractDigest,
            [Status] = @Status, [TestSummary] = @TestSummary, [Compatibility] = @Compatibility,
            [ArtifactHashes] = @ArtifactHashes, [Metadata] = @Metadata, [UpdatedUtc] = SYSUTCDATETIME()
        WHERE [Scope] = @Scope AND [EvidenceKey] = @EvidenceKey;
    ELSE
    BEGIN
        INSERT INTO [agent].[ReleaseEvidence]
            ([Scope], [EvidenceKey], [App], [Version], [Environment], [ContractDigest], [Status], [TestSummary], [Compatibility], [ArtifactHashes], [Metadata])
        VALUES (@Scope, @EvidenceKey, @App, @Version, @Environment, @ContractDigest, @Status, @TestSummary, @Compatibility, @ArtifactHashes, @Metadata);
    END
    SELECT [EvidenceId] FROM [agent].[ReleaseEvidence] WHERE [Scope] = @Scope AND [EvidenceKey] = @EvidenceKey;
END');
