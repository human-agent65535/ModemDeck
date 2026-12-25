import { watch } from 'vue'
import { sessionState } from './session'

// What a tab remembers when its page is loaded again. It goes when the tab is closed.
const keys = {
  references: 'modemdeck:message-route-references:v1',
  unsentMessages: 'modemdeck:unsent-messages:v1'
}
type Kind = keyof typeof keys

/** What the person who is signed in left here. */
export function recall(kind: Kind): unknown[] {
  try {
    const { userID, records } = JSON.parse(window.sessionStorage.getItem(keys[kind]) || '{}')
    return userID === sessionState.userID ? [...records] : []
  } catch {
    // Without a store, or with a damaged one, the page starts as in a new tab.
    return []
  }
}

export function remember(kind: Kind, records: readonly unknown[]): void {
  try {
    if (records.length) window.sessionStorage.setItem(keys[kind], JSON.stringify({ userID: sessionState.userID, records }))
    else window.sessionStorage.removeItem(keys[kind])
  } catch {
    // What the page itself knows is enough until it is loaded again.
  }
}

// The next person at this tab must not find whom the one before wrote to, or what, also if somebody
// else signed in in another tab before the page started again.
watch([() => sessionState.status, () => sessionState.userID], ([status, userID]) => {
  if (status !== 'anonymous' && !userID) return
  for (const kind of Object.keys(keys) as Kind[]) if (!recall(kind).length) remember(kind, [])
}, { flush: 'sync', immediate: true })
