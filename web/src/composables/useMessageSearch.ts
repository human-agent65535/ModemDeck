import { reactive, ref, watch } from 'vue'
import { gateway } from '../api/client'
import type { MessageMatch, Resource } from '../api/types'
import { translate } from '../i18n'
import {
  acceptReloadedPages,
  loadNextPage,
  paginationState,
  reloadPages,
  resetPagination
} from '../state/pagination'
import { errorResourceStatus, userErrorMessage } from '../utils/errorMessage'
import { useDebouncedCallback } from './useDebouncedCallback'
import { useDurablePageRefresh } from './useDurablePageRefresh'

const PAUSE_MS = 250

/**
 * Finds messages by their text while somebody types. What was found stays until the next answer is
 * there, so that nothing flickers with every letter. A word is not looked for while it is composed.
 */
export function useMessageSearch(wanted: () => { q: string; line_id?: string; limit?: number }) {
  // `loading` while what is there answers an earlier question.
  const found = reactive<Resource<MessageMatch[]>>({ status: 'idle', data: [], error: '' })
  const pagination = reactive(paginationState())
  const composing = ref(false)
  let generation = 0
  const failure = (error: unknown): string => userErrorMessage(error, translate('messages.loadFailed'))

  async function ask(loaded = 0): Promise<void> {
    const current = (generation += 1)
    const query = wanted()
    try {
      const page = await reloadPages(loaded, more => gateway.searchMessages({ ...query, ...more }))
      if (current !== generation) return
      found.data = page.items
      found.status = 'ready'
      found.error = ''
      acceptReloadedPages(pagination, page.meta)
    } catch (error) {
      if (current !== generation) return
      if (!loaded) found.data = []
      found.status = errorResourceStatus(error)
      found.error = failure(error)
    }
  }

  const askSoon = useDebouncedCallback(() => void ask(), PAUSE_MS)
  watch([() => wanted().q, () => wanted().line_id, composing], ([q]) => {
    // Whatever is still on its way answers another question.
    generation += 1
    askSoon.cancel()
    found.status = q ? 'loading' : 'idle'
    found.error = ''
    if (!q) {
      found.data = []
      resetPagination(pagination)
    } else if (!composing.value) askSoon.schedule()
  })
  useDurablePageRefresh(() => ask(found.data.length), {
    enabled: () => found.status !== 'idle' && found.status !== 'loading'
  })

  return {
    found,
    pagination,
    /** For the field, to know when a word is being composed. */
    fieldListeners: {
      compositionstart: () => { composing.value = true },
      compositionend: () => { composing.value = false }
    },
    retry(): Promise<void> {
      found.status = 'loading'
      found.error = ''
      return ask()
    },
    loadMore: () => loadNextPage({
      target: found,
      pagination,
      generation: () => generation,
      loader: cursor => gateway.searchMessages({ ...wanted(), cursor }),
      restart: () => ask().then(() => found.data),
      identity: message => message.id,
      errorMessage: failure
    })
  }
}
