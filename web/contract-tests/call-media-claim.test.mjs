import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { createRequire } from 'node:module'
import test from 'node:test'
import vm from 'node:vm'
import ts from 'typescript'
import { CALL_AUDIO_FORMAT } from '../src/state/callAudioProtocol.ts'
import {
  CALL_MEDIA_TAB_LOCK_PREFIX,
  createCallMediaClaims
} from '../src/state/callMediaClaim.ts'

const MEDIA_LOCK_PREFIX = 'modemdeck-call-media:'
const lineLock = lineID => `${MEDIA_LOCK_PREFIX}line:${lineID}`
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

function broadcastHub(dispatch = (_data, deliver) => setTimeout(deliver, 0)) {
  const members = new Set()
  return {
    join() {
      const member = {
        onmessage: null,
        close() { members.delete(member) },
        postMessage(data) {
          for (const other of members) {
            if (other !== member) dispatch(data, (message = data) => {
              if (members.has(other)) other.onmessage?.({ data: message })
            })
          }
        }
      }
      members.add(member)
      return member
    }
  }
}

const mediaURL = new URL('../src/state/callMedia.ts', import.meta.url)
const mediaRequire = createRequire(mediaURL)
const imports = new Map(await Promise.all([
  'vue', '../api/client', '../i18n', '../utils/errorMessage', './browserSounds',
  './callMediaClaim', './callAudioProtocol', './audio', '../api/types', './ui', './workspace', './browserNotifications'
].map(async name => [name, await import(mediaRequire.resolve(name))])))
function moduleScript(url) {
  return new vm.Script(ts.transpileModule(readFileSync(url, 'utf8'), {
    compilerOptions: { target: ts.ScriptTarget.ES2022, module: ts.ModuleKind.CommonJS }
  }).outputText)
}
const mediaScript = moduleScript(mediaURL)
const callScript = moduleScript(new URL('../src/state/call.ts', import.meta.url))

// Run the full media module per tab. Tests can advance the worklet and socket
// handshake after the capture graph is connected.
function captureTab(t, tabID, locks, hub, { beforeCapture, addModule = async () => {} } = {}) {
  const atConnection = []
  const connected = Promise.withResolvers()
  const tracks = []
  let worklet
  let epoch
  let socketCreated = Promise.withResolvers()
  async function getUserMedia() {
    if (beforeCapture) await beforeCapture()
    const track = Object.assign(new EventTarget(), {
      enabled: true, readyState: 'live', stops: 0, stop() { this.stops++; this.readyState = 'ended' }
    })
    tracks.push(track)
    return { getAudioTracks: () => [track], getTracks: () => [track] }
  }
  class AudioNode {
    connect(next) { return next }
    disconnect() {}
  }
  const audio = {
    playing: false, setAttribute() {}, remove() {}, async play() { this.playing = true }, pause() { this.playing = false }
  }
  const channel = hub.join()
  const media = {}
  mediaScript.runInNewContext({
    exports: media,
    require(name) {
      if (name === './audioCore.ts') return { loadAudioCore: async () => new ArrayBuffer(0) }
      if (name.endsWith('?worker&url')) return { default: 'test-worklet' }
      if (name === '../api/client') return { ...imports.get(name), gateway: { releaseCallMedia: async () => {} } }
      return imports.get(name)
    },
    crypto: { randomUUID: () => tabID },
    navigator: { locks, mediaDevices: { getUserMedia } },
    BroadcastChannel: class { constructor() { return channel } },
    AbortController, AbortSignal,
    DOMException, performance, URL,
    window: { setTimeout, clearTimeout, setInterval, clearInterval, location: { href: 'https://calls.example.test/' } },
    document: { createElement: () => audio, body: { append() {} } },
    AudioWorkletNode: class extends AudioNode {
      constructor() { super(); worklet = this }
      port = { postMessage(message) { if (message.type === 'activate') epoch = message.epoch } }
    },
    WebSocket: class {
      static OPEN = 1
      readyState = 1
      bufferedAmount = 0
      constructor() { socketCreated.resolve(this) }
      send() {}
      close() {}
    },
    AudioContext: class {
      state = 'running'
      audioWorklet = { addModule }
      async resume() {}
      async close() {}
      createMediaStreamDestination() { return Object.assign(new AudioNode(), { stream: { getTracks: () => [] } }) }
      createMediaStreamSource(stream) {
        atConnection.push(stream.getAudioTracks()[0].enabled)
        connected.resolve()
        return new AudioNode()
      }
      createGain() { return Object.assign(new AudioNode(), { gain: {} }) }
      createDynamicsCompressor() {
        return Object.assign(new AudioNode(), { threshold: {}, knee: {}, ratio: {}, attack: {}, release: {} })
      }
    }
  })
  media.startCallMediaCoordination()
  t.after(() => { media.shutdownCallMedia(); media.stopCallMediaCoordination() })
  async function connectSocket() {
    worklet.port.onmessage({ data: { type: 'ready', ingressCapacity: 8, sendCapacity: 8 } })
    const socket = await socketCreated.promise
    socketCreated = Promise.withResolvers()
    socket.onopen()
    socket.onmessage({ data: JSON.stringify({ type: 'ready', ...CALL_AUDIO_FORMAT }) })
    return socket
  }
  return {
    media, get track() { return tracks.at(-1) }, atConnection, connected: connected.promise,
    get otherSideHeard() { return audio.playing },
    failProcessor() { worklet.onprocessorerror() },
    unplugMicrophone() {
      const track = tracks.at(-1)
      track.readyState = 'ended'
      track.dispatchEvent(new Event('ended'))
    },
    connectSocket,
    async readyOutgoingMedia() {
      const socket = await connectSocket()
      worklet.port.onmessage({ data: { type: 'encoded', epoch, sequence: 0, payload: new Uint8Array([0xf8]) } })
      socket.onmessage({ data: JSON.stringify({ type: 'uplink_ready' }) })
    },
    crash(lineID) {
      channel.close()
      locks.close(CALL_MEDIA_TAB_LOCK_PREFIX + tabID)
      locks.close(lineLock(lineID))
    }
  }
}

