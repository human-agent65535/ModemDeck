// Tabs that share a session all see the same owned calls. The tab that answers,
// dials or asks for the audio claims the call's media scope (its line), and the
// others leave that line's microphone and speaker to that tab until it closes
// or another tab claims the line. Calls on other lines are claimed separately.

export const CALL_MEDIA_CHANNEL = 'modemdeck-call-media'
export const CALL_MEDIA_TAB_LOCK_PREFIX = 'modemdeck-call-media-tab:'
const CLAIM_HISTORY_LIMIT = 32

type ClaimMessage =
  | { type: 'claim'; scope: string; tabID: string }
  | { type: 'query' }

export type CallMediaClaimChannel = Pick<BroadcastChannel, 'postMessage' | 'onmessage' | 'close'>

export type CallMediaClaimLocks = Pick<LockManager, 'request'>

export type CallMediaClaims = {
  readonly tabID: string
  /** Makes this tab the one that plays the scope's audio and tells the other tabs. */
  claim(scope: string): void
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
  if (
    message.type === 'claim' &&
    typeof message.scope === 'string' && message.scope &&
    typeof message.tabID === 'string' && message.tabID
  ) {
    return { type: 'claim', scope: message.scope, tabID: message.tabID }
  }
  return undefined
}

export function createCallMediaClaims(options: {
  tabID: string
  locks: CallMediaClaimLocks
  channel?: CallMediaClaimChannel
  /** Called when another tab claims a scope, so the media owner can step aside. */
  onClaimedElsewhere: (scope: string) => void
}): CallMediaClaims {
  const { tabID, locks, channel } = options
  const claims = new Map<string, string>()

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
      if (message.type === 'query') {
        for (const [scope, claimant] of claims) {
          if (claimant === tabID) channel.postMessage({ type: 'claim', scope, tabID })
        }
        return
      }
      if (message.tabID === tabID) return
      remember(message.scope, message.tabID)
      options.onClaimedElsewhere(message.scope)
    }
    channel.postMessage({ type: 'query' })
  }

  return {
    tabID,
    claim(scope) {
      remember(scope, tabID)
      channel?.postMessage({ type: 'claim', scope, tabID })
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
      if (channel) {
        channel.onmessage = null
        channel.close()
      }
      releaseTab()
    }
  }
}
