// Tool catalog for the toolbox-persistence facade.
// Each tool wraps one store.mjs method; the store does its own validation.
const CONTEXT_CATEGORIES = ['fact', 'decision', 'task-context', 'environment-resource', 'note', 'reference'];
const TASK_STATUSES = ['pending', 'in_progress', 'blocked', 'completed', 'failed', 'cancelled'];
const APPROVAL_DECISIONS = ['requested', 'approved', 'rejected'];

const scopeProp = { type: 'string', description: 'Storage scope; defaults to the facade scope.' };

export const TOOLS = [
  {
    name: 'put_context',
    description: 'Store or update a keyed context-memory item (text).',
    inputSchema: {
      type: 'object',
      properties: {
        scope: scopeProp,
        key: { type: 'string', description: 'Identifier, e.g. project/root' },
        category: { type: 'string', enum: CONTEXT_CATEGORIES },
        content: { type: 'string', maxLength: 8000 },
        metadata: { type: 'object' },
      },
      required: ['key', 'content'],
    },
    run: (store, args, ctx) => store.putContext({ ...args, scope: args.scope ?? ctx.defaultScope }),
  },
  {
    name: 'search_context',
    description: 'Text search over stored context items.',
    inputSchema: {
      type: 'object',
      properties: {
        scope: scopeProp,
        query: { type: 'string', maxLength: 200 },
        category: { type: 'string', enum: CONTEXT_CATEGORIES },
        limit: { type: 'integer', minimum: 1, maximum: 50, default: 20 },
      },
      required: ['query'],
    },
    run: (store, args, ctx) => store.searchContext({ ...args, scope: args.scope ?? ctx.defaultScope }),
  },
  {
    name: 'get_context',
    description: 'Fetch one context item by key.',
    inputSchema: {
      type: 'object',
      properties: { scope: scopeProp, key: { type: 'string' } },
      required: ['key'],
    },
    run: (store, args, ctx) => store.getContext({ ...args, scope: args.scope ?? ctx.defaultScope }),
  },
  {
    name: 'delete_context',
    description: 'Delete one context item by key.',
    inputSchema: {
      type: 'object',
      properties: { scope: scopeProp, key: { type: 'string' } },
      required: ['key'],
    },
    run: (store, args, ctx) => store.deleteContext({ ...args, scope: args.scope ?? ctx.defaultScope }),
  },
  {
    name: 'put_context_embedding',
    description: 'Attach a 1024-dimension embedding vector to a context key (shorter vectors are zero-padded).',
    inputSchema: {
      type: 'object',
      properties: {
        scope: scopeProp,
        key: { type: 'string' },
        model: { type: 'string', description: 'Embedding model identifier' },
        embedding: { type: 'array', items: { type: 'number' } },
      },
      required: ['key', 'model', 'embedding'],
    },
    run: (store, args, ctx) => store.putContextEmbedding({ ...args, scope: args.scope ?? ctx.defaultScope }),
  },
  {
    name: 'search_context_by_vector',
    description: 'Exact cosine-similarity search over stored embeddings; returns rows ranked by a similarity score in -1..1.',
    inputSchema: {
      type: 'object',
      properties: {
        scope: scopeProp,
        model: { type: 'string' },
        embedding: { type: 'array', items: { type: 'number' } },
        limit: { type: 'integer', minimum: 1, maximum: 50, default: 10 },
      },
      required: ['embedding'],
    },
    run: (store, args, ctx) => store.searchContextByVector({ ...args, scope: args.scope ?? ctx.defaultScope }),
  },
  {
    name: 'start_task',
    description: 'Create a work task in the task ledger.',
    inputSchema: {
      type: 'object',
      properties: {
        taskKey: { type: 'string' },
        title: { type: 'string', maxLength: 500 },
        metadata: { type: 'object' },
      },
      required: ['taskKey'],
    },
    run: (store, args) => store.startTask(args),
  },
  {
    name: 'checkpoint_task',
    description: 'Append a checkpoint to a task with status and summary.',
    inputSchema: {
      type: 'object',
      properties: {
        taskKey: { type: 'string' },
        checkpointKey: { type: 'string' },
        status: { type: 'string', enum: TASK_STATUSES },
        summary: { type: 'string', maxLength: 2000 },
        metadata: { type: 'object' },
      },
      required: ['taskKey', 'checkpointKey'],
    },
    run: (store, args) => store.checkpointTask(args),
  },
  {
    name: 'record_approval',
    description: 'Record an approval request/decision in the tamper-evident approval ledger.',
    inputSchema: {
      type: 'object',
      properties: {
        approvalId: { type: 'string' },
        taskKey: { type: 'string' },
        tool: { type: 'string', description: 'Tool name the approval covers' },
        decision: { type: 'string', enum: APPROVAL_DECISIONS },
        requestedUtc: { type: 'string', description: 'UTC ISO timestamp' },
        decidedUtc: { type: 'string' },
        decider: { type: 'string' },
        reason: { type: 'string', maxLength: 1000 },
        metadata: { type: 'object' },
      },
      required: ['approvalId', 'tool', 'decision', 'requestedUtc'],
    },
    run: (store, args) => store.recordApproval(args),
  },
  {
    name: 'verify_ledger',
    description: 'Recompute both ledger hash chains and report whether every entry still verifies.',
    inputSchema: {
      type: 'object',
      properties: {},
    },
    run: (store) => store.verifyLedger(),
  },
  {
    name: 'enqueue_outbox',
    description: 'Enqueue an event for at-least-once delivery.',
    inputSchema: {
      type: 'object',
      properties: {
        eventKey: { type: 'string' },
        eventType: { type: 'string' },
        payload: { type: 'object' },
        availableUtc: { type: 'string' },
      },
      required: ['eventKey', 'eventType', 'payload'],
    },
    run: (store, args) => store.enqueueOutbox(args),
  },
  {
    name: 'claim_outbox',
    description: 'Lease a batch of pending outbox events.',
    inputSchema: {
      type: 'object',
      properties: {
        owner: { type: 'string', description: 'Lease owner identifier' },
        batchSize: { type: 'integer', minimum: 1, maximum: 100, default: 20 },
      },
      required: ['owner'],
    },
    run: (store, args) => store.claimOutbox(args),
  },
  {
    name: 'complete_outbox',
    description: 'Mark a claimed outbox event delivered.',
    inputSchema: {
      type: 'object',
      properties: { eventId: { type: 'integer' }, owner: { type: 'string' } },
      required: ['eventId', 'owner'],
    },
    run: (store, args) => store.completeOutbox(args),
  },
  {
    name: 'fail_outbox',
    description: 'Return a claimed outbox event for retry, or dead-letter it.',
    inputSchema: {
      type: 'object',
      properties: {
        eventId: { type: 'integer' },
        owner: { type: 'string' },
        errorCode: { type: 'string' },
        deadLetter: { type: 'boolean', default: false },
      },
      required: ['eventId', 'owner'],
    },
    run: (store, args) => store.failOutbox(args),
  },
  {
    name: 'facade_status',
    description: 'Store readiness, applied migrations, scope and transport state.',
    inputSchema: { type: 'object', properties: {} },
    run: (store) => store.status(),
  },
];

export const TOOL_MAP = Object.fromEntries(TOOLS.map((t) => [t.name, t]));