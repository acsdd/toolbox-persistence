-- version: 006
-- name: audit-history
-- Audit history for records that must be explainable after the fact.
--   ContextItems and Tasks become system-versioned temporal tables: every change keeps the prior row.
--   Approvals and ReleaseEvidence get append-only ledger tables that the recording procedures write in the same
--   transaction. The ledger can be checked for tampering with sys.sp_verify_database_ledger.
-- Existing tables cannot be converted to ledger tables, so the ledger is a separate copy and the working tables stay as they are.
-- One batch, no GO separators: the migration runner submits the whole file through sp_executesql.
-- Every statement is guarded, so running this again against a database that already has these objects changes nothing.

-- Temporal tables may contain rows; existing rows become the first version of their item.
IF EXISTS (SELECT 1 FROM [sys].[tables] WHERE [object_id] = OBJECT_ID(N'agent.ContextItems') AND [temporal_type] = 0)
BEGIN
    ALTER TABLE [agent].[ContextItems]
        ADD [ValidFrom] datetime2(3) GENERATED ALWAYS AS ROW START HIDDEN NOT NULL CONSTRAINT [DF_ContextItems_ValidFrom] DEFAULT SYSUTCDATETIME(),
            [ValidTo] datetime2(3) GENERATED ALWAYS AS ROW END HIDDEN NOT NULL CONSTRAINT [DF_ContextItems_ValidTo] DEFAULT '9999-12-31 23:59:59.999',
            PERIOD FOR SYSTEM_TIME ([ValidFrom], [ValidTo]);
    ALTER TABLE [agent].[ContextItems] SET (SYSTEM_VERSIONING = ON (HISTORY_TABLE = [agent].[ContextItemsHistory]));
END;
IF EXISTS (SELECT 1 FROM [sys].[tables] WHERE [object_id] = OBJECT_ID(N'agent.Tasks') AND [temporal_type] = 0)
BEGIN
    ALTER TABLE [agent].[Tasks]
        ADD [ValidFrom] datetime2(3) GENERATED ALWAYS AS ROW START HIDDEN NOT NULL CONSTRAINT [DF_Tasks_ValidFrom] DEFAULT SYSUTCDATETIME(),
            [ValidTo] datetime2(3) GENERATED ALWAYS AS ROW END HIDDEN NOT NULL CONSTRAINT [DF_Tasks_ValidTo] DEFAULT '9999-12-31 23:59:59.999',
            PERIOD FOR SYSTEM_TIME ([ValidFrom], [ValidTo]);
    ALTER TABLE [agent].[Tasks] SET (SYSTEM_VERSIONING = ON (HISTORY_TABLE = [agent].[TasksHistory]));
END;

-- One row per recorded state of an approval. Rows are only ever inserted here.
IF OBJECT_ID(N'agent.ApprovalLedger', N'U') IS NULL
CREATE TABLE [agent].[ApprovalLedger]
(
    [EntryId] bigint IDENTITY(1,1) NOT NULL CONSTRAINT [PK_ApprovalLedger] PRIMARY KEY,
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
    [RecordedUtc] datetime2(3) NOT NULL CONSTRAINT [DF_ApprovalLedger_RecordedUtc] DEFAULT SYSUTCDATETIME(),
    [ValidFrom] datetime2(3) GENERATED ALWAYS AS ROW START NOT NULL,
    [ValidTo] datetime2(3) GENERATED ALWAYS AS ROW END NOT NULL,
    CONSTRAINT [CK_ApprovalLedger_Decision] CHECK ([Decision] IN (N'requested', N'approved', N'denied', N'expired')),
    CONSTRAINT [CK_ApprovalLedger_Metadata_Json] CHECK ([Metadata] IS NULL OR ISJSON([Metadata]) = 1),
    PERIOD FOR SYSTEM_TIME ([ValidFrom], [ValidTo])
)
WITH (SYSTEM_VERSIONING = ON (HISTORY_TABLE = [agent].[ApprovalLedgerHistory]), LEDGER = ON);
IF NOT EXISTS (SELECT 1 FROM [sys].[indexes] WHERE [name] = N'IX_ApprovalLedger_Scope_Id' AND [object_id] = OBJECT_ID(N'agent.ApprovalLedger'))
    EXEC(N'CREATE INDEX [IX_ApprovalLedger_Scope_Id] ON [agent].[ApprovalLedger] ([Scope], [ApprovalId], [RecordedUtc]);');
