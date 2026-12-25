import { readFile } from 'node:fs/promises'
import https from 'node:https'

function argument(name, fallback = '') {
  const index = process.argv.indexOf(name)
  return index >= 0 ? process.argv[index + 1] || '' : fallback
}

const certificatePath = argument('--cert')
const keyPath = argument('--key')
const port = Number(argument('--port', '8443'))
const token = process.env.MODEMDECK_UAT_TOKEN || ''
const mutable = process.argv.includes('--mutable')
let online = true

// 本地 UAT fixture 仅使用文档保留号码与合成标识，不包含真实个人信息。

if (!certificatePath || !keyPath || !Number.isSafeInteger(port) || port < 1 || port > 65535) {
  throw new Error('Usage: node scripts/uat-mock-server.mjs --cert CERT --key KEY [--port 8443]')
}
if (!/^md_ios_[A-Za-z0-9_-]{43}$/.test(token)) {
  throw new Error('MODEMDECK_UAT_TOKEN must be a valid disposable iOS pairing token')
}

const pageMeta = { limit: 50, next_cursor: '', has_more: false }
const bootstrap = {
  capabilities: {
    agent_connected: true,
    dial: true,
    message: true,
    wss_audio: true,
    device_control: false,
    volte_control: false,
    vowifi_control: false,
    unavailable_reasons: {}
  },
  lines: [
    {
      id: 'uat-line-a',
      phone_number: '+1 202 555 0100',
      operator: 'Example Mobile',
      home_country_iso: 'US',
      serving_operator_name: 'Example Mobile',
      registration_state: 'registered',
      roaming: false,
      device_name: 'UAT modem',
      line_label: 'Line A',
      line_color: 'teal',
      state: 'registered',
      signal_quality: 82,
      capabilities: {
        modem: true,
        sim: true,
        voice: true,
        messaging: true,
        media: true,
        dial: true,
        answer_call: true,
        reject_call: true,
        hangup_call: true,
        send_dtmf: true,
        send_message: true
      }
    }
  ],
  line_catalog: [],
  line_settings: { default_line_id: 'uat-line-a', revision: 1 },
  system_settings: { language: 'zh-CN', revision: 1 }
}
bootstrap.line_catalog = bootstrap.lines

const contacts = [
  {
    id: 'uat-contact-example',
    display_name: '示例联系人',
    avatar: '',
    notes: '仅用于本机界面测试',
    preferred_line_id: 'uat-line-a',
    favorite: true,
    revision: 1,
    created_at: '2026-08-09T08:00:00Z',
    updated_at: '2026-08-09T08:00:00Z',
    phones: [
      {
        id: 'uat-phone-example',
        label: 'mobile',
        original_number: '+1 202 555 0101',
        canonical_e164: '+12025550101',
        region: 'US',
        primary: true
      }
    ]
  }
]

const threads = [
  {
    key: 'uat-line-a:+12025550101',
    line_id: 'uat-line-a',
    peer: '+1 202 555 0101',
    contact_id: 'uat-contact-example',
    contact_name: '示例联系人',
    last_message_id: 30,
    last_timestamp: '2026-08-09T08:32:00Z',
    last_content: '第三条未读 UAT 消息。',
    unread_count: 3,
    first_unread_message_id: 28,
    marked_unread: false,
    favorite: true
  },
  {
    key: 'uat-line-a:UAT-SERVICE',
    line_id: 'uat-line-a',
    peer: 'UAT-SERVICE',
    last_message_id: 31,
    last_timestamp: '2026-08-09T08:33:00Z',
    last_content: '未绑定发送方 UAT 消息。',
    unread_count: 0,
    first_unread_message_id: null,
    marked_unread: false,
    favorite: false
  }
]

const messages = [
  ...Array.from({ length: 27 }, (_, index) => {
    const incoming = index % 3 !== 0
    return {
      id: index + 1,
      line_id: 'uat-line-a',
      peer: '+1 202 555 0101',
      direction: incoming ? 'incoming' : 'outgoing',
      content: incoming
        ? `历史 UAT 消息 ${index + 1}`
        : `历史 UAT 回复 ${index + 1}`,
      timestamp: new Date(Date.UTC(2026, 7, index < 12 ? 8 : 9, 8, index)).toISOString(),
      type: incoming ? 1 : 2,
      status: 0,
      delivery_status: incoming ? '' : 'delivered',
      revision: 1
    }
  }),
  ...[28, 29, 30].map(id => ({
    id,
    line_id: 'uat-line-a',
    peer: '+1 202 555 0101',
    direction: 'incoming',
    content: `第 ${id - 27} 条未读 UAT 消息。`,
    timestamp: `2026-08-09T08:${id + 2}:00Z`,
    type: 1,
    status: 0,
    delivery_status: '',
    revision: 1
  }))
]

messages.push({
  id: 31, line_id: 'uat-line-a', peer: 'UAT-SERVICE', direction: 'incoming',
  content: '未绑定发送方 UAT 消息。', timestamp: '2026-08-09T08:33:00Z',
  type: 1, status: 0, delivery_status: '', revision: 1
})

const calls = [
  {
    id: 'uat-call-example',
    line_id: 'uat-line-a',
    direction: 'incoming',
    remote_number: '+1 202 555 0101',
    contact_id: 'uat-contact-example',
    contact_name: '示例联系人',
    started_at: '2026-08-09T07:45:00Z',
    ended_at: '2026-08-09T07:47:05Z',
    duration_seconds: 125,
    missed: false,
    read: true,
    favorite: false
  },
  {
    id: 'uat-call-missed', line_id: 'uat-line-a', direction: 'incoming',
    remote_number: '+1 202 555 0103', started_at: '2026-08-09T07:40:00Z',
    ended_at: '2026-08-09T07:40:30Z', duration_seconds: 0,
    missed: true, read: false, favorite: false
  },
  {
    id: 'uat-call-screened', line_id: 'uat-line-a', direction: 'incoming',
    remote_number: '+1 202 555 0104', started_at: '2026-08-09T07:30:00Z',
    ended_at: '2026-08-09T07:30:02Z', duration_seconds: 0,
    missed: false, do_not_disturb: true, read: true, favorite: false
  }
]

