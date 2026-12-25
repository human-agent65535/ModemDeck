<script setup lang="ts">
import { computed, nextTick, onBeforeUnmount, onMounted, ref, useId } from 'vue'
import { useI18n } from 'vue-i18n'
import { useRouter } from 'vue-router'
import type { RouteLocationRaw } from 'vue-router'
import { History, MessageSquare, MessageSquareText, UsersRound } from '@lucide/vue'
import type { MessageMatch } from '../api/types'
import { useMessageSearch } from '../composables/useMessageSearch'
import {
  callsResource,
  communicationPeerName,
  CONTACT_NAME_FIRST,
  contactIndexResource,
  ensureSearchData,
  searchableContactIndex,
  threadsResource
} from '../state/workspace'
import { formatRelativeDate } from '../utils/format'
import { communicationQuery, matchesCommunicationQuery, matchesContact } from '../utils/communicationSearch'
import { isComposing } from '../utils/inputMethod'
import { messageThreadRoute } from '../router/messageRoute'
import LoadFailure from './LoadFailure.vue'
import MatchText from './MatchText.vue'
import SearchField from './SearchField.vue'

type Result = { name: string; detail?: string; match?: MessageMatch['match']; to: RouteLocationRaw }

const SHOWN = 4

const emit = defineEmits<{
  opened: []
}>()

const router = useRouter()
const { t } = useI18n()
const root = ref<HTMLElement | null>(null)
const query = ref('')
const open = ref(false)
const chosenIndex = ref(0)
const listID = `global-search-${useId()}`

const normalized = computed(() => communicationQuery(query.value))
const messageSearch = useMessageSearch(() => ({ q: open.value ? query.value.trim() : '', limit: SHOWN }))
const messages = messageSearch.found

function matching<Record>(
  records: readonly Record[],
  matches: (record: Record) => boolean,
  result: (record: Record) => Result
): Result[] {
  if (!normalized.value.text) return []
  return records.filter(matches).slice(0, SHOWN).map(result)
}

function peerName(number: string, lineID: string, recordName?: string): string {
  return communicationPeerName({ number, lineID, recordName }, CONTACT_NAME_FIRST)
}

/** Whether somebody was meant, by the name that is shown or that the record has, or by the number. */
function isMeant(number: string, lineID: string, recordName?: string): boolean {
  return matchesCommunicationQuery(normalized.value, {
    names: [peerName(number, lineID, recordName), recordName],
    numbers: [number]
  })
}

// Messages come last: they arrive later than the rest and must not move what is about to be chosen.
const groups = computed(() =>
  [
    {
      label: t('shell.contacts'),
      icon: UsersRound,
      results: matching(
        searchableContactIndex.value,
        contact => matchesContact(normalized.value, contact),
        contact => ({
          name: contact.display_name,
          detail: contact.phones[0]?.number || '',
          to: { name: 'contacts', params: { contactId: contact.id } }
        })
      )
    },
    {
      label: t('messages.conversations'),
      icon: MessageSquareText,
      results: matching(
        threadsResource.data,
        thread => isMeant(thread.peer, thread.line_id, thread.contact_name),
        thread => ({
          name: peerName(thread.peer, thread.line_id, thread.contact_name),
          detail: thread.last_content || t('messages.noText'),
          to: messageThreadRoute(thread.key)
        })
      )
    },
    {
      label: t('shell.calls'),
      icon: History,
      results: matching(
        callsResource.data,
        call => isMeant(call.remote_number, call.line_id, call.display_name),
        call => ({
          name: peerName(call.remote_number, call.line_id, call.display_name),
          detail: formatRelativeDate(call.started_at),
          to: { name: 'calls', query: { selected: call.id } }
        })
      )
    },
    {
      label: t('shell.messages'),
      icon: MessageSquare,
      results: messages.data.map((message): Result => ({
        name: peerName(message.peer, message.line_id, message.contact_name),
        match: message.match,
        to: messageThreadRoute(message.thread_key, { at: message.id })
      }))
    }
  ].filter(group => group.results.length > 0)
)
const results = computed(() => groups.value.flatMap(group => group.results))
// There may be fewer by now.
const activeIndex = computed(() => Math.min(chosenIndex.value, results.value.length - 1))
const loading = computed(() =>
  [contactIndexResource, threadsResource, callsResource, messages].some(resource => resource.status === 'loading')
)
const panelOpen = computed(() => open.value && Boolean(normalized.value.text))

