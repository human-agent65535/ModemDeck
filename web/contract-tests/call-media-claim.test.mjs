import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import test from 'node:test'
import vm from 'node:vm'
import ts from 'typescript'
import {
  CALL_MEDIA_TAB_LOCK_PREFIX,
  createCallMediaClaims
} from '../src/state/callMediaClaim.ts'

const MEDIA_LOCK = 'modemdeck-call-media'
const tick = () => new Promise(resolve => setTimeout(resolve, 0))

// Web Locks shared by the tabs of one browser. `close` drops whatever a tab
// held, as the browser does when the tab closes or crashes.
function browserLocks() {
  const queues = new Map()
  const held = new Map()
  const queue = name => {
    if (!queues.has(name)) queues.set(name, [])
    return queues.get(name)
  }
  function pump(name) {
    if (held.has(name)) return
    queue(name).shift()?.grant()
  }
  return {
    isHeld: name => held.has(name),
    close(name) {
      held.delete(name)
      pump(name)
    },
    request(name, options, callback) {
      if (typeof options === 'function') [options, callback] = [{}, options]
      return new Promise((resolve, reject) => {
        const entry = {
          grant() {
            const token = {}
            held.set(name, token)
            Promise.resolve()
              .then(() => callback({ name }))
              .then(resolve, reject)
              .finally(() => {
                if (held.get(name) !== token) return
                held.delete(name)
                pump(name)
              })
          }
        }
        if (options.ifAvailable && (held.has(name) || queue(name).length > 0)) {
          Promise.resolve().then(() => callback(null)).then(resolve, reject)
          return
        }
        options.signal?.addEventListener('abort', () => {
          const index = queue(name).indexOf(entry)
          if (index < 0) return
          queue(name).splice(index, 1)
          reject(new DOMException('Aborted', 'AbortError'))
        })
        queue(name).push(entry)
        pump(name)
      })
    }
  }
}

function broadcastHub() {
  const members = new Set()
  return {
    join() {
      const member = {
        onmessage: null,
        close() { members.delete(member) },
        postMessage(data) {
          for (const other of members) {
            if (other !== member) setTimeout(() => other.onmessage?.({ data }), 0)
          }
        }
      }
      members.add(member)
      return member
    }
  }
}

function tab(tabID, locks, hub, onClaimedElsewhere = () => undefined) {
  return createCallMediaClaims({ tabID, locks, channel: hub.join(), onClaimedElsewhere })
}

// Runs the real ownAndConnect of one tab against the shared locks and its claims.
function mediaTab(claims, locks, callID) {
  const source = readFileSync(new URL('../src/state/callMedia.ts', import.meta.url), 'utf8')
  const ast = ts.createSourceFile('callMedia.ts', source, ts.ScriptTarget.Latest, true)
  const code = ast.statements
    .filter(statement => ts.isFunctionDeclaration(statement) &&
      ['isCurrent', 'ownAndConnect'].includes(statement.name?.text))
    .map(statement => statement.getText(ast))
    .join('\n')
  const held = []
  let release
  const context = vm.createContext({
    generation: 1,
    currentCallID: callID,
    mediaLockAbort: undefined,
    callMediaState: { status: 'requesting' },
    navigator: { locks },
    MEDIA_LOCK,
    callMediaClaims: () => claims,
    holdMedia: id => {
      held.push(id)
      context.callMediaState.status = 'active'
      return new Promise(resolve => { release = resolve })
    },
    failConnection: (_id, _token, error) => { throw error },
    LocalizedError: Error,
    translate: key => key
  })
  vm.runInContext(
    ts.transpileModule(code, { compilerOptions: { target: ts.ScriptTarget.ES2022 } }).outputText,
    context
  )
  const controller = new AbortController()
  context.mediaLockAbort = controller
  return {
    held,
    get status() { return context.callMediaState.status },
    start: () => context.ownAndConnect(callID, 1, controller),
    release: () => release?.()
  }
}

test('the answering tab gets the audio even when another tab sees the owned call first', async () => {
  const locks = browserLocks()
  const hub = broadcastHub()
  const answering = tab('tab-a', locks, hub)
  const background = tab('tab-b', locks, hub)
  await tick()

  // Answer claims the audio before the answer request goes out.
  answering.claim('call-1')
  await tick()
  const backgroundMedia = mediaTab(background, locks, 'call-1')
  void backgroundMedia.start()
  await tick()
  assert.equal(backgroundMedia.status, 'elsewhere')
  assert.deepEqual(backgroundMedia.held, [])
  assert.equal(locks.isHeld(MEDIA_LOCK), false)

  const answeringMedia = mediaTab(answering, locks, 'call-1')
  void answeringMedia.start()
  await tick()
  assert.deepEqual(answeringMedia.held, ['call-1'])
  assert.equal(backgroundMedia.status, 'elsewhere')

  // The claiming tab closes: the other tab takes the call's audio over.
  locks.close(`${CALL_MEDIA_TAB_LOCK_PREFIX}tab-a`)
  locks.close(MEDIA_LOCK)
  await tick()
  await tick()
  assert.deepEqual(backgroundMedia.held, ['call-1'])
  assert.equal(backgroundMedia.status, 'active')
})

test('an unclaimed call waits behind the tab that already plays its audio', async () => {
  const locks = browserLocks()
  const hub = broadcastHub()
  const playing = mediaTab(tab('tab-a', locks, hub), locks, 'call-2')
  const reloaded = mediaTab(tab('tab-b', locks, hub), locks, 'call-2')
  await tick()

  void playing.start()
  await tick()
  void reloaded.start()
  await tick()
  assert.deepEqual(playing.held, ['call-2'])
  assert.deepEqual(reloaded.held, [])
  assert.equal(reloaded.status, 'elsewhere')

  playing.release()
  await tick()
  await tick()
  assert.deepEqual(reloaded.held, ['call-2'])
})

test('moving the audio tells the playing tab to step aside and reaches tabs opened later', async () => {
  const locks = browserLocks()
  const hub = broadcastHub()
  const stepAside = []
  const playing = tab('tab-a', locks, hub, callID => stepAside.push(callID))
  const moving = tab('tab-b', locks, hub)
  await tick()
  playing.claim('call-3')
  await tick()
  assert.equal(moving.claimedElsewhere('call-3'), true)

  moving.claim('call-3')
  await tick()
  assert.deepEqual(stepAside, ['call-3'])
  assert.equal(playing.claimedElsewhere('call-3'), true)
  assert.equal(moving.claimedHere('call-3'), true)

  const later = tab('tab-c', locks, hub)
  await tick()
  await tick()
  assert.equal(later.claimedElsewhere('call-3'), true)
})

test('a tab that stops coordinating, as on sign-out, hands its claimed call to the others', async () => {
  const locks = browserLocks()
  const hub = broadcastHub()
  const leaving = tab('tab-a', locks, hub)
  const staying = tab('tab-b', locks, hub)
  await tick()
  leaving.claim('call-4')
  await tick()

  let exited = false
  void staying.waitForClaimantExit('call-4', new AbortController().signal).then(() => { exited = true })
  await tick()
  assert.equal(exited, false)

  leaving.close()
  await tick()
  await tick()
  assert.equal(exited, true)
  assert.equal(staying.claimedElsewhere('call-4'), false)
})