for (const takeover of ['move muted', 'move unmuted', 'owner exit', 'different call on same SIM', 'move after dial']) {
  test(`${takeover} sets the receiving tab's mute and capture track before connecting`, { timeout: 2000 }, async t => {
    const locks = browserLocks()
    // In the explicit moves here the reply reaches B before its capture starts.
    const hub = broadcastHub((data, deliver) => data.type === 'mute' ? queueMicrotask(deliver) : setTimeout(deliver, 0))
    const a = captureTab(t, 'tab-a', locks, hub)
    const session = { id: 'call-1', line_id: '1', phase: 'active', media_available: true }
    if (takeover === 'move after dial') {
      const preparing = a.media.prepareOutgoingCallMedia({
        preparation_id: 'preparation-1', media_socket_path: '/test'
      }, session.line_id)
      // This harness ends before the synthetic worklet reports ready.
      const stopped = assert.rejects(preparing, /preparation stopped/)
      t.after(() => stopped)
    } else {
      a.media.claimCallMedia(session.line_id, session.id)
      a.media.syncCallMedia(session)
    }
    await a.connected
    assert.deepEqual(a.atConnection, [true], 'a fresh answer or dial enables its microphone')
    if (takeover === 'move after dial') a.media.adoptPreparedCallMedia(session)
    a.media.toggleCallMute()
    assert.equal(a.track.enabled, false)
    if (takeover !== 'move muted') a.media.toggleCallMute()

    const b = captureTab(t, 'tab-b', locks, hub)
    await tick()
    await tick()
    const target = takeover === 'different call on same SIM' ? { ...session, id: 'call-2' } : session
    b.media.syncCallMedia(target)
    await tick()
    assert.equal(b.media.callMediaState.status, 'elsewhere')
    assert.deepEqual(b.atConnection, [])
    if (takeover === 'owner exit') a.crash(session.line_id)
    else b.media.moveCallAudioHere(target)
    await b.connected
    const enabled = takeover === 'move unmuted' || takeover === 'move after dial'
    assert.deepEqual(b.atConnection, [enabled])
    assert.equal(b.track.enabled, enabled)
    assert.equal(b.media.callMediaState.muted, !enabled)
    b.media.toggleCallMute()
    assert.equal(b.track.enabled, !enabled)
    assert.equal(b.media.callMediaState.muted, enabled)
  })
}

async function callWithMicrophones(t, open, chosen = '') {
  const { audioState, setSelectedAudioInput } = imports.get('./audio')
  setSelectedAudioInput(chosen)
  let opened = 0
  const tab = captureTab(t, 'tab-a', browserLocks(), broadcastHub(), { beforeCapture: () => open(++opened) })
  const session = { id: 'call-1', line_id: '1', phase: 'active', media_available: true }
  tab.media.claimCallMedia(session.line_id, session.id)
  tab.media.syncCallMedia(session)
  await tab.connected
  const socket = await tab.connectSocket()
  t.after(() => setSelectedAudioInput(''))
  assert.equal(tab.media.callMediaState.status, 'active')
  return {
    ...tab, get track() { return tab.track }, get otherSideHeard() { return tab.otherSideHeard },
    socket, audioState, setSelectedAudioInput
  }
}

