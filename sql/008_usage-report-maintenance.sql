-- version: 008
-- name: usage-report-maintenance
-- Usage and cost reporting, and the maintenance procedure that keeps the telemetry tables bounded.
--   agent.UsageReport       live totals per scope and limit, computed from the reservations that still exist
--   agent.UsageDaily        per-day totals kept after the reservations behind them are removed
--   agent.RunMaintenance    rolls finished reservations into UsageDaily, then removes old telemetry
-- RunMaintenance removes telemetry only: finished reservations, finished outbox events, old tool executions and
-- route requests, and embeddings whose context item is gone. It never removes a business record, an unsettled
-- reservation, a temporal history row or a ledger row. SQL Server Agent runs it from scripts/sql-agent-maintenance.sql.
-- One batch, no GO separators: the migration runner submits the whole file through sp_executesql.

EXEC(N'CREATE OR ALTER VIEW [agent].[UsageReport]
AS
SELECT [reservation].[Scope], [reservation].[LimitKey], [policy].[WindowKind], [policy].[MaxRequests], [policy].[MaxTokens],
       [policy].[MaxCostMicros], [policy].[Enabled],
       COUNT(*) AS [Attempts],
       ISNULL(SUM(CASE WHEN [reservation].[Allowed] = 1 THEN 1 ELSE 0 END), 0) AS [GrantedRequests],
       ISNULL(SUM(CASE WHEN [reservation].[Allowed] = 0 THEN 1 ELSE 0 END), 0) AS [RefusedRequests],
       ISNULL(SUM(CASE WHEN [reservation].[Reason] = N''REQUEST_LIMIT'' THEN 1 ELSE 0 END), 0) AS [RequestLimitRefusals],
       ISNULL(SUM(CASE WHEN [reservation].[Reason] = N''TOKEN_LIMIT'' THEN 1 ELSE 0 END), 0) AS [TokenLimitRefusals],
       ISNULL(SUM(CASE WHEN [reservation].[Reason] = N''COST_LIMIT'' THEN 1 ELSE 0 END), 0) AS [CostLimitRefusals],
       ISNULL(SUM([reservation].[ReservedTokens]), 0) AS [ReservedTokens],
       -- A reservation that was never settled is counted at its estimate.
       ISNULL(SUM(ISNULL([reservation].[ActualTotalTokens], [reservation].[ReservedTokens])), 0) AS [ReportedTokens],
       ISNULL(SUM([reservation].[ReservedCostMicros]), 0) AS [ReservedCostMicros],
       ISNULL(SUM(ISNULL([reservation].[ActualCostMicros], [reservation].[ReservedCostMicros])), 0) AS [EffectiveCostMicros],
       ISNULL(SUM(CASE WHEN [reservation].[Status] = N''reserved'' THEN 1 ELSE 0 END), 0) AS [UnsettledRequests],
       MAX([reservation].[CreatedUtc]) AS [LastAttemptUtc]
FROM [agent].[UsageReservations] AS [reservation]
LEFT JOIN [agent].[UsagePolicies] AS [policy]
    ON [policy].[Scope] = [reservation].[Scope] AND [policy].[LimitKey] = [reservation].[LimitKey]
GROUP BY [reservation].[Scope], [reservation].[LimitKey], [policy].[WindowKind], [policy].[MaxRequests], [policy].[MaxTokens],
         [policy].[MaxCostMicros], [policy].[Enabled];');
IF OBJECT_ID(N'agent.GetUsageReport', N'P') IS NULL
EXEC(N'CREATE PROCEDURE [agent].[GetUsageReport]
    @LimitKey nvarchar(128) = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SELECT * FROM [agent].[UsageReport]
    WHERE @LimitKey IS NULL OR [LimitKey] = @LimitKey
    ORDER BY [Scope], [LimitKey];
END');

IF OBJECT_ID(N'agent.UsageDaily', N'U') IS NULL
CREATE TABLE [agent].[UsageDaily]
(
    [UsageDay] date NOT NULL,
    [Scope] nvarchar(128) NOT NULL,
    [LimitKey] nvarchar(128) NOT NULL,
    [Attempts] int NOT NULL,
    [GrantedRequests] int NOT NULL,
    [RefusedRequests] int NOT NULL,
    [ReservedTokens] bigint NOT NULL,
    [ReportedTokens] bigint NOT NULL,
    [ReservedCostMicros] bigint NOT NULL,
    [EffectiveCostMicros] bigint NOT NULL,
    [RefundedMicros] bigint NOT NULL,
    [UpdatedUtc] datetime2(3) NOT NULL CONSTRAINT [DF_UsageDaily_UpdatedUtc] DEFAULT SYSUTCDATETIME(),
    CONSTRAINT [PK_UsageDaily] PRIMARY KEY ([UsageDay], [Scope], [LimitKey])
);
IF OBJECT_ID(N'agent.RunMaintenance', N'P') IS NULL
EXEC(N'CREATE PROCEDURE [agent].[RunMaintenance]
    @UsageRetentionDays int = 90, @TelemetryRetentionDays int = 180, @OutboxRetentionDays int = 30,
    @PurgedRows bigint = 0 OUTPUT
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    IF @UsageRetentionDays < 0 OR @TelemetryRetentionDays < 0 OR @OutboxRetentionDays < 0
        THROW 51006, N''Retention must not be negative.'', 1;
    DECLARE @now datetime2(3) = SYSUTCDATETIME(), @purged bigint = 0;
    DECLARE @usageCutoff datetime2(3) = DATEADD(day, -@UsageRetentionDays, @now),
            @telemetryCutoff datetime2(3) = DATEADD(day, -@TelemetryRetentionDays, @now),
            @outboxCutoff datetime2(3) = DATEADD(day, -@OutboxRetentionDays, @now);
    BEGIN TRANSACTION;
    -- Roll up the reservations that are about to be removed, so reporting keeps their totals.
    -- The range lock stops another session from adding a row between the rollup and the delete.
    MERGE [agent].[UsageDaily] AS [target]
    USING
    (
        SELECT CONVERT(date, [WindowStartUtc]) AS [UsageDay], [Scope], [LimitKey],
               COUNT(*) AS [Attempts],
               SUM(CASE WHEN [Allowed] = 1 THEN 1 ELSE 0 END) AS [GrantedRequests],
               SUM(CASE WHEN [Allowed] = 0 THEN 1 ELSE 0 END) AS [RefusedRequests],
               SUM([ReservedTokens]) AS [ReservedTokens],
               SUM(ISNULL([ActualTotalTokens], [ReservedTokens])) AS [ReportedTokens],
               SUM([ReservedCostMicros]) AS [ReservedCostMicros],
               SUM(ISNULL([ActualCostMicros], [ReservedCostMicros])) AS [EffectiveCostMicros],
               SUM(CASE WHEN [Status] = N''settled'' THEN [ReservedCostMicros] - [ActualCostMicros] ELSE 0 END) AS [RefundedMicros]
        FROM [agent].[UsageReservations] WITH (UPDLOCK, HOLDLOCK)
        WHERE [CreatedUtc] < @usageCutoff AND [Status] IN (N''settled'', N''refused'')
        GROUP BY CONVERT(date, [WindowStartUtc]), [Scope], [LimitKey]
    ) AS [source]
    ON [target].[UsageDay] = [source].[UsageDay] AND [target].[Scope] = [source].[Scope] AND [target].[LimitKey] = [source].[LimitKey]
    WHEN MATCHED THEN
        UPDATE SET [Attempts] = [target].[Attempts] + [source].[Attempts],
                   [GrantedRequests] = [target].[GrantedRequests] + [source].[GrantedRequests],
                   [RefusedRequests] = [target].[RefusedRequests] + [source].[RefusedRequests],
                   [ReservedTokens] = [target].[ReservedTokens] + [source].[ReservedTokens],
                   [ReportedTokens] = [target].[ReportedTokens] + [source].[ReportedTokens],
                   [ReservedCostMicros] = [target].[ReservedCostMicros] + [source].[ReservedCostMicros],
                   [EffectiveCostMicros] = [target].[EffectiveCostMicros] + [source].[EffectiveCostMicros],
                   [RefundedMicros] = [target].[RefundedMicros] + [source].[RefundedMicros],
                   [UpdatedUtc] = @now
    WHEN NOT MATCHED THEN
        INSERT ([UsageDay], [Scope], [LimitKey], [Attempts], [GrantedRequests], [RefusedRequests], [ReservedTokens], [ReportedTokens],
               [ReservedCostMicros], [EffectiveCostMicros], [RefundedMicros], [UpdatedUtc])
        VALUES ([source].[UsageDay], [source].[Scope], [source].[LimitKey], [source].[Attempts], [source].[GrantedRequests], [source].[RefusedRequests],
                [source].[ReservedTokens], [source].[ReportedTokens], [source].[ReservedCostMicros], [source].[EffectiveCostMicros],
                [source].[RefundedMicros], @now);

    DELETE FROM [agent].[UsageReservations]
    WHERE [CreatedUtc] < @usageCutoff AND [Status] IN (N''settled'', N''refused'');
    SET @purged += @@ROWCOUNT;

    DELETE FROM [agent].[OutboxEvents]
    WHERE [Status] IN (N''completed'', N''dead_letter'') AND ISNULL([CompletedUtc], [CreatedUtc]) < @outboxCutoff;
    SET @purged += @@ROWCOUNT;

    DELETE FROM [agent].[ToolExecutions] WHERE [RecordedUtc] < @telemetryCutoff;
    SET @purged += @@ROWCOUNT;
    DELETE FROM [agent].[RouteRequests] WHERE [RecordedUtc] < @telemetryCutoff;
    SET @purged += @@ROWCOUNT;

    DELETE FROM [agent].[ContextEmbeddings]
    WHERE NOT EXISTS (SELECT 1 FROM [agent].[ContextItems] WHERE [ContextItems].[ContextItemId] = [ContextEmbeddings].[ContextItemId]);
    SET @purged += @@ROWCOUNT;

    SET @PurgedRows = @purged;
    COMMIT TRANSACTION;
END');