// Incoming-call policy: the account-wide mode and each line's own choice.
const callSettings = { receive_calls: true, revision: 1 }
let role = 'admin'
// What another client changes is announced to every open app.
const runtimeStreams = new Set()
const messageStreams = new Set()
let dataRevision = 0
function announceChange() {
  dataRevision += 1
  const event = { epoch: 'uat', revision: dataRevision, data_revision: dataRevision }
  for (const stream of runtimeStreams) stream.write(`event: state\ndata: ${JSON.stringify(event)}\n\n`)
}
const linePolicies = new Map()
function lineIncomingCalls(lineID) {
  if (!linePolicies.has(lineID)) linePolicies.set(lineID, { policy: 'follow_global', revision: 1 })
  const line = linePolicies.get(lineID)
  // The account-wide do-not-disturb covers every line; a line's own policy adds to it.
  const doNotDisturb = line.policy === 'do_not_disturb' || !callSettings.receive_calls
  return {
    incoming_calls: {
      policy: line.policy,
      revision: line.revision,
      effective_policy: doNotDisturb ? 'do_not_disturb' : 'receive',
      global_receive_calls: callSettings.receive_calls,
      global_revision: callSettings.revision,
      updated_at: '2026-08-09T08:00:00Z',
      // The first line can reject a call; any other only stays silent.
      enforcement: { mode: 'one_shot_reject', available: lineID === 'uat-line-a', config_only: lineID !== 'uat-line-a' }
    }
  }
}
const lineConfigurationPath = /^\/api\/v1\/devices\/([^/]+)\/configuration$/

const recordings = [
  {
    segment: {
      id: 'uat-recording-example',
      call_id: 'uat-call-example',
      segment_index: 1,
      status: 'ready',
      created_at: '2026-08-09T07:45:00Z',
      started_at: '2026-08-09T07:45:03Z',
      ended_at: '2026-08-09T07:47:05Z',
      duration_ms: 122000,
      size_bytes: 48000
    },
    call: {
      id: 'uat-call-example',
      line_id: 'uat-line-a',
      direction: 'incoming',
      remote_number: '+1 202 555 0101',
      contact_id: 'uat-contact-example',
      contact_name: '示例联系人',
      started_at: '2026-08-09T07:45:00Z',
      ended_at: '2026-08-09T07:47:05Z',
      duration_seconds: 125,
      missed: false
    },
    playable: true,
    favorite: false
  }
]

// 30 seconds of a quiet tone, so a recording page can really play.
const recordingAudio = (() => {
  const rate = 8000
  const samples = rate * 30
  const audio = Buffer.alloc(44 + samples * 2)
  audio.write('RIFF', 0)
  audio.writeUInt32LE(36 + samples * 2, 4)
  audio.write('WAVEfmt ', 8)
  audio.writeUInt32LE(16, 16)
  audio.writeUInt16LE(1, 20)
  audio.writeUInt16LE(1, 22)
  audio.writeUInt32LE(rate, 24)
  audio.writeUInt32LE(rate * 2, 28)
  audio.writeUInt16LE(2, 32)
  audio.writeUInt16LE(16, 34)
  audio.write('data', 36)
  audio.writeUInt32LE(samples * 2, 40)
  for (let index = 0; index < samples; index++) audio.writeInt16LE(Math.round(Math.sin(index / 3) * 800), 44 + index * 2)
  return audio
})()

const devices = [
  {
    imei: '000000000000001',
    endpoint_id: 'uat-endpoint-a',
    name: 'UAT modem',
    model: 'Example LTE Modem',
    firmware: 'UAT-1.0',
    port: '/dev/uat-modem',
    public_ip: '',
    private_ip: '',
    public_ipv6: '',
    private_ipv6: '',
    current_iccid: '8900000000000000001',
    sim_inserted: true,
    signal_quality: 82,
    signal_dbm: -75,
    signal_rsrq: -9,
    signal_rsrp: -96,
    last_seen: '2026-08-09T08:20:00Z',
    present: true,
    created_at: '2026-08-09T07:00:00Z',
    updated_at: '2026-08-09T08:20:00Z'
  }
]

const users = [
  {
    id: 'ios-uat-user',
    username: 'ios-uat-admin',
    role: 'admin',
    enabled: true,
    ios_pairing_enabled: true,
    ios_pairing_has_credential: true,
    ios_pairing_paired: true,
    ios_pairing_device_count: 2,
    ios_pairing_pending: false,
    profile_name: 'UAT Administrator',
    line_ids: ['uat-line-a'],
    revision: 1,
    created_at: '2026-08-09T07:00:00Z',
    updated_at: '2026-08-09T08:20:00Z'
  },
  {
    id: 'ios-uat-member',
    username: 'ios-uat-member',
    role: 'member',
    enabled: true,
    ios_pairing_enabled: true,
    ios_pairing_has_credential: true,
    ios_pairing_paired: true,
    ios_pairing_device_count: 1,
    ios_pairing_pending: false,
    profile_name: 'UAT Member',
    line_ids: ['uat-line-a'],
    revision: 1,
    created_at: '2026-08-09T07:10:00Z',
    updated_at: '2026-08-09T08:20:00Z'
  }
]