function indexOf(result: Result): number {
  return results.value.indexOf(result)
}

function optionID(index: number): string {
  return `${listID}-option-${index}`
}

function show(): void {
  open.value = true
  void ensureSearchData()
}

function type(value: string): void {
  query.value = value
  chosenIndex.value = 0
  show()
}

// The results come with the focus in the field, and go when it leaves the search.
function onFocusout(event: FocusEvent): void {
  if (!root.value?.contains(event.relatedTarget as Node | null)) open.value = false
}

async function go(result: Result): Promise<void> {
  query.value = ''
  open.value = false
  await router.push(result.to)
  emit('opened')
}

function onKeydown(event: KeyboardEvent): void {
  if (isComposing(event)) return
  if (event.key === 'ArrowDown' || event.key === 'ArrowUp') {
    if (!results.value.length) return
    event.preventDefault()
    if (!panelOpen.value) {
      show()
      return
    }
    const count = results.value.length
    chosenIndex.value = (activeIndex.value + (event.key === 'ArrowDown' ? 1 : count - 1)) % count
    void nextTick(() => {
      root.value?.querySelector('[aria-selected="true"]')?.scrollIntoView({ block: 'nearest' })
    })
    return
  }
  if (event.key === 'Enter' && panelOpen.value) {
    event.preventDefault()
    const result = results.value[activeIndex.value]
    // Whoever types and presses Enter at once does not mean what was found before.
    if (result && !(result.match && messageSearch.outdated.value)) void go(result)
  }
}

function onEscape(event: KeyboardEvent): void {
  if (isComposing(event) || !panelOpen.value) return
  event.preventDefault()
  open.value = false
}

function field(): HTMLInputElement | null | undefined {
  return root.value?.querySelector('input')
}

const applePlatform = /mac|iphone|ipad/i.test(globalThis.navigator?.platform || '')
const shortcutHint = applePlatform ? '⌘K' : 'Ctrl K'

function editableTarget(target: EventTarget | null): boolean {
  const element = target as HTMLElement | null
  return Boolean(
    element?.isContentEditable ||
    element?.closest?.('input, textarea, select, [contenteditable="true"]')
  )
}

// ⌘K / Ctrl+K from anywhere, and "/" outside text entry, as in Linear, GitHub and Gmail.
function onDocumentKeydown(event: KeyboardEvent): void {
  if (event.defaultPrevented || isComposing(event)) return
  const commandK =
    event.key.toLowerCase() === 'k' &&
    (event.metaKey || event.ctrlKey) &&
    !event.altKey &&
    !event.shiftKey
  const slash =
    event.key === '/' &&
    !event.metaKey &&
    !event.ctrlKey &&
    !event.altKey &&
    !editableTarget(event.target)
  if (!commandK && !slash) return
  const input = field()
  // Hidden on phones, where the search field is not part of the header.
  if (!input || !input.offsetParent) return
  event.preventDefault()
  input.focus()
  input.select()
}

onMounted(() => document.addEventListener('keydown', onDocumentKeydown))
onBeforeUnmount(() => document.removeEventListener('keydown', onDocumentKeydown))
</script>

