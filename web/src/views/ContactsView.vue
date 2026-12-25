<script setup lang="ts">
import { computed, onMounted, ref, watch } from 'vue'
import { useI18n } from 'vue-i18n'
import { useRoute, useRouter } from 'vue-router'
import {
  MessageSquareText,
  Pencil,
  Phone,
  Star,
  Trash2,
  UserPlus,
  UserRound
} from '@lucide/vue'
import type { Contact, ContactIndexEntry, ContactInput } from '../api/types'
import LineTag from '../components/LineTag.vue'
import RecentActivitySection from '../components/RecentActivitySection.vue'
import BatchActionBar from '../components/BatchActionBar.vue'
import BaseAvatar from '../components/BaseAvatar.vue'
import ContactEditor from '../components/ContactEditor.vue'
import ContactNumberActions from '../components/ContactNumberActions.vue'
import InfiniteScrollTrigger from '../components/InfiniteScrollTrigger.vue'
import ListItemAvatarStatus from '../components/ListItemAvatarStatus.vue'
import ListItemStatusRail from '../components/ListItemStatusRail.vue'
import ListSkeleton from '../components/ListSkeleton.vue'
import ListSelectionToggle from '../components/ListSelectionToggle.vue'
import SearchField from '../components/SearchField.vue'
import SelectableListRow from '../components/SelectableListRow.vue'
import StatePanel from '../components/StatePanel.vue'
import SwipeActionRow from '../components/SwipeActionRow.vue'
import LoadingSkeletonBoundary from '../components/skeletons/LoadingSkeletonBoundary.vue'
import WorkspaceDetailSkeleton from '../components/skeletons/WorkspaceDetailSkeleton.vue'
import CommunicationListToolbar from '../components/workspace/CommunicationListToolbar.vue'
import FavoriteActionButton from '../components/workspace/FavoriteActionButton.vue'
import WorkspaceDetailActions from '../components/workspace/WorkspaceDetailActions.vue'
import WorkspaceDetailHeader from '../components/workspace/WorkspaceDetailHeader.vue'
import WorkspaceDetailPane from '../components/workspace/WorkspaceDetailPane.vue'
import WorkspaceListHeader from '../components/workspace/WorkspaceListHeader.vue'
import WorkspaceMasterDetail from '../components/workspace/WorkspaceMasterDetail.vue'
import { useInitialLoadBarrier } from '../composables/useInitialLoadBarrier'
import { useContactDetails } from '../composables/useContactDetails'
import { useDurablePageRefresh } from '../composables/useDurablePageRefresh'
import { useListArrivals } from '../composables/useListArrivals'
import { useListSelection } from '../composables/useListSelection'
import { skeletonPreviewEnabled } from '../composables/useSkeletonPreview'
import { messageComposeRoute } from '../router/messageRoute'
import { attempt } from '../state/attempt'
import { requestConfirmation } from '../state/confirmation'
import { showSuccess } from '../state/feedback'
import { PAGE } from '../state/pagination'
import { openDialer } from '../state/ui'
import {
  capabilityReason,
  bootstrapResource,
  contactDetailResource,
  contactIndexResource,
  contactsResource,
  contactsPagination,
  contactEditingAvailable,
  contactMatchesIndex,
  defaultLineID,
  deleteContact,
  deleteContacts,
  lineKey,
  lineName,
  loadBootstrap,
  loadContactDetails,
  loadContactIndex,
  loadContacts,
  loadMoreContacts,
  refreshContacts,
  saveContact
} from '../state/workspace'
import { phoneDestination, primaryPhone, primaryPhoneDestination } from '../utils/format'
import { contactInputFromContact } from '../utils/contactInput'
import { userErrorMessage } from '../utils/errorMessage'
import { communicationQuery, matchesContact } from '../utils/communicationSearch'

type ListedContact = Contact | ContactIndexEntry

const route = useRoute()
const router = useRouter()
const { t } = useI18n()
const search = ref('')
const contactList = ref<HTMLElement | null>(null)
const editorOpen = ref(false)
const editing = ref<Contact | undefined>()
const saving = ref(false)
const editorError = ref('')
const deleting = ref(false)
const favoritePending = ref(false)
const batchBusy = ref(false)
const selection = useListSelection<ListedContact>(contact => contact.id)
const selecting = selection.active
const selectionCount = selection.count
const { loading: initialLoading, waitFor: waitForInitialLoad } = useInitialLoadBarrier()
useDurablePageRefresh(() => refreshContacts(), {
  enabled: () => route.name === 'contacts'
})
const contactArrivals = useListArrivals(
  () => ({
    items: contactsResource.data,
    ready: contactsResource.status === 'ready',
    animate: !contactsPagination.loadingMore
  }),
  contact => contact.id
)