const telegramUnits = [
  {
    id: 'uat-telegram',
    display_name: 'UAT notifications',
    enabled: true,
    chat_id: '-1000000000000',
    admin_id: '100000000',
    assigned_user_id: 'ios-uat-user',
    assigned_username: 'ios-uat-admin',
    all_assigned_lines: true,
    effective_enabled: true,
    line_scopes: [],
    incoming_sms: true,
    missed_calls: true,
    token_configured: true,
    token_hint: '0000',
    bot_username: 'modemdeck_uat_bot',
    verified_at: '2026-08-09T08:00:00Z',
    last_error_class: '',
    revision: 1,
    created_at: '2026-08-09T07:00:00Z',
    updated_at: '2026-08-09T08:20:00Z'
  }
]

function send(response, status, body, contentType = 'application/json; charset=utf-8') {
  const payload = body === undefined ? '' : JSON.stringify(body)
  response.writeHead(status, {
    'Cache-Control': 'no-store',
    'Content-Type': contentType,
    'Content-Length': Buffer.byteLength(payload)
  })
  response.end(payload)
}

function authorize(request, response) {
  if (request.headers.authorization === `Bearer ${token}`) return true
  send(response, 401, {
    code: 'authentication_required',
    message: 'Authentication is required'
  })
  return false
}

function readOnlyBody(pathname) {
  if (/^\/api\/v1\/calls\/[^/]+\/recordings$/.test(pathname)) {
    const callID = decodeURIComponent(pathname.split('/')[4] || '')
    return {
      state: {
        call_id: callID,
        enabled: fixtureRecordingEnabled,
        status: fixtureRecordingEnabled ? 'recording' : 'off',
        active_segment_id: null,
        last_error_code: null
      },
      segments: []
    }
  }
  const lineConfiguration = lineConfigurationPath.exec(pathname)
  if (lineConfiguration) return lineIncomingCalls(decodeURIComponent(lineConfiguration[1]))
  switch (pathname) {
  case '/api/v1/mobile/session':
    return {
      authenticated: true,
      setup_required: false,
      user_id: 'ios-uat-user',
      username: 'ios-uat-admin',
      role,
      profile_contact_id: 'uat-contact-example',
      ios_pairing_enabled: true,
      language: bootstrap.system_settings.language,
      allowed_line_ids: ['uat-line-a']
    }
  case '/api/v1/bootstrap':
    return bootstrap
  case '/api/v1/contacts':
    return { contacts, meta: pageMeta }
  case '/api/v1/messages/threads':
    return {
      threads: threads.map(thread => {
        const last = messages.findLast(item => item.line_id === thread.line_id && item.peer === thread.peer)
        return { ...thread, last_type: last?.type ?? 1, last_delivery_status: last?.delivery_status ?? '' }
      }),
      meta: pageMeta
    }
  case '/api/v1/messages/unread-summary':
    return unreadSummary()
  case '/api/v1/calls':
    return { calls, meta: pageMeta }
  case '/api/v1/calls/active':
    return { calls: [], reservations: [] }
  case '/api/v1/recordings':
    return { recordings, meta: pageMeta }
  case '/api/v1/devices':
    return { devices }
  case '/api/v1/account/sessions':
    return {
      sessions: [
        {
          id: 'ios-pairing-uat-phone',
          kind: 'ios',
          created_at: '2026-08-09T07:00:00Z',
          paired_at: '2026-08-09T07:01:00Z',
          last_seen_at: '2026-08-09T08:20:00Z',
          current: true,
          paired: true,
          device: {
            device_name: 'UAT iPhone',
            device_model: 'iPhone',
            device_model_identifier: 'iPhone-UAT',
            os_name: 'iOS',
            os_version: '27.0',
            app_version: '0.1.0',
            app_build: '7'
          }
        },
        {
          id: 'ios-pairing-uat-tablet',
          kind: 'ios',
          created_at: '2026-08-09T07:05:00Z',
          paired_at: '2026-08-09T07:06:00Z',
          last_seen_at: '2026-08-09T08:19:00Z',
          current: false,
          paired: true,
          device: {
            device_name: 'UAT iPad',
            device_model: 'iPad',
            device_model_identifier: 'iPad-UAT',
            os_name: 'iPadOS',
            os_version: '27.0',
            app_version: '0.1.0',
            app_build: '7'
          }
        }
      ]
    }
  case '/api/v1/users':
    return { users }
  case '/api/v1/settings/telegram':
    return { units: telegramUnits }
  case '/api/v1/settings/calls':
    return callSettings
  case '/api/v1/settings/recording':
    return { settings: { default_enabled: false, revision: 1 } }
  case '/api/v1/diagnostics':
    return {
      status: 'ok',
      observed_at: '2026-08-09T08:20:00Z',
      database: { available: true },
      host_agent: {
        connected: true,
        provider: 'UAT hardware service',
        agent_version: 'UAT-1.0',
        runtime_version: 'UAT-runtime',
        boot_epoch: 'uat-boot',
        revision: 'uat-revision',
        observed_at: '2026-08-09T08:20:00Z',
        capabilities: {}
      },
      call_runtime: { available: true },
      lines: bootstrap.lines,
      active_calls: []
    }
  default:
    return undefined
  }
}

// Mutable mode is explicitly opt-in and only edits these in-memory fixtures.
// It never proxies to a real server, device, messaging or call service.
const initial = structuredClone({ contacts, threads, messages, calls, recordings, systemSettings: bootstrap.system_settings })
const operations = []
async function readJSON(request) {
  let body = ''
  for await (const chunk of request) {
    body += chunk
    if (body.length > 65536) throw new Error('Fixture request too large')
  }
  return body ? JSON.parse(body) : {}
}

// The server reads a number without a country code by its region, and refuses it without one.
function contactNumber({ number, region }) {
  const digits = String(number || '').replace(/[^+0-9]/g, '')
  const country = { US: '1', CN: '86', VN: '84' }[region]
  const canonical = digits.startsWith('+') ? digits : country ? `+${country}${digits}` : ''
  return /^\+\d{8,15}$/.test(canonical) ? canonical : ''
}