test('a call goes on with the next microphone when the one in use is unplugged', async t => {
  const call = await callWithMicrophones(t, () => {})
  const unplugged = call.track
  call.media.toggleCallMute()
  call.unplugMicrophone()
  await tick()
  assert.notEqual(call.track, unplugged)
  assert.equal(call.media.callMediaState.status, 'active')
  assert.equal(call.track.enabled, false, 'a muted call stays muted')
  call.media.toggleCallMute()
  assert.equal(call.track.enabled, true)
  assert.equal(call.track.readyState, 'live')
})

for (const [microphone, chosen, next, resume] of [
  ['its only microphone', '', 'plugged in again', call => { call.audioState.devicesRevision += 1 }],
  ['the chosen microphone', 'headset', 'plugged in again', call => { call.audioState.devicesRevision += 1 }],
  ['the chosen microphone', 'headset', 'replaced by choosing another one', call => call.setSelectedAudioInput('desk')]
]) {
  test(`a call without ${microphone} says so and is still heard, and goes on once it is ${next}`, async t => {
    let available = true
    const call = await callWithMicrophones(t, () => {
      if (!available) throw new DOMException('', chosen ? 'OverconstrainedError' : 'NotFoundError')
    }, chosen)
    const told = imports.get('../i18n').translate(chosen ? 'runtime.microphoneUnavailable' : 'runtime.noMicrophone')
    available = false
    call.unplugMicrophone()
    await tick()
    assert.equal(call.media.callMediaState.error, told)
    assert.equal(call.media.callMediaState.status, 'active')
    assert.equal(call.otherSideHeard, true)

    call.socket.onclose({})
    await call.connectSocket()
    await tick()
    assert.equal(call.media.callMediaState.status, 'active')
    assert.equal(call.media.callMediaState.error, told, 'still without it after the connection came back')

    available = true
    resume(call)
    await tick()
    assert.equal(call.track.readyState, 'live')
    assert.equal(call.track.enabled, true)
    assert.equal(call.media.callMediaState.error, '')
  })
}

for (const muted of [false, true]) {
  test(`another microphone takes over once it is open, with mute ${muted ? 'pressed meanwhile' : 'off'}`, async t => {
    const opening = Promise.withResolvers()
    const call = await callWithMicrophones(t, opened => opened > 1 ? opening.promise : undefined)
    const previous = call.track
    call.setSelectedAudioInput('headset')
    await tick()
    assert.equal(previous.readyState, 'live', 'the call is still heard')
    if (muted) call.media.toggleCallMute()
    opening.resolve()
    await tick()
    assert.notEqual(call.track, previous)
    assert.equal(call.atConnection.at(-1), false, 'silent until it is installed')
    assert.equal(call.track.enabled, !muted)
    assert.equal(previous.readyState, 'ended')
  })
}

test('a call keeps its microphone when another one that was chosen does not open', async t => {
  const call = await callWithMicrophones(t, opened => {
    if (opened > 1) throw new DOMException('', 'OverconstrainedError')
  })
  const inUse = call.track
  call.setSelectedAudioInput('headset')
  await tick()
  await tick()
  assert.notEqual(call.audioState.inputRoutingError, '')
  assert.equal(call.media.callMediaState.status, 'active')
  assert.equal(inUse.readyState, 'live')
})

async function tabsWithAnsweredCall(t, hub, receiverOptions) {
  const locks = browserLocks()
  const a = captureTab(t, 'tab-a', locks, hub)
  const session = { id: 'call-1', line_id: '1', phase: 'active', media_available: true }
  a.media.claimCallMedia(session.line_id, session.id)
  a.media.syncCallMedia(session)
  await a.connected
  const b = captureTab(t, 'tab-b', locks, hub, receiverOptions)
  await tick()
  await tick()
  b.media.syncCallMedia(session)
  await tick()
  assert.equal(b.media.callMediaState.status, 'elsewhere')
  return { a, b, session }
}

test('moving audio takes the free line muted if the owner exits without replying', async t => {
  const { a, b, session } = await tabsWithAnsweredCall(t, broadcastHub())
  b.media.moveCallAudioHere(session)
  a.crash(session.line_id)
  await b.connected
  assert.deepEqual(b.atConnection, [false])
  assert.equal(b.media.callMediaState.muted, true)
  b.media.toggleCallMute()
  assert.equal(b.track.enabled, true)
  assert.equal(b.media.callMediaState.muted, false)
})

