import assert from 'node:assert/strict'
import { readFile } from 'node:fs/promises'
import test from 'node:test'

import {
  initializeMessageRuntime,
  incomingMessageRoute,
  shutdownMessageRuntime,
  shouldAlertIncomingMessage
} from '../src/state/messageRuntime.ts'
import {
  browserNotificationsActive,
  shouldDisplayBrowserNotification
} from '../src/state/browserNotifications.ts'
import {
  claimIncomingCallNotification,
  incomingCallRoute
} from '../src/state/call.ts'
import { gateway } from '../src/api/client.ts'
import { messageThreadKeyFromReference, messageThreadRoute } from '../src/router/messageRoute.ts'
import {
  loadMessages,
  messagesFor,
  queueIncomingMessageArrival,
  recentIncomingMessageIDs,
  recentIncomingThreadKeys,
  refreshMessageWorkspace,
  resetWorkspaceState
} from '../src/state/workspace.ts'

const event = {
  message_id: '42',
  thread_key: 'line-main|+818012345678',
  line_id: 'line-main',
  peer: '+818012345678',
  content: 'hello',
  timestamp: '2026-07-24T07:30:00Z',
  observed_at: '2026-07-24T07:30:05Z'
}

test('browser permission and the local notification preference remain independent', () => {
  assert.equal(browserNotificationsActive(false, true, true, 'granted'), false)
  assert.equal(browserNotificationsActive(true, true, true, 'default'), false)
  assert.equal(browserNotificationsActive(true, true, true, 'denied'), false)
  assert.equal(browserNotificationsActive(true, false, true, 'granted'), false)
  assert.equal(browserNotificationsActive(true, true, false, 'granted'), false)
  assert.equal(browserNotificationsActive(true, true, true, 'granted'), true)
})

test('enabled browser notifications are delivered for every live event', () => {
  assert.equal(shouldDisplayBrowserNotification(true, true), true)
  assert.equal(shouldDisplayBrowserNotification(false, true), false)
  assert.equal(shouldDisplayBrowserNotification(true, false), false)
})

test('notification click route preserves the exact line and peer thread identity', () => {
  const route = incomingMessageRoute(event)
  assert.equal(route.name, 'messages')
  assert.match(route.params.threadRef, /^m_[a-f0-9]{16}$/)
  assert.equal(
    messageThreadKeyFromReference(route.params.threadRef),
    event.thread_key
  )
})

test('incoming call notification is claimed once for one genuinely ringing call', () => {
  const claimed = new Set()
  const incomingCall = {
    id: 'call-incoming-1',
    line_id: 'line-main',
    direction: 'incoming',
    remote_number: '+818012345678',
    phase: 'ringing',
    control_state: 'available',
    media_available: false,
    created_at: '2026-07-24T08:00:00Z'
  }

  assert.equal(claimIncomingCallNotification(incomingCall, claimed), true)
  assert.equal(claimIncomingCallNotification(incomingCall, claimed), false)
  assert.equal(
    claimIncomingCallNotification(
      { ...incomingCall, id: 'call-outgoing-1', direction: 'outgoing' },
      claimed
    ),
    false
  )
  assert.equal(
    claimIncomingCallNotification(
      { ...incomingCall, id: 'call-active-1', phase: 'active' },
      claimed
    ),
    false
  )
  assert.equal(
    claimIncomingCallNotification(
      { ...incomingCall, id: 'call-occupied-1', control_state: 'occupied' },
      claimed
    ),
    false
  )
  assert.equal(
    claimIncomingCallNotification({ ...incomingCall, id: 'call-incoming-2' }, claimed),
    true
  )
  assert.deepEqual(incomingCallRoute(), { name: 'calls' })
})

test('incoming call notification history stays bounded', () => {
  const claimed = new Set()
  for (let index = 0; index < 300; index += 1) {
    assert.equal(
      claimIncomingCallNotification(
        {
          id: `call-${index}`,
          line_id: 'line-main',
          direction: 'incoming',
          remote_number: '+818012345678',
          phase: 'ringing',
          control_state: 'available',
          media_available: false,
          created_at: '2026-07-24T08:00:00Z'
        },
        claimed
      ),
      true
    )
  }
  assert.equal(claimed.size, 256)
  assert.equal(claimed.has('call-0'), false)
  assert.equal(claimed.has('call-299'), true)
})

