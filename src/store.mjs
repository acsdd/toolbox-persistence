import { createPostgresSqlAdapter } from './postgres-adapter.mjs'
import { runMigrations } from './migrations.mjs'
import { safeMetadata, safeSummary, assertSafeText, stableStringify, hashText } from './safe-json.mjs'

const IDENTIFIER = /^[A-Za-z0-9_.:@/-]{1,256}$/
const ERROR_CODE = /^[A-Z][A-Z0-9_]{0,63}$/

function text(value, label, maxLength = 256, options = {}) {
  if (typeof value !== 'string') throw new TypeError(`${label} must be a string`)
  const result = options.trim === false ? value : value.trim()
  if (!result && !options.allowEmpty) throw new Error(`${label} must not be empty`)
  if (result.length > maxLength) throw new Error(`${label} exceeds ${maxLength} characters`)
  return result
}

function identifier(value, label) {
  const result = text(value, label, 256)
  if (!IDENTIFIER.test(result)) throw new Error(`${label} contains invalid characters`)
  return result
}

function enumeration(value, label, allowed) {
  const result = text(value, label, 32)
  if (!allowed.includes(result)) throw new Error(`${label} is invalid`)
  return result
}

function integer(value, label, min = 0, max = Number.MAX_SAFE_INTEGER) {
  const result = Number(value)
  if (!Number.isSafeInteger(result) || result < min || result > max) throw new Error(`${label} is invalid`)
  return result
}

function utc(value, label) {
  const result = typeof value === 'string' ? value : value instanceof Date ? value.toISOString() : ''
  if (!result || !Number.isFinite(Date.parse(result))) throw new Error(`${label} must be a valid UTC timestamp`)
  return new Date(result).toISOString()
}

function digest(value, label, { optional = false } = {}) {
  if (value === undefined && optional) return null
  if (typeof value !== 'string' || !/^[a-f0-9]{64}$/.test(value)) throw new Error(`${label} must be a SHA-256 digest`)
  return value
}

function errorCodeText(value) {
  const code = text(value, 'error code', 64)
  if (!ERROR_CODE.test(code)) throw new Error('Error code is invalid')
  return code
}

function metadataJson(value) {
  return value === undefined ? null : JSON.stringify(safeMetadata(value))
}

const EMBEDDING_DIMENSIONS = 1024
const CONTEXT_CATEGORIES = ['fact', 'decision', 'task-context', 'environment-resource', 'note', 'reference']
const EXECUTION_SOURCES = ['mcp', 'router', 'desktop']
const EXECUTION_STATUSES = ['ok', 'error', 'denied', 'cancelled']
const SETTLEMENT_STATUSES = ['ok', 'error', 'cancelled']
const ROUTE_STATUSES = ['ok', 'error', 'cancelled', 'rate_limited', 'budget_exceeded']

function errorCode(error) {
  return typeof error?.code === 'string' && ERROR_CODE.test(error.code) ? error.code : 'PERSISTENCE_ERROR'
}

// psql CSV mode renders booleans as 't'/'f' and every value as text, so boolean columns are
// compared through this helper instead of === true.
function booleanFlag(value) {
  return value === true || value === 't' || value === 'true'
}

function idValue(value) {
  if (value === null || value === undefined || value === '') return null
  const number = Number(value)
  return Number.isSafeInteger(number) ? number : null
}

function embeddingVector(value) {
  if (!Array.isArray(value) || value.length === 0 || value.length > EMBEDDING_DIMENSIONS
      || !value.every((item) => typeof item === 'number' && Number.isFinite(item))) {
    throw new Error(`Embedding must be an array of 1 to ${EMBEDDING_DIMENSIONS} finite numbers`)
  }
  return value
}

function padEmbedding(values) {
  return values.length === EMBEDDING_DIMENSIONS ? values : [...values, ...new Array(EMBEDDING_DIMENSIONS - values.length).fill(0)]
}

