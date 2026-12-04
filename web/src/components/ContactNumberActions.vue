<script setup lang="ts">
import { computed, ref, watch } from 'vue'
import { useI18n } from 'vue-i18n'
import { showSuccess } from '../state/feedback'
import { ContactRound, Link2, UserPlus, X } from '@lucide/vue'
import type { Contact, ContactInput } from '../api/types'
import BaseAvatar from './BaseAvatar.vue'
import ContactEditor from './ContactEditor.vue'
import OverlayDialog from './OverlayDialog.vue'
import SearchField from './SearchField.vue'
import { useContactDetails } from '../composables/useContactDetails'
import { isContactPhoneCandidate } from '../utils/communicationAddress'
import { communicationQuery, matchesCommunicationQuery } from '../utils/communicationSearch'
import {
  bootstrapResource,
  contactEditingAvailable,
  contactIDForRecord,
  contactIndexCurrent,
  contactIndexResource,
  contactMatchesIndex,
  contactPhoneRegion,
  defaultLineID,
  isSavedContactNumber,
  lineKey,
  loadContactIndex,
  saveContact
} from '../state/workspace'
import { contactInputFromContact, contactPhoneInputs } from '../utils/contactInput'
import { userErrorMessage } from '../utils/errorMessage'

const props = withDefaults(
  defineProps<{
    number: string
    contactId?: string
    lineId?: string
    compact?: boolean
  }>(),
  { compact: false }
)
const { t } = useI18n()

const emit = defineEmits<{
  saved: [contact: Contact]
}>()

const createOpen = ref(false)
const addOpen = ref(false)
const phoneLabel = ref(t('contacts.mobile'))
const search = ref('')
const selectedContactID = ref('')
const page = ref(0)
const saving = ref(false)
const error = ref('')
const numberIsContactable = computed(() => isContactPhoneCandidate(props.number))
const indexReady = computed(() => contactIndexResource.status === 'ready')
const region = computed(() => contactPhoneRegion(props.lineId))
const contactID = computed(() => contactIDForRecord(props.number, props.lineId, props.contactId))
const indexFailed = computed(() =>
  contactIndexResource.status === 'error' || contactIndexResource.status === 'forbidden'
)
const numberIsSaved = computed(() => Boolean(contactID.value || isSavedContactNumber(props.number, region.value)))
const canEditNumber = computed(() => contactEditingAvailable && contactIndexCurrent.value && !numberIsSaved.value)

const pageSize = 50
const sortedContacts = computed(() =>
  contactIndexResource.data.slice().sort((a, b) => a.display_name.localeCompare(b.display_name))
)
const filteredContacts = computed(() => {
  const query = communicationQuery(search.value)
  if (!query.text) return sortedContacts.value
  return sortedContacts.value.filter(contact => matchesCommunicationQuery(query, {
    text: [contact.display_name],
    numbers: contact.phones.flatMap(phone => [phone.number, phone.normalized_number])
  }))
})
const pageCount = computed(() => Math.ceil(filteredContacts.value.length / pageSize))
const currentPage = computed(() => Math.min(page.value, Math.max(0, pageCount.value - 1)))
const visibleContacts = computed(() => {
  const offset = currentPage.value * pageSize
  return filteredContacts.value.slice(offset, offset + pageSize)
})
const contactLines = computed(
  () => bootstrapResource.data?.lines.filter(line => Boolean(lineKey(line))) || []
)

const selectedContactDetails = useContactDetails(() => selectedContactID.value || undefined)
const selectedContact = computed(() => {
  const contact = selectedContactDetails.value?.data
  return contact && contactMatchesIndex(contact) ? contact : null
})

function selectContact(id: string): void {
  if (canEditNumber.value) selectedContactID.value = id
}

watch(search, () => { page.value = 0 })
watch(numberIsSaved, saved => {
  if (saved) {
    closeCreate()
    closeAdd()
  }
})

watch(numberIsContactable, contactable => {
  if (contactable) {
    if (contactIndexResource.status === 'idle') void loadContactIndex()
    return
  }
  createOpen.value = false
  addOpen.value = false
}, { immediate: true })

function closeCreate(): void {
  if (saving.value) return
  createOpen.value = false
  error.value = ''
}

function closeAdd(): void {
  if (saving.value) return
  addOpen.value = false
  search.value = ''
  selectedContactID.value = ''
  error.value = ''
}

function openCreate(): void {
  if (!numberIsContactable.value || !canEditNumber.value) return
  error.value = ''
  createOpen.value = true
}

function openAdd(): void {
  if (!numberIsContactable.value || !canEditNumber.value) return
  phoneLabel.value = t('contacts.mobile')
  search.value = ''
  page.value = 0
  selectedContactID.value = ''
  error.value = ''
  addOpen.value = true
}