test('incoming SMS alerts require a fresh server observation', () => {
  const now = Date.parse('2026-07-24T07:31:00Z')

  assert.equal(shouldAlertIncomingMessage(event, now), true)
  assert.equal(
    shouldAlertIncomingMessage(
      { ...event, observed_at: '2026-07-24T07:29:59Z' },
      now
    ),
    false
  )
  assert.equal(
    shouldAlertIncomingMessage({ ...event, observed_at: 'invalid' }, now),
    false
  )
})

test('a queued stale SMS still converges persisted message state', async () => {
  const originalSubscribe = gateway.subscribeMessageEvents
  const originalListThreads = gateway.listThreads
  let handlers
  let threadReads = 0

  try {
    shutdownMessageRuntime()
    resetWorkspaceState()
    gateway.subscribeMessageEvents = currentHandlers => {
      handlers = currentHandlers
      currentHandlers.onOpen?.()
      return () => undefined
    }
    gateway.listThreads = async () => {
      threadReads += 1
      return { items: [], meta: { next_cursor: '', has_more: false } }
    }
    initializeMessageRuntime({
      currentRoute: { value: { name: 'dashboard', params: {}, query: {} } }
    })

    handlers.onMessage({
      ...event,
      observed_at: '2020-01-01T00:00:00Z'
    })
    await Promise.resolve()
    await Promise.resolve()

    assert.equal(threadReads, 1)
  } finally {
    shutdownMessageRuntime()
    gateway.subscribeMessageEvents = originalSubscribe
    gateway.listThreads = originalListThreads
    resetWorkspaceState()
  }
})

test('an SSE reconnect refreshes the thread list and the visible thread, the first open does not', async () => {
  const originalSubscribe = gateway.subscribeMessageEvents
  const originalListThreads = gateway.listThreads
  const originalListMessages = gateway.listMessages
  const thread = {
    key: event.thread_key,
    line_id: event.line_id,
    peer: event.peer,
    last_timestamp: event.timestamp,
    last_content: event.content,
    last_message_id: event.message_id,
    unread_count: 0,
    marked_unread: false,
    favorite: false
  }
  const meta = { next_cursor: '', has_more: false }
  const settle = () => new Promise(resolve => setImmediate(resolve))
  let handlers
  let closed = 0
  const threadReads = []
  const messageReads = []

  try {
    shutdownMessageRuntime()
    resetWorkspaceState()
    gateway.subscribeMessageEvents = currentHandlers => {
      handlers = currentHandlers
      return () => { closed += 1 }
    }
    gateway.listThreads = async query => {
      threadReads.push(query)
      return { items: [{ ...thread }], meta }
    }
    gateway.listMessages = async query => {
      messageReads.push(query)
      return { items: [], meta }
    }
    // The page has opened it.
    await loadMessages(thread)
    messageReads.length = 0
    initializeMessageRuntime({
      currentRoute: { value: { ...messageThreadRoute(thread.key), query: {} } }
    })

    // The first open is the initial connection: the page loads its own data.
    handlers.onOpen()
    await settle()
    assert.equal(threadReads.length, 0)
    assert.equal(messageReads.length, 0)

    // A reopen means events may have been missed while disconnected.
    handlers.onOpen()
    await settle()
    assert.equal(threadReads.length, 1)
    assert.deepEqual(messageReads.map(query => [query.line_id, query.peer]), [[thread.line_id, thread.peer]])

    handlers.onOpen()
    await settle()
    assert.equal(threadReads.length, 2, 'every later reconnect refreshes again')

    // After shutdown a new runtime starts over: its first open does not refresh.
    shutdownMessageRuntime()
    assert.equal(closed, 1)
    initializeMessageRuntime({
      currentRoute: { value: { name: 'dashboard', params: {}, query: {} } }
    })
    handlers.onOpen()
    await settle()
    assert.equal(threadReads.length, 2)
  } finally {
    shutdownMessageRuntime()
    gateway.subscribeMessageEvents = originalSubscribe
    gateway.listThreads = originalListThreads
    gateway.listMessages = originalListMessages
    resetWorkspaceState()
  }
})

