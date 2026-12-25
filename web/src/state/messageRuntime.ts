import type { Router } from 'vue-router'
import { fixtureMode, gateway } from '../api/client'
import type { IncomingMessageEvent } from '../api/types'
import { translate } from '../i18n'
import {
  messageThreadRoute,
  visibleMessageThreadKey
} from '../router/messageRoute'
import {
  communicationPeerName,
  CONTACT_NAME_FIRST,
  lineForKey,
  lineLabel,
  queueIncomingMessageArrival,
  refreshMessageWorkspace
} from './workspace'
import { showBrowserNotification } from './browserNotifications'
import { playIncomingMessageSound } from './browserSounds'
import { uncoverPage } from './ui'

const incomingMessageAlertWindowMilliseconds = 60_000

let closeStream: (() => void) | undefined
let activeRouter: Router | undefined
let streamOpened = false

export function initializeMessageRuntime(router: Router): void {
  if (activeRouter || fixtureMode) return
  activeRouter = router
  closeStream = gateway.subscribeMessageEvents({
    onOpen: () => {
      if (activeRouter !== router) return
      if (streamOpened) {
        void refreshMessageWorkspace(
          visibleMessageThreadKey(router.currentRoute.value)
        )
      }
      streamOpened = true
    },
    onMessage: event => {
      if (activeRouter !== router) return
      const shouldAlert = shouldAlertIncomingMessage(event)
      if (shouldAlert) queueIncomingMessageArrival(event)
      void refreshMessageWorkspace(
        visibleMessageThreadKey(router.currentRoute.value)
      )
      if (!shouldAlert) return
      playIncomingMessageSound(event.message_id)
      showIncomingMessageNotification(event, router)
    }
  })
}

export function shutdownMessageRuntime(): void {
  closeStream?.()
  closeStream = undefined
  activeRouter = undefined
  streamOpened = false
}

export function shouldAlertIncomingMessage(
  event: IncomingMessageEvent,
  now = Date.now()
): boolean {
  const observedAt = Date.parse(event.observed_at)
  return (
    Number.isFinite(observedAt) &&
    Math.abs(now - observedAt) <= incomingMessageAlertWindowMilliseconds
  )
}

export function incomingMessageRoute(event: IncomingMessageEvent): {
  name: 'messages'
  params: { threadRef: string }
} {
  return messageThreadRoute(event.thread_key) as {
    name: 'messages'
    params: { threadRef: string }
  }
}

function showIncomingMessageNotification(event: IncomingMessageEvent, router: Router): void {
  const line = lineForKey(event.line_id)
  // The event carries no name of its own, so only the contact's name applies.
  const sender = communicationPeerName(
    { number: event.peer, lineID: event.line_id },
    CONTACT_NAME_FIRST
  )
  const title = line ? `${sender} · ${lineLabel(line)}` : sender
  showBrowserNotification({
    title,
    body: event.content || translate('runtime.newMessage'),
    tag: `modemdeck-sms-${event.message_id}`,
    onClick: () => {
      window.focus()
      uncoverPage()
      void router.push(incomingMessageRoute(event))
    }
  })
}