async function createContact(input: ContactInput): Promise<void> {
  if (!canEditNumber.value || saving.value) return
  saving.value = true
  error.value = ''
  try {
    const saved = await saveContact(input)
    createOpen.value = false
    showSuccess(t('common.saved'))
    emit('saved', saved)
  } catch (cause) {
    error.value = userErrorMessage(cause, t('contacts.saveFailed'))
  } finally {
    saving.value = false
  }
}

async function addToContact(): Promise<void> {
  const contact = selectedContact.value
  if (!contact || !canEditNumber.value || !numberIsContactable.value || saving.value) return
  saving.value = true
  error.value = ''
  try {
    const saved = await saveContact(
      contactInputFromContact(contact, {
        phones: [
          ...contactPhoneInputs(contact.phones),
          {
            label: phoneLabel.value.trim() || t('contacts.other'),
            number: props.number.trim(),
            ...(region.value ? { region: region.value } : {}),
            primary: !contact.phones.some(phone => phone.primary)
          }
        ]
      }),
      contact.id
    )
    addOpen.value = false
    showSuccess(t('common.saved'))
    emit('saved', saved)
  } catch (cause) {
    error.value = userErrorMessage(cause, t('contacts.saveFailed'))
  } finally {
    saving.value = false
  }
}
</script>

<template>
  <div
    v-if="numberIsContactable"
    class="contact-number-actions"
    :class="{ 'is-compact': compact }"
  >
    <p v-if="indexFailed" class="field-error" role="alert">
      {{ contactIndexResource.error || t('contacts.loadFailed') }}
    </p>
    <RouterLink
      v-if="contactID"
      class="secondary-button"
      :to="{ name: 'contacts', params: { contactId: contactID } }"
      :aria-label="t('contacts.view')"
      :title="t('contacts.view')"
    >
      <ContactRound :size="17" />
      <span class="contact-number-action__label">{{ t('contacts.view') }}</span>
    </RouterLink>
    <template v-else-if="canEditNumber">
      <button
        class="secondary-button"
        type="button"
        :aria-label="t('contacts.new')"
        :title="t('contacts.new')"
        @click="openCreate"
      >
        <UserPlus :size="17" />
        <span class="contact-number-action__label">{{ compact ? t('contacts.new') : t('contacts.newShort') }}</span>
      </button>
      <button
        class="secondary-button"
        type="button"
        :aria-label="t('contacts.addExisting')"
        :title="t('contacts.addExisting')"
        @click="openAdd"
      >
        <Link2 :size="17" />
        <span class="contact-number-action__label">{{ compact ? t('contacts.addExisting') : t('contacts.addExistingShort') }}</span>
      </button>
    </template>
  </div>

  <ContactEditor
    v-if="numberIsContactable"
    :open="createOpen"
    :initial-phone="number"
    :initial-phone-region="region"
    :lines="contactLines"
    :default-line-id="defaultLineID"
    :saving="saving"
    :save-disabled="!canEditNumber"
    :error="error"
    @close="closeCreate"
    @save="createContact"
  />

  <OverlayDialog
    v-if="numberIsContactable"
    :open="addOpen"
    size="medium"
    surface-class="quick-contact-dialog"
    :label="t('contacts.addExisting')"
    initial-focus='input[aria-label]'
    @close="closeAdd"
  >
    <div class="quick-contact-dialog">
      <header class="tool-header">
        <h2>{{ t('contacts.addExisting') }}</h2>
        <button
          class="icon-button"
          type="button"
          :title="t('common.close')"
          :aria-label="t('common.close')"
          :disabled="saving"
          @click="closeAdd"
        >
          <X :size="19" />
        </button>
      </header>

      <form class="quick-contact-form" @submit.prevent="addToContact">
      <div class="quick-contact-target">
        <span>{{ t('contacts.phoneNumber') }}</span>
        <strong>{{ number }}</strong>
      </div>
      <label class="field">
        <span>{{ t('contacts.phoneType') }}</span>
        <input v-model="phoneLabel" :aria-label="t('contacts.phoneType')" />
      </label>
      <SearchField v-model="search" :placeholder="t('contacts.search')" />
      <p
        v-if="!indexReady && !indexFailed"
        class="quick-contact-state"
      >
        {{ t('contacts.loading') }}
      </p>
      <p
        v-else-if="indexFailed"
        class="field-error"
        role="alert"
      >
        {{ contactIndexResource.error || t('contacts.loadFailed') }}
      </p>
      <template v-else-if="visibleContacts.length">
        <div :key="currentPage" class="quick-contact-list" role="listbox">
          <button
            v-for="candidate in visibleContacts"
            :key="candidate.id"
            class="quick-contact-option"
            :class="{ 'is-selected': candidate.id === selectedContactID }"
            type="button"
            role="option"
            :aria-selected="candidate.id === selectedContactID"
            :disabled="!canEditNumber"
            @click="selectContact(candidate.id)"
          >
            <BaseAvatar :name="candidate.display_name" :contact-id="candidate.id" />
            <span>
              <strong>{{ candidate.display_name }}</strong>
              <small>{{ candidate.phones[0]?.number || t('contacts.noNumber') }}</small>
            </span>
          </button>
        </div>
        <div v-if="pageCount > 1" class="quick-contact-pages">
          <button type="button" class="secondary-button" :disabled="currentPage === 0" @click="page = currentPage - 1">
            {{ t('contacts.previousResults') }}
          </button>
          <span role="status">{{ currentPage + 1 }} / {{ pageCount }}</span>
          <button type="button" class="secondary-button" :disabled="currentPage + 1 >= pageCount" @click="page = currentPage + 1">
            {{ t('contacts.nextResults') }}
          </button>
        </div>
      </template>
      <p v-else class="quick-contact-state">{{ t('contacts.noMatches') }}</p>
      <p v-if="selectedContactDetails?.error" class="field-error" role="alert">
        {{ selectedContactDetails.error }}
      </p>
      <p v-if="error" class="field-error" role="alert">{{ error }}</p>
      <footer class="dialog-actions">
        <button class="secondary-button" type="button" :disabled="saving" @click="closeAdd">
          {{ t('common.cancel') }}
        </button>
        <button
          class="primary-button"
          type="submit"
          :disabled="!selectedContact || !canEditNumber || saving"
        >
          {{ saving ? t('common.saving') : t('contacts.addNumber') }}
        </button>
      </footer>
      </form>
    </div>
  </OverlayDialog>