test('message SSE observes heartbeats and reconnects without replay state', () => {
  const originalEventSource = globalThis.EventSource
  const originalSetTimeout = globalThis.setTimeout
  const originalClearTimeout = globalThis.clearTimeout
  const timers = new Map()
  let nextTimerID = 0

  class FakeEventSource {
    static instances = []

    constructor(url, options) {
      this.closed = false
      this.listeners = new Map()
      this.url = url
      this.withCredentials = options?.withCredentials
      FakeEventSource.instances.push(this)
    }

    addEventListener(type, handler) {
      this.listeners.set(type, handler)
    }

    close() {
      this.closed = true
    }

    emit(type, data) {
      this.listeners.get(type)?.({ data })
    }
  }

  try {
    globalThis.EventSource = FakeEventSource
    globalThis.setTimeout = callback => {
      nextTimerID += 1
      timers.set(nextTimerID, callback)
      return nextTimerID
    }
    globalThis.clearTimeout = timerID => {
      timers.delete(timerID)
    }

    const messages = []
    const close = gateway.subscribeMessageEvents({
      onMessage(message) {
        messages.push(message)
      }
    })

    assert.equal(FakeEventSource.instances[0].url, '/api/v1/messages/events')
    assert.equal(FakeEventSource.instances[0].withCredentials, true)
    assert.equal(FakeEventSource.instances[0].listeners.has('ready'), false)
    assert.equal(FakeEventSource.instances[0].listeners.has('reset'), false)
    FakeEventSource.instances[0].emit(
      'heartbeat',
      '{"at":"2026-07-30T08:00:00Z"}'
    )

    const [firstTimerID, expireFirst] = timers.entries().next().value
    timers.delete(firstTimerID)
    expireFirst()

    assert.equal(FakeEventSource.instances[0].closed, true)
    assert.equal(FakeEventSource.instances[1].url, '/api/v1/messages/events')

    FakeEventSource.instances[1].emit(
      'sms',
      JSON.stringify({ ...event, message_id: '43' })
    )
    assert.equal(messages.length, 1)
    assert.equal(messages[0].message_id, '43')

    const [secondTimerID, expireSecond] = timers.entries().next().value
    timers.delete(secondTimerID)
    expireSecond()

    assert.equal(FakeEventSource.instances[2].url, '/api/v1/messages/events')
    close()
    assert.equal(FakeEventSource.instances[2].closed, true)
    assert.equal(timers.size, 0)
  } finally {
    globalThis.setTimeout = originalSetTimeout
    globalThis.clearTimeout = originalClearTimeout
    if (originalEventSource === undefined) {
      delete globalThis.EventSource
    } else {
      globalThis.EventSource = originalEventSource
    }
  }
})

test('message convergence reloads only the visible thread without mutating hidden caches', async () => {
  const originalListThreads = gateway.listThreads
  const originalListMessages = gateway.listMessages
  const threads = Array.from({ length: 20 }, (_, index) => ({
    key: `line-main|+81800000${String(index).padStart(3, '0')}`,
    line_id: 'line-main',
    peer: `+81800000${String(index).padStart(3, '0')}`,
    last_timestamp: `2026-07-24T07:${String(index).padStart(2, '0')}:00Z`,
    unread_count: 0,
    marked_unread: false,
    favorite: false
  }))
  const page = items => ({
    items,
    meta: { next_cursor: '', has_more: false }
  })
  const messageRequests = []

  try {
    resetWorkspaceState()
    gateway.listThreads = async () => page(threads)
    gateway.listMessages = async query => {
      messageRequests.push(query.peer)
      return page([])
    }

    for (const thread of threads) await loadMessages(thread, true)
    messageRequests.length = 0

    const visible = threads[7]
    await refreshMessageWorkspace(visible.key)

    assert.deepEqual(messageRequests, [visible.peer])
    assert.equal(messagesFor(visible.key).status, 'ready')
    for (const thread of threads) {
      if (thread.key !== visible.key) {
        assert.equal(messagesFor(thread.key).status, 'ready')
      }
    }

    const reopened = threads[12]
    messageRequests.length = 0
    await loadMessages(reopened, true)
    assert.deepEqual(messageRequests, [reopened.peer])

    messageRequests.length = 0
    await refreshMessageWorkspace('')
    assert.deepEqual(messageRequests, [])
    assert.equal(messagesFor(visible.key).status, 'ready')
  } finally {
    gateway.listThreads = originalListThreads
    gateway.listMessages = originalListMessages
    resetWorkspaceState()
  }
})