test('only a matching call and request can set mute before capture', async t => {
  const capture = Promise.withResolvers()
  const reply = Promise.withResolvers()
  const hub = broadcastHub((data, deliver) => {
    if (data.type === 'mute') reply.resolve({ data, deliver })
    else setTimeout(deliver, 0)
  })
  const { b, session } = await tabsWithAnsweredCall(t, hub, { beforeCapture: () => capture.promise })
  b.media.moveCallAudioHere(session)
  const { data, deliver } = await reply.promise
  deliver({ ...data, callID: 'other-call' })
  deliver({ ...data, requestID: 'other-request' })
  assert.equal(b.media.callMediaState.muted, true)
  deliver()
  capture.resolve()
  await b.connected
  assert.deepEqual(b.atConnection, [true])
  assert.equal(b.media.callMediaState.muted, false)
})

test('a reply from a previous move of the same call cannot unmute a later takeover', async t => {
  const capture = Promise.withResolvers()
  let captures = 0
  const replies = []
  const hub = broadcastHub((data, deliver) => {
    if (data.type === 'mute') replies.push(deliver)
    else setTimeout(deliver, 0)
  })
  const { a, b, session } = await tabsWithAnsweredCall(t, hub, {
    beforeCapture: () => ++captures === 2 ? capture.promise : undefined
  })
  b.media.moveCallAudioHere(session)
  await b.connected
  a.media.moveCallAudioHere(session)
  await tick()
  assert.equal(b.media.callMediaState.status, 'elsewhere')
  b.media.moveCallAudioHere(session)
  await tick()
  assert.deepEqual(b.atConnection, [false])
  assert.equal(replies.length, 3)
  replies[0]()
  assert.equal(b.media.callMediaState.muted, true)
  capture.resolve()
  await tick()
  assert.deepEqual(b.atConnection, [false, false])
  assert.equal(b.track.enabled, false)
  assert.equal(b.media.callMediaState.muted, true)
})

for (const ownerExits of [false, true]) {
  test(`worklet loading keeps the microphone muted and hangup stops it immediately (owner exits: ${ownerExits})`, async t => {
    const loading = Promise.withResolvers()
    const loaded = Promise.withResolvers()
    const reply = Promise.withResolvers()
    const hub = broadcastHub((data, deliver) => data.type === 'mute' ? reply.resolve(deliver) : setTimeout(deliver, 0))
    const { a, b, session } = await tabsWithAnsweredCall(t, hub, {
      addModule() { loading.resolve(); return loaded.promise }
    })
    b.media.moveCallAudioHere(session)
    if (ownerExits) a.crash(session.line_id)
    await loading.promise
    if (!ownerExits) {
      const deliver = await reply.promise
      deliver()
    }
    const track = b.track
    const whileLoading = { muted: b.media.callMediaState.muted, enabled: track.enabled, stops: track.stops }
    b.media.syncCallMedia(null)
    const onHangup = { status: b.media.callMediaState.status, stops: track.stops }
    loaded.resolve()
    await tick()
    assert.deepEqual(
      { whileLoading, onHangup, afterLoad: track.stops, connected: b.atConnection },
      { whileLoading: { muted: true, enabled: false, stops: 0 },
        onHangup: { status: 'idle', stops: 1 }, afterLoad: 1, connected: [] }
    )
  })
}

for (const muted of [false, true]) {
  test(`retrying in the only tab keeps the local mute choice (${muted}) after automatic acquisition`, async t => {
    const a = captureTab(t, 'tab-a', browserLocks(), broadcastHub())
    const session = { id: 'call-1', line_id: '1', phase: 'active', media_available: true }
    a.media.syncCallMedia(session)
    await a.connected
    await a.connectSocket()
    if (!muted) a.media.toggleCallMute()
    assert.equal(a.track.enabled, !muted)
    a.failProcessor()
    assert.equal(a.media.callMediaState.status, 'error')
    a.media.retryCallMedia(session)
    await tick()
    assert.deepEqual(a.atConnection, [false, !muted])
    assert.equal(a.media.callMediaState.muted, muted)
    assert.equal(a.track.enabled, !muted)
  })

  test(`the same call resumes with its last mute choice (${muted}) after media is unavailable`, async t => {
    const a = captureTab(t, 'tab-a', browserLocks(), broadcastHub())
    const session = { id: 'call-1', line_id: '1', phase: 'active', media_available: true }
    a.media.claimCallMedia(session.line_id, session.id)
    a.media.syncCallMedia(session)
    await a.connected
    if (muted) a.media.toggleCallMute()
    const original = a.track
    const unavailable = { ...session, media_available: false }
    a.media.syncCallMedia(unavailable)
    a.media.syncCallMedia(unavailable)
    assert.equal(original.stops, 1)
    a.media.syncCallMedia(session)
    await tick()
    assert.notEqual(a.track, original)
    assert.deepEqual(a.atConnection, [true, !muted])
    assert.equal(a.track.enabled, !muted)
    assert.equal(a.media.callMediaState.muted, muted)
  })
}

