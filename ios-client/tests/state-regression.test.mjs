import assert from 'node:assert/strict'
import { readFile, mkdtemp, writeFile, rm } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import path from 'node:path'
import { spawnSync } from 'node:child_process'
import test from 'node:test'

function declaration(source, marker) {
  const start = source.indexOf(marker)
  assert.ok(start >= 0, `missing ${marker}`)
  const body = source.indexOf('{', start)
  let depth = 0
  for (let index = body; index < source.length; index++) {
    if (source[index] === '{') depth++
    if (source[index] === '}' && --depth === 0) return source.slice(start, index + 1)
  }
  assert.fail(`unclosed ${marker}`)
}

// Product types a fixture's own globals refer to; everything else goes where its methods belong.
const productGlobals = /^(?:enum ModemDeckCallAudioError|struct ModemDeckAudioPacket|struct ModemDeckRuntimeCallState|struct ModemDeckActiveCallsResponse|struct ModemDeckServerError|private final class ModemDeckAudioRenderer)/

async function verify(template, declarations, sections = {}) {
  const directory = await mkdtemp(path.join(tmpdir(), 'modemdeck-swift-regression-'))
  try {
    let stubs = await readFile(new URL(`fixtures/${template}`, import.meta.url), 'utf8')
    for (const [marker, code] of Object.entries(sections)) stubs = stubs.replace(marker, () => code)
    const file = path.join(directory, 'test.swift')
    const binary = path.join(directory, 'test')
    const needsCore = declarations.some(value => /md_(?:audio|neteq|opus)_/.test(value))
    const core = new URL('../../dist/audio-core/host/', import.meta.url).pathname
    const coreArguments = needsCore ? ['-I', path.join(core, 'include'), path.join(core, 'libmd_audio_core.a'),
      '-lc++', '-framework', 'CoreFoundation', '-Xlinker', '-dead_strip'] : []
    await writeFile(file, (needsCore ? 'import ModemDeckAudioCore\n' : '') + stubs.replace('// INSERT_PRODUCT_GLOBALS', declarations.filter(value => productGlobals.test(value)).join('\n')).replace('// INSERT_PRODUCT_METHODS', declarations.filter(value => !stubs.includes('// INSERT_PRODUCT_GLOBALS') || !productGlobals.test(value)).join('\n')))
    const compiled = spawnSync('xcrun', ['swiftc', '-parse-as-library', file,
      new URL('fixtures/diagnostics-stub.swift', import.meta.url).pathname, ...coreArguments, '-o', binary], {
      env: { ...process.env, DEVELOPER_DIR: process.env.DEVELOPER_DIR || '/Applications/Xcode.app/Contents/Developer' }, encoding: 'utf8'
    })
    assert.equal(compiled.status, 0, compiled.stderr)
    const result = spawnSync(binary, [], { encoding: 'utf8' })
    assert.equal(result.status, 0, result.stderr)
    return result.stdout
  } finally { await rm(directory, { recursive: true, force: true }) }
}

test('native message and search queries preserve phone prefixes and reserved characters on the server', { skip: process.platform !== 'darwin' }, async () => {
  const source = await readFile(new URL('../ios/App/App/ModemDeckAPI.swift', import.meta.url), 'utf8')
  const output = await verify('query-encoding-stubs.swift', [
    'func messagePage(', 'private func listPath(', 'private func path('
  ].map(marker => declaration(source, marker)))
  const cases = JSON.parse(output)
  assert.equal(cases.length, 13)
  for (const { path: requestPath, parameters } of cases) {
    // Like Go's net/url, URLSearchParams interprets a literal query '+' as a space.
    const url = new URL(requestPath, 'https://example.invalid')
    assert.equal(url.pathname, 'peer' in parameters ? '/api/v1/messages' : '/api/v1/messages/threads')
    assert.equal(url.hash, '')
    assert.deepEqual(Object.fromEntries(url.searchParams), parameters, requestPath)
  }
})

test('native collections fetch all pages, retain filters, and reject partial snapshots', { skip: process.platform !== 'darwin' }, async () => {
  const source = await readFile(new URL('../ios/App/App/ModemDeckAPI.swift', import.meta.url), 'utf8')
  // allPages follows cursors with the shared page follower.
  await verify('pagination-stubs.swift', ['func contacts(', 'func calls()', 'func recordings()',
    'private func allPages<', 'private func isCurrentCredential(', 'private func path(',
    'func modemDeckFollowPages('].map(marker => declaration(source, marker)))
})

test('call stream decodes server fields, ownership-only updates and rejects malformed events', { skip: process.platform !== 'darwin' }, async () => {
  const source = await readFile(new URL('../ios/App/App/ModemDeckNative.swift', import.meta.url), 'utf8')
  await verify('call-stream-stubs.swift', [
    'struct ModemDeckRuntimeCallState:',
    'final class ModemDeckRuntimeCallStream:'
  ].map(marker => declaration(source, marker)))
})

test('audio teardown survives owner release and mute persists before capture starts', { skip: process.platform !== 'darwin' }, async () => {
  const source = await readFile(new URL('../ios/App/App/ModemDeckCallAudio.swift', import.meta.url), 'utf8')
  await verify('call-audio-lifetime-stubs.swift', [
    'func setMuted(_ muted: Bool)', 'func stop()'
  ].map(marker => declaration(source, marker).replace('private func', 'func')))
})

test('native voice graph fixes both directions to mono, preserves the engine across notifications and reports failures', { skip: process.platform !== 'darwin' }, async () => {
  const source = await readFile(new URL('../ios/App/App/ModemDeckCallAudio.swift', import.meta.url), 'utf8')
  await verify('voice-graph-stubs.swift', [
    'enum ModemDeckCallAudioError:', 'private enum ModemDeckAudioDropReason', 'private struct ModemDeckAudioDropCounts',
    'private func recordDroppedFrames(', 'private func resetCaptureStream(', 'private func updateCaptureDropCounts()', 'private func captureBatch(', 'private func startAudioIfReady()',
    'private func matchesVoiceFormat(', 'private func voiceGraphMatches(',
    'private func configureVoiceGraph(', 'private func startVoiceGraph(',
    'private func audioConfigurationChanged(',
    'private func stopAudio()', 'private func failMedia(', 'private func finishConnection('
  ].map(marker => declaration(source, marker)))
})

test('native NetEq adapter uses real Opus, demand pulls, wrap metadata and bounded transport backpressure', { skip: process.platform !== 'darwin' }, async () => {
  const source = await readFile(new URL('../ios/App/App/ModemDeckCallAudio.swift', import.meta.url), 'utf8')
  await verify('neteq-native-stubs.swift', ['enum ModemDeckCallAudioError:', 'struct ModemDeckAudioPacket {',
    'private final class ModemDeckAudioRenderer {', 'private enum ModemDeckAudioDropReason',
    'private struct ModemDeckAudioDropCounts', 'private func recordDroppedFrames(', 'private func capture(',
    'private func sendNext(', 'private func checkSendDeadline(', 'private func receiveAudio(', 'private func resetMediaForReady()',
    'private func updateRenderedAudioStatistics()', 'private func neteqStatisticsFields('
  ].map(marker => declaration(source, marker)))
})