test('incoming message arrivals begin only after refreshed data is observable', async () => {
  const originalListThreads = gateway.listThreads
  const originalListMessages = gateway.listMessages
  const incomingThread = {
    key: event.thread_key,
    line_id: event.line_id,
    peer: event.peer,
    last_message_id: event.message_id,
    last_timestamp: event.timestamp,
    unread_count: 1,
    marked_unread: false,
    favorite: false
  }
  const incomingMessage = {
    id: event.message_id,
    line_id: event.line_id,
    peer: event.peer,
    direction: 'incoming',
    content: event.content,
    timestamp: event.timestamp,
    type: 1,
    status: 0,
    delivery_status: 'delivered'
  }
  const page = items => ({
    items,
    meta: { next_cursor: '', has_more: false }
  })
  let releaseThreads
  let releaseMessages
  let notifyMessagesRequested
  const messagesRequested = new Promise(resolve => {
    notifyMessagesRequested = resolve
  })

  try {
    resetWorkspaceState()
    gateway.listThreads = async () => page([incomingThread])
    gateway.listMessages = async () => page([])
    await refreshMessageWorkspace('')
    await loadMessages(incomingThread, true)

    gateway.listThreads = () => new Promise(resolve => {
      releaseThreads = resolve
    })
    gateway.listMessages = () => {
      notifyMessagesRequested()
      return new Promise(resolve => {
        releaseMessages = resolve
      })
    }

    queueIncomingMessageArrival(event)
    const refresh = refreshMessageWorkspace(event.thread_key)
    assert.equal(recentIncomingThreadKeys[event.thread_key], undefined)
    assert.equal(recentIncomingMessageIDs[event.message_id], undefined)

    releaseThreads(page([incomingThread]))
    await messagesRequested
    assert.equal(recentIncomingThreadKeys[event.thread_key], true)
    assert.equal(recentIncomingMessageIDs[event.message_id], undefined)

    releaseMessages(page([incomingMessage]))
    await refresh
    assert.equal(recentIncomingMessageIDs[event.message_id], true)
  } finally {
    gateway.listThreads = originalListThreads
    gateway.listMessages = originalListMessages
    resetWorkspaceState()
  }
})

