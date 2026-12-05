// Tabs that share a session all see the same owned calls. The tab that answers,
// dials or asks for the audio claims the call's media scope (its line), and the
// others leave that line's microphone and speaker to that tab until it closes
// or another tab claims the line. Calls on other lines are claimed separately.

export const CALL_MEDIA_CHANNEL = 'modemdeck-call-media'
export const CALL_MEDIA_TAB_LOCK_PREFIX = 'modemdeck-call-media-tab:'
const CLAIM_HISTORY_LIMIT = 32

type MuteRequest = { callID: string; requestID: string }
type MuteReply = MuteRequest & { type: 'mute'; muted: boolean }
type ClaimMessage =
  | { type: 'claim'; scope: string; tabID: string; muteRequest?: MuteRequest }
  | MuteReply
  | { type: 'query' }

export type CallMediaClaimChannel = Pick<BroadcastChannel, 'postMessage' | 'onmessage' | 'close'>

export type CallMediaClaimLocks = Pick<LockManager, 'request'>

export type CallMediaClaims = {
  readonly tabID: string
  /** Makes this tab the one that plays the scope's audio and tells the other tabs. */
  claim(scope: string): void
  /** Claims the line immediately. A reply can arrive before or after the line lock. */
  takeOver(scope: string, callID: string, signal: AbortSignal, onMute: (muted: boolean) => void): void
  claimedHere(scope: string): boolean
  claimedElsewhere(scope: string): boolean
  /** Resolves once the tab holding the claim has closed, clearing its claim. */
  waitForClaimantExit(scope: string, signal: AbortSignal): Promise<void>
  /** Stops coordinating, as if the tab had closed. */
  close(): void
}

function claimMessage(value: unknown): ClaimMessage | undefined {
  if (!value || typeof value !== 'object') return undefined
  const message = value as Record<string, unknown>
  if (message.type === 'query') return { type: 'query' }
  if (message.type === 'mute' && typeof message.callID === 'string' &&
      typeof message.requestID === 'string' && typeof message.muted === 'boolean') {
    return { type: 'mute', callID: message.callID, requestID: message.requestID, muted: message.muted }
  }
  const { scope, tabID, muteRequest } = message
  if (message.type !== 'claim' || typeof scope !== 'string' || !scope || typeof tabID !== 'string' || !tabID) return undefined
  if (muteRequest === undefined) return { type: 'claim', scope, tabID }
  if (!muteRequest || typeof muteRequest !== 'object') return undefined
  const { callID, requestID } = muteRequest as Record<string, unknown>
  if (typeof callID !== 'string' || !callID || typeof requestID !== 'string' || !requestID) return undefined
  return { type: 'claim', scope, tabID, muteRequest: { callID, requestID } }
}

export function createCallMediaClaims(options: {
  tabID: string
  locks: CallMediaClaimLocks
  channel?: CallMediaClaimChannel
  muteForCall: (scope: string, callID: string, claimedHere: boolean) => boolean | undefined
  /** Called when another tab claims a scope, so the media owner can step aside. */
  onClaimedElsewhere: (scope: string) => void
}): CallMediaClaims {
  const { tabID, locks, channel } = options
  const claims = new Map<string, string>()
  const handoffs = new Map<string, (reply: MuteReply) => void>()

  function claim(scope: string, muteRequest?: MuteRequest): void {
    remember(scope, tabID)
    channel?.postMessage({ type: 'claim', scope, tabID, muteRequest })
  }

  function remember(scope: string, claimant: string): void {
    claims.delete(scope)
    claims.set(scope, claimant)
    while (claims.size > CLAIM_HISTORY_LIMIT) {
      const oldest = claims.keys().next().value
      if (oldest === undefined) break
      claims.delete(oldest)
    }
  }

  // Held for the life of the tab: other tabs learn it closed when they get it.
  let closed = false
  let releaseTab: () => void = () => undefined
  void locks.request(
    `${CALL_MEDIA_TAB_LOCK_PREFIX}${tabID}`,
    () => new Promise<void>(resolve => {
      releaseTab = resolve
      if (closed) resolve()
    })
  )

  if (channel) {
    channel.onmessage = ({ data }) => {
      const message = claimMessage(data)
      if (!message) return
      if (message.type === 'mute') {
        handoffs.get(message.requestID)?.(message)
        return
      }
      if (message.type === 'query') {
        for (const [scope, claimant] of claims) {
          if (claimant === tabID) channel.postMessage({ type: 'claim', scope, tabID })
        }
        return
      }
      if (message.tabID === tabID) return
      const claimant = claims.get(message.scope)
      if (message.muteRequest && (claimant === undefined || claimant === tabID)) {
        const { callID, requestID } = message.muteRequest
        const muted = options.muteForCall(message.scope, callID, claimant === tabID)
        if (muted !== undefined) channel.postMessage({ type: 'mute', callID, requestID, muted })
      }
      remember(message.scope, message.tabID)
      options.onClaimedElsewhere(message.scope)
    }
    channel.postMessage({ type: 'query' })
  }

  return {
    tabID,
    claim,
    takeOver(scope, callID, signal, onMute) {
      signal.throwIfAborted()
      if (!channel) {
        claim(scope)
        return
      }
      const requestID = crypto.randomUUID()
      const forget = () => handoffs.delete(requestID)
      signal.addEventListener('abort', forget, { once: true })
      handoffs.set(requestID, reply => {
        if (reply.callID !== callID) return
        signal.removeEventListener('abort', forget)
        forget()
        onMute(reply.muted)
      })
      claim(scope, { callID, requestID })
    },
    claimedHere(scope) {
      return claims.get(scope) === tabID
    },
    claimedElsewhere(scope) {
      const claimant = claims.get(scope)
      return claimant !== undefined && claimant !== tabID
    },
    async waitForClaimantExit(scope, signal) {
      const claimant = claims.get(scope)
      if (claimant === undefined || claimant === tabID) return
      await locks.request(`${CALL_MEDIA_TAB_LOCK_PREFIX}${claimant}`, { signal }, () => undefined)
      if (claims.get(scope) === claimant) claims.delete(scope)
    },
    close() {
      closed = true
      handoffs.clear()
      if (channel) {
        channel.onmessage = null
        channel.close()
      }
      releaseTab()
    }
  }
}