test('restoring media for a different call on the line cannot inherit the previous unmute', async t => {
  const a = captureTab(t, 'tab-a', browserLocks(), broadcastHub())
  const session = { id: 'call-1', line_id: '1', phase: 'active', media_available: true }
  a.media.claimCallMedia(session.line_id, session.id)
  a.media.syncCallMedia(session)
  await a.connected
  a.media.syncCallMedia({ ...session, media_available: false })
  const otherCall = { ...session, id: 'call-2' }
  a.media.syncCallMedia({ ...otherCall, media_available: false })
  a.media.syncCallMedia(otherCall)
  await tick()
  assert.deepEqual(a.atConnection, [true, false])
  assert.equal(a.media.callMediaState.muted, true)
})

test('losing the line while media is unavailable discards the former owner\'s unmute', async t => {
  const { a, b, session } = await tabsWithAnsweredCall(t, broadcastHub())
  a.media.syncCallMedia({ ...session, media_available: false })
  b.media.moveCallAudioHere(session)
  await b.connected
  await tick()
  b.crash(session.line_id)
  a.media.syncCallMedia(session)
  await tick()
  assert.deepEqual(a.atConnection, [true, false])
  assert.equal(a.media.callMediaState.muted, true)
})

for (const interruption of ['error', 'unavailable']) {
  test(`an explicit move gets the live owner's mute reply after media becomes ${interruption}`, async t => {
    const capture = Promise.withResolvers()
    const reply = Promise.withResolvers()
    const hub = broadcastHub((data, deliver) => data.type === 'mute' ? reply.resolve(deliver) : setTimeout(deliver, 0))
    const { a, b, session } = await tabsWithAnsweredCall(t, hub, { beforeCapture: () => capture.promise })
    if (interruption === 'error') a.failProcessor()
    else a.media.syncCallMedia({ ...session, media_available: false })
    assert.equal(a.media.callMediaState.status, interruption)
    assert.equal(a.media.callMediaState.muted, false)
    b.media.moveCallAudioHere(session)
    const deliver = await reply.promise
    deliver()
    capture.resolve()
    await b.connected
    assert.deepEqual(b.atConnection, [true])
    assert.equal(b.media.callMediaState.muted, false)
    assert.equal(b.track.enabled, true)
  })
}

for (const muted of [false, true]) {
  test(`a bound outgoing call keeps its mute choice (${muted}) when its processor fails and retries`, async t => {
    const a = captureTab(t, 'tab-a', browserLocks(), broadcastHub())
    const session = { id: 'call-1', line_id: '1', phase: 'active', media_available: true }
    const preparing = a.media.prepareOutgoingCallMedia({ preparation_id: 'prep-1', media_socket_path: '/test' }, session.line_id)
    await a.connected
    await a.readyOutgoingMedia()
    await preparing
    assert.equal(a.media.preparedCallMediaIsReady(), true)
    a.media.adoptPreparedCallMedia(session)
    if (muted) a.media.toggleCallMute()
    assert.equal(a.track.enabled, !muted)
    a.failProcessor()
    assert.equal(a.media.callMediaState.status, 'error')
    const failedID = a.media.callMediaState.callID
    a.media.retryCallMedia(session)
    await tick()
    assert.deepEqual(a.atConnection, [true, !muted])
    assert.equal(a.track.enabled, !muted)
    assert.equal(a.media.callMediaState.muted, muted)
    assert.equal(failedID, session.id)
  })
}

function callRuntime(t, media, gateway) {
  const call = {}
  callScript.runInNewContext({
    exports: call, setTimeout, clearTimeout,
    require(name) {
      if (name === './callMedia') return media
      if (name === '../api/client') return { gateway }
      if (name === './recording') return { syncCallRecording() {}, preferredCallRecording() {} }
      return imports.get(name)
    }
  })
  call.initializeCallRuntime()
  t.after(() => call.shutdownCallRuntime())
  return call
}