<template>
  <div ref="root" class="global-search" @focusout="onFocusout" @keydown.esc="onEscape">
    <SearchField
      :model-value="query"
      type="text"
      role="combobox"
      autocomplete="off"
      spellcheck="false"
      maxlength="200"
      :placeholder="t('shell.globalSearchPlaceholder')"
      :label="t('shell.globalSearch')"
      :shortcut="shortcutHint"
      aria-keyshortcuts="Meta+K Control+K /"
      aria-autocomplete="list"
      aria-haspopup="listbox"
      :aria-expanded="panelOpen"
      :aria-controls="listID"
      :aria-activedescendant="panelOpen && results.length ? optionID(activeIndex) : undefined"
      @update:model-value="type"
      @focus="show"
      @click="show"
      @keydown="onKeydown"
      v-on="messageSearch.fieldListeners"
    />
    <!-- Whatever is pressed here, also the scroll bar, takes the focus and gives it back to the field. -->
    <div v-if="panelOpen" class="global-search__panel" tabindex="-1" @focusin="field()?.focus()">
      <div v-if="results.length" :id="listID" role="listbox" :aria-label="t('shell.globalSearch')">
        <div v-for="group in groups" :key="group.label" role="group" :aria-label="group.label">
          <div class="global-search__group" aria-hidden="true">
            <component :is="group.icon" :size="15" />{{ group.label }}
          </div>
          <button
            v-for="result in group.results"
            :id="optionID(indexOf(result))"
            :key="indexOf(result)"
            class="global-search__result"
            :class="{ 'is-active': indexOf(result) === activeIndex }"
            type="button"
            role="option"
            tabindex="-1"
            :aria-selected="indexOf(result) === activeIndex"
            @pointermove="chosenIndex = indexOf(result)"
            @click="go(result)"
          >
            <span>{{ result.name }}</span>
            <small><MatchText v-if="result.match" :match="result.match" /><template v-else>{{ result.detail }}</template></small>
          </button>
        </div>
      </div>
      <LoadFailure v-if="messages.error" @retry="messageSearch.retry">
        <p class="global-search__status" role="alert">
          {{ messages.error }}
          <button type="button" @click="messageSearch.retry">{{ t('common.retry') }}</button>
        </p>
      </LoadFailure>
      <p v-else-if="messages.status === 'loading' || !results.length" class="global-search__status" role="status">
        {{ loading ? t('shell.searching') : t('shell.noSearchResults') }}
      </p>
    </div>
  </div>
</template>

<style scoped>
.global-search {
  position: relative;
  width: min(680px, 66vw);
  /* Gives way to the header controls (call pill, receive-calls menu) before they wrap. */
  min-width: 200px;
}

.global-search :deep(.search-field) {
  background: var(--background);
}

.global-search__panel {
  position: absolute;
  top: calc(100% + 9px);
  right: 0;
  left: 0;
  max-height: min(560px, calc(100vh - 100px));
  padding: 7px;
  overflow-y: auto;
  background: var(--surface);
  border: 1px solid var(--border);
  border-radius: var(--radius-sm);
  box-shadow: var(--shadow);
}

.global-search__group {
  display: flex;
  min-height: 30px;
  align-items: center;
  gap: 7px;
  padding: 7px 10px 4px;
  color: var(--faint);
  font-size: var(--text-2xs);
  font-weight: var(--weight-strong);
  text-transform: uppercase;
}

.global-search__result {
  display: flex;
  width: 100%;
  min-height: 46px;
  align-items: center;
  justify-content: space-between;
  gap: var(--space-4);
  padding: 8px 10px;
  text-align: left;
  border-radius: var(--radius-sm);
}

.global-search__result.is-active {
  background: var(--surface-selected);
}

.global-search__result > span,
.global-search__result > small {
  overflow: hidden;
  text-overflow: ellipsis;
  white-space: nowrap;
}

.global-search__result > span {
  min-width: 0;
  font-size: var(--text-base);
  font-weight: var(--weight-strong);
}

.global-search__result > small {
  max-width: 46%;
  color: var(--muted);
  font-size: var(--text-xs);
}

.global-search__status {
  padding: 24px 14px;
  color: var(--muted);
  font-size: var(--text-sm);
  text-align: center;
}

.global-search__status button {
  color: var(--accent-strong);
  font-weight: var(--weight-strong);
}

@media (max-width: 1100px) {
  .global-search {
    width: auto;
    min-width: 0;
    flex: 1 1 auto;
  }
}

@media (max-width: 640px) {
  .global-search {
    display: none;
  }
}
</style>