function applyState(items, predicate, action) {
  for (let i = items.length - 1; i >= 0; i--) {
    const item = items[i]
    if (!predicate(item)) continue
    if (action === 'delete') items.splice(i, 1)
    if (action === 'favorite' || action === 'unfavorite') item.favorite = action === 'favorite'
    if (action === 'read' || action === 'unread') {
      if ('unread_count' in item) {
        item.unread_count = action === 'read' ? 0 : item.unread_count
        item.first_unread_message_id = action === 'read' ? null : item.first_unread_message_id
        item.marked_unread = action === 'unread'
      } else if (item.missed) item.read = action === 'read'
    }
  }
}

function unreadSummary() {
  const counts = threads.map(thread => Math.max(thread.unread_count || 0, thread.marked_unread ? 1 : 0))
  return {
    badge_count: counts.reduce((total, count) => total + count, 0),
    unread_message_count: threads.reduce((total, thread) => total + (thread.unread_count || 0), 0),
    unread_thread_count: counts.filter(count => count > 0).length
  }
}

/** A page of a conversation runs from old to new. `through` takes everything back to that message at once, and a page before it. */
function messagePage(query) {
  const limit = Number(query.get('limit')) || pageMeta.limit
  const conversation = messages.filter(message => message.line_id === query.get('line_id') && message.peer === query.get('peer'))
    .sort((a, b) => Date.parse(a.timestamp) - Date.parse(b.timestamp) || a.id - b.id)
  const at = name => conversation.findIndex(message => message.id === Number(query.get(name)))
  const end = query.get('cursor') ? at('cursor') : conversation.length
  const oldest = query.get('through') && !query.get('cursor') ? at('through') : end
  if (oldest < 0) return undefined
  const start = Math.max(0, oldest - limit)
  return { messages: conversation.slice(start, end), meta: { limit, has_more: start > 0, next_cursor: start > 0 ? String(conversation[start].id) : '' } }
}

/** Neither case nor accents matter. */
const folded = text => text.normalize('NFD').replace(/\p{M}/gu, '').toLowerCase().replaceAll('đ', 'd')

/** Messages with a text in them, the newest first. */
function foundMessages(query) {
  const wanted = folded((query.get('q') || '').trim())
  const limit = Number(query.get('limit')) || pageMeta.limit
  const found = messages.flatMap(message => {
    const thread = threads.find(item => item.line_id === message.line_id && item.peer === message.peer)
    const at = folded(message.content).indexOf(wanted)
    if (!thread || at < 0 || (query.get('line_id') && message.line_id !== query.get('line_id'))) return []
    const text = message.content.replaceAll('\n', ' ')
    return [{ ...message, thread_key: thread.key, ...(thread.contact_id ? { contact_id: thread.contact_id, contact_name: thread.contact_name } : {}),
      match: { before: (at > 10 ? '…' : '') + text.slice(Math.max(0, at - 10), at), text: text.slice(at, at + wanted.length), after: text.slice(at + wanted.length) } }]
  }).sort((a, b) => Date.parse(b.timestamp) - Date.parse(a.timestamp) || b.id - a.id)
  const start = Number(query.get('cursor')) || 0, end = start + limit
  return { messages: found.slice(start, end), meta: { limit, has_more: end < found.length, next_cursor: end < found.length ? String(end) : '' } }
}

const diagnosticBatches = []
const sends = new Map()

// A simulated server update: the API "restarts" partway through, as a real update does.
const updateFixture = { current: '1.24.0', latest: '1.25.0', operation: null, startedAt: 0 }
const updateComponentNames = ['api', 'web', 'hardware']
const updateSteps = ['pending', 'pulling', 'staged', 'restarting', 'ready']

function updateOperation() {
  const operation = updateFixture.operation
  if (!operation) return null
  const step = Math.floor((Date.now() - updateFixture.startedAt) / 3000)
  operation.components = updateComponentNames.map((name, index) => ({
    name,
    state: updateSteps[Math.max(0, Math.min(updateSteps.length - 1, step - index))]
  }))
  if (operation.components.every(component => component.state === 'ready') && operation.state === 'running') {
    operation.state = 'succeeded'
    operation.finished_at = new Date().toISOString()
    updateFixture.current = operation.target_version
  }
  return operation
}

function updateRestarting() {
  return updateFixture.operation?.state === 'running' &&
    updateOperation()?.components.some(component => component.name === 'api' && component.state === 'restarting')
}

function updateCheck() {
  const operation = updateOperation()
  const available = updateFixture.current !== updateFixture.latest
  return {
    status: available ? 'update_available' : 'up_to_date',
    current_version: updateFixture.current,
    latest_version: updateFixture.latest,
    release_name: `ModemDeck v${updateFixture.latest}`,
    release_url: 'https://example.com/releases/modemdeck',
    release_notes: '## Highlights\n- Dialer finds contacts by pinyin and keypad letters\n- Administrators can update the server from iOS',
    published_at: '2026-11-10T08:00:00Z',
    checked_at: new Date().toISOString(),
    apply_available: available,
    hardware_confirmation_required: available,
    components: updateComponentNames.map(name => ({
      name,
      current_version: updateFixture.current,
      target_version: updateFixture.latest,
      changed: available
    })),
    ...(operation ? { operation } : {})
  }
}
let fixtureRecordingEnabled = false
let contactDeleteDelayMS = 0
let messageReadDelayMS = 0
let messageReadsStarted = 0
let messageReadsCompleted = 0
let historyDelayMS = 0
let historyReadsStarted = 0
let historyReadsCompleted = 0