for (const choice of ['unmuted', 'muted', 'another tab muted']) {
  test(`a rejected hangup restores the surviving call's microphone (${choice})`, async t => {
    const locks = browserLocks()
    const hub = broadcastHub((_data, deliver) => queueMicrotask(deliver))
    const a = captureTab(t, 'tab-a', locks, hub)
    const hangup = Promise.withResolvers()
    let session = { id: 'call-1', line_id: '1', direction: 'incoming', phase: 'ringing', control_state: 'available', media_available: false }
    const snapshot = () => ({ calls: [session], reservations: [] })
    const gateway = {
      getActiveCallSnapshot: async () => snapshot(),
      renewCallLease: async () => {},
      async callAction(_id, action) {
        if (action === 'hangup') return hangup.promise
        assert.equal(action, 'answer')
        session = { ...session, phase: 'active', control_state: 'owned', media_available: true }
      }
    }
    const call = callRuntime(t, a.media, gateway)
    await call.requestActiveCallRefresh()
    await call.answerCall()
    await a.connected
    if (choice === 'muted') a.media.toggleCallMute()
    const original = a.track
    const pending = call.hangupCall()
    assert.equal(original.stops, 1, 'submitting hangup stops capture immediately')
    call.acceptRuntimeActiveCalls(snapshot())
    await tick()
    assert.equal(a.atConnection.length, 1, 'an active snapshot cannot restart capture while hangup is pending')
    if (choice === 'another tab muted') {
      const b = captureTab(t, 'tab-b', locks, hub)
      await tick()
      await tick()
      b.media.syncCallMedia(session)
      await tick()
      b.media.moveCallAudioHere(session)
      await b.connected
      assert.equal(b.track.enabled, true, 'the former owner can answer until the call ends')
      b.media.toggleCallMute()
      assert.equal(b.track.enabled, false)
      b.crash(session.line_id)
    }
    hangup.reject(new Error('Gateway rejected hangup'))
    await pending
    await tick()
    assert.equal(call.callState.session?.phase, 'active')
    assert.ok(call.callState.error)
    const enabled = choice === 'unmuted'
    assert.deepEqual(a.atConnection, [true, enabled])
    assert.equal(a.track.enabled, enabled)
    assert.equal(a.media.callMediaState.muted, !enabled)
  })
}

for (const { returns, listings, enabled } of [
  { returns: 'comes back', listings: [[], [{ id: 'call-1' }]], enabled: true },
  { returns: 'comes back after the user muted it', listings: ['mute', [], [{ id: 'call-1' }]], enabled: false },
  { returns: 'is listed under a new ID', listings: [[{ id: 'call-2' }]], enabled: true },
  { returns: 'is listed under a new ID after the user muted it', listings: ['mute', [{ id: 'call-2' }]], enabled: false },
  { returns: 'comes back, is muted and is missed again', listings: [[], [{ id: 'call-1' }], 'mute', [], [{ id: 'call-1' }]], enabled: false },
  { returns: 'is followed by a call with someone else', listings: [[], [{ id: 'call-2', remote_number: '+810322220002' }]], enabled: false }
]) {
  test(`a call that a listing missed ${returns}: microphone on is ${enabled}`, async t => {
    const a = captureTab(t, 'tab-a', browserLocks(), broadcastHub())
    let session = { id: 'call-1', line_id: '1', direction: 'incoming', remote_number: '+810322220001', phase: 'ringing', control_state: 'available', media_available: false }
    const call = callRuntime(t, a.media, {
      getActiveCallSnapshot: async () => ({ calls: [session], reservations: [] }),
      renewCallLease: async () => {},
      callAction: async () => { session = { ...session, phase: 'active', control_state: 'owned', media_available: true } }
    })
    await call.requestActiveCallRefresh()
    await call.answerCall()
    await a.connected
    const answered = a.track
    for (const listing of listings) {
      if (listing === 'mute') a.media.toggleCallMute()
      else call.acceptRuntimeActiveCalls({ calls: listing.map(changed => ({ ...session, ...changed })), reservations: [] })
      await tick()
    }
    assert.notEqual(a.track, answered)
    assert.equal(a.atConnection.at(-1), enabled)
    assert.equal(a.track.enabled, enabled)
    assert.equal(a.media.callMediaState.muted, !enabled)
  })
}

function tab(tabID, locks, hub, onClaimedElsewhere = () => undefined) {
  return createCallMediaClaims({
    tabID, locks, channel: hub.join(), muteForCall: () => undefined, onClaimedElsewhere
  })
}