test('native drop accounting and server stats expose only enumerated numeric facts', { skip: process.platform !== 'darwin' }, async () => {
  const source = await readFile(new URL('../ios/App/App/ModemDeckCallAudio.swift', import.meta.url), 'utf8')
  const route = await readFile(new URL('../ios/App/App/ModemDeckAudioRoute.swift', import.meta.url), 'utf8')
  await verify('audio-observability-stubs.swift', ['private enum ModemDeckAudioDropReason',
    'private struct ModemDeckAudioDropCounts', 'private func recordDroppedFrames(',
    'private func updateServerAudioStatistics(', 'private func localAudioStatisticsFields()', 'private func recordConnectionEvent('
  ].map(marker => declaration(source, marker)).concat('final class ModemDeckAudioRoute {\n' + ['static func fields(', 'private static func port('].map(marker => declaration(route, marker)).join('\n') + '\n}'))
})

test('native conversation refresh removes deleted cache entries and send completion preserves newer drafts', { skip: process.platform !== 'darwin' }, async () => {
  const source = await readFile(new URL('../ios/App/App/ModemDeckSession.swift', import.meta.url), 'utf8')
  // The conversation's refresh follows cursors with the shared page follower.
  const api = await readFile(new URL('../ios/App/App/ModemDeckAPI.swift', import.meta.url), 'utf8')
  await verify('conversation-stubs.swift', [
    declaration(api, 'func modemDeckFollowPages('),
    declaration(api, 'enum ModemDeckDelivery:'),
    declaration(api, 'struct ModemDeckMessageLink:'),
    ...['struct ModemDeckOutgoingMessage:', 'struct ModemDeckConversationEntry:', 'func modemDeckHandOffDirectDraft('].map(marker => declaration(source, marker)),
    ...['final class ModemDeckMessageOutbox:', 'final class ModemDeckConversationStore:', 'final class ModemDeckMessageDraft:']
      .map(marker => '@MainActor\n' + declaration(source, marker))
  ])
})

test('a message is never sent twice without asking, says what is known about it, and is kept until it is sent', { skip: process.platform !== 'darwin' }, async () => {
  const [session, api, calls] = await Promise.all(['ModemDeckSession', 'ModemDeckAPI', 'ModemDeckCallViews']
    .map(name => readFile(new URL(`../ios/App/App/${name}.swift`, import.meta.url), 'utf8')))
  await verify('outbox-stubs.swift', [
    ...['enum ModemDeckErrorLanguage', 'enum ModemDeckAPIError:', 'struct ModemDeckServerError:', 'enum ModemDeckDelivery:', 'struct ModemDeckMessageLink:', 'struct ModemDeckMessage:',
      'struct ModemDeckMessageThread:', 'enum ModemDeckPhoneIdentity', 'struct ModemDeckContactPhone:', 'struct ModemDeckContact:',
      'extension Collection where Element == ModemDeckMessageThread'].map(marker => declaration(api, marker)),
    declaration(calls, 'struct ModemDeckDialSuggestion:'),
    ...['struct ModemDeckOutgoingMessage:', 'extension [ModemDeckMessageThread]', 'struct ModemDeckConversationEntry:'].map(marker => declaration(session, marker)),
    ...['final class ModemDeckMessageOutbox:', 'final class ModemDeckNewMessageDraft:', 'final class ModemDeckNewMessageDrafts']
      .map(marker => '@MainActor\n' + declaration(session, marker))
  ], { '// INSERT_API_METHODS': declaration(api, 'func sendOutcomeUnknown(') })
})

test('a number that the line cannot read is told as such, with what to do', { skip: process.platform !== 'darwin' }, async () => {
  const [api, audio] = await Promise.all(['ModemDeckAPI', 'ModemDeckCallAudio']
    .map(name => readFile(new URL(`../ios/App/App/${name}.swift`, import.meta.url), 'utf8')))
  await verify('number-refusal-stubs.swift',
    ['enum ModemDeckErrorLanguage', 'enum ModemDeckAPIError:', 'struct ModemDeckServerError:'].map(marker => declaration(api, marker)), {
      '// INSERT_API_METHODS': ['func sendMessage(', 'func prepareCall('].map(marker => declaration(api, marker)).join('\n'),
      '// INSERT_CALL_METHODS': ['private func commitPreparationIfReady()', 'private func transportFailed(', 'private static func exchangeResult(']
        .map(marker => declaration(audio, marker).replace('private ', '')).join('\n')
    })
})

test('a phone is paired, disconnected and signed out completely, and only when it should be', { skip: process.platform !== 'darwin' }, async () => {
  const [session, api, native] = await Promise.all(['ModemDeckSession', 'ModemDeckAPI', 'ModemDeckNative']
    .map(name => readFile(new URL(`../ios/App/App/${name}.swift`, import.meta.url), 'utf8')))
  const methods = ['func start() async', 'private func retryUnreadableCredential()', 'func pair(using payloadText: String)', 'func disconnect()',
    'func removeLocalPairing()', 'func passwordChanged()', 'func handleAuthenticationFailure()', 'private func resetAfterRevocation()']
  // The dialer has another start(); this is the session controller's.
  const controller = session.slice(session.indexOf('final class ModemDeckSessionController:'))
  await verify('pairing-flow-stubs.swift', [
    ...['enum ModemDeckErrorLanguage', 'enum ModemDeckAPIError: LocalizedError', 'struct ModemDeckServerError:', 'struct ModemDeckPairingPayload:'].map(marker => declaration(api, marker)),
    ...['struct ModemDeckCredential:', 'private enum ModemDeckNativeError:', 'func validatedCredential('].map(marker => declaration(native, marker))
  ], { '// INSERT_CONTROLLER_METHODS': methods.map(marker => declaration(controller, marker).replace('private func', 'func')).join('\n') })
})

test('activity snapshot preserves all historical rows, date ordering and stable identities', { skip: process.platform !== 'darwin' }, async () => {
  const source = await readFile(new URL('../ios/App/App/ModemDeckHomeView.swift', import.meta.url), 'utf8')
  // Timestamps are read as everywhere in the app.
  const app = await readFile(new URL('../ios/App/App/ModemDeckApp.swift', import.meta.url), 'utf8')
  const [api, calls] = await Promise.all(['ModemDeckAPI', 'ModemDeckCallViews']
    .map(name => readFile(new URL(`../ios/App/App/${name}.swift`, import.meta.url), 'utf8')))
  await verify('activity-stubs.swift', ['private enum ModemDeckActivityItem:',
    'private struct ModemDeckActivitySource:', 'private struct ModemDeckActivityDay:',
    'private struct ModemDeckActivitySnapshot'].map(marker => declaration(source, marker))
    .concat(declaration(app, 'enum ModemDeckDateText'), declaration(api, 'enum ModemDeckPhoneIdentity'), declaration(calls, 'struct ModemDeckCallGroup:')))
})