async function fixtureWrite(request, response, pathname) {
  const body = await readJSON(request)
  if (pathname === '/api/v1/settings/calls' && request.method === 'PATCH') {
    if (body.expected_revision !== callSettings.revision) return send(response, 409, { code: 'revision_conflict' })
    callSettings.receive_calls = body.receive_calls === true
    callSettings.revision += 1
    return send(response, 200, callSettings)
  }
  const lineConfiguration = lineConfigurationPath.exec(pathname)
  if (lineConfiguration && request.method === 'PATCH') {
    const lineID = decodeURIComponent(lineConfiguration[1])
    const line = lineIncomingCalls(lineID) && linePolicies.get(lineID)
    if (body.expected_policy_revision !== line.revision) return send(response, 409, { code: 'revision_conflict' })
    line.policy = body.incoming_call_policy
    line.revision += 1
    return send(response, 200, lineIncomingCalls(lineID))
  }
  if (pathname === '/__uat/reset') {
    role = 'admin'
    callSettings.receive_calls = true
    linePolicies.clear()
    for (const [name, items] of Object.entries({ contacts, threads, messages, calls, recordings })) {
      items.splice(0, items.length, ...structuredClone(initial[name]))
    }
    bootstrap.system_settings = structuredClone(initial.systemSettings)
    online = true
    fixtureRecordingEnabled = false
    contactDeleteDelayMS = 0
    messageReadDelayMS = 0
    messageReadsStarted = 0
    messageReadsCompleted = 0
    historyDelayMS = 0
    historyReadsStarted = 0
    historyReadsCompleted = 0
    operations.length = 0
    sends.clear()
    diagnosticBatches.length = 0
    Object.assign(updateFixture, { current: '1.24.0', operation: null, startedAt: 0 })
  } else if (pathname === '/api/v1/mobile/diagnostics') {
    diagnosticBatches.push(body)
  } else if (pathname === '/__uat/configure') {
    contactDeleteDelayMS = Math.max(0, Math.min(8000, Number(body.contactDeleteDelayMS) || 0))
    messageReadDelayMS = Math.max(0, Math.min(8000, Number(body.messageReadDelayMS) || 0))
    historyDelayMS = Math.max(0, Math.min(30000, Number(body.historyDelayMS) || 0))
    if (body.largeHistory) {
      for (let index = 0; index < 3000; index++) {
        calls.push({ ...initial.calls[0], id: `uat-history-${index}`,
          started_at: new Date(Date.UTC(2026, 7, 8 - index % 900, 7, index % 60)).toISOString() })
      }
    }
    if (body.messagesRead) applyState(threads, () => true, 'read')
    if (body.role) role = body.role
    if (typeof body.doNotDisturb === 'boolean') {
      Object.assign(callSettings, { receive_calls: !body.doNotDisturb, revision: callSettings.revision + 1 })
      announceChange()
    }
    if (body.shortUnreadThread) Object.assign(threads[1], { unread_count: 1, first_unread_message_id: 31 })
    if (body.missedAgain) {
      // The missed call once more after one and two minutes. Before it, that number was missed, then called back.
      const missed = calls.find(call => call.id === 'uat-call-missed')
      const at = (id, minutes, fields) => {
        const time = new Date(Date.parse(missed.started_at) + minutes * 60_000).toISOString()
        return { ...missed, id, started_at: time, ended_at: time, ...fields }
      }
      calls.push(at('uat-missed-third', 2), at('uat-missed-second', 1),
        at('uat-called-back', -4, { direction: 'outgoing', missed: false, read: true, duration_seconds: 20 }), at('uat-missed-before', -6))
      announceChange()
    }
    if (body.hiddenCall) {
      for (const call of [calls[0], recordings[0].call]) {
        Object.assign(call, { remote_number: '', contact_id: null, contact_name: null, failure_code: 'busy' })
      }
    }
    if (Number.isInteger(body.firstUnreadMessageID) && body.firstUnreadMessageID >= 1 && body.firstUnreadMessageID <= 30) {
      threads[0].first_unread_message_id = body.firstUnreadMessageID
      threads[0].unread_count = messages.filter(message => message.id >= body.firstUnreadMessageID && message.type === 1).length
    }
    if (body.secondContact) {
      const extra = structuredClone(initial.contacts[0])
      extra.id = 'uat-contact-second'
      extra.display_name = '第二个测试联系人'
      extra.phones[0].id = 'uat-phone-second'
      extra.phones[0].original_number = '+1 202 555 0102'
      extra.phones[0].canonical_e164 = '+12025550102'
      contacts.push(extra)
    }
    if (body.savedSender) {
      // A contact gets a country for every number. The conversation keeps the number of a sender the way it came.
      const extra = structuredClone(initial.contacts[0]), peer = '10690000005'
      Object.assign(extra, { id: 'uat-contact-sender', display_name: '示例银行', favorite: false, phones: [
        { ...extra.phones[0], id: 'uat-phone-sender', original_number: peer, canonical_e164: `+86${peer}`, region: 'CN' }
      ] })
      contacts.push(extra)
      const message = { ...structuredClone(messages[0]), id: 50, peer, direction: 'incoming', type: 1, delivery_status: '', content: '【示例银行】您的卡已寄出。' }
      messages.push(message)
      threads.push({ ...structuredClone(threads[0]), key: `uat-line-a:${peer}`, peer, contact_id: null, contact_name: null, last_message_id: message.id,
        last_timestamp: message.timestamp, last_content: message.content, unread_count: 0, first_unread_message_id: null, favorite: false })
    }
    if (body.contactWithTwoNumbers) {
      const extra = structuredClone(initial.contacts[0])
      Object.assign(extra, { id: 'uat-contact-two-numbers', display_name: '两个号码', favorite: false, phones: [
        { ...extra.phones[0], id: 'uat-phone-two-mobile', original_number: '+1 202 555 0107', canonical_e164: '+12025550107' },
        // Saved without its country.
        { ...extra.phones[0], id: 'uat-phone-two-work', label: 'work', original_number: '202 555 0108', canonical_e164: '+12025550108', primary: false }
      ] })
      contacts.push(extra)
    }
    if (body.savedSender) {
      // A sender that was saved as a contact: the contact's number got a country, the conversation's has none.
      const peer = '10690000005', content = 'UAT 账单已出', timestamp = '2026-08-09T09:30:00Z'
      messages.push({ ...structuredClone(messages[0]), id: 45, line_id: 'uat-line-a', peer, content, timestamp, type: 1 })
      threads.unshift({ ...structuredClone(threads[0]), key: `uat-line-a:${peer}`, line_id: 'uat-line-a', peer, contact_id: null, contact_name: null,
        last_message_id: 45, last_timestamp: timestamp, last_content: content, unread_count: 0, first_unread_message_id: null })
      const sender = structuredClone(initial.contacts[0])
      Object.assign(sender, { id: 'uat-contact-sender', display_name: 'UAT 银行' })
      Object.assign(sender.phones[0], { id: 'uat-phone-sender', original_number: peer, canonical_e164: `+86${peer}`, region: 'CN' })
      contacts.push(sender)
    }
    if (body.bouncedReply) {
      const [thread] = threads
      messages.push({ ...structuredClone(messages[0]), id: 40, content: '退回来的 UAT 短信', timestamp: '2026-08-09T09:00:00Z', delivery_status: 'failed' })
      Object.assign(thread, { last_message_id: 40, last_timestamp: '2026-08-09T09:00:00Z', last_content: '退回来的 UAT 短信' })
    }
    if (body.messagesToday) {
      // The last three came today, the third after a pause, and with a code somebody has to read.
      const [thread] = threads
      const today = messages.filter(message => message.peer === thread.peer).slice(-3)
      for (const [index, time] of [[9, 5], [9, 20], [12, 33]].entries()) {
        today[index].timestamp = new Date(new Date().setHours(...time, 0, 0)).toISOString()
      }
      today[2].content = '【示例银行】验证码 482913，您正在登录手机银行，5 分钟内有效，请勿告诉他人。'
      today[2].code = '482913'
      Object.assign(thread, { last_timestamp: today[2].timestamp, last_content: today[2].content })
    }
    if (body.webAddress) {
      const [thread] = threads
      const [received, sent] = messages.filter(message => message.peer === thread.peer).slice(-2)
      Object.assign(received, { content: '详情见 example.com/notice，或看 https://example.net/map 上的地图。', links: [
        { text: 'example.com/notice', url: 'http://example.com/notice', host: 'example.com' },
        { text: 'https://example.net/map', url: 'https://example.net/map', host: 'example.net' }
      ] })
      Object.assign(sent, { type: 2, direction: 'outgoing', delivery_status: 'delivered', content: '我发你 www.example.org',
        links: [{ text: 'www.example.org', url: 'http://www.example.org', host: 'www.example.org' }] })
      Object.assign(thread, { last_content: sent.content, unread_count: 0, first_unread_message_id: null })
    }
    if (body.longConversation) {
      // What is looked for was said long ago, and the last two messages are new.
      const count = Math.min(5000, Number(body.longConversation)), peer = '+12025550150', from = 1001
      const line = { line_id: 'uat-line-a', peer }
      for (let index = 0; index < count; index++) {
        const incoming = index % 4 !== 0
        messages.push({ id: from + index, ...line, direction: incoming ? 'incoming' : 'outgoing', type: incoming ? 1 : 2, status: 0, revision: 1,
          content: index === 21 ? '小区通知：明天上午 9 点到 12 点停水，请提前储水。' : `长对话第 ${index + 1} 条`,
          timestamp: new Date(Date.UTC(2026, 7, 9, 9) - (count - index) * 3_600_000).toISOString(), delivery_status: incoming ? '' : 'delivered' })
      }
      const last = messages.at(-1)
      threads.unshift({ key: `${line.line_id}:${peer}`, ...line, last_message_id: last.id, last_timestamp: last.timestamp, last_content: last.content,
        unread_count: 2, first_unread_message_id: last.id - 1, marked_unread: false, favorite: false })
    }
    for (let index = 1; index <= Math.min(200, Number(body.moreContacts) || 0); index++) {
      const extra = structuredClone(initial.contacts[0])
      extra.id = `uat-contact-more-${index}`
      extra.display_name = `更多联系人 ${index}`
      extra.favorite = false
      extra.phones[0].id = `uat-phone-more-${index}`
      extra.phones[0].original_number = `+1 202 555 ${1000 + index}`
      extra.phones[0].canonical_e164 = `+1202555${1000 + index}`
      contacts.push(extra)
    }
  } else if (/^\/api\/v1\/calls\/[^/]+\/recording$/.test(pathname)) {
    fixtureRecordingEnabled = body.enabled === true
    send(response, 200, { state: { call_id: decodeURIComponent(pathname.split('/')[4]), enabled: fixtureRecordingEnabled, status: fixtureRecordingEnabled ? 'recording' : 'off' } })
    return
  } else if (pathname === '/__uat/connectivity') {
    online = body.online !== false
  } else if (pathname === '/__uat/receive') {
    // A message comes in while the app is open.
    const thread = threads.find(item => item.key === body.thread_key)
    const message = { id: Math.max(...messages.map(item => item.id)) + 1, line_id: thread.line_id, peer: thread.peer, direction: 'incoming',
      content: body.content, ...(body.code ? { code: body.code } : {}), timestamp: new Date().toISOString(), type: 1, status: 0, delivery_status: '', revision: 1 }
    messages.push(message)
    Object.assign(thread, { last_message_id: message.id, last_timestamp: message.timestamp, last_content: message.content,
      unread_count: thread.unread_count + 1, first_unread_message_id: thread.first_unread_message_id ?? message.id })
    for (const stream of messageStreams) stream.write(`event: sms\ndata: ${JSON.stringify(message)}\n\n`)
  } else if (pathname === '/api/v1/messages/read') {
    applyState(threads, item => item.line_id === body.line_id && item.peer === body.peer, 'read')
  } else if (pathname === '/api/v1/messages/read-all') {
    applyState(threads, item => !body.line_id || item.line_id === body.line_id, 'read')
  } else if (pathname === '/api/v1/messages/threads/state') {
    applyState(threads, item => body.threads?.some(target => target.line_id === item.line_id && target.peer === item.peer), body.action)
  } else if (pathname === '/api/v1/messages/threads') {
    applyState(threads, item => item.line_id === body.line_id && item.peer === body.peer, 'delete')
  } else if (pathname === '/api/v1/calls/batch') {
    // Whoever looked at one missed call has seen the others from that number too.
    const callers = calls.filter(item => body.action === 'read' && item.missed && item.remote_number && body.ids?.includes(item.id))
      .map(item => item.remote_number)
    applyState(calls, item => body.ids?.includes(item.id) || (item.missed && callers.includes(item.remote_number)), body.action)
    if (body.action === 'delete') applyState(recordings, item => body.ids?.includes(item.call.id), 'delete')
    announceChange()
  } else if (pathname === '/api/v1/recordings/batch') {
    applyState(recordings, item => body.recordings?.some(target => target.id === item.segment.id && target.call_id === item.call.id), body.action)
  } else if (pathname === '/api/v1/messages') {
    // The server passes a request to the modem once and notes what became of it. "#fail" in the
    // text is refused by the modem, "#lost" may have gone out but gets no answer.
    const text = String(body.content || '')
    const noted = sends.get(body.request_id)
    if (noted?.id) {
      send(response, 201, { message: noted })
      return
    }
    if (noted) {
      send(response, 409, { code: noted, message: 'This request was already handled', outcome: noted === 'request_failed' ? 'not_sent' : 'unknown' })
      return
    }
    if (/^1[3-9]\d{9}$/.test(body.to)) {
      // A Chinese number without its country, which the American line cannot read.
      send(response, 400, { code: 'invalid_argument', message: 'recipient is not valid for the selected line', outcome: 'not_sent' })
      return
    }
    if (text.includes('#fail')) {
      sends.set(body.request_id, 'request_failed')
      send(response, 503, { code: 'communications_unavailable', message: 'The modem rejected the message', outcome: 'not_sent' })
      return
    }
    if (text.includes('#lost')) {
      sends.set(body.request_id, 'request_indeterminate')
      response.destroy()
      return
    }
    const message = {
      id: Math.max(0, ...messages.map(item => item.id), ...threads.map(item => item.last_message_id || 0)) + 1,
      line_id: body.line_id,
      peer: body.to,
      direction: 'outgoing',
      content: text,
      timestamp: new Date().toISOString(),
      type: 2,
      status: 0,
      delivery_status: 'submitted',
      revision: 1
    }
    messages.push(message)
    sends.set(body.request_id, message)
    const thread = threads.find(item => item.line_id === message.line_id && item.peer === message.peer)
    if (thread) Object.assign(thread, { last_message_id: message.id, last_timestamp: message.timestamp, last_content: message.content })
    else threads.unshift({ key: `${message.line_id}:${message.peer}`, line_id: message.line_id, peer: message.peer,
      last_message_id: message.id, last_timestamp: message.timestamp, last_content: message.content,
      unread_count: 0, first_unread_message_id: null, marked_unread: false, favorite: false })
    operations.push({ pathname, action: 'send' })
    send(response, 201, { message })
    return
  } else if (pathname === '/api/v1/contacts' ||
    (/^\/api\/v1\/contacts\/[^/]+$/.test(pathname) && pathname !== '/api/v1/contacts/batch')) {
    const existing = pathname === '/api/v1/contacts' ? null
      : contacts.find(item => item.id === decodeURIComponent(pathname.split('/')[4]))
    const numbers = (body.phones || []).map(contactNumber)
    if (numbers.includes('')) {
      send(response, 400, { code: 'invalid_contact', message: 'Contact data is invalid', field: `phones[${numbers.indexOf('')}].number` })
      return
    }
    if (contacts.some(item => item !== existing && item.phones.some(phone => numbers.includes(phone.canonical_e164)))) {
      send(response, 409, { code: 'phone_conflict', message: 'Phone number is already assigned to another contact', field: 'phones' })
      return
    }
    const now = new Date().toISOString()
    const contact = {
      ...(existing || { id: `uat-contact-${Date.now()}`, created_at: now, revision: 0 }),
      display_name: body.display_name,
      avatar: body.avatar || '',
      notes: body.notes || '',
      preferred_line_id: body.preferred_line_id || null,
      favorite: body.favorite === true,
      updated_at: now,
      phones: (body.phones || []).map((phone, index) => ({
        id: phone.id || `uat-phone-${Date.now()}-${index}`,
        label: phone.label || 'mobile',
        original_number: phone.number,
        canonical_e164: numbers[index],
        region: phone.region || '',
        primary: phone.primary === true
      }))
    }
    contact.revision = (existing?.revision || 0) + 1
    if (existing) contacts.splice(contacts.indexOf(existing), 1, contact)
    else contacts.push(contact)
    send(response, existing ? 200 : 201, { contact })
    return
  } else if (pathname === '/api/v1/settings/system') {
    bootstrap.system_settings = { language: body.language || 'auto', revision: bootstrap.system_settings.revision + 1 }
    send(response, 200, { settings: bootstrap.system_settings })
    return
  } else if (pathname === '/api/v1/contacts/batch' && body.action === 'delete') {
    operations.push({ pathname, phase: 'started' })
    if (contactDeleteDelayMS) await new Promise(resolve => setTimeout(resolve, contactDeleteDelayMS))
    applyState(contacts, item => body.contacts?.some(target => target.id === item.id), 'delete')
  } else {
    send(response, 409, { code: 'uat_write_disabled', message: 'This fixture operation is not enabled' })
    return
  }
  if (pathname.startsWith('/api/')) {
    operations.push({
      pathname,
      action: body.action ?? 'read',
      ...(body.through_message_id ? { through_message_id: body.through_message_id } : {})
    })
  }
  send(response, 200, pathname.startsWith('/api/v1/messages/') ? unreadSummary() : { ok: true })
}

