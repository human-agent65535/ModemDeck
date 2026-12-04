// Tabs that share a session all see the same owned call. The tab that answers,
// dials or asks for the audio claims it, and the others leave the microphone
// and speaker to that tab until it closes or another tab claims the call.

export const CALL_MEDIA_CHANNEL = 'modemdeck-call-media'
export const CALL_MEDIA_TAB_LOCK_PREFIX = 'modemdeck-call-media-tab:'
const CLAIM_HISTORY_LIMIT = 32

type ClaimMessage =
  | { type: 'claim'; callID: string; tabID: string }
  | { type: 'query' }

export type CallMediaClaimChannel = Pick<BroadcastChannel, 'postMessage' | 'onmessage' | 'close'>

export type CallMediaClaimLocks = Pick<LockManager, 'request'>

export type CallMediaClaims = {
  readonly tabID: string
  /** Makes this tab the one that plays the call's audio and tells the other tabs. */
  claim(callID: string): void
  claimedHere(callID: string): boolean
  claimedElsewhere(callID: string): boolean
  /** Resolves once the tab holding the claim has closed, clearing its claim. */
  waitForClaimantExit(callID: string, signal: AbortSignal): Promise<void>
  /** Stops coordinating, as if the tab had closed. */
  close(): void
}

function claimMessage(value: unknown): ClaimMessage | undefined {
  if (!value || typeof value !== 'object') return undefined
  const message = value as Record<string, unknown>
  if (message.type === 'query') return { type: 'query' }
  if (
    message.type === 'claim' &&
    typeof message.callID === 'string' && message.callID &&
    typeof message.tabID === 'string' && message.tabID
  ) {
    return { type: 'claim', callID: message.callID, tabID: message.tabID }
  }
  return undefined
}

export function createCallMediaClaims(options: {
  tabID: string
  locks: CallMediaClaimLocks
  channel?: CallMediaClaimChannel
  /** Called when another tab claims a call, so the media owner can step aside. */
  onClaimedElsewhere: (callID: string) => void
}): CallMediaClaims {
  const { tabID, locks, channel } = options
  const claims = new Map<string, string>()

  function remember(callID: string, claimant: string): void {
    claims.delete(callID)
    claims.set(callID, claimant)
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
      if (message.type === 'query') {
        for (const [callID, claimant] of claims) {
          if (claimant === tabID) channel.postMessage({ type: 'claim', callID, tabID })
        }
        return
      }
      if (message.tabID === tabID) return
      remember(message.callID, message.tabID)
      options.onClaimedElsewhere(message.callID)
    }
    channel.postMessage({ type: 'query' })
  }

  return {
    tabID,
    claim(callID) {
      remember(callID, tabID)
      channel?.postMessage({ type: 'claim', callID, tabID })
    },
    claimedHere(callID) {
      return claims.get(callID) === tabID
    },
    claimedElsewhere(callID) {
      const claimant = claims.get(callID)
      return claimant !== undefined && claimant !== tabID
    },
    async waitForClaimantExit(callID, signal) {
      const claimant = claims.get(callID)
      if (claimant === undefined || claimant === tabID) return
      await locks.request(`${CALL_MEDIA_TAB_LOCK_PREFIX}${claimant}`, { signal }, () => undefined)
      if (claims.get(callID) === claimant) claims.delete(callID)
    },
    close() {
      closed = true
      if (channel) {
        channel.onmessage = null
        channel.close()
      }
      releaseTab()
    }
  }
}
