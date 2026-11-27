-- version: 003
-- name: usage-budgets
-- Usage limits per scope and limit key, with atomic reservation and settlement.
-- One batch, no GO separators: the migration runner submits the whole file through sp_executesql.
IF OBJECT_ID(N'agent.UsagePolicies', N'U') IS NULL
CREATE TABLE [agent].[UsagePolicies]
(
    [PolicyId] bigint IDENTITY(1,1) NOT NULL CONSTRAINT [PK_UsagePolicies] PRIMARY KEY,
    [Scope] nvarchar(128) NOT NULL,
    [LimitKey] nvarchar(128) NOT NULL,
    [WindowKind] nvarchar(16) NOT NULL,
    [MaxRequests] int NOT NULL,
    [MaxTokens] bigint NOT NULL,
    [MaxCostMicros] bigint NULL,
    [InputCostMicrosPerMillion] bigint NOT NULL,
    [OutputCostMicrosPerMillion] bigint NOT NULL,
    [Enabled] bit NOT NULL,
    [Metadata] nvarchar(max) NULL,
    [CreatedUtc] datetime2(3) NOT NULL CONSTRAINT [DF_UsagePolicies_CreatedUtc] DEFAULT SYSUTCDATETIME(),
    [UpdatedUtc] datetime2(3) NOT NULL CONSTRAINT [DF_UsagePolicies_UpdatedUtc] DEFAULT SYSUTCDATETIME(),
    CONSTRAINT [UQ_UsagePolicies_Scope_Key] UNIQUE ([Scope], [LimitKey]),
    CONSTRAINT [CK_UsagePolicies_WindowKind] CHECK ([WindowKind] IN (N'minute', N'hour', N'day')),
    CONSTRAINT [CK_UsagePolicies_Limits] CHECK ([MaxRequests] > 0 AND [MaxTokens] > 0 AND [InputCostMicrosPerMillion] >= 0 AND [OutputCostMicrosPerMillion] >= 0 AND ([MaxCostMicros] IS NULL OR [MaxCostMicros] > 0)),
    CONSTRAINT [CK_UsagePolicies_Metadata_Json] CHECK ([Metadata] IS NULL OR ISJSON([Metadata]) = 1)
);
IF OBJECT_ID(N'agent.UsageReservations', N'U') IS NULL
CREATE TABLE [agent].[UsageReservations]
(
    [ReservationId] bigint IDENTITY(1,1) NOT NULL CONSTRAINT [PK_UsageReservations] PRIMARY KEY,
    [RouteId] nvarchar(256) NOT NULL,
    [Scope] nvarchar(128) NOT NULL,
    [LimitKey] nvarchar(128) NOT NULL,
    [WindowStartUtc] datetime2(3) NOT NULL,
    [EstimatedPromptTokens] bigint NOT NULL,
    [EstimatedCompletionTokens] bigint NOT NULL,
    [ReservedTokens] bigint NOT NULL,
    [ReservedCostMicros] bigint NOT NULL,
    [InputRateMicrosPerMillion] bigint NOT NULL,
    [OutputRateMicrosPerMillion] bigint NOT NULL,
    [Allowed] bit NOT NULL,
    [Reason] nvarchar(32) NOT NULL,
    [Status] nvarchar(16) NOT NULL,
    [ActualPromptTokens] bigint NULL,
    [ActualCompletionTokens] bigint NULL,
    [ActualTotalTokens] bigint NULL,
    [ActualCostMicros] bigint NULL,
    [RouteStatus] nvarchar(16) NULL,
    [CreatedUtc] datetime2(3) NOT NULL CONSTRAINT [DF_UsageReservations_CreatedUtc] DEFAULT SYSUTCDATETIME(),
    [SettledUtc] datetime2(3) NULL,
    CONSTRAINT [CK_UsageReservations_Status] CHECK ([Status] IN (N'reserved', N'refused', N'settled')),
    CONSTRAINT [CK_UsageReservations_Tokens] CHECK ([EstimatedPromptTokens] >= 0 AND [EstimatedCompletionTokens] >= 0 AND [ReservedTokens] >= 0 AND [ReservedCostMicros] >= 0)
);
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE [name] = N'IX_UsageReservations_Window' AND [object_id] = OBJECT_ID(N'agent.UsageReservations'))
    EXEC(N'CREATE INDEX [IX_UsageReservations_Window] ON [agent].[UsageReservations] ([Scope], [LimitKey], [WindowStartUtc], [Status]) INCLUDE ([ReservedTokens], [ReservedCostMicros]);');
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE [name] = N'IX_UsageReservations_Route' AND [object_id] = OBJECT_ID(N'agent.UsageReservations'))
    EXEC(N'CREATE INDEX [IX_UsageReservations_Route] ON [agent].[UsageReservations] ([RouteId], [Status]);');