const activeStreams = new Set()
const server = https.createServer(
  {
    cert: await readFile(certificatePath),
    key: await readFile(keyPath)
  },
  async (request, response) => {
    const url = new URL(request.url || '/', `https://${request.headers.host || 'localhost'}`)
    let status = 200
    if (!authorize(request, response)) {
      status = 401
    } else if (mutable && url.pathname === '/__uat/state' && request.method === 'GET') {
      send(response, 200, { online, contacts, threads, calls, recordings, operations, messageReadsStarted, messageReadsCompleted, historyReadsStarted, historyReadsCompleted, diagnosticBatches })
    } else if (mutable && url.pathname.startsWith('/__uat/') && request.method === 'POST') {
      try { await fixtureWrite(request, response, url.pathname) } catch { send(response, 400, { code: 'invalid_fixture_request' }) }
    } else if (!online || (url.pathname.startsWith('/api/v1/updates/') && updateRestarting())) {
      // What a proxy says when it does not reach the server: no ModemDeck error code.
      status = 502
      send(response, status, '<html><title>502 Bad Gateway</title></html>', 'text/html')
    } else if (url.pathname === '/api/v1/updates/check' && request.method === 'GET') {
      send(response, 200, updateCheck())
    } else if (url.pathname === '/api/v1/updates/status' && request.method === 'GET') {
      const operation = updateOperation()
      status = operation ? 200 : 503
      send(response, status, operation ?? { code: 'updater_unavailable', message: 'No update has run' })
    } else if (mutable && url.pathname === '/api/v1/updates/apply' && request.method === 'POST') {
      const body = await readJSON(request)
      if (body.confirm_hardware !== true) {
        status = 409
        send(response, status, { code: 'hardware_confirmation_required', message: 'Hardware update confirmation is required' })
      } else if (updateFixture.operation?.state === 'running') {
        status = 409
        send(response, status, { code: 'update_in_progress', message: 'A software update is already running' })
      } else {
        updateFixture.startedAt = Date.now()
        updateFixture.operation = {
          id: `uat-update-${updateFixture.startedAt}`,
          state: 'running',
          target_version: body.version,
          started_at: new Date().toISOString()
        }
        status = 202
        send(response, status, updateOperation())
      }
    } else if (
      request.method === 'GET' &&
      (url.pathname === '/api/v1/runtime/events' || url.pathname === '/api/v1/messages/events')
    ) {
      response.writeHead(200, {
        'Cache-Control': 'no-store',
        'Content-Type': 'text/event-stream; charset=utf-8',
        Connection: 'keep-alive'
      })
      response.write(': ios-uat-connected\n\n')
      const timer = setInterval(() => response.write(': keepalive\n\n'), 10_000)
      activeStreams.add(timer)
      const streams = url.pathname === '/api/v1/runtime/events' ? runtimeStreams : messageStreams
      streams.add(response)
      request.on('close', () => {
        clearInterval(timer)
        activeStreams.delete(timer)
        streams.delete(response)
      })
    } else if (request.method === 'GET') {
      if (['/api/v1/calls', '/api/v1/recordings'].includes(url.pathname)) {
        historyReadsStarted += 1
        if (historyDelayMS) await new Promise(resolve => setTimeout(resolve, historyDelayMS))
        historyReadsCompleted += 1
      }
      if (url.pathname === '/api/v1/messages') {
        messageReadsStarted += 1
        if (messageReadDelayMS) await new Promise(resolve => setTimeout(resolve, messageReadDelayMS))
        messageReadsCompleted += 1
      }
      if (/^\/api\/v1\/calls\/[^/]+\/recordings\/[^/]+\/download$/.test(url.pathname)) {
        response.writeHead(200, { 'Content-Type': 'audio/wav', 'Content-Length': recordingAudio.length })
        response.end(recordingAudio)
        return
      }
      const body = url.pathname === '/api/v1/messages' ? messagePage(url.searchParams)
        : url.pathname === '/api/v1/messages/search' ? foundMessages(url.searchParams)
          : readOnlyBody(url.pathname)
      if (body !== undefined) {
        send(response, 200, body)
      } else if (url.pathname === '/api/v1/network' || url.pathname === '/api/v1/proxies') {
        status = 403
        send(response, status, {
          code: 'forbidden',
          message: 'This read-only UAT user cannot access network administration'
        })
      } else {
        status = 404
        send(response, status, { code: 'not_found', message: 'Not found' })
      }
    } else if (mutable && (request.method === 'PATCH' || request.method === 'DELETE' ||
      (request.method === 'PUT' && /^\/api\/v1\/calls\/[^/]+\/recording$/.test(url.pathname)) ||
      (request.method === 'PUT' && /^\/api\/v1\/contacts\/[^/]+$/.test(url.pathname)) ||
      (request.method === 'POST' && ['/api/v1/mobile/diagnostics', '/api/v1/messages', '/api/v1/contacts'].includes(url.pathname)))) {
      try { await fixtureWrite(request, response, url.pathname) } catch { send(response, 400, { code: 'invalid_fixture_request' }) }
    } else {
      status = 409
      send(response, status, {
        code: 'uat_write_disabled',
        message: 'This local iOS UAT server is read-only'
      })
    }
    process.stdout.write(`${request.method || 'GET'} ${url.pathname} ${status}\n`)
  }
)

server.listen(port, '127.0.0.1', () => {
  process.stdout.write(`ModemDeck iOS ${mutable ? 'in-memory mutable' : 'read-only'} UAT server listening on https://127.0.0.1:${port}\n`)
})

function shutdown() {
  for (const timer of activeStreams) clearInterval(timer)
  server.close(() => process.exit(0))
}

process.on('SIGINT', shutdown)
process.on('SIGTERM', shutdown)