test('communication notifications share one explicit browser preference', async () => {
  const [
    runtime,
    runtimeEvents,
    client,
    browserNotifications,
    calls,
    shell,
    workspace,
    messages
  ] = await Promise.all([
    readFile(new URL('../src/state/messageRuntime.ts', import.meta.url), 'utf8'),
    readFile(new URL('../src/state/runtimeEvents.ts', import.meta.url), 'utf8'),
    readFile(new URL('../src/api/client.ts', import.meta.url), 'utf8'),
    readFile(
      new URL('../src/state/browserNotifications.ts', import.meta.url),
      'utf8'
    ),
    readFile(new URL('../src/state/call.ts', import.meta.url), 'utf8'),
    readFile(new URL('../src/components/AppShell.vue', import.meta.url), 'utf8'),
    readFile(new URL('../src/state/workspace.ts', import.meta.url), 'utf8'),
    readFile(new URL('../src/views/MessagesView.vue', import.meta.url), 'utf8')
  ])

  assert.match(runtime, /gateway\.subscribeMessageEvents\(/)
  assert.match(client, /MESSAGE_EVENT_INACTIVITY_TIMEOUT_MS = 40_000/)
  assert.match(client, /source\.addEventListener\('heartbeat'/)
  assert.doesNotMatch(runtime, /setInterval|refreshIncomingMessage/)
  assert.match(runtime, /queueIncomingMessageArrival\(event\)/)
  assert.match(
    runtime,
    /onMessage:[\s\S]*?queueIncomingMessageArrival\(event\)[\s\S]*?refreshMessageWorkspace\([\s\S]*?visibleMessageThreadKey\(router\.currentRoute\.value\)/
  )
  assert.doesNotMatch(runtimeEvents, /case 'messages'|RuntimeResource/)
  const messageSubscriptionStart = client.indexOf('subscribeMessageEvents(')
  const runtimeSubscriptionStart = client.indexOf(
    'subscribeRuntimeEvents(',
    messageSubscriptionStart
  )
  const messageSubscription = client.slice(messageSubscriptionStart, runtimeSubscriptionStart)
  assert.doesNotMatch(
    messageSubscription,
    /setCursor|addEventListener\('ready'|addEventListener\('reset'/
  )
  assert.match(runtime, /showBrowserNotification\(/)
  assert.match(calls, /showBrowserNotification\(/)
  assert.match(calls, /claimIncomingCallNotification\(session, notifiedIncomingCallIDs\)/)
  assert.match(browserNotifications, /modemdeck\.browserNotifications/)
  assert.doesNotMatch(browserNotifications, /modemdeck\.messageNotifications/)
  assert.match(browserNotifications, /Notification\.requestPermission\(\)/)
  assert.match(browserNotifications, /window\.addEventListener\('storage'/)
  assert.match(shell, /@click="toggleBrowserNotifications"/)
  assert.match(shell, /t\('shell\.notificationsRequireHTTPS'\)/)
  assert.match(shell, /t\('shell\.notificationsDisable'\)/)
  assert.match(shell, /t\('shell\.notificationsEnable'\)/)
  const notificationClick = shell.indexOf('@click="toggleBrowserNotifications"')
  const notificationButton = shell.slice(
    shell.lastIndexOf('<button', notificationClick),
    shell.indexOf('</button>', notificationClick)
  )
  assert.match(notificationButton, /:disabled=/)
  assert.match(notificationButton, /!browserNotificationState\.secureContext/)
  assert.match(notificationButton, /<BellRing v-if="browserNotificationState\.active"/)
  assert.match(notificationButton, /<BellOff v-else/)
  assert.doesNotMatch(
    notificationButton,
    /v-if="[^"]*browserNotificationState\.(?:secureContext|supported)/
  )
  assert.doesNotMatch(shell, /onMounted\([^]*requestPermission/)
  const refreshWorkspaceStart = workspace.indexOf(
    'export async function refreshMessageWorkspace('
  )
  const refreshWorkspaceEnd = workspace.indexOf(
    'async function refreshResource',
    refreshWorkspaceStart
  )
  const refreshWorkspace = workspace.slice(refreshWorkspaceStart, refreshWorkspaceEnd)
  assert.match(refreshWorkspace, /let threads = await refreshThreads\(\)/)
  assert.match(
    refreshWorkspace,
    /pendingIncomingThreadMessageIDs\.size > 0[\s\S]*const refreshedThreads = await refreshThreads\(\)/
  )
  assert.match(
    refreshWorkspace,
    /messageIDAtLeast\(thread\.last_message_id, messageID\)/
  )
  assert.match(refreshWorkspace, /markArrival\([\s\S]*?recentIncomingThreadKeys/)
  assert.match(refreshWorkspace, /const refreshedMessages = await refreshMessages\(thread\)/)
  assert.match(refreshWorkspace, /markArrival\([\s\S]*?recentIncomingMessageIDs/)
  assert.match(messages, /canAcknowledgeMessageThread\(/)
  assert.match(
    messages,
    /async function openThread\([\s\S]*?loadMessages\(thread, true, at\)/
  )
  assert.match(messages, /document\.visibilityState === 'visible'/)
  assert.match(messages, /document\.hasFocus\(\)/)
  assert.match(messages, /viewportAtBottom\.value/)
  assert.match(messages, /recentIncomingMessageIDs\[entry\.message\.id\]/)
  assert.match(messages, /`message-row--\$\{entry\.direction\}`/)
  assert.match(messages, /\.message-row--incoming\s*\{[^}]*align-items: flex-start/s)
  assert.match(messages, /\.message-row--outgoing\s*\{[^}]*align-items: flex-end/s)
  assert.match(messages, /prefers-reduced-motion: reduce/)
})
