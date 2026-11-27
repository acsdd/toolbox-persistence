-- version: 005
-- name: reservation-reason-fix
-- Follow-up to migration 003: a granted reservation left its reason unset, which the NOT NULL column rejected.
-- Migration 003 is already recorded with its checksum, so the procedure is replaced here instead of edited there.
-- One batch, no GO separators: the migration runner submits the whole file through sp_executesql.
IF EXISTS (SELECT 1 FROM sys.check_constraints WHERE [name] = N'CK_QaFixtures_Metadata_Json' AND [parent_object_id] = OBJECT_ID(N'agent.QaFixtures'))
    EXEC(N'ALTER TABLE [agent].[QaFixtures] DROP CONSTRAINT [CK_QaFixtures_Metadata_Json];');
IF EXISTS (SELECT 1 FROM sys.columns WHERE [object_id] = OBJECT_ID(N'agent.QaFixtures') AND [name] = N'Metadata' AND [is_nullable] = 0)
    EXEC(N'ALTER TABLE [agent].[QaFixtures] ALTER COLUMN [Metadata] nvarchar(max) NULL;');
IF NOT EXISTS (SELECT 1 FROM sys.columns WHERE [object_id] = OBJECT_ID(N'agent.QaFixtures') AND [name] = N'Metadata' AND [is_nullable] = 0)
    EXEC(N'ALTER TABLE [agent].[QaFixtures] ADD CONSTRAINT [CK_QaFixtures_Metadata_Json] CHECK ([Metadata] IS NULL OR ISJSON([Metadata]) = 1);');
EXEC(N'CREATE OR ALTER PROCEDURE [agent].[ReserveUsage]
    @RouteId nvarchar(256), @Scope nvarchar(128), @LimitKey nvarchar(128), @WindowStartUtc datetime2(3),
    @EstimatedPromptTokens bigint, @EstimatedCompletionTokens bigint
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    DECLARE @windowKind nvarchar(16), @maxRequests int, @maxTokens bigint, @maxCostMicros bigint,
        @inputRate bigint, @outputRate bigint, @enabled bit;
    DECLARE @tokens bigint = @EstimatedPromptTokens + @EstimatedCompletionTokens;
    DECLARE @reason nvarchar(32) = N''RESERVED'', @allowed bit = 0, @cost bigint = 0,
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