// The list comes page by page, the index of all contacts at once: a search goes through that.
const query = computed(() => communicationQuery(search.value))
const searching = computed(() => Boolean(query.value.text))
const listed = computed(() => (searching.value ? contactIndexResource : contactsResource))
const filteredContacts = computed<ListedContact[]>(() => {
  const contacts = searching.value
    ? contactIndexResource.data.filter(contact => matchesContact(query.value, contact))
    : contactsResource.data.slice()
  return contacts.sort((a, b) => a.display_name.localeCompare(b.display_name))
})
// What a search finds is all there at once, but drawing thousands would hold up every letter.
const drawn = ref(PAGE)
const drawnContacts = computed(() =>
  searching.value ? filteredContacts.value.slice(0, drawn.value) : filteredContacts.value
)
const loadedContacts = computed(() => new Map(contactsResource.data.map(contact => [contact.id, contact])))

/** What the index leaves out, for contacts that are not in the list yet with the details of their avatar. */
function known(contact: ListedContact): Contact | null | undefined {
  return loadedContacts.value.get(contact.id) ?? contactDetailResource(contact.id)?.data
}

const selectedId = computed(() => String(route.params.contactId || ''))
const listedContact = computed(() =>
  contactsResource.data.find(contact => contact.id === selectedId.value && contactMatchesIndex(contact))
)
const selectedDetails = useContactDetails(() =>
  selectedId.value && !listedContact.value
    ? selectedId.value
    : undefined
)
const selected = computed(() => listedContact.value || selectedDetails.value?.data || undefined)
const messageUnavailable = computed(() => capabilityReason('message'))
const dialUnavailable = computed(() => capabilityReason('dial'))
const selectedPrimaryNumber = computed(() =>
  selected.value ? primaryPhoneDestination(selected.value.phones) : ''
)
const searchedPhone = computed(() => {
  const value = search.value.trim()
  const digits = value.replace(/\D/g, '')
  return digits.length >= 3 && /^[+\d\s().-]+$/.test(value) ? value : ''
})
const contactLines = computed(
  () => bootstrapResource.data?.lines.filter(line => Boolean(lineKey(line))) || []
)
const batchContacts = computed(() => selection.selected(filteredContacts.value))

watch(search, () => {
  drawn.value = PAGE
  selection.clear()
  if (contactList.value) contactList.value.scrollTop = 0
})
watch(filteredContacts, contacts => selection.reconcile(contacts))

function selectContact(contact: ListedContact): void {
  void router.push({ name: 'contacts', params: { contactId: contact.id } })
}

function openNew(): void {
  editing.value = undefined
  editorError.value = ''
  editorOpen.value = true
}

function openEdit(contact: Contact): void {
  editing.value = contact
  editorError.value = ''
  editorOpen.value = true
}

async function save(input: ContactInput): Promise<void> {
  saving.value = true
  editorError.value = ''
  try {
    const contact = await saveContact(input, editing.value?.id)
    editorOpen.value = false
    await router.push({ name: 'contacts', params: { contactId: contact.id } })
    showSuccess(t('common.saved'))
  } catch (error) {
    editorError.value = userErrorMessage(error, t('contacts.saveFailed'))
  } finally {
    saving.value = false
  }
}

async function remove(contact: ListedContact): Promise<void> {
  const confirmed = await requestConfirmation({
    title: t('contacts.deleteConfirmTitle'),
    message: t('contacts.deleteConfirmMessage', { name: contact.display_name }),
    confirmLabel: t('common.delete'),
    tone: 'danger'
  })
  if (!confirmed) return
  deleting.value = true
  await attempt(`contact-delete:${contact.id}`, t('contacts.deleteFailed'), async () => {
    await deleteContact(contact)
    if (selectedId.value === contact.id) {
      await router.replace({ name: 'contacts' })
    }
  })
  deleting.value = false
}