-- One row per recorded state of a release evidence record. Rows are only ever inserted here.
IF OBJECT_ID(N'agent.ReleaseEvidenceLedger', N'U') IS NULL
CREATE TABLE [agent].[ReleaseEvidenceLedger]
(
    [EntryId] bigint IDENTITY(1,1) NOT NULL CONSTRAINT [PK_ReleaseEvidenceLedger] PRIMARY KEY,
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
    [RecordedUtc] datetime2(3) NOT NULL CONSTRAINT [DF_ReleaseEvidenceLedger_RecordedUtc] DEFAULT SYSUTCDATETIME(),
    [ValidFrom] datetime2(3) GENERATED ALWAYS AS ROW START NOT NULL,
    [ValidTo] datetime2(3) GENERATED ALWAYS AS ROW END NOT NULL,
    CONSTRAINT [CK_ReleaseEvidenceLedger_TestSummary_Json] CHECK (ISJSON([TestSummary]) = 1),
    CONSTRAINT [CK_ReleaseEvidenceLedger_Compatibility_Json] CHECK (ISJSON([Compatibility]) = 1),
    CONSTRAINT [CK_ReleaseEvidenceLedger_ArtifactHashes_Json] CHECK (ISJSON([ArtifactHashes]) = 1),
    CONSTRAINT [CK_ReleaseEvidenceLedger_Metadata_Json] CHECK ([Metadata] IS NULL OR ISJSON([Metadata]) = 1),
    PERIOD FOR SYSTEM_TIME ([ValidFrom], [ValidTo])
)
WITH (SYSTEM_VERSIONING = ON (HISTORY_TABLE = [agent].[ReleaseEvidenceLedgerHistory]), LEDGER = ON);
IF NOT EXISTS (SELECT 1 FROM [sys].[indexes] WHERE [name] = N'IX_ReleaseEvidenceLedger_Scope_Key' AND [object_id] = OBJECT_ID(N'agent.ReleaseEvidenceLedger'))
    EXEC(N'CREATE INDEX [IX_ReleaseEvidenceLedger_Scope_Key] ON [agent].[ReleaseEvidenceLedger] ([Scope], [EvidenceKey], [RecordedUtc]);');

-- The recording procedures gain one statement each: the same values are appended to the ledger.
EXEC(N'CREATE OR ALTER PROCEDURE [agent].[RecordApproval]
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
    -- The ledger keeps what was submitted, even where the working table kept a final decision instead.
    INSERT INTO [agent].[ApprovalLedger]
        ([Scope], [ApprovalId], [TaskKey], [ToolName], [Decision], [RequestedUtc], [DecidedUtc], [Decider], [Reason], [Metadata])
    VALUES (@Scope, @ApprovalId, @TaskKey, @ToolName, @Decision, @RequestedUtc, @DecidedUtc, @Decider, @Reason, @Metadata);
    COMMIT TRANSACTION;
END');
EXEC(N'CREATE OR ALTER PROCEDURE [agent].[RecordReleaseEvidence]
    @EvidenceKey nvarchar(256), @Scope nvarchar(128), @App nvarchar(256), @Version nvarchar(64), @Environment nvarchar(128),
    @ContractDigest char(64), @Status nvarchar(16), @TestSummary nvarchar(max), @Compatibility nvarchar(max),
    @ArtifactHashes nvarchar(max), @Metadata nvarchar(max) = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    BEGIN TRANSACTION;
    IF EXISTS (SELECT 1 FROM [agent].[ReleaseEvidence] WITH (UPDLOCK, HOLDLOCK) WHERE [Scope] = @Scope AND [EvidenceKey] = @EvidenceKey)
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
    -- The ledger keeps every recorded state, including versions that were overwritten in the working table.
    INSERT INTO [agent].[ReleaseEvidenceLedger]
        ([Scope], [EvidenceKey], [App], [Version], [Environment], [ContractDigest], [Status], [TestSummary], [Compatibility], [ArtifactHashes], [Metadata])
    VALUES (@Scope, @EvidenceKey, @App, @Version, @Environment, @ContractDigest, @Status, @TestSummary, @Compatibility, @ArtifactHashes, @Metadata);
    COMMIT TRANSACTION;
    SELECT [EvidenceId] FROM [agent].[ReleaseEvidence] WHERE [Scope] = @Scope AND [EvidenceKey] = @EvidenceKey;
END');