</template>

<style scoped>
.contact-number-actions {
  display: flex;
  flex-wrap: wrap;
  gap: var(--space-2);
}

.contact-number-actions.is-compact {
  flex-wrap: nowrap;
  gap: var(--detail-action-gap);
}

.contact-number-actions.is-compact .secondary-button {
  min-height: var(--detail-action-size);
  padding: 0 10px;
  white-space: nowrap;
}

.quick-contact-dialog {
  display: flex;
  max-height: inherit;
  flex-direction: column;
}

.quick-contact-form {
  display: flex;
  max-height: calc(100dvh - 94px);
  flex-direction: column;
  gap: var(--space-4);
  padding: 18px;
  overflow-y: auto;
}

.quick-contact-target {
  display: flex;
  min-height: 48px;
  align-items: center;
  justify-content: space-between;
  gap: var(--space-4);
  padding: 0 12px;
  background: var(--surface-subtle);
  border-radius: var(--radius-sm);
}

.quick-contact-target span,
.quick-contact-state {
  color: var(--muted);
  font-size: var(--text-sm);
}

.quick-contact-target strong {
  overflow-wrap: anywhere;
  font-size: var(--text-base);
}

.quick-contact-list {
  max-height: min(360px, 44dvh);
  overflow-y: auto;
  border: 1px solid var(--border);
  border-radius: var(--radius-sm);
}

.quick-contact-pages {
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  justify-content: space-between;
  gap: var(--space-2);
}

.quick-contact-option {
  display: flex;
  width: 100%;
  min-height: 62px;
  align-items: center;
  gap: 11px;
  padding: 8px 12px;
  color: var(--text);
  text-align: left;
  background: var(--surface);
  border-bottom: 1px solid var(--border);
}

.quick-contact-option:last-child {
  border-bottom: 0;
}

.quick-contact-option:hover,
.quick-contact-option.is-selected {
  background: var(--accent-soft);
}

.quick-contact-option.is-selected {
  box-shadow: inset 3px 0 var(--accent);
}

.quick-contact-option > span {
  display: flex;
  min-width: 0;
  flex-direction: column;
  gap: 3px;
}

.quick-contact-option strong,
.quick-contact-option small {
  overflow: hidden;
  text-overflow: ellipsis;
  white-space: nowrap;
}

.quick-contact-option strong {
  font-size: var(--text-base);
}

.quick-contact-option small {
  color: var(--muted);
  font-size: var(--text-xs);
}

.quick-contact-state {
  padding: 20px 12px;
  text-align: center;
}

@media (max-width: 640px) {
  .contact-number-actions.is-compact .secondary-button {
    width: var(--detail-action-size);
    min-width: var(--detail-action-size);
    padding: 0;
  }

  .contact-number-actions.is-compact .contact-number-action__label {
    display: none;
  }
}

@media (max-width: 560px) {
  .contact-number-actions:not(.is-compact),
  .contact-number-actions:not(.is-compact) .secondary-button {
    width: 100%;
  }

}
</style>