test('missed calls in a row from one caller share a row, the same in every list and on the page opened from it', { skip: process.platform !== 'darwin' }, async () => {
  const [api, app, calls, people] = await Promise.all(['ModemDeckAPI', 'ModemDeckApp', 'ModemDeckCallViews', 'ModemDeckPeopleSearch']
    .map(name => readFile(new URL(`../ios/App/App/${name}.swift`, import.meta.url), 'utf8')))
  const recordings = calls.slice(calls.indexOf('struct ModemDeckRecordingsView:'))
  await verify('call-group-stubs.swift', [
    people.replace('import Foundation', ''),
    ...['enum ModemDeckErrorLanguage', 'enum ModemDeckPhoneIdentity', 'func modemDeckCallName(', 'struct ModemDeckCallRecord:',
      'extension Collection where Element == ModemDeckContact'].map(marker => declaration(api, marker)),
    declaration(app, 'enum ModemDeckDateText'),
    declaration(calls, 'struct ModemDeckCallGroup:'),
    '@MainActor\n' + declaration(calls, 'final class ModemDeckCallsFilter:')
  ], {
    '// INSERT_RECORDINGS_METHODS': ['private var filteredRecordings:', 'private func contact(for', 'private func displayName(for']
      .map(marker => declaration(recordings, marker).replace('private ', '')).join('\n')
  })
})

test('conversation read receipts cover historical imports without acknowledging later arrivals', { skip: process.platform !== 'darwin' }, async () => {
  const source = await readFile(new URL('../ios/App/App/ModemDeckCommunicationViews.swift', import.meta.url), 'utf8')
  await verify('message-read-stubs.swift', ['private var readThroughMessageID:', 'private var newestIncomingMessageID:']
    .map(marker => declaration(source, marker).replace('private var', 'var')))
})

test('CallKit end closes locally without an HTTP response and auxiliary timeouts preserve calls', { skip: process.platform !== 'darwin' }, async () => {
  const source = await readFile(new URL('../ios/App/App/ModemDeckNative.swift', import.meta.url), 'utf8')
  await verify('callkit-stubs.swift', [
    'func provider(_ provider: CXProvider, perform action: CXEndCallAction)',
    'func provider(_ provider: CXProvider, timedOutPerforming action: CXAction)',
    'private func endCallVerb(', 'private func isLocalTestCall(',
    'private func reportCallEnded('
  ].map(marker => declaration(source, marker)))
})

test('call termination survives answer races, ambiguous responses and background suspension', { skip: process.platform !== 'darwin' }, async () => {
  const source = await readFile(new URL('../ios/App/App/ModemDeckNative.swift', import.meta.url), 'utf8')
  await verify('call-end-operation-stubs.swift', [declaration(source, '@MainActor\nprivate final class ModemDeckCallEndOperation')])
})

test('an answer that fails on this phone leaves the call to the other devices', { skip: process.platform !== 'darwin' }, async () => {
  const source = await readFile(new URL('../ios/App/App/ModemDeckNative.swift', import.meta.url), 'utf8')
  const methods = ['func provider(_ provider: CXProvider, perform action: CXAnswerCallAction)', 'private func performAnswer(',
    'func provider(_ provider: CXProvider, perform action: CXEndCallAction)', 'func provider(_ provider: CXProvider, timedOutPerforming action: CXAction)',
    'private func endCallVerb(', 'private func sendEndCallAction(', 'private func installPendingCallEnd(', 'private func isLocalTestCall(',
    'private func finishProviderCallAction(']
  await verify('answer-failure-stubs.swift', ['struct ModemDeckCredential:', 'private struct ModemDeckCallEndIntent:',
    '@MainActor\nprivate final class ModemDeckCallEndOperation'].map(marker => declaration(source, marker)),
  { '// INSERT_COORDINATOR_METHODS': methods.map(marker => declaration(source, marker).replace('private func', 'func')).join('\n') })
})

test('in-app hangup interrupts answering and ignores errors for an ended call', { skip: process.platform !== 'darwin' }, async () => {
  const source = await readFile(new URL('../ios/App/App/ModemDeckSession.swift', import.meta.url), 'utf8')
  await verify('call-controller-stubs.swift', ['func end() async', 'private func perform(']
    .map(marker => declaration(source, marker)))
})

test('outgoing media completions cannot revive a removed call', { skip: process.platform !== 'darwin' }, async () => {
  const source = await readFile(new URL('../ios/App/App/ModemDeckNative.swift', import.meta.url), 'utf8')
  await verify('call-outgoing-stubs.swift', [declaration(source, 'audioSession.onBecameActive = { [weak self, weak audioSession] in'), declaration(source, 'let connected: ModemDeckCallAudioSession.ConnectionCompletion =').replace('let connected: ModemDeckCallAudioSession.ConnectionCompletion =', 'pending =')])
})

test('a ringing or unfollowed call is read from the server and an unanswered ring is bounded', { skip: process.platform !== 'darwin' }, async () => {
  const source = await readFile(new URL('../ios/App/App/ModemDeckNative.swift', import.meta.url), 'utf8')
  const output = await verify('call-ring-backstop-stubs.swift', [
    'private func isRingingIncomingCall(', 'private func scheduleRingTimeout(', 'private func needsCallStatePoll(',
    'private func scheduleCallStatePoll(', 'private func pollCallState('
  ].map(marker => declaration(source, marker).replace('private func', 'func')))
  assert.match(output, /ring backstop regressions passed/)

  // The product bounds: a ring cap well past normal network ringing, a poll faster than a person gives up.
  const ringTimeout = Number(source.match(/static let incomingRingTimeout: TimeInterval = (\d+)/)?.[1])
  const pollInterval = Number(source.match(/static let callStatePollInterval: TimeInterval = (\d+)/)?.[1])
  assert.ok(ringTimeout >= 60 && ringTimeout <= 180, `ring timeout ${ringTimeout}`)
  assert.ok(pollInterval > 0 && pollInterval <= 10, `poll interval ${pollInterval}`)

  // Push, stream, poll and bound each close the call: a reported real call starts the bound and the
  // poll, a lost stream polls every call, and cleanup cancels both.
  const incoming = declaration(source, 'private func reportIncomingCall(')
  assert.match(incoming, /startRuntimeCallStream\(forceRestart: true\)\s*self\.scheduleRingTimeout\(uuid\)\s*self\.scheduleCallStatePoll\(uuid\)/)
  assert.match(declaration(source, 'private func scheduleRuntimeCallReconnect('), /for uuid in Array\(callIDsByUUID\.keys\) \{ scheduleCallStatePoll\(uuid\) \}/)
  const cleanup = declaration(source, 'private func cleanupCall(')
  assert.match(cleanup, /ringTimeouts\.removeValue\(forKey: uuid\)\?\.cancel\(\)/)
  assert.match(cleanup, /callStatePolls\.removeValue\(forKey: uuid\)\?\.cancel\(\)/)
  assert.match(declaration(source, 'private func handleVoIPPush('), /payload\["modemdeck_call_end"\][\s\S]*reportTerminalCall/)
})