// Runs the real ownAndConnect of one tab against the shared locks and its
// claims, for a call on the given line.
function mediaTab(claims, locks, callID, lineID = '1') {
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
    MEDIA_LOCK_PREFIX,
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
    start: () => context.ownAndConnect(callID, `line:${lineID}`, 1, controller),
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
  answering.claim('line:1')
  await tick()
  const backgroundMedia = mediaTab(background, locks, 'call-1')
  void backgroundMedia.start()
  await tick()
  assert.equal(backgroundMedia.status, 'elsewhere')
  assert.deepEqual(backgroundMedia.held, [])
  assert.equal(locks.isHeld(lineLock('1')), false)

  const answeringMedia = mediaTab(answering, locks, 'call-1')
  void answeringMedia.start()
  await tick()
  assert.deepEqual(answeringMedia.held, ['call-1'])
  assert.equal(backgroundMedia.status, 'elsewhere')

  // The claiming tab closes: the other tab takes the call's audio over.
  locks.close(`${CALL_MEDIA_TAB_LOCK_PREFIX}tab-a`)
  locks.close(lineLock('1'))
  await tick()
  await tick()
  assert.deepEqual(backgroundMedia.held, ['call-1'])
  assert.equal(backgroundMedia.status, 'active')
})

for (const stage of ['before the answer response', 'while waiting for the line', 'after connecting']) {
  test(`the answering tab keeps its microphone when the background tab has connected (${stage})`, { timeout: 2000 }, async t => {
    const locks = browserLocks()
    const claim = Promise.withResolvers()
    const hub = broadcastHub((message, deliver) => {
      if (message.type === 'claim' && message.tabID === 'tab-a') claim.resolve(deliver)
      else queueMicrotask(deliver)
    })
    const a = captureTab(t, 'tab-a', locks, hub)
    const b = captureTab(t, 'tab-b', locks, hub)
    const answer = Promise.withResolvers()
    let session = { id: 'call-1', line_id: '1', direction: 'incoming', phase: 'ringing', control_state: 'available', media_available: false }
    const call = callRuntime(t, a.media, {
      getActiveCallSnapshot: async () => ({ calls: [session], reservations: [] }),
      renewCallLease: async () => {},
      callAction: (_id, action) => {
        assert.equal(action, 'answer')
        return answer.promise
      }
    })
    await call.requestActiveCallRefresh()
    const answering = call.answerCall()
    const deliverClaim = await claim.promise
    session = { ...session, phase: 'active', control_state: 'owned', media_available: true }
    b.media.syncCallMedia(session)
    await b.connected
    await b.connectSocket()

    if (stage === 'before the answer response') {
      deliverClaim()
      await tick()
      assert.equal(b.track.stops, 1)
      assert.equal(b.media.callMediaState.status, 'elsewhere')
      assert.equal(locks.isHeld(lineLock('1')), false)
      answer.resolve()
      await answering
    } else {
      answer.resolve()
      await answering
      assert.equal(a.track, undefined)
      assert.equal(b.track.stops, 0)
      deliverClaim()
    }
    await a.connected
    const original = a.track
    if (stage === 'after connecting') {
      assert.equal(original.enabled, true)
      assert.equal(b.track.stops, 1)
      assert.equal(b.media.callMediaState.status, 'elsewhere')
    }
    await tick()
    assert.deepEqual(a.atConnection, [true])
    await a.connectSocket()
    assert.equal(original.stops, 0)
    assert.equal(original.enabled, true)
    assert.equal(a.media.callMediaState.status, 'active')
    assert.equal(a.media.callMediaState.muted, false)
    assert.equal(b.track.stops, 1)
    assert.equal(b.media.callMediaState.status, 'elsewhere')
  })
}