export function createPersistence(options = {}) {
  const adapter = options.adapter ?? createPostgresSqlAdapter(options.sql ?? {})
  const app = identifier(options.app ?? 'toolbox', 'application')
  const version = text(options.version ?? '0.0.0', 'application version', 64)
  const defaultScope = identifier(options.scope ?? 'local/toolbox', 'scope')
  const migrate = options.migrate !== false
  const logger = options.logger ?? console
  let initialized = false
  let closed = false
  let lastErrorCode = null
  let migrationVersions = []

  function requireReady() {
    if (closed) throw new Error('Persistence is closed')
    if (!initialized) throw new Error('Persistence is not initialized')
  }

  // Every call reports its outcome as { ok, result, errorCode } so a best-effort
  // caller learns why it failed without reading shared state: a concurrent
  // successful call must not be able to clear the code of a failing one.
  async function invoke(name, parameters, { bestEffort = false } = {}) {
    requireReady()
    try {
      const result = await adapter.call(name, parameters)
      lastErrorCode = null
      return { ok: true, result }
    } catch (error) {
      const code = errorCode(error)
      lastErrorCode = code
      if (bestEffort) {
        logger.warn?.(JSON.stringify({ event: 'persistence_degraded', code, operation: name }))
        return { ok: false, result: null, errorCode: code }
      }
      throw error
    }
  }

  function scope(value) {
    return identifier(value ?? defaultScope, 'scope')
  }

  return {
    adapter,
    async init() {
      if (closed) throw new Error('Persistence is closed')
      if (initialized) return
      await adapter.init()
      if (migrate) migrationVersions = (await runMigrations(adapter, { appliedBy: `${app}/${version}` })).map((entry) => entry.version)
      initialized = true
    },

    async putContext({ scope: itemScope, key, category = 'fact', content, metadata } = {}) {
      const { result } = await invoke('agent.UpsertContext', {
        Scope: scope(itemScope),
        ItemKey: identifier(key, 'context key'),
        Category: enumeration(category, 'context category', CONTEXT_CATEGORIES),
        Content: assertSafeText(content, 'context content', { maxLength: 8_000 }),
        Metadata: metadataJson(metadata)
      })
      return { created: booleanFlag(result.output?.created) }
    },

    async searchContext({ scope: itemScope, query, category, limit = 20 } = {}) {
      const { result } = await invoke('agent.SearchContext', {
        Scope: scope(itemScope),
        Query: text(query, 'search query', 200),
        Category: category ? enumeration(category, 'context category', CONTEXT_CATEGORIES) : null,
        Limit: integer(limit, 'result limit', 1, 50)
      })
      return result.resultSets?.[0] ?? []
    },

    async getContext({ scope: itemScope, key } = {}) {
      const { result } = await invoke('agent.GetContext', {
        Scope: scope(itemScope),
        ItemKey: identifier(key, 'context key')
      })
      return result.resultSets?.[0]?.[0] ?? null
    },

    async deleteContext({ scope: itemScope, key } = {}) {
      const { result } = await invoke('agent.DeleteContext', {
        Scope: scope(itemScope),
        ItemKey: identifier(key, 'context key')
      })
      return { deleted: booleanFlag(result.output?.deleted) }
    },

    async recordToolExecution({
      executionId, tool, source = 'mcp', status = 'ok', startedUtc, durationMs = 0,
      resultBytes = 0, argumentsSha256, errorCode: toolErrorCode, metadata
    } = {}) {
      const outcome = await invoke('agent.RecordToolExecution', {
        ExecutionId: identifier(executionId, 'execution id'),
        Scope: scope(),
        ToolName: identifier(tool, 'tool name'),
        Source: enumeration(source, 'execution source', EXECUTION_SOURCES),
        Status: enumeration(status, 'execution status', EXECUTION_STATUSES),
        StartedUtc: utc(startedUtc, 'start time'),
        DurationMs: integer(durationMs, 'duration', 0, 86_400_000),
        ResultBytes: integer(resultBytes, 'result bytes', 0, 1_000_000_000),
        ArgumentsSha256: digest(argumentsSha256, 'arguments digest', { optional: true }),
        ErrorCode: toolErrorCode ? errorCodeText(toolErrorCode) : null,
        Metadata: metadataJson(metadata)
      }, { bestEffort: true })
      if (!outcome.ok) return { persisted: false, errorCode: outcome.errorCode }
      const row = outcome.result.resultSets?.[0]?.[0]
      // agent.recordtoolexecution returns TEXT; a scalar function's result column is named after the function.
      return { executionId: row?.recordtoolexecution ?? executionId, persisted: true }
    },

    async configureUsagePolicy({
      limitKey, window = 'day', maxRequests = 120, maxTokens = 1_000_000, maxCostMicros,
      inputCostMicrosPerMillion = 0, outputCostMicrosPerMillion = 0, enabled = true, metadata
    } = {}) {
      await invoke('agent.ConfigureUsagePolicy', {
        Scope: scope(),
        LimitKey: identifier(limitKey, 'limit key'),
        WindowKind: enumeration(window, 'usage window', ['minute', 'hour', 'day']),
        MaxRequests: integer(maxRequests, 'request limit', 1, 1_000_000),
        MaxTokens: integer(maxTokens, 'token limit', 1, 1_000_000_000),
        MaxCostMicros: maxCostMicros === undefined || maxCostMicros === null ? null : integer(maxCostMicros, 'cost limit', 1, 1_000_000_000_000),
        InputCostMicrosPerMillion: integer(inputCostMicrosPerMillion, 'input rate', 0, 1_000_000_000),
        OutputCostMicrosPerMillion: integer(outputCostMicrosPerMillion, 'output rate', 0, 1_000_000_000),
        Enabled: Boolean(enabled),
        Metadata: metadataJson(metadata)
      })
      return { limitKey, configured: true }
    },

    async reserveUsage({ routeId, limitKey, windowStartUtc, estimatedPromptTokens = 0, estimatedCompletionTokens = 0 } = {}) {
      const { result } = await invoke('agent.ReserveUsage', {
        RouteId: identifier(routeId, 'route id'),
        Scope: scope(),
        LimitKey: identifier(limitKey, 'limit key'),
        WindowStartUtc: utc(windowStartUtc, 'window start'),
        EstimatedPromptTokens: integer(estimatedPromptTokens, 'estimated prompt tokens', 0, 100_000_000),
        EstimatedCompletionTokens: integer(estimatedCompletionTokens, 'estimated completion tokens', 0, 100_000_000)
      })
      const row = result.resultSets?.[0]?.[0] ?? {}
      return {
        allowed: booleanFlag(row.allowed),
        reason: row.reason ?? 'RESERVED',
        reservedTokens: integer(row.reservedtokens ?? 0, 'reserved tokens', 0, 200_000_000),
        reservedCostMicros: integer(row.reservedcostmicros ?? 0, 'reserved cost', 0, 1_000_000_000_000),
        remainingRequests: row.remainingrequests === null || row.remainingrequests === undefined ? null : integer(row.remainingrequests, 'remaining requests', 0, 1_000_000),
        remainingTokens: row.remainingtokens === null || row.remainingtokens === undefined ? null : integer(row.remainingtokens, 'remaining tokens', 0, 1_000_000_000)
      }
    },

    async settleUsage({ routeId, promptTokens = 0, completionTokens = 0, totalTokens, status = 'ok' } = {}) {
      const prompt = integer(promptTokens, 'prompt tokens', 0, 100_000_000)
      const completion = integer(completionTokens, 'completion tokens', 0, 100_000_000)
      const outcome = await invoke('agent.SettleUsage', {
        RouteId: identifier(routeId, 'route id'),
        PromptTokens: prompt,
        CompletionTokens: completion,
        TotalTokens: integer(totalTokens ?? prompt + completion, 'total tokens', 0, 200_000_000),
        Status: enumeration(status, 'route status', SETTLEMENT_STATUSES)
      }, { bestEffort: true })
      if (!outcome.ok) return { settled: false, errorCode: outcome.errorCode, refundMicros: 0 }
      return {
        settled: booleanFlag(outcome.result.output?.settled),
        refundMicros: integer(outcome.result.output?.refundmicros ?? 0, 'refund', 0, 1_000_000_000_000)
      }
    },

    async recordRouteRequest({
      routeId, publicModel, upstreamModel, stream = false, status = 'ok', failureCode,
      startedUtc, durationMs = 0, promptTokens = 0, completionTokens = 0, totalTokens,
      modelRounds = 0, toolCalls = 0, approvalRequiredCount = 0, attempts = [], metadata
    } = {}) {
      const prompt = integer(promptTokens, 'prompt tokens', 0, 100_000_000)
      const completion = integer(completionTokens, 'completion tokens', 0, 100_000_000)
      if (!Array.isArray(attempts) || attempts.length > 20) throw new Error('route attempts must contain at most 20 entries')
      const safeAttempts = attempts.map((entry, index) => {
        if (!entry || typeof entry !== 'object' || Array.isArray(entry)) throw new Error('route attempt is invalid')
        return safeMetadata({
          attempt: integer(entry.attempt ?? index + 1, 'attempt number', 1, 100),
          httpStatus: entry.httpStatus === null || entry.httpStatus === undefined ? null : integer(entry.httpStatus, 'HTTP status', 100, 599),
          durationMs: integer(entry.durationMs ?? 0, 'attempt duration', 0, 86_400_000),
          failureCode: entry.failureCode ?? null
        })
      })
      const outcome = await invoke('agent.RecordRouteRequest', {
        RouteId: identifier(routeId, 'route id'),
        Scope: scope(),
        PublicModel: identifier(publicModel, 'public model'),
        UpstreamModel: identifier(upstreamModel, 'upstream model'),
        Stream: Boolean(stream),
        Status: enumeration(status, 'route status', ROUTE_STATUSES),
        FailureCode: failureCode ? text(failureCode, 'failure code', 64) : null,
        StartedUtc: utc(startedUtc, 'start time'),
        DurationMs: integer(durationMs, 'duration', 0, 86_400_000),
        PromptTokens: prompt,
        CompletionTokens: completion,
        TotalTokens: integer(totalTokens ?? prompt + completion, 'total tokens', 0, 200_000_000),
        ModelRounds: integer(modelRounds, 'model rounds', 0, 100),
        ToolCalls: integer(toolCalls, 'tool calls', 0, 1_000),
        ApprovalRequiredCount: integer(approvalRequiredCount, 'approval count', 0, 1_000),
        Attempts: JSON.stringify(safeAttempts),
        Metadata: metadataJson(metadata)
      }, { bestEffort: true })
      return outcome.ok ? { persisted: true, routeId } : { persisted: false, errorCode: outcome.errorCode }
    },

    async startTask({ taskKey, title, metadata } = {}) {
      const { result } = await invoke('agent.StartTask', {
        TaskKey: identifier(taskKey, 'task key'),
        Scope: scope(),
        Title: safeSummary(title, 500),
        Metadata: metadataJson(metadata)
      })
      return { taskKey, created: booleanFlag(result.output?.starttask) }
    },

    async checkpointTask({ taskKey, checkpointKey, status = 'in_progress', summary, metadata } = {}) {
      await invoke('agent.CheckpointTask', {
        TaskKey: identifier(taskKey, 'task key'),
        CheckpointKey: identifier(checkpointKey, 'checkpoint key'),
        Status: enumeration(status, 'task status', ['pending', 'in_progress', 'blocked', 'completed', 'failed', 'cancelled']),
        Summary: safeSummary(summary, 2_000),
        Details: metadataJson(metadata)
      })
      return { taskKey, checkpointKey }
    },

    async recordApproval({
      approvalId, taskKey, tool, decision = 'requested', requestedUtc, decidedUtc, decider, reason, metadata
    } = {}, { bestEffort = false } = {}) {
      const state = enumeration(decision, 'approval decision', ['requested', 'approved', 'denied', 'expired'])
      if (state !== 'requested' && (!decider || !decidedUtc)) throw new Error('A decided approval requires a decider and decision time')
      const outcome = await invoke('agent.RecordApproval', {
        ApprovalId: identifier(approvalId, 'approval id'),
        TaskKey: taskKey ? identifier(taskKey, 'task key') : null,
        Scope: scope(),
        ToolName: identifier(tool, 'tool name'),
        Decision: state,
        RequestedUtc: utc(requestedUtc, 'request time'),
        DecidedUtc: decidedUtc ? utc(decidedUtc, 'decision time') : null,
        Decider: decider ? identifier(decider, 'decider') : null,
        Reason: reason ? safeSummary(reason, 1_000) : null,
        Metadata: metadataJson(metadata)
      }, { bestEffort })
      if (!outcome.ok) return { approvalId, recorded: false, errorCode: outcome.errorCode }
      return { approvalId, recorded: true }
    },

    async recordContractSnapshot({
      component, contractVersion = 1, toolCount = 0, digest: contractDigest,
      status = 'valid', drift = null, metadata
    } = {}) {
      const outcome = await invoke('agent.RecordContractSnapshot', {
        Scope: scope(),
        Component: identifier(component, 'contract component'),
        ContractVersion: integer(contractVersion, 'contract version', 1, 1_000_000),
        ToolCount: integer(toolCount, 'tool count', 0, 10_000),
        Digest: digest(contractDigest, 'contract digest', { optional: status === 'unavailable' }),
        Status: enumeration(status, 'contract status', ['valid', 'unavailable', 'invalid', 'drift']),
        Drift: drift ? JSON.stringify(safeMetadata(drift)) : null,
        Metadata: metadataJson(metadata)
      }, { bestEffort: true })
      if (!outcome.ok) return { snapshotId: null, recorded: false, errorCode: outcome.errorCode }
      return {
        snapshotId: idValue(outcome.result.resultSets?.[0]?.[0]?.recordcontractsnapshot),
        recorded: true
      }
    },

    async recordAsset({ assetKey, kind, name, version, sha256, sizeBytes = 0, relativePath, metadata } = {}) {
      const path = text(relativePath ?? '', 'relative path', 512, { allowEmpty: true }).replace(/\\/g, '/')
      if (path && (path.startsWith('/') || /^[A-Za-z]:/.test(path) || path.split('/').includes('..'))) {
        throw new Error('Asset path must be a safe relative path')
      }
      await invoke('agent.RecordAsset', {
        Scope: scope(),
        AssetKey: identifier(assetKey, 'asset key'),
        Kind: enumeration(kind, 'asset kind', ['executable', 'archive', 'schema', 'migration', 'license', 'document']),
        Name: text(name, 'asset name', 256),
        Version: text(version, 'asset version', 64),
        Sha256: digest(sha256, 'asset digest'),
        SizeBytes: integer(sizeBytes, 'asset size', 0, 100_000_000_000),
        RelativePath: path || null,
        Metadata: metadataJson(metadata)
      })
      return { assetKey, recorded: true }
    },

    async putConfiguration({ configKey, category = 'runtime', value, schemaVersion = 1 } = {}) {
      if (!value || typeof value !== 'object' || Array.isArray(value)) throw new Error('Configuration value must be an object')
      const safeValue = safeMetadata(value)
      const configHash = hashText(stableStringify(safeValue))
      await invoke('agent.PutConfiguration', {
        Scope: scope(),
        ConfigKey: identifier(configKey, 'configuration key'),
        Category: enumeration(category, 'configuration category', ['runtime', 'retention', 'limit', 'policy', 'compatibility']),
        ValueJson: JSON.stringify(safeValue),
        SchemaVersion: integer(schemaVersion, 'configuration schema version', 1, 1_000),
        ConfigHash: configHash
      })
      return { configKey, configHash }
    },

    async registerQaFixture({
      fixtureKey, name, version = '1.0.0', kind, payloadSha256, expectedSha256, active = true, metadata
    } = {}) {
      const safeFixtureMetadata = safeMetadata(metadata ?? {})
      if (safeFixtureMetadata.synthetic !== true) throw new Error('QA fixtures must be explicitly marked synthetic')
      await invoke('agent.RegisterQaFixture', {
        Scope: scope(),
        FixtureKey: identifier(fixtureKey, 'fixture key'),
        Name: text(name, 'fixture name', 256),
        Version: text(version, 'fixture version', 64),
        Kind: enumeration(kind, 'fixture kind', ['router-flow', 'mcp-tool', 'sql-migration', 'compatibility']),
        PayloadSha256: digest(payloadSha256, 'fixture payload digest'),
        ExpectedSha256: digest(expectedSha256, 'fixture expectation digest'),
        Active: Boolean(active),
        Metadata: JSON.stringify(safeFixtureMetadata)
      })
      return { fixtureKey, registered: true }
    },

    async recordReleaseEvidence({
      evidenceKey, app: releaseApp = app, version: releaseVersion = version, environment,
      contractDigest, status = 'verified', testSummary, compatibility, artifactHashes, metadata
    } = {}) {
      const { result } = await invoke('agent.RecordReleaseEvidence', {
        EvidenceKey: identifier(evidenceKey, 'evidence key'),
        Scope: scope(),
        App: identifier(releaseApp, 'application'),
        Version: text(releaseVersion, 'release version', 64),
        Environment: identifier(environment, 'environment'),
        ContractDigest: digest(contractDigest, 'contract digest'),
        Status: enumeration(status, 'evidence status', ['pending', 'verified', 'failed', 'incompatible']),
        TestSummary: JSON.stringify(safeMetadata(testSummary ?? {})),
        Compatibility: JSON.stringify(safeMetadata(compatibility ?? [])),
        ArtifactHashes: JSON.stringify(safeMetadata(artifactHashes ?? {})),
        Metadata: metadataJson(metadata)
      })
      return { evidenceKey, recorded: true, evidenceId: idValue(result.resultSets?.[0]?.[0]?.recordreleaseevidence) }
    },

    async enqueueOutbox({ eventKey, eventType, payload, availableUtc } = {}) {
      if (!payload || typeof payload !== 'object' || Array.isArray(payload)) throw new Error('Outbox payload must be an object')
      const { result } = await invoke('agent.EnqueueOutbox', {
        Scope: scope(),
        EventKey: identifier(eventKey, 'event key'),
        EventType: identifier(eventType, 'event type'),
        PayloadJson: JSON.stringify(safeMetadata(payload)),
        AvailableUtc: availableUtc ? utc(availableUtc, 'available time') : null
      })
      return { eventId: idValue(result.output?.enqueueoutbox ?? result.resultSets?.[0]?.[0]?.enqueueoutbox), enqueued: true }
    },

    async claimOutbox({ owner, batchSize = 20 } = {}) {
      const { result } = await invoke('agent.ClaimOutbox', {
        Owner: identifier(owner, 'lease owner'),
        BatchSize: integer(batchSize, 'batch size', 1, 100)
      })
      return result.resultSets?.[0] ?? []
    },

    async completeOutbox({ eventId, owner } = {}) {
      await invoke('agent.CompleteOutbox', {
        EventId: integer(eventId, 'event id', 1),
        Owner: identifier(owner, 'lease owner')
      })
      return { eventId, completed: true }
    },

    async failOutbox({ eventId, owner, errorCode: failureCode = 'OUTBOX_HANDLER_FAILED', deadLetter = false } = {}) {
      await invoke('agent.FailOutbox', {
        EventId: integer(eventId, 'event id', 1),
        Owner: identifier(owner, 'lease owner'),
        ErrorCode: errorCodeText(failureCode),
        DeadLetter: Boolean(deadLetter)
      })
      return { eventId, failed: true, deadLetter: Boolean(deadLetter) }
    },

    // Stored vectors always have EMBEDDING_DIMENSIONS elements. Shorter input is padded with zeros,
    // which leaves cosine similarity unchanged, so any model with fewer dimensions can be stored.
    async putContextEmbedding({ scope: itemScope, key, model, embedding } = {}) {
      const values = embeddingVector(embedding)
      await invoke('agent.PutContextEmbedding', {
        Scope: scope(itemScope),
        ItemKey: identifier(key, 'context key'),
        Model: identifier(model, 'embedding model'),
        EmbeddingJson: JSON.stringify(padEmbedding(values)),
        Dimensions: values.length
      })
      return { key, model, dimensions: values.length, recorded: true }
    },

    async searchContextByVector({ scope: itemScope, model, embedding, limit = 10 } = {}) {
      const values = embeddingVector(embedding)
      const { result } = await invoke('agent.SearchContextByVector', {
        Scope: scope(itemScope),
        Model: model ? identifier(model, 'embedding model') : null,
        EmbeddingJson: JSON.stringify(padEmbedding(values)),
        Limit: integer(limit, 'result limit', 1, 50)
      })
      // Parameters are positional against searchcontextbyvector(scope, model, embeddingjson,
      // limit_count): the SQL Server RPC was name-bound, the psql call path is not.
      return (result.resultSets?.[0] ?? []).map((row) => ({
        ...row,
        similarity: row.similarity === null || row.similarity === undefined ? null : Number(row.similarity)
      }))
    },

    async getUsageReport({ limitKey } = {}) {
      const { result } = await invoke('agent.GetUsageReport', { LimitKey: limitKey ? identifier(limitKey, 'limit key') : null })
      return result.resultSets?.[0] ?? []
    },

    // A retention of 0 removes every finished row regardless of age; it is meant for tests only.
    async runMaintenance({ usageRetentionDays = 90, telemetryRetentionDays = 180, outboxRetentionDays = 30 } = {}) {
      const { result } = await invoke('agent.RunMaintenance', {
        UsageRetentionDays: integer(usageRetentionDays, 'usage retention days', 0, 3650),
        TelemetryRetentionDays: integer(telemetryRetentionDays, 'telemetry retention days', 0, 3650),
        OutboxRetentionDays: integer(outboxRetentionDays, 'outbox retention days', 0, 3650)
      })
      return { purgedRows: integer(result.output?.runmaintenance ?? 0, 'purged rows') }
    },

    // Recomputes both ledger chains at read time and reports the first entry id whose stored digest
    // no longer matches (null when the table verifies). Best effort is deliberately NOT used: a
    // verification call that silently degrades would look exactly like a clean ledger.
    async verifyLedger() {
      const tables = []
      for (const table of ['approvalledger', 'releaseevidenceledger']) {
        const { result } = await invoke('agent.VerifyLedger', { TableName: table })
        const row = result.resultSets?.[0]?.[0] ?? {}
        tables.push({
          tablename: row.tablename ?? table,
          rowcount: Number(row.rowcount ?? 0),
          brokenat: row.brokenat === null || row.brokenat === undefined ? null : Number(row.brokenat),
          verified: row.verified === true
        })
      }
      return { tables, ok: tables.every((entry) => entry.verified) }
    },

    status() {
      return {
        ready: initialized && !closed,
        app,
        version,
        scope: defaultScope,
        migrations: [...migrationVersions],
        lastErrorCode,
        transport: adapter.status?.() ?? { available: initialized && !closed }
      }
    },

    async close() {
      if (closed) return
      closed = true
      await adapter.close()
    }
  }
}
