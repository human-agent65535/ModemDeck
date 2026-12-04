import assert from 'node:assert/strict'
import test from 'node:test'
import { gateway } from '../src/api/client.ts'
import enUS from '../src/i18n/locales/en-US.ts'
import { ensureSession, sessionState, setup } from '../src/state/session.ts'

function jsonResponse(status, body) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { 'Content-Type': 'application/json' }
  })
}

function setupStatus() {
  return jsonResponse(200, {
    authenticated: false,
    setup_required: true,
    setup_code_required: true,
    ios_pairing_enabled: false,
    language: 'auto'
  })
}

test('the session contract requires setup_code_required', async () => {
  const originalFetch = globalThis.fetch
  globalThis.fetch = async () =>
    jsonResponse(200, {
      authenticated: false,
      setup_required: true,
      ios_pairing_enabled: false,
      language: 'auto'
    })
  try {
    await assert.rejects(gateway.getSession(), error => error?.code === 'invalid_response')
  } finally {
    globalThis.fetch = originalFetch
  }
})

test('Quick Start sends the setup code and keeps asking for it after a refusal', async () => {
  const originalFetch = globalThis.fetch
  const setupBodies = []
  const refusals = [
    jsonResponse(403, {
      code: 'setup_code_invalid',
      message: 'Administrator setup code is incorrect',
      field: 'setup_code'
    }),
    jsonResponse(503, {
      code: 'setup_code_not_configured',
      message: 'Administrator setup code is not configured'
    })
  ]
  globalThis.fetch = async (path, init = {}) => {
    const method = (init.method || 'GET').toUpperCase()
    if (method === 'GET' && String(path).endsWith('/session')) return setupStatus()
    if (method === 'POST' && String(path).endsWith('/setup')) {
      setupBodies.push(JSON.parse(init.body))
      return refusals.shift()
    }
    throw new Error(`unexpected request ${method} ${path}`)
  }

  try {
    assert.equal(await ensureSession(), false)
    assert.equal(sessionState.setupRequired, true)
    assert.equal(sessionState.setupCodeRequired, true)

    await assert.rejects(
      setup('owner', 'a secure initial password', 'wrong-code-0123456789'),
      error => error?.status === 403 && error?.code === 'setup_code_invalid'
    )
    assert.deepEqual(setupBodies[0], {
      username: 'owner',
      password: 'a secure initial password',
      setup_code: 'wrong-code-0123456789'
    })
    assert.equal(sessionState.status, 'anonymous')
    assert.equal(sessionState.setupRequired, true)
    assert.equal(sessionState.setupCodeRequired, true)
    assert.equal(sessionState.error, enUS.errors.setup_code_invalid)

    await assert.rejects(
      setup('owner', 'a secure initial password', 'quick-start-setup-code-0123'),
      error => error?.status === 503 && error?.code === 'setup_code_not_configured'
    )
    assert.equal(sessionState.setupCodeRequired, true)
    assert.equal(sessionState.error, enUS.errors.setup_code_not_configured)
  } finally {
    globalThis.fetch = originalFetch
  }
})