test('moving an open microphone keeps it enabled when the other tab still holds the line lock', { timeout: 2000 }, async t => {
  const locks = browserLocks()
  const claim = Promise.withResolvers()
  const hub = broadcastHub((message, deliver) => {
    if (message.type === 'claim' && message.tabID === 'tab-b') claim.resolve(deliver)
    else queueMicrotask(deliver)
  })
  const a = captureTab(t, 'tab-a', locks, hub)
  const b = captureTab(t, 'tab-b', locks, hub)
  const session = { id: 'call-1', line_id: '1', phase: 'active', media_available: true }
  a.media.syncCallMedia(session)
  await a.connected
  await a.connectSocket()
  if (a.media.callMediaState.muted) a.media.toggleCallMute()
  assert.equal(a.track.enabled, true)
  b.media.syncCallMedia(session)
  await tick()
  assert.equal(b.media.callMediaState.status, 'elsewhere')
  b.media.moveCallAudioHere(session)
  const deliverClaim = await claim.promise
  assert.equal(a.track.stops, 0)
  assert.equal(b.track, undefined)
  deliverClaim()
  await b.connected
  assert.deepEqual(b.atConnection, [true])
  await b.connectSocket()
  assert.equal(b.track.enabled, true)
  assert.equal(b.media.callMediaState.muted, false)
  assert.equal(b.media.callMediaState.status, 'active')
  assert.equal(a.track.stops, 1)
  assert.equal(a.media.callMediaState.status, 'elsewhere')
})

test('an unclaimed call waits behind the tab that already plays its audio', async () => {
  const locks = browserLocks()
  const messages = []
  const hub = broadcastHub((message, deliver) => {
    messages.push(message.type)
    setTimeout(deliver, 0)
  })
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
  assert.deepEqual(messages, ['query'], 'automatic lock transfers do not announce a claim or request mute')
})

test('moving the audio tells the playing tab to step aside and reaches tabs opened later', async () => {
  const locks = browserLocks()
  const hub = broadcastHub()
  const stepAside = []
  const playing = tab('tab-a', locks, hub, callID => stepAside.push(callID))
  const moving = tab('tab-b', locks, hub)
  await tick()
  playing.claim('line:3')
  await tick()
  assert.equal(moving.claimedElsewhere('line:3'), true)

  moving.claim('line:3')
  await tick()
  assert.deepEqual(stepAside, ['line:3'])
  assert.equal(playing.claimedElsewhere('line:3'), true)
  assert.equal(moving.claimedHere('line:3'), true)

  const later = tab('tab-c', locks, hub)
  await tick()
  await tick()
  assert.equal(later.claimedElsewhere('line:3'), true)
})

test('a tab that stops coordinating, as on sign-out, hands its claimed call to the others', async () => {
  const locks = browserLocks()
  const hub = broadcastHub()
  const leaving = tab('tab-a', locks, hub)
  const staying = tab('tab-b', locks, hub)
  await tick()
  leaving.claim('line:4')
  await tick()

  let exited = false
  void staying.waitForClaimantExit('line:4', new AbortController().signal).then(() => { exited = true })
  await tick()
  assert.equal(exited, false)

  leaving.close()
  await tick()
  await tick()
  assert.equal(exited, true)
  assert.equal(staying.claimedElsewhere('line:4'), false)
})

test('calls on different lines play in different tabs at the same time', async () => {
  const locks = browserLocks()
  const hub = broadcastHub()
  const first = tab('tab-a', locks, hub)
  const second = tab('tab-b', locks, hub)
  await tick()

  first.claim('line:1')
  await tick()
  const firstMedia = mediaTab(first, locks, 'call-1', '1')
  void firstMedia.start()
  await tick()
  assert.deepEqual(firstMedia.held, ['call-1'])

  // The other tab dials on line 2 while line 1 plays in the first tab.
  second.claim('line:2')
  await tick()
  const secondMedia = mediaTab(second, locks, 'call-2', '2')
  void secondMedia.start()
  await tick()
  assert.deepEqual(secondMedia.held, ['call-2'])
  assert.equal(secondMedia.status, 'active')
  assert.equal(firstMedia.status, 'active')

  // An unclaimed call on a third line, as after a reload, is not held back either.
  const reloadedMedia = mediaTab(tab('tab-c', locks, hub), locks, 'call-3', '3')
  await tick()
  void reloadedMedia.start()
  await tick()
  assert.deepEqual(reloadedMedia.held, ['call-3'])
})

test('a dialed call keeps its audio in the dialing tab when it commits under a new ID', async () => {
  const locks = browserLocks()
  const hub = broadcastHub()
  const dialing = tab('tab-a', locks, hub)
  const other = tab('tab-b', locks, hub)
  await tick()

  // The preparation claims and locks line 1 under its preparation ID.
  dialing.claim('line:1')
  const preparing = mediaTab(dialing, locks, 'preparation-1', '1')
  void preparing.start()
  await tick()
  assert.deepEqual(preparing.held, ['preparation-1'])

  // Another tab sees the committed call, with its own ID, on the same line.
  const committed = mediaTab(other, locks, 'call-1', '1')
  void committed.start()
  await tick()
  assert.deepEqual(committed.held, [])
  assert.equal(committed.status, 'elsewhere')
})
