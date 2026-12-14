const SAFE_ERROR_CODE = /^[A-Z][A-Z0-9_]{0,63}$/

export function createOutboxDispatcher({
  store,
  handler,
  owner,
  intervalMs = 2_000,
  batchSize = 20,
  maxAttempts = 8,
  logger = console
}) {
  if (!store || typeof handler !== 'function') throw new Error('Outbox dispatcher requires a store and handler')
  if (!Number.isInteger(intervalMs) || intervalMs < 10) throw new Error('Outbox interval must be at least 10 ms')
  if (!Number.isInteger(batchSize) || batchSize < 1 || batchSize > 100) throw new Error('Outbox batch size is invalid')
  if (!Number.isInteger(maxAttempts) || maxAttempts < 1 || maxAttempts > 100) throw new Error('Outbox max attempts is invalid')
  const worker = String(owner ?? 'toolbox-worker').replace(/[^A-Za-z0-9_.:-]/g, '').slice(0, 128) || 'toolbox-worker'
  let started = false
  let running = false
  let current = null
  let timer = null

  async function tick() {
    if (running || !started) return
    running = true
    const work = (async () => {
      let events
      try {
        events = await store.claimOutbox({ owner: worker, batchSize })
      } catch (error) {
        logger.warn?.(JSON.stringify({ event: 'outbox_claim_failed', code: safeCode(error) }))
        return
      }
      for (const event of Array.isArray(events) ? events : []) {
        if (!started) return
        // The psql adapter hands every column over as lowercase text: coerce the id (and
        // attempts at use sites) into numbers so validation and the complete/fail calls
        // receive typed values.
        const eventId = Number(event?.eventid)
        if (!event || !Number.isSafeInteger(eventId) || eventId < 1 || typeof event.eventtype !== 'string') {
          logger.warn?.(JSON.stringify({ event: 'outbox_invalid_event' }))
          continue
        }
        try {
          await handler(event)
          await store.completeOutbox({ eventId, owner: worker })
        } catch (error) {
          const code = safeCode(error, 'OUTBOX_HANDLER_FAILED')
          const deadLetter = Number(event.attempts) >= maxAttempts
          try {
            await store.failOutbox({ eventId, owner: worker, errorCode: code, deadLetter })
          } catch (failure) {
            logger.warn?.(JSON.stringify({ event: 'outbox_retry_failed', code: safeCode(failure) }))
          }
        }
      }
    })()
    current = work
    try { await work } finally { running = false; current = null }
  }

  return {
    start() {
      if (started) return
      started = true
      timer = setInterval(() => { void tick() }, intervalMs)
      timer.unref?.()
      void tick()
    },
    tick,
    async close() {
      started = false
      if (timer) clearInterval(timer)
      timer = null
      if (current) await current
    },
    status: () => ({ started, running, owner: worker, batchSize, maxAttempts })
  }
}

function safeCode(error, fallback = 'OUTBOX_ERROR') {
  return typeof error?.code === 'string' && SAFE_ERROR_CODE.test(error.code) ? error.code : fallback
}