async function batchDelete(): Promise<void> {
  const contacts = batchContacts.value
  if (batchBusy.value || contacts.length === 0) return
  const confirmed = await requestConfirmation({
    title: t('contacts.deleteSelectedTitle'),
    message: t('contacts.deleteSelectedMessage', { count: contacts.length }),
    confirmLabel: t('common.delete'),
    tone: 'danger'
  })
  if (!confirmed) return
  batchBusy.value = true
  await attempt('contacts-delete', t('contacts.deleteFailed'), async () => {
    const deleted = new Set(contacts.map(contact => contact.id))
    await deleteContacts(contacts)
    if (deleted.has(selectedId.value)) {
      await router.replace({ name: 'contacts' })
    }
    selection.exit()
  })
  batchBusy.value = false
}

async function toggleFavorite(contact: Contact): Promise<void> {
  if (favoritePending.value) return
  favoritePending.value = true
  await attempt(`contact-favorite:${contact.id}`, t('common.favoriteFailed'), () =>
    saveContact(
      contactInputFromContact(contact, { favorite: !contact.favorite }),
      contact.id
    )
  )
  favoritePending.value = false
}

function call(contact: Contact, number: string): void {
  if (dialUnavailable.value) return
  openDialer(number, contact.display_name, contact.preferred_line_id || '')
}

function message(contact: Contact, number: string): void {
  if (messageUnavailable.value) return
  void router.push(
    messageComposeRoute({
      recipient: number,
      name: contact.display_name,
      lineKey: contact.preferred_line_id || ''
    })
  )
}

function openSavedContact(contact: Contact): void {
  search.value = ''
  selectContact(contact)
}

function preferredLineName(contact: Contact): string {
  return contact.preferred_line_id ? lineName(contact.preferred_line_id) : ''
}

function preferredLine(contact: Contact) {
  return contactLines.value.find(item => lineKey(item) === contact.preferred_line_id)
}

onMounted(() => {
  void loadContactIndex()
  void waitForInitialLoad([() => loadBootstrap(), () => refreshContacts()])
})
</script>

