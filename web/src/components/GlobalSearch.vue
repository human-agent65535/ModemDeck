<script setup lang="ts">
import { computed, onBeforeUnmount, onMounted, ref } from 'vue'
import { useI18n } from 'vue-i18n'
import { useRouter } from 'vue-router'
import type { RouteLocationRaw } from 'vue-router'
import { History, MessageSquareText, Phone, UsersRound } from '@lucide/vue'
import {
  callsResource,
  communicationPeerName,
  contactIndexResource,
  ensureSearchData,
  RECORD_NAME_ONLY,
  searchableContactIndex,
  threadsResource
} from '../state/workspace'
import { formatRelativeDate } from '../utils/format'
import { communicationQuery, matchesCommunicationQuery } from '../utils/communicationSearch'
import { messageThreadRoute } from '../router/messageRoute'
import SearchField from './SearchField.vue'

const router = useRouter()
const { t } = useI18n()
const root = ref<HTMLElement | null>(null)
const query = ref('')
const open = ref(false)

const normalized = computed(() => communicationQuery(query.value))

// Matches only names carried on each record; it does not look up contact names.
const contactResults = computed(() =>
  searchableContactIndex.value
    .filter(contact => {
      if (!normalized.value.text) return false
      return matchesCommunicationQuery(normalized.value, {
        text: [contact.display_name],
        numbers: contact.phones.flatMap(phone => [phone.number, phone.normalized_number])
      })
    })
    .slice(0, 4)
)

const threadResults = computed(() =>
  threadsResource.data
    .filter(thread => {
      if (!normalized.value.text) return false
      return matchesCommunicationQuery(normalized.value, {
        text: [thread.contact_name, thread.last_content],
        numbers: [thread.peer]
      })
    })
    .slice(0, 4)
)

const callResults = computed(() =>
  callsResource.data
    .filter(call => {
      if (!normalized.value.text) return false
      return matchesCommunicationQuery(normalized.value, {
        text: [call.display_name],
        numbers: [call.remote_number]
      })
    })
    .slice(0, 4)
)

const loading = computed(
  () =>
    contactIndexResource.status === 'loading' ||
    threadsResource.status === 'loading' ||
    callsResource.status === 'loading'
)
const hasResults = computed(
  () => contactResults.value.length + threadResults.value.length + callResults.value.length > 0
)

function activate(): void {
  open.value = true
  void ensureSearchData()
}

function close(): void {
  open.value = false
}

async function go(to: RouteLocationRaw): Promise<void> {
  query.value = ''
  close()
  await router.push(to)
}

function onDocumentPointerDown(event: PointerEvent): void {
  if (root.value && !root.value.contains(event.target as Node)) close()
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
  if (event.defaultPrevented || event.isComposing) return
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
  const input = root.value?.querySelector<HTMLInputElement>('input')
  // Hidden on phones, where the search field is not part of the header.
  if (!input || !input.offsetParent) return
  event.preventDefault()
  input.focus()
  input.select()
}

onMounted(() => {
  document.addEventListener('pointerdown', onDocumentPointerDown)
  document.addEventListener('keydown', onDocumentKeydown)
})
onBeforeUnmount(() => {
  document.removeEventListener('pointerdown', onDocumentPointerDown)
  document.removeEventListener('keydown', onDocumentKeydown)
})
</script>

<template>
  <div ref="root" class="global-search" @keydown.esc="close">
    <SearchField
      v-model="query"
      :placeholder="t('shell.globalSearchPlaceholder')"
      :label="t('shell.globalSearch')"
      :shortcut="shortcutHint"
      keyshortcuts="Meta+K Control+K /"
      @focus="activate"
    />
    <div v-if="open && normalized" class="global-search__panel">
      <div v-if="loading && !hasResults" class="global-search__status">
        {{ t('shell.searching') }}
      </div>

      <template v-if="contactResults.length">
        <div class="search-group-label">
          <UsersRound :size="15" />{{ t('shell.contacts') }}
        </div>
        <button
          v-for="contact in contactResults"
          :key="contact.id"
          class="global-search__result"
          type="button"
          @click="go({ name: 'contacts', params: { contactId: contact.id } })"
        >
          <span>{{ contact.display_name }}</span>
          <small>{{ contact.phones[0]?.number }}</small>
        </button>
      </template>

      <template v-if="threadResults.length">
        <div class="search-group-label">
          <MessageSquareText :size="15" />{{ t('shell.messages') }}
        </div>
        <button
          v-for="thread in threadResults"
          :key="thread.key"
          class="global-search__result"
          type="button"
          @click="go(messageThreadRoute(thread.key))"
        >
          <span>{{
            communicationPeerName(
              { number: thread.peer, lineID: thread.line_id, recordName: thread.contact_name },
              RECORD_NAME_ONLY
            )
          }}</span>
          <small>{{ thread.last_content || t('messages.noText') }}</small>
        </button>
      </template>

      <template v-if="callResults.length">
        <div class="search-group-label">
          <History :size="15" />{{ t('shell.calls') }}
        </div>
        <button
          v-for="call in callResults"
          :key="call.id"
          class="global-search__result"
          type="button"
          @click="go({ name: 'calls', query: { selected: call.id } })"
        >
          <span>
            <Phone :size="14" />{{
              communicationPeerName(
                {
                  number: call.remote_number,
                  lineID: call.line_id,
                  recordName: call.display_name
                },
                RECORD_NAME_ONLY
              )
            }}
          </span>
          <small>{{ formatRelativeDate(call.started_at) }}</small>
        </button>
      </template>

      <div v-if="!loading && !hasResults" class="global-search__status">
        {{ t('shell.noSearchResults') }}
      </div>
    </div>
  </div>
</template>