test('a call is followed from the moment it is placed until it has really ended', { skip: process.platform !== 'darwin' }, async () => {
  const source = await readFile(new URL('../ios/App/App/ModemDeckNative.swift', import.meta.url), 'utf8')
  const methods = ['func applicationDidBecomeActive()', 'func connectionMayBeAvailable()', 'private func startRuntimeCallStream(',
    'private func acceptRuntimeCallState(', 'private func scheduleRuntimeCallReconnect()', 'private func stopRuntimeCallStream()',
    'private func reconcileRuntimeCall(', 'private func primaryCallUUID(', 'private func isRingingIncomingCall(',
    'private func needsCallStatePoll(', 'private func scheduleCallStatePoll(', 'private func pollCallState(']
    .map(marker => declaration(source, marker).replace('private func', 'func'))
  const reason = source.slice(source.indexOf('        from call: ModemDeckRuntimeCallState,\n        uuid: UUID\n    ) -> CXCallEndedReason {'))
  methods.push('func callEndedReason(\n' + declaration(reason, '        from call: ModemDeckRuntimeCallState,'))
  await verify('call-follow-stubs.swift', [declaration(source, 'struct ModemDeckRuntimeCallState:'), ...methods])
})

test('a second call is declined locally and the current call and stream target are deterministic', { skip: process.platform !== 'darwin' }, async () => {
  const source = await readFile(new URL('../ios/App/App/ModemDeckNative.swift', import.meta.url), 'utf8')
  const output = await verify('call-concurrency-stubs.swift', [
    'private func primaryCallUUID(', 'private func currentCallStatePayload(', 'private func declineConcurrentCall('
  ].map(marker => declaration(source, marker).replace('private func', 'func')))
  assert.match(output, /call concurrency regressions passed/)

  // Before a new call claims its UUID, any existing or starting call sends the push to the decline.
  const incoming = declaration(source, 'private func reportIncomingCall(')
  const beforeClaim = incoming.slice(0, incoming.indexOf('callIDsByUUID[uuid] = callID'))
  assert.match(beforeClaim, /if !callIDsByUUID\.isEmpty \|\| !pendingOutgoingCalls\.isEmpty \{\s*declineConcurrentCall\(/)
  // A decline never asks the server to reject: that would end the call on every ringing device.
  assert.doesNotMatch(declaration(source, 'private func declineConcurrentCall('), /sendCallAction|sendEndCallAction|"reject"/)

  // The stream follows the primary real call and moves to a remaining call when its target ends.
  assert.match(declaration(source, 'private func startRuntimeCallStream('), /guard let target = primaryCallUUID\(realOnly: true\)/)
  assert.match(declaration(source, 'private func cleanupCall('),
    /stopRuntimeCallStream\(\)\s*\} else if endedCallID != nil, endedCallID == runtimeCallTargetID \{[^}]*startRuntimeCallStream\(\)/)
  assert.doesNotMatch(source, /callIDsByUUID\.keys\.first|callIDsByUUID\.first\(where: \{\s*!testCallUUIDs/)
})

test('runtime reconciliation accepts ownership-only changes and rejects obsolete streams', { skip: process.platform !== 'darwin' }, async () => {
  const source = await readFile(new URL('../ios/App/App/ModemDeckNative.swift', import.meta.url), 'utf8')
  await verify('call-state-cursor-stubs.swift', [declaration(source, 'private func acceptRuntimeCallState(').replace('private func', 'func')])
})

test('real and test call ownership heartbeats renew before capture exists', { skip: process.platform !== 'darwin' }, async () => {
  const source = await readFile(new URL('../ios/App/App/ModemDeckCallAudio.swift', import.meta.url), 'utf8')
  // callPath builds its segment with the shared path-segment function.
  const api = await readFile(new URL('../ios/App/App/ModemDeckAPI.swift', import.meta.url), 'utf8')
  await verify('call-heartbeat-stubs.swift', ['func startControlHeartbeat()', 'private func startLeaseHeartbeat()', 'private func callPath(']
    .map(marker => declaration(source, marker)).concat(declaration(api, 'func modemDeckPathSegment(')))
})

test('persisted hangups recover only with the original credential and reconcile before sending', { skip: process.platform !== 'darwin' }, async () => {
  const source = await readFile(new URL('../ios/App/App/ModemDeckNative.swift', import.meta.url), 'utf8')
  const declarations = ['struct ModemDeckCredential:', 'private struct ModemDeckCallEndIntent:']
    .map(marker => declaration(source, marker))
  // Types live outside the coordinator; the fixture inserts the actual recovery method separately.
  const recovery = declaration(source, 'private func resumePendingCallEnds()').replace('private func', 'func')
  await verify('call-end-recovery-stubs.swift', [declarations.join('\n') + '\n' + recoveryFixture(recovery)])
})

function recoveryFixture(method) {
  return `private final class Recovery {\n${method}\n` + `
    var credential: ModemDeckCredential?
    var pendingEndIntents: [UUID: ModemDeckCallEndIntent] = [:]
    var pendingCallEnds: [UUID: Operation] = [:]
    var installed: [UUID] = [], remembered: [UUID] = []
    var backgrounds = 0
    func loadCredential() -> ModemDeckCredential? { credential }
    func rememberEndedCall(_ uuid: UUID) { remembered.append(uuid) }
    func beginCallEndBackgroundTask(_ uuid: UUID) { backgrounds += 1 }
    func finishCallEndBackgroundTask(_ uuid: UUID) {}
    func installPendingCallEnd(_ intent: ModemDeckCallEndIntent, credential: ModemDeckCredential, reconcileFirst: Bool) {
        precondition(reconcileFirst)
        installed.append(intent.uuid)
        pendingCallEnds[intent.uuid] = Operation()
    }
}`
}

test('CallKit repeated answers share permission and connection outcomes without reconnecting active calls', { skip: process.platform !== 'darwin' }, async () => {
  const source = await readFile(new URL('../ios/App/App/ModemDeckNative.swift', import.meta.url), 'utf8')
  await verify('callkit-answer-stubs.swift', [
    'func provider(_ provider: CXProvider, perform action: CXAnswerCallAction)',
    'private func finishProviderCallAction(', 'private func isLocalTestCall('
  ].map(marker => declaration(source, marker)))
})


test('WSS audio framing validates header, limits, byte order and wrapping counters', { skip: process.platform !== 'darwin' }, async () => {
  const source = await readFile(new URL('../ios/App/App/ModemDeckCallAudio.swift', import.meta.url), 'utf8')
  await verify('audio-packet-stubs.swift', [declaration(source, 'struct ModemDeckAudioPacket {')])
})


test('transient server media errors recover transport without ending the call', { skip: process.platform !== 'darwin' }, async () => {
  const source = await readFile(new URL('../ios/App/App/ModemDeckCallAudio.swift', import.meta.url), 'utf8')
  await verify('media-error-stubs.swift', [declaration(source, 'private func handleServerError(')])
})

test('WSS reconnect waits for successful owner cleanup and stops at its deadline', { skip: process.platform !== 'darwin' }, async () => {
  const source = await readFile(new URL('../ios/App/App/ModemDeckCallAudio.swift', import.meta.url), 'utf8')
  await verify('media-release-stubs.swift', [declaration(source, 'private func releaseForReconnect(')])
})


test('a call goes on when its audio connection drops while it rings', { skip: process.platform !== 'darwin' }, async () => {
  const source = await readFile(new URL('../ios/App/App/ModemDeckCallAudio.swift', import.meta.url), 'utf8')
  await verify('media-reconnect-stubs.swift', ['struct ModemDeckActiveCallsResponse:', 'func applyRuntimeState(phase: String)', 'private func transportFailed(',
    'private func allowReconnect(', 'private func releaseForReconnect(', 'private func probeForReconnect('].map(marker => declaration(source, marker).replace('private func', 'func')))
})

test('repeated early ready/errors preserve the retry budget until duplex media stabilizes', { skip: process.platform !== 'darwin' }, async () => {
  const source = await readFile(new URL('../ios/App/App/ModemDeckCallAudio.swift', import.meta.url), 'utf8')
  await verify('media-health-stubs.swift', ['struct ModemDeckMediaRecoveryHealth {',
    'private func markSocketReady(', 'private func clearRecoveryAfterStableMedia('].map(marker => declaration(source, marker)))
})


test('transport failure accounts queued media and exhausted recovery reports failure rather than remote hangup', { skip: process.platform !== 'darwin' }, async () => {
  const source = await readFile(new URL('../ios/App/App/ModemDeckCallAudio.swift', import.meta.url), 'utf8')
  await verify('media-transport-stubs.swift', ['private func transportFailed(', 'private func allowReconnect(']
    .map(marker => declaration(source, marker)))
})


test('durable SSE revisions refresh history after call end and recording finalization without losing in-flight invalidations', { skip: process.platform !== 'darwin' }, async () => {
  const source = await readFile(new URL('../ios/App/App/ModemDeckSession.swift', import.meta.url), 'utf8')
  const methods = ['private func startRuntimeEvents()', 'private func scheduleRuntimeEventsReconnect()',
    'private func stopRuntimeEvents(', 'private func acceptRuntimeHeartbeat(', 'private func acceptRuntimeEvent(',
    'private func requestRuntimeCollectionsRefresh()', 'func refreshCollections()']
    .map(marker => declaration(source, marker).replace('private func', 'func'))
  const api = await readFile(new URL('../ios/App/App/ModemDeckAPI.swift', import.meta.url), 'utf8')
  // Reconnect delays come from the shared backoff schedule.
  const recovery = await readFile(new URL('../ios/App/App/ModemDeckConnectionRecovery.swift', import.meta.url), 'utf8')
  await verify('runtime-history-stubs.swift', [
    declaration(recovery, 'enum ModemDeckBackoff'),
    declaration(source, 'struct ModemDeckRuntimeDataWatermark'),
    ...['struct ModemDeckCapabilities:', 'struct ModemDeckLineCapabilities:', 'struct ModemDeckLine:', 'struct ModemDeckLineSettings:',
      'struct ModemDeckSystemSettings:', 'struct ModemDeckBootstrap:', 'extension ModemDeckBootstrap'].map(marker => declaration(api, marker)),
    `@MainActor final class Store {\n${runtimeStoreFields}\n${['func load()', 'private func finishWaitingLoads()', 'func clear()'].map(marker => declaration(source.slice(source.indexOf('final class ModemDeckCallsStore:')), marker)).join('\n')}\n}`,
    `@MainActor final class Controller {\n${methods.join('\n')}\n${runtimeControllerFields}\n}`
  ])
})

const runtimeControllerFields = `
  var phase = Phase.paired
  var bootstrap: ModemDeckBootstrap?
  var runtimeForeground = true
  var runtimeEventStream: ModemDeckRuntimeCallStream?
  var runtimeEventGeneration = 0
  var runtimeReconnectWorkItem: DispatchWorkItem?
  var runtimeReconnectAttempts = 0
  var runtimeWatermark = ModemDeckRuntimeDataWatermark()
  var runtimeCollectionsTask: Task<Void, Never>?
  var runtimeCollectionsGeneration = 0
  var runtimeReloadRequested = false
  let credentialStore = CredentialStore()
  let contactsStore = Store()
  let messagesStore = Store()
  let callsStore = Store()
  var revoked = false
  func handleAuthenticationFailure() async { revoked = true; phase = .unpaired }
  var callModeReads = 0
  func loadIncomingCallMode() async { callModeReads += 1 }
`

test('a line that was picked for a call or a message is never replaced by another SIM', { skip: process.platform !== 'darwin' }, async () => {
  const [session, api, calls, communication] = await Promise.all(['ModemDeckSession', 'ModemDeckAPI', 'ModemDeckCallViews', 'ModemDeckCommunicationViews']
    .map(name => readFile(new URL(`../ios/App/App/${name}.swift`, import.meta.url), 'utf8')))
  const methods = (source, markers) => markers.map(marker => declaration(source, marker).replace('private ', '')).join('\n')
  await verify('line-choice-stubs.swift', ['struct ModemDeckCapabilities:', 'struct ModemDeckLineCapabilities:', 'struct ModemDeckLine:',
    'struct ModemDeckLineSettings:', 'struct ModemDeckSystemSettings:', 'struct ModemDeckBootstrap:', 'extension ModemDeckBootstrap',
    'extension Collection where Element == ModemDeckLine']
    .map(marker => declaration(api, marker)), {
    '// INSERT_CONTROLLER_METHODS': methods(session, ['var voiceDialLines: [ModemDeckLine]', 'func voiceDialLine(preferredID',
      'func requestDial(', 'func startCall(']),
    '// INSERT_DIALER_METHODS': methods(calls.slice(calls.indexOf('struct ModemDeckDialerView:')),
      ['private var lines: [ModemDeckLine]', 'private var selectedLine: ModemDeckLine?', 'private func chooseLine()',
        'private var messageLineID: String?']),
    '// INSERT_DIRECT_MESSAGE_METHODS': methods(communication.slice(communication.indexOf('struct ModemDeckDirectMessageView:')),
      ['private var lines: [ModemDeckLine]', 'private var line: ModemDeckLine?', 'private var lineReady: Bool']),
    '// INSERT_NEW_MESSAGE_METHODS': methods(communication.slice(communication.indexOf('struct ModemDeckNewMessageView:')),
      ['private var lines: [ModemDeckLine]', 'private var selectedLine: ModemDeckLine?', 'private func setRecipient(', 'private func chooseLine('])
  })
})

test('whoever the dialer names is the one it calls, also from a SIM of another country', { skip: process.platform !== 'darwin' }, async () => {
  const [api, calls] = await Promise.all(['ModemDeckAPI', 'ModemDeckCallViews']
    .map(name => readFile(new URL(`../ios/App/App/${name}.swift`, import.meta.url), 'utf8')))
  const dialer = calls.slice(calls.indexOf('struct ModemDeckDialerView:'))
  await verify('dial-number-stubs.swift', [
    ...['struct ModemDeckContactPhone:', 'struct ModemDeckContact:', 'extension Collection where Element == ModemDeckContact',
      'enum ModemDeckPhoneIdentity'].map(marker => declaration(api, marker)),
    ...['enum ModemDeckDialTargetError:', 'struct ModemDeckDialTarget', 'func normalizeModemDeckDialTarget('].map(marker => declaration(calls, marker))
  ], {
    '// INSERT_DIALER_METHODS': [...dialer.matchAll(/ {4}private var (matched\w+|dialTarget|canDial):/g)].map(([marker]) => marker.trim())
      .concat('private func startCall()').map(marker => declaration(dialer, marker).replace('private ', '')).join('\n')
  })
})

test('a new contact number starts in the country of the default line, and a refused one is found again', { skip: process.platform !== 'darwin' }, async () => {
  const api = await readFile(new URL('../ios/App/App/ModemDeckAPI.swift', import.meta.url), 'utf8')
  await verify('contact-number-stubs.swift', ['struct ModemDeckCapabilities:', 'struct ModemDeckLineCapabilities:', 'struct ModemDeckLine:',
    'struct ModemDeckLineSettings:', 'struct ModemDeckSystemSettings:', 'struct ModemDeckBootstrap:', 'extension ModemDeckBootstrap',
    'enum ModemDeckErrorLanguage', 'enum ModemDeckAPIError:', 'struct ModemDeckServerError:'].map(marker => declaration(api, marker)))
})

test('a call from a hidden number says so and leaves nothing to copy, and a failed call says so in words', { skip: process.platform !== 'darwin' }, async () => {
  const [api, calls] = await Promise.all(['ModemDeckAPI', 'ModemDeckCallViews']
    .map(name => readFile(new URL(`../ios/App/App/${name}.swift`, import.meta.url), 'utf8')))
  await verify('call-name-stubs.swift', [
    ...['enum ModemDeckErrorLanguage', 'enum ModemDeckAPIError:', 'struct ModemDeckServerError:', 'func modemDeckCallName(',
      'struct ModemDeckCallRecord:', 'struct ModemDeckRecordingCall:'].map(marker => declaration(api, marker)),
    declaration(calls, 'extension ModemDeckSessionController')
  ])
})

test('do not disturb is read again after a failure, for every line and only by who may', { skip: process.platform !== 'darwin' }, async () => {
  const [api, session] = await Promise.all(['ModemDeckAPI', 'ModemDeckSession']
    .map(name => readFile(new URL(`../ios/App/App/${name}.swift`, import.meta.url), 'utf8')))
  await verify('incoming-mode-stubs.swift', [
    ...['struct ModemDeckGlobalCallSettings:', 'struct ModemDeckLineIncomingCalls:'].map(marker => declaration(api, marker)),
    '@MainActor\n' + declaration(session, 'final class ModemDeckIncomingCallModeStore:'),
    declaration(session, 'enum ModemDeckIncomingCallPolicyText')
  ])
})

test('opened call and recording details resolve updates through their existing collection owner', { skip: process.platform !== 'darwin' }, async () => {
  const source = await readFile(new URL('../ios/App/App/ModemDeckCallViews.swift', import.meta.url), 'utf8')
  await verify('runtime-detail-stubs.swift', [
    `struct CallDetail { let group: ModemDeckCallGroup; let store: Store;\n${declaration(source, 'private var recordings: [ModemDeckRecording]').replace('private var', 'var')}\n}`,
    `struct RecordingDetail { let initialRecording: ModemDeckRecording; let store: Store;\n${declaration(source, 'private var recording: ModemDeckRecording').replace('private var', 'var')}\n}`
  ])
})

test('a recording is shared as a file named after the other side and the time, and read only once', { skip: process.platform !== 'darwin' }, async () => {
  const [app, calls] = await Promise.all(['ModemDeckApp', 'ModemDeckCallViews']
    .map(name => readFile(new URL(`../ios/App/App/${name}.swift`, import.meta.url), 'utf8')))
  await verify('shared-recording-stubs.swift', [declaration(app, 'enum ModemDeckDateText'), declaration(calls, 'extension ModemDeckRecording {')], {
    '// INSERT_PLAYER_METHODS': ['private func audio() async throws', 'func file(named']
      .map(marker => declaration(calls, marker).replace('private ', '')).join('\n')
  })
})

const runtimeStoreFields = `
  var calls: [Int] = [], recordings: [Int] = []
  var loading = false, lastLoadSucceeded = false, reloadRequested = false
  var revision = 0, scope = 0
  var errorMessage = ""
  var reloadWaiters: [CheckedContinuation<Void, Never>] = []
  let api = HistoryAPI()
  var loads: Int { api.loads }
  var fail: Bool { get { api.fail } set { api.fail = newValue } }
  var block: Bool { get { api.block } set { api.block = newValue } }
  var continuation: CheckedContinuation<Void, Never>? { api.gates.values.first }
  func release() { api.block = false; let gates = api.gates; api.gates.removeAll(); gates.values.forEach { $0.resume() } }
`


test('pairing keeps only a credential made for this phone, late responses of an old pairing change nothing, and a server that answers is not offline', { skip: process.platform !== 'darwin' }, async () => {
  const source = await readFile(new URL('../ios/App/App/ModemDeckAPI.swift', import.meta.url), 'utf8')
  // The error body is read by the product's ModemDeckServerError.
  await verify('pairing-request-stubs.swift', ['func pair(with', 'func verify(', 'private func decode<', 'private func data(',
    'private func isCurrentCredential(', 'private func reportConnectivity(', 'struct ModemDeckServerError:']
    .map(marker => declaration(source, marker).replace('private func', 'func')))
})


test('call end presentation separates local media stop from confirmation, freezes duration and cannot dismiss a replacement call', { skip: process.platform !== 'darwin' }, async () => {
  const source = await readFile(new URL('../ios/App/App/ModemDeckSession.swift', import.meta.url), 'utf8')
  await verify('call-end-presentation-stubs.swift', [
    declaration(source, 'struct ModemDeckPresentedCall:'), declaration(source, 'struct ModemDeckEndedCall:'),
    `@MainActor final class Controller {\n${endingControllerFields}\n${['func callStateDidChange(', 'func callTerminationDidChange(',
      'private func applyCallTermination(', 'private func presentEndedCall(', 'private func scheduleEndedCallDismissal()',
      'func closeEndedCall()', 'func dismissEndedCall()', 'func end()', 'private func resetCallState()', 'private func prepareForNewCall(']
      .map(marker => declaration(source, marker).replace('private func', 'func')).join('\n')}\n}`
  ])
})

const endingControllerFields = `
 var call: ModemDeckPresentedCall?, endedCall: ModemDeckEndedCall?
 var endedCallClosing = false, busy = false, ending = false, muteBusy = false, recordingBusy = false, dtmfBusy = false
 var recordingEnabled = false, recordingReady = false
 var recordingStatus = "off", errorMessage = "", connectionFailureMessage = "", testCallResult = "", recordingSnapshotCallID = ""
 var recordingGeneration = 0, endedCallGeneration = 0
 var endedCallDismissWorkItem: DispatchWorkItem?
 var localEndRequestedCallID: String?
 var lastTerminationStatus: (callID: String, status: String)?
 var dtmfQueue: [String] = []
 var visibleCall: ModemDeckPresentedCall? { call ?? endedCall?.call }
 func reconcileRecording(for call: ModemDeckPresentedCall) { recordingReady = true }
`

test('native termination owner publishes pending after local teardown and confirms only its original pairing', { skip: process.platform !== 'darwin' }, async () => {
  const source = await readFile(new URL('../ios/App/App/ModemDeckNative.swift', import.meta.url), 'utf8')
  await verify('call-end-owner-stubs.swift', [declaration(source, 'private struct ModemDeckCallEndIntent:'),
    declaration(source, '@MainActor\nprivate final class ModemDeckCallEndOperation'),
    `@MainActor private final class Coordinator {\n${endingOwnerFields}\n${['private func installPendingCallEnd(', 'private func publishCallTermination(', 'private func cleanupCall(']
      .map(marker => declaration(source, marker).replace('private func', 'func')).join('\n')}\n}`
  ])
})

const endingOwnerFields = `
 struct CallControlTarget { let callID: String; let credential: ModemDeckCredential }
 var credential = ModemDeckCredential(token: "old")
 var pendingCallEnds: [UUID: ModemDeckCallEndOperation] = [:]
 var pendingEndIntents: [UUID: ModemDeckCallEndIntent] = [:]
 var answerRequestsInFlight = Set<UUID>()
 var callIDsByUUID: [UUID: String] = [:]
 var presentedCalls: [UUID: PresentedCall] = [:]
 var audioTestCallUUIDs = Set<UUID>(), testCallUUIDs = Set<UUID>()
 var answeredCallUUIDs = Set<UUID>(), answerRequestedCallUUIDs = Set<UUID>()
 var outgoingCallUUIDs = Set<UUID>(), mutedCallUUIDs = Set<UUID>()
 var preparationCallUUIDs = Set<UUID>()
 var preferredRecordingByUUID: [UUID: Bool] = [:]
 var callAudioSessions: [UUID: Audio] = [:]
 var testCallTimeouts: [UUID: DispatchWorkItem] = [:]
 var ringTimeouts: [UUID: DispatchWorkItem] = [:]
 var callStatePolls: [UUID: DispatchWorkItem] = [:]
 var runtimeCallTargetID: String?
 let testCallTone = Audio()
 var callStateObserver: Observer? = Observer()
 var readCompletion: ((Result<ModemDeckCallEndOperation.Observation, Error>) -> Void)?
 var saves = 0, backgrounds = 0
 func loadCredential() -> ModemDeckCredential? { credential }
 func sendCallAction(verb: String, callUUID: UUID, operationID: String, target: CallControlTarget, completion: @escaping (Result<Void, Error>) -> Void) { completion(.success(())) }
 func readCallEndState(target: CallControlTarget, completion: @escaping (Result<ModemDeckCallEndOperation.Observation, Error>) -> Void) { readCompletion = completion }
 func savePendingEndIntents() { saves += 1 }
 func beginCallEndBackgroundTask(_ uuid: UUID) { backgrounds += 1 }
 func finishCallEndBackgroundTask(_ uuid: UUID) { backgrounds -= 1 }
 func settleProviderCallActions(for uuid: UUID) {}
 func failRequestedCallActions(_ error: Error, for uuid: UUID) {}
 func rememberEndedCall(_ uuid: UUID) {}
 func stopRuntimeCallStream() {}
 func startRuntimeCallStream() {}
 func currentCallStatePayload() -> [String: Any] { ["state": "idle"] }
 func publishCallState() { callStateObserver?.callStateDidChange(currentCallStatePayload()) }
`


test('late mute, DTMF and recording completions cannot change a replacement call', { skip: process.platform !== 'darwin' }, async () => {
  const source = await readFile(new URL('../ios/App/App/ModemDeckSession.swift', import.meta.url), 'utf8')
  await verify('call-control-scope-stubs.swift', [
    `@MainActor final class Controller {\n${controlScopeFields}\n${['private struct DTMFRequest:', 'func setMuted(', 'func enqueueDTMF(', 'private func drainDTMFQueue()',
      'func toggleRecording()', 'private func acceptRecordingState(', 'private func prepareForNewCall('].map(marker => declaration(source, marker).replace('private struct', 'struct').replace('private func', 'func')).join('\n')}\n}`
  ])
})

const controlScopeFields = `
 var call: Call? = Call(callID: "old")
 var busy = false, ending = false, muteBusy = false, dtmfBusy = false, recordingBusy = false, recordingReady = true, recordingEnabled = false
 var recordingGeneration = 0, recordingStatus = "off", errorMessage = "", recordingSnapshotCallID = ""
 var outgoingRecordingSnapshots: [String: Bool] = [:], pendingOutgoingRecording: Bool?
 var dtmfQueue: [DTMFRequest] = []
 let api = RecordingAPI()
 var recordingReads = 0
 func refreshRecordingState(callID: String) async { recordingReads += 1 }
 func reconcileRecording(for call: ModemDeckPresentedCall) { recordingReady = true }
`

test('outgoing reservation commits only after WSS, local engine and server uplink, and cancellation is terminal', { skip: process.platform !== 'darwin' }, async () => {
  const source = await readFile(new URL('../ios/App/App/ModemDeckCallAudio.swift', import.meta.url), 'utf8')
  const output = await verify('outgoing-preparation-stubs.swift', [declaration(source, 'struct ModemDeckOutgoingPreparationGate')])
  assert.match(output, /outgoing-preparation-ok/)
})

test('shared native source rings for remote ringing only and audible early media permanently suppresses the tone', { skip: process.platform !== 'darwin' }, async () => {
  const source = await readFile(new URL('../ios/App/App/ModemDeckCallAudio.swift', import.meta.url), 'utf8')
  const output = await verify('ringback-stubs.swift', [declaration(source, 'private final class ModemDeckRingbackRenderer')])
  assert.match(output, /ringback-ok/)
})

test('message stream reconnects catch up once and direct-message input survives the conversation handoff', { skip: process.platform !== 'darwin' }, async () => {
  const source = await readFile(new URL('../ios/App/App/ModemDeckSession.swift', import.meta.url), 'utf8')
  const output = await verify('message-sync-stubs.swift', [
    'struct ModemDeckMessageStreamResync', 'func modemDeckHandOffDirectDraft('
  ].map(marker => declaration(source, marker)))
  assert.equal(output.trim(), 'ok')
})

test('session and direct-message view wire the resync and draft handoff', async () => {
  const [session, communication, native] = await Promise.all([
    readFile(new URL('../ios/App/App/ModemDeckSession.swift', import.meta.url), 'utf8'),
    readFile(new URL('../ios/App/App/ModemDeckCommunicationViews.swift', import.meta.url), 'utf8'),
    readFile(new URL('../ios/App/App/ModemDeckNative.swift', import.meta.url), 'utf8')
  ])
  const start = declaration(session, 'private func startMessageEvents()')
  assert.match(start, /onOpen: \{[\s\S]*?messageStreamResync\.streamEstablished\(\)[\s\S]*?requestLiveMessageRefresh\(\)/)
  assert.match(start, /guard status != 401, status != 403 else \{ return \}\s*\n\s*self\.messageStreamResync\.streamDropped\(\)/)
  assert.match(start, /if event == "sms" \{ self\.requestLiveMessageRefresh\(\) \}/)
  assert.doesNotMatch(start, /event == "heartbeat"/)
  assert.match(declaration(session, 'private func stopMessageEvents()'), /messageStreamResync\.reset\(\)/)
  assert.match(native, /if accepted \{\s*onOpen\?\(\)/)

  const direct = declaration(communication, 'struct ModemDeckDirectMessageView')
  // The sent text leaves the editor when it becomes a bubble, before the request starts, so
  // nothing typed during the send is ever cleared by its completion.
  const tap = declaration(direct, 'private func send()')
  assert.ok(tap.indexOf('draft.write("")') < tap.indexOf('deliver(message'))
  assert.doesNotMatch(declaration(direct, 'private func deliver('), /draft\.write\(/, 'only the hand-off empties the editor')
  const handOff = declaration(direct, 'private func showConversation(')
  assert.ok(
    handOff.indexOf('modemDeckHandOffDirectDraft(typed: draft.text') < handOff.indexOf('thread = target'),
    'typed text moves to the conversation draft before the editor is replaced'
  )
})

test('a section keeps one path of open pages in both layouts', { skip: process.platform !== 'darwin' }, async () => {
  const [app, routes] = await Promise.all(['ModemDeckApp', 'ModemDeckListInteraction']
    .map(name => readFile(new URL(`../ios/App/App/${name}.swift`, import.meta.url), 'utf8')))
  await verify('section-navigation-stubs.swift', [
    declaration(routes, 'enum ModemDeckRoute'), '@MainActor\n' + declaration(app, 'final class ModemDeckSectionNavigation')
  ])
})

test('people are found by name, pinyin, initials or number, as on the Web', { skip: process.platform !== 'darwin' }, async () => {
  const [api, people, calls, communication] = await Promise.all(['ModemDeckAPI', 'ModemDeckPeopleSearch', 'ModemDeckCallViews', 'ModemDeckCommunicationViews']
    .map(name => readFile(new URL(`../ios/App/App/${name}.swift`, import.meta.url), 'utf8')))
  const methods = (view, markers) => {
    const source = communication.slice(communication.indexOf(`struct ${view}:`))
    return markers.map(marker => declaration(source, marker).replace('private ', '')).join('\n')
  }
  await verify('people-search-stubs.swift', [
    ...['enum ModemDeckPhoneIdentity', 'enum ModemDeckDelivery:', 'struct ModemDeckContactPhone:', 'struct ModemDeckContact:',
      'extension Collection where Element == ModemDeckContact', 'struct ModemDeckMessageThread:'].map(marker => declaration(api, marker)),
    people.replace('import Foundation', ''),
    ...['private enum ModemDeckDialKey', 'struct ModemDeckDialSuggestion:', 'private extension ModemDeckNameForms',
      'extension Array where Element == ModemDeckContact'].map(marker => declaration(calls, marker))
  ], {
    '// INSERT_CONTACTS_METHODS': methods('ModemDeckContactsView', ['private var filteredContacts:']),
    '// INSERT_MESSAGES_METHODS': methods('ModemDeckMessagesView', ['private var filteredThreads:', 'private func contact(for', 'private func displayName(for'])
  })
})

test('a row of a list names its line only while another one is in use', { skip: process.platform !== 'darwin' }, async () => {
  const [api, communication, calls] = await Promise.all(['ModemDeckAPI', 'ModemDeckCommunicationViews', 'ModemDeckCallViews']
    .map(name => readFile(new URL(`../ios/App/App/${name}.swift`, import.meta.url), 'utf8')))
  const row = (source, view) => declaration(source.slice(source.indexOf(`struct ${view}:`)), 'private var line: ModemDeckLine?').replace('private ', '')
  await verify('line-name-stubs.swift', ['struct ModemDeckCapabilities:', 'struct ModemDeckLineCapabilities:', 'struct ModemDeckLine:',
    'struct ModemDeckLineSettings:', 'struct ModemDeckSystemSettings:', 'struct ModemDeckBootstrap:', 'extension ModemDeckBootstrap']
    .map(marker => declaration(api, marker)), {
    '// INSERT_MESSAGE_ROW': row(communication, 'ModemDeckMessageThreadRow'),
    '// INSERT_CALL_ROW': row(calls, 'ModemDeckCallRecordRow'),
    '// INSERT_RECORDING_ROW': row(calls, 'ModemDeckRecordingRow')
  })
})

test('a message comes with its code and its web addresses, each in its place', { skip: process.platform !== 'darwin' }, async () => {
  const [api, session] = await Promise.all(['ModemDeckAPI', 'ModemDeckSession']
    .map(name => readFile(new URL(`../ios/App/App/${name}.swift`, import.meta.url), 'utf8')))
  await verify('message-content-stubs.swift', [
    ...['enum ModemDeckDelivery:', 'struct ModemDeckMessageLink:', 'struct ModemDeckMessage:'].map(marker => declaration(api, marker)),
    declaration(session, 'struct ModemDeckConversationEntry:')
  ])
})

test('a text is looked for in every message, once it is typed, and what was found waits for whoever comes back', { skip: process.platform !== 'darwin' }, async () => {
  const session = await readFile(new URL('../ios/App/App/ModemDeckSession.swift', import.meta.url), 'utf8')
  await verify('message-search-stubs.swift', ['@MainActor\n' + declaration(session, 'final class ModemDeckMessageSearch:')])
})