IF OBJECT_ID(N'agent.ConfigureUsagePolicy', N'P') IS NULL
EXEC(N'CREATE PROCEDURE [agent].[ConfigureUsagePolicy]
    @Scope nvarchar(128), @LimitKey nvarchar(128), @WindowKind nvarchar(16), @MaxRequests int, @MaxTokens bigint,
    @MaxCostMicros bigint = NULL, @InputCostMicrosPerMillion bigint, @OutputCostMicrosPerMillion bigint,
    @Enabled bit, @Metadata nvarchar(max) = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    IF EXISTS (SELECT 1 FROM [agent].[UsagePolicies] WHERE [Scope] = @Scope AND [LimitKey] = @LimitKey)
        UPDATE [agent].[UsagePolicies]
        SET [WindowKind] = @WindowKind, [MaxRequests] = @MaxRequests, [MaxTokens] = @MaxTokens, [MaxCostMicros] = @MaxCostMicros,
            [InputCostMicrosPerMillion] = @InputCostMicrosPerMillion, [OutputCostMicrosPerMillion] = @OutputCostMicrosPerMillion,
            [Enabled] = @Enabled, [Metadata] = @Metadata, [UpdatedUtc] = SYSUTCDATETIME()
        WHERE [Scope] = @Scope AND [LimitKey] = @LimitKey;
    ELSE
        INSERT INTO [agent].[UsagePolicies]
            ([Scope], [LimitKey], [WindowKind], [MaxRequests], [MaxTokens], [MaxCostMicros],
             [InputCostMicrosPerMillion], [OutputCostMicrosPerMillion], [Enabled], [Metadata])
        VALUES (@Scope, @LimitKey, @WindowKind, @MaxRequests, @MaxTokens, @MaxCostMicros,
                @InputCostMicrosPerMillion, @OutputCostMicrosPerMillion, @Enabled, @Metadata);
END');
IF OBJECT_ID(N'agent.ReserveUsage', N'P') IS NULL
EXEC(N'CREATE PROCEDURE [agent].[ReserveUsage]
    @RouteId nvarchar(256), @Scope nvarchar(128), @LimitKey nvarchar(128), @WindowStartUtc datetime2(3),
    @EstimatedPromptTokens bigint, @EstimatedCompletionTokens bigint
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    DECLARE @windowKind nvarchar(16), @maxRequests int, @maxTokens bigint, @maxCostMicros bigint,
        @inputRate bigint, @outputRate bigint, @enabled bit;
    DECLARE @tokens bigint = @EstimatedPromptTokens + @EstimatedCompletionTokens;
    DECLARE @reason nvarchar(32), @allowed bit = 0, @cost bigint = 0,
        @usedRequests int = 0, @usedTokens bigint = 0, @usedCost bigint = 0;
    BEGIN TRANSACTION;
    -- The policy row is locked until commit, so concurrent reservations for one limit are serialized.
    SELECT @windowKind = [WindowKind], @maxRequests = [MaxRequests], @maxTokens = [MaxTokens], @maxCostMicros = [MaxCostMicros],
           @inputRate = [InputCostMicrosPerMillion], @outputRate = [OutputCostMicrosPerMillion], @enabled = [Enabled]
    FROM [agent].[UsagePolicies] WITH (UPDLOCK, HOLDLOCK)
    WHERE [Scope] = @Scope AND [LimitKey] = @LimitKey;

    IF @windowKind IS NULL
        SET @reason = N''POLICY_MISSING'';
    ELSE IF @enabled = 0
        SET @reason = N''POLICY_DISABLED'';
    ELSE
    BEGIN
        -- Cost is rounded up per component so a reservation never undercounts.
        SET @cost = (@EstimatedPromptTokens * @inputRate + 999999) / 1000000 + (@EstimatedCompletionTokens * @outputRate + 999999) / 1000000;
        DECLARE @windowEnd datetime2(3) = CASE @windowKind
            WHEN N''minute'' THEN DATEADD(minute, 1, @WindowStartUtc)
            WHEN N''hour'' THEN DATEADD(hour, 1, @WindowStartUtc)
            ELSE DATEADD(day, 1, @WindowStartUtc) END;
        -- Only reservations that were granted count against the window.
        SELECT @usedRequests = COUNT(*), @usedTokens = CONVERT(bigint, ISNULL(SUM([ReservedTokens]), 0)), @usedCost = CONVERT(bigint, ISNULL(SUM([ReservedCostMicros]), 0))
        FROM [agent].[UsageReservations] WITH (UPDLOCK, HOLDLOCK)
        WHERE [Scope] = @Scope AND [LimitKey] = @LimitKey
          AND [WindowStartUtc] >= @WindowStartUtc AND [WindowStartUtc] < @windowEnd
          AND [Status] IN (N''reserved'', N''settled'');

        IF @usedRequests >= @maxRequests
            SET @reason = N''REQUEST_LIMIT'';
        ELSE IF @usedTokens + @tokens > @maxTokens
            SET @reason = N''TOKEN_LIMIT'';
        ELSE IF @maxCostMicros IS NOT NULL AND @usedCost + @cost > @maxCostMicros
            SET @reason = N''COST_LIMIT'';
        ELSE
            SET @allowed = 1;
    END;

    -- Every attempt is recorded; a refused attempt reserves nothing.
    INSERT INTO [agent].[UsageReservations]
        ([RouteId], [Scope], [LimitKey], [WindowStartUtc], [EstimatedPromptTokens], [EstimatedCompletionTokens],
         [ReservedTokens], [ReservedCostMicros], [InputRateMicrosPerMillion], [OutputRateMicrosPerMillion], [Allowed], [Reason], [Status])
    VALUES (@RouteId, @Scope, @LimitKey, @WindowStartUtc, @EstimatedPromptTokens, @EstimatedCompletionTokens,
            CASE WHEN @allowed = 1 THEN @tokens ELSE 0 END, CASE WHEN @allowed = 1 THEN @cost ELSE 0 END,
            ISNULL(@inputRate, 0), ISNULL(@outputRate, 0), @allowed, @reason, CASE WHEN @allowed = 1 THEN N''reserved'' ELSE N''refused'' END);

    -- Remaining values are NULL when nothing was granted, so a refusal is never reported as headroom.
    SELECT @allowed AS [Allowed], @reason AS [Reason],
           CASE WHEN @allowed = 1 THEN @tokens ELSE 0 END AS [ReservedTokens],
           CASE WHEN @allowed = 1 THEN @cost ELSE 0 END AS [ReservedCostMicros],
           CASE WHEN @allowed = 1 THEN @maxRequests - @usedRequests - 1 END AS [RemainingRequests],
           CASE WHEN @allowed = 1 THEN @maxTokens - @usedTokens - @tokens END AS [RemainingTokens];
    COMMIT TRANSACTION;
END');
IF OBJECT_ID(N'agent.SettleUsage', N'P') IS NULL
EXEC(N'CREATE PROCEDURE [agent].[SettleUsage]
    @RouteId nvarchar(256), @PromptTokens bigint, @CompletionTokens bigint, @TotalTokens bigint, @Status nvarchar(16),
    @Settled bit = 0 OUTPUT, @RefundMicros bigint = 0 OUTPUT
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    BEGIN TRANSACTION;
    DECLARE @id bigint, @reservedCost bigint, @inputRate bigint, @outputRate bigint;
    SELECT TOP (1) @id = [ReservationId], @reservedCost = [ReservedCostMicros],
           @inputRate = [InputRateMicrosPerMillion], @outputRate = [OutputRateMicrosPerMillion]
    FROM [agent].[UsageReservations] WITH (UPDLOCK, ROWLOCK)
    WHERE [RouteId] = @RouteId AND [Status] = N''reserved''
    ORDER BY [CreatedUtc] DESC, [ReservationId] DESC;
    IF @id IS NOT NULL
    BEGIN
        DECLARE @actual bigint = (@PromptTokens * @inputRate + 999999) / 1000000 + (@CompletionTokens * @outputRate + 999999) / 1000000;
        IF @actual < @reservedCost
            SET @RefundMicros = @reservedCost - @actual;
        UPDATE [agent].[UsageReservations]
        SET [Status] = N''settled'', [ActualPromptTokens] = @PromptTokens, [ActualCompletionTokens] = @CompletionTokens,
            [ActualTotalTokens] = @TotalTokens, [ActualCostMicros] = @actual, [RouteStatus] = @Status, [SettledUtc] = SYSUTCDATETIME()
        WHERE [ReservationId] = @id;
        SET @Settled = 1;
    END;
    COMMIT TRANSACTION;
END');