<template>
  <WorkspaceMasterDetail
    :has-selection="Boolean(selectedId)"
    :batch-selecting="selecting"
  >
    <template #list>
      <WorkspaceListHeader
        :title="t('shell.contacts')"
        :more="!searching && contactsPagination.hasMore"
        compact-mode="floating-action"
        :count="
          !initialLoading && listed.status === 'ready'
            ? filteredContacts.length
            : undefined
        "
      >
        <template #actions>
          <button
            v-if="contactEditingAvailable"
            class="pane-create-button mobile-list-fab"
            type="button"
            :title="t('contacts.new')"
            :aria-label="t('contacts.new')"
            @click="openNew"
          >
            <UserPlus :size="19" />
            <span>{{ t('contacts.new') }}</span>
          </button>
        </template>
      </WorkspaceListHeader>
      <CommunicationListToolbar>
        <template #primary>
          <ListSelectionToggle
            :active="selecting"
            :label="t('common.selectMultiple')"
            :done-label="t('common.done')"
            :disabled="contactsResource.status !== 'ready' || contactsResource.data.length === 0"
            @toggle="selection.toggleMode"
          />
          <SearchField v-model="search" :placeholder="t('common.search')" />
        </template>
      </CommunicationListToolbar>

      <LoadingSkeletonBoundary
        :loading="initialLoading || listed.status === 'loading'"
      >
        <template #skeleton>
          <ListSkeleton :label="t('contacts.loading')" />
        </template>
        <StatePanel
          v-if="listed.status === 'forbidden'"
          state="forbidden"
          :title="t('contacts.forbidden')"
          :detail="listed.error"
        />
        <StatePanel
          v-else-if="listed.status === 'error'"
          state="error"
          :title="t('contacts.loadFailed')"
          :detail="listed.error"
          retryable
          @retry="searching ? loadContactIndex() : loadContacts(true)"
        />
        <div v-else ref="contactList" class="item-list" role="list">
        <div
          v-if="
            filteredContacts.length === 0 &&
            (searching || (!contactsPagination.hasMore && !contactsPagination.loadingMore))
          "
          class="contact-empty-state"
        >
          <StatePanel
            state="empty"
            :title="searching ? t('contacts.noMatches') : t('contacts.empty')"
          >
            <template v-if="searching && !searchedPhone" #actions>
              <button class="secondary-button" type="button" @click="search = ''">
                {{ t('common.clearSearch') }}
              </button>
            </template>
          </StatePanel>
          <ContactNumberActions
            v-if="searchedPhone"
            :number="searchedPhone"
            @saved="openSavedContact"
          />
        </div>
        <template v-else>
          <SelectableListRow
            v-for="contact in drawnContacts"
            :key="contact.id"
            :active="selecting"
            :selected="selection.has(contact)"
            :arriving="contactArrivals.isArriving(contact.id)"
            :label="t('common.selectItem', { name: contact.display_name })"
            @toggle="selection.toggle(contact)"
          >
            <SwipeActionRow
              :delete-label="t('common.delete')"
              :disabled="selecting || deleting"
              @delete="remove(contact)"
            >
              <button
                class="list-item"
                :class="{ 'is-selected': contact.id === selectedId }"
                type="button"
                :aria-current="contact.id === selectedId ? 'true' : undefined"
                @click="selectContact(contact)"
              >
                <ListItemAvatarStatus>
                  <BaseAvatar
                    :name="contact.display_name"
                    :src="known(contact)?.avatar"
                    :contact-id="loadedContacts.has(contact.id) ? undefined : contact.id"
                  />
                </ListItemAvatarStatus>
                <span class="list-item__content">
                  <strong>{{ contact.display_name }}</strong>
                  <small>{{ primaryPhone(contact.phones) || t('contacts.noNumber') }}</small>
                </span>
                <ListItemStatusRail>
                  <template #favorite>
                    <Star
                      v-if="known(contact)?.favorite"
                      class="contact-favorite-mark"
                      :size="15"
                      fill="currentColor"
                      :aria-label="t('contacts.favorited')"
                    />
                  </template>
                </ListItemStatusRail>
              </button>
            </SwipeActionRow>
          </SelectableListRow>
        </template>
        <InfiniteScrollTrigger
          :has-more="searching ? drawnContacts.length < filteredContacts.length : contactsPagination.hasMore"
          :loading="!searching && contactsPagination.loadingMore"
          :error="searching ? '' : contactsPagination.error"
          :loading-label="t('contacts.loading')"
          :retry-label="t('common.retry')"
          @load="searching ? (drawn += PAGE) : loadMoreContacts()"
        />
        </div>
      </LoadingSkeletonBoundary>
      <BatchActionBar
        v-if="selecting"
        :selected="selectionCount"
        :total="filteredContacts.length"
        :selected-label="t('common.selectedCount', { count: selectionCount })"
        :select-all-label="t('common.selectAll')"
        :clear-all-label="t('common.clearAll')"
        :done-label="t('common.done')"
        :busy="batchBusy"
        @select-all="selection.selectAll(filteredContacts)"
        @done="selection.exit"
      >
        <button
          v-if="batchContacts.length > 0"
          class="is-danger"
          type="button"
          :disabled="batchBusy"
          :title="t('common.delete')"
          @click="batchDelete"
        >
          <Trash2 :size="17" />
          <span>{{ t('common.delete') }}</span>
        </button>
      </BatchActionBar>
    </template>

    <template #detail>
      <WorkspaceDetailPane
        :content-key="initialLoading || skeletonPreviewEnabled ? null : selected?.id"
      >
        <template v-if="selected">
          <WorkspaceDetailHeader>
          <template #identity>
            <BaseAvatar
              :name="selected.display_name"
              :src="selected.avatar"
              size="medium"
            />
            <div class="workspace-detail-identity">
              <h2>{{ selected.display_name }}</h2>
              <span v-if="selectedPrimaryNumber">{{ primaryPhone(selected.phones) }}</span>
            </div>
          </template>
          <template #actions>
            <WorkspaceDetailActions>
              <template v-if="selectedPrimaryNumber" #primary>
                <button
                  class="workspace-detail-command workspace-detail-command--primary"
                  type="button"
                  :disabled="Boolean(dialUnavailable)"
                  :title="dialUnavailable || t('calls.dial')"
                  :aria-label="t('dashboard.callContact', { name: selected.display_name })"
                  @click="call(selected, selectedPrimaryNumber)"
                >
                  <Phone :size="17" />
                  <span>{{ t('calls.dial') }}</span>
                </button>
                <button
                  class="workspace-detail-command"
                  type="button"
                  :disabled="Boolean(messageUnavailable)"
                  :title="messageUnavailable || t('dashboard.message')"
                  :aria-label="t('dashboard.messageContact', { name: selected.display_name })"
                  @click="message(selected, selectedPrimaryNumber)"
                >
                  <MessageSquareText :size="17" />
                  <span>{{ t('dashboard.message') }}</span>
                </button>
              </template>
              <template v-if="contactEditingAvailable" #trailing>
                <FavoriteActionButton
                  :active="selected.favorite"
                  :disabled="favoritePending"
                  :activate-label="t('contacts.favorite')"
                  :deactivate-label="t('contacts.unfavorite')"
                  @toggle="toggleFavorite(selected)"
                />
              </template>
              <template v-if="contactEditingAvailable" #secondary>
                <button
                  class="icon-button"
                  type="button"
                  :title="t('contacts.edit')"
                  @click="openEdit(selected)"
                >
                  <Pencil :size="18" />
                  <span class="workspace-detail-action__label">{{ t('contacts.edit') }}</span>
                </button>
                <button
                  class="icon-button icon-button--danger"
                  type="button"
                  :title="t('contacts.delete')"
                  :disabled="deleting"
                  @click="remove(selected)"
                >
                  <Trash2 :size="18" />
                  <span class="workspace-detail-action__label">{{ t('contacts.delete') }}</span>
                </button>
              </template>
            </WorkspaceDetailActions>
          </template>
        </WorkspaceDetailHeader>

        <div class="contact-detail">
          <section class="detail-section">
            <h3>{{ t('contacts.phoneNumbers') }}</h3>
            <div v-for="phone in selected.phones" :key="phone.id" class="phone-detail-row">
              <span>
                <small>
                  {{ phone.label || t('contacts.phone')
                  }}{{ phone.primary ? ` · ${t('contacts.primary')}` : '' }}
                </small>
                <strong>{{ phone.number }}</strong>
              </span>
              <span class="row-actions">
                <button
                  class="icon-button"
                  type="button"
                  :disabled="Boolean(dialUnavailable)"
                  :title="dialUnavailable || t('calls.dial')"
                  @click="call(selected, phoneDestination(phone))"
                >
                  <Phone :size="18" />
                </button>
                <button
                  class="icon-button"
                  type="button"
                  :disabled="Boolean(messageUnavailable)"
                  :title="messageUnavailable || t('messages.sendMessage')"
                  @click="message(selected, phoneDestination(phone))"
                >
                  <MessageSquareText :size="18" />
                </button>
              </span>
            </div>
            <p v-if="selected.preferred_line_id" class="contact-preferred-line">
              <small>{{ t('contacts.preferredLine') }}</small>
              <LineTag
                v-if="preferredLine(selected)"
                :line="preferredLine(selected)!"
                :fallback="preferredLineName(selected)"
              />
              <strong v-else>{{ preferredLineName(selected) }}</strong>
            </p>
          </section>
          <section v-if="selected.notes" class="detail-section contact-notes">
            <h3>{{ t('contacts.notes') }}</h3>
            <p>{{ selected.notes }}</p>
          </section>
          <RecentActivitySection
            :numbers="selected.phones.map(phone => phoneDestination(phone))"
          />
          <p v-if="dialUnavailable || messageUnavailable" class="unavailable-note">
            {{ dialUnavailable || messageUnavailable }}
          </p>
          </div>
        </template>
        <template #empty>
          <LoadingSkeletonBoundary
            :loading="Boolean(selectedId) && (initialLoading || selectedDetails?.status === 'loading')"
          >
            <template #skeleton>
              <WorkspaceDetailSkeleton
                :label="t('contacts.loading')"
                shape="contact"
              />
            </template>
            <StatePanel
              v-if="selectedDetails?.status === 'error' || selectedDetails?.status === 'forbidden'"
              :state="selectedDetails.status"
              :title="t('contacts.loadFailed')"
              :detail="selectedDetails.error"
              retryable
              @retry="loadContactDetails(selectedId)"
            />
            <StatePanel
              v-else
              state="empty"
              :title="t('contacts.select')"
              :detail="t('contacts.detailPlaceholder')"
            >
              <template #icon><UserRound :size="24" /></template>
            </StatePanel>
          </LoadingSkeletonBoundary>
        </template>
      </WorkspaceDetailPane>
    </template>
  </WorkspaceMasterDetail>

  <ContactEditor
    :open="editorOpen"
    :contact="editing"
    :lines="contactLines"
    :default-line-id="defaultLineID"
    :saving="saving"
    :error="editorError"
    @close="editorOpen = false"
    @save="save"
  />
</template>

<style scoped>
.contact-empty-state {
  display: flex;
  flex-direction: column;
  align-items: center;
  gap: var(--space-3);
  padding: 0 20px 24px;
}

.contact-favorite-mark {
  flex: 0 0 auto;
  color: var(--favorite);
}

</style>
