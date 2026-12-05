// Tabs that share a session all see the same owned calls. The tab that answers,
// dials or asks for the audio claims the call's media scope (its line), and the
// others leave that line's microphone and speaker to that tab until it closes
// or another tab claims the line. Calls on other lines are claimed separately.

export const CALL_MEDIA_CHANNEL = 'modemdeck-call-media'
export const CALL_MEDIA_TAB_LOCK_PREFIX = 'modemdeck-call-media-tab:'
const CLAIM_HISTORY_LIMIT = 32

type MuteRequest = { callID: string; requestID: string }
type MuteReply = MuteRequest & { type: 'mute'; muted: boolean }
type LineOwner = { type: 'claim' | 'acquire'; scope: string; tabID: string }
type ClaimMessage =
  | (LineOwner & { muteRequest?: MuteRequest })
  | MuteReply
  | { type: 'query' }

export type CallMediaClaimChannel = Pick<BroadcastChannel, 'postMessage' | 'onmessage' | 'close'>

export type CallMediaClaimLocks = Pick<LockManager, 'request'>

export type CallMediaClaims = {
  readonly tabID: string
  /** Makes this tab the one that plays the scope's audio and tells the other tabs. */
  claim(scope: string): void
  /** Announce an explicit move or an acquired line lock and request the previous owner's mute choice. */
  takeOver(type: LineOwner['type'], scope: string, callID: string, signal: AbortSignal, onMute: (muted: boolean) => void): void
  claimedHere(scope: string): boolean
  /** Only an explicit claim reserves the line while its media lock is free. */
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
  const { type, scope, tabID, muteRequest } = message
  if ((type !== 'claim' && type !== 'acquire') || typeof scope !== 'string' || !scope || typeof tabID !== 'string' || !tabID) return undefined
  if (muteRequest === undefined) return { type, scope, tabID }
  if (!muteRequest || typeof muteRequest !== 'object') return undefined
  const { callID, requestID } = muteRequest as Record<string, unknown>
  if (typeof callID !== 'string' || !callID || typeof requestID !== 'string' || !requestID) return undefined
  return { type, scope, tabID, muteRequest: { callID, requestID } }
}

export function createCallMediaClaims(options: {
  tabID: string
  locks: CallMediaClaimLocks
  channel?: CallMediaClaimChannel
  holdsMediaLock: (scope: string) => boolean
  muteForCall: (scope: string, callID: string) => boolean | undefined
  /** Called when another tab claims a scope, so the media owner can step aside. */
  onClaimedElsewhere: (scope: string) => void
}): CallMediaClaims {
  const { tabID, locks, channel } = options
  const claims = new Map<string, LineOwner>()
  const handoffs = new Map<string, (reply: MuteReply) => void>()

  function announce(type: LineOwner['type'], scope: string, muteRequest?: MuteRequest): void {
    const owner = { type, scope, tabID }
    remember(owner)
    channel?.postMessage({ ...owner, muteRequest })
  }

  function remember(owner: LineOwner): void {
    const { scope } = owner
    claims.delete(scope)
    claims.set(scope, owner)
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
        for (const owner of claims.values()) {
          if (owner.tabID === tabID && owner.type === 'claim') channel.postMessage(owner)
        }
        return
      }
      if (message.tabID === tabID) return
      // An acquisition predates our own lock on this line. An explicit claim still requests a handoff.
      if (message.type === 'acquire' && options.holdsMediaLock(message.scope)) return
      if (message.muteRequest && claims.get(message.scope)?.tabID === tabID) {
        const { callID, requestID } = message.muteRequest
        const muted = options.muteForCall(message.scope, callID)
        if (muted !== undefined) channel.postMessage({ type: 'mute', callID, requestID, muted })
      }
      remember(message)
      options.onClaimedElsewhere(message.scope)
    }
    channel.postMessage({ type: 'query' })
  }

  return {
    tabID,
    claim(scope) { announce('claim', scope) },
    takeOver(type, scope, callID, signal, onMute) {
      signal.throwIfAborted()
      if (!channel) {
        announce(type, scope)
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
      announce(type, scope, { callID, requestID })
    },
    claimedHere(scope) {
      return claims.get(scope)?.tabID === tabID
    },
    claimedElsewhere(scope) {
      const claimant = claims.get(scope)
      return claimant?.type === 'claim' && claimant.tabID !== tabID
    },
    async waitForClaimantExit(scope, signal) {
      const claimant = claims.get(scope)?.tabID
      if (claimant === undefined || claimant === tabID) return
      await locks.request(`${CALL_MEDIA_TAB_LOCK_PREFIX}${claimant}`, { signal }, () => undefined)
      if (claims.get(scope)?.tabID === claimant) claims.delete(scope)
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
