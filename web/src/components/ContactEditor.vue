<script setup lang="ts">
import { computed, reactive, ref, watch } from 'vue'
import { useI18n } from 'vue-i18n'
import { Plus, Star, Trash2, X } from '@lucide/vue'
import type { Contact, ContactInput, LineSummary } from '../api/types'
import ContactAvatarPicker from './ContactAvatarPicker.vue'
import CountryRegionSelector from './CountryRegionSelector.vue'
import LineSelector from './LineSelector.vue'
import OverlayDialog from './OverlayDialog.vue'
import { contactPhoneInputs } from '../utils/contactInput'
import { defaultContactPhoneRegion } from '../utils/communicationAddress'

type PhoneDraft = {
  id?: string
  label: string
  number: string
  region?: string
  primary: boolean
}

const { t } = useI18n()
const props = defineProps<{
  open: boolean
  contact?: Contact
  lines?: LineSummary[]
  defaultLineId?: string
  initialPhone?: string
  initialPhoneRegion?: string
  saving?: boolean
  error?: string
}>()

const emit = defineEmits<{
  close: []
  save: [input: ContactInput]
}>()

const draft = reactive<{
  name: string
  avatar: string
  notes: string
  favorite: boolean
  preferredLineID: string
  phones: PhoneDraft[]
}>({
  name: '',
  avatar: '',
  notes: '',
  favorite: false,
  preferredLineID: '',
  phones: []
})
const avatarBusy = ref(false)
// Snapshot of the opened draft, to tell whether something in it has been edited.
const initialDraft = ref('')
const dirty = computed(() => props.open && JSON.stringify(draft) !== initialDraft.value)
const preferredPhoneRegions = computed(() => {
  const regions = new Set<string>()
  for (const line of props.lines || []) {
    const region = line.home_country_iso.trim().toUpperCase()
    if (/^[A-Z]{2}$/.test(region)) regions.add(region)
  }
  for (const phone of draft.phones) {
    const region = phone.region?.trim().toUpperCase() || ''
    if (/^[A-Z]{2}$/.test(region)) regions.add(region)
  }
  return Array.from(regions)
})
const defaultPhoneRegion = computed(() => defaultContactPhoneRegion(props.lines, props.defaultLineId))
const valid = computed(
  () =>
    !avatarBusy.value &&
    Boolean(draft.name.trim()) &&
    draft.phones.length > 0 &&
    draft.phones.every(phone => Boolean(phone.number.trim())) &&
    draft.phones.filter(phone => phone.primary).length === 1
)

watch(
  () => [props.open, props.contact] as const,
  ([open, contact]) => {
    if (!open) return
    draft.name = contact?.display_name || ''
    draft.avatar = contact?.avatar || ''
    draft.notes = contact?.notes || ''
    draft.favorite = contact?.favorite || false
    draft.preferredLineID = contact?.preferred_line_id || ''
    const initialNumber = props.initialPhone?.trim() || ''
    draft.phones = contact?.phones.length
      ? contactPhoneInputs(contact.phones)
      : [{
          label: t('contacts.mobile'),
          number: initialNumber,
          region: initialNumber.startsWith('+') ? '' : props.initialPhoneRegion ?? defaultPhoneRegion.value,
          primary: true
        }]
    initialDraft.value = JSON.stringify(draft)
  },
  { immediate: true }
)

function addPhone(): void {
  draft.phones.push({
    label: draft.phones.length === 0 ? t('contacts.mobile') : t('contacts.other'),
    number: '',
    region: defaultPhoneRegion.value,
    primary: draft.phones.length === 0
  })
}

function removePhone(index: number): void {
  const wasPrimary = draft.phones[index]?.primary
  draft.phones.splice(index, 1)
  if (wasPrimary && draft.phones[0]) draft.phones[0].primary = true
}

function setPrimary(index: number): void {
  draft.phones.forEach((phone, phoneIndex) => {
    phone.primary = phoneIndex === index
  })
}

function submit(): void {
  if (!valid.value || props.saving) return
  emit('save', {
    display_name: draft.name.trim(),
    avatar: draft.avatar || undefined,
    favorite: draft.favorite,
    notes: draft.notes.trim() || undefined,
    preferred_line_id: draft.preferredLineID || undefined,
    revision: props.contact?.revision,
    phones: draft.phones.map(phone => ({
      id: phone.id,
      label: phone.label.trim() || t('contacts.phone'),
      number: phone.number.trim(),
      region: phone.region?.trim().toUpperCase() || undefined,
      primary: phone.primary
    }))
  })
}
</script>

<template>
  <OverlayDialog
    :open="open"
    size="large"
    :label="contact ? t('contacts.edit') : t('contacts.new')"
    initial-focus='input[autocomplete="name"]'
    :guard-close="dirty"
    :busy="saving"
    @close="emit('close')"
  >
    <header class="tool-header">
      <h2>{{ contact ? t('contacts.edit') : t('contacts.new') }}</h2>
      <button
        class="icon-button"
        type="button"
        :title="t('common.close')"
        :aria-label="t('common.close')"
        :disabled="saving"
        @click="emit('close')"
      >
        <X :size="19" />
      </button>
    </header>

    <form class="editor-form" @submit.prevent="submit">
      <div class="editor-form__fields">
        <ContactAvatarPicker
          v-model="draft.avatar"
          :name="draft.name"
          :disabled="saving"
          @processing="avatarBusy = $event"
        />

        <label class="field">
          <span>{{ t('contacts.name') }}</span>
          <input v-model="draft.name" autocomplete="name" required />
        </label>

        <label class="contact-favorite-toggle">
          <span>
            <Star :size="18" :fill="draft.favorite ? 'currentColor' : 'none'" />
            <strong>{{ t('contacts.favorite') }}</strong>
          </span>
          <input
            v-model="draft.favorite"
            class="ui-switch"
            type="checkbox"
            role="switch"
          />
        </label>

        <fieldset class="phone-fields">
          <legend>{{ t('contacts.phoneNumbers') }}</legend>
          <div v-for="(phone, index) in draft.phones" :key="phone.id || index" class="phone-row">
            <input
              v-model="phone.label"
              class="phone-row__label"
              :aria-label="t('contacts.phoneType')"
            />
            <div class="phone-row__number">
              <CountryRegionSelector
                v-model="phone.region"
                :regions="preferredPhoneRegions"
              />
              <input
                v-model="phone.number"
                type="tel"
                autocomplete="tel"
                :aria-label="t('contacts.phoneNumber')"
                required
              />
            </div>
            <label
              class="primary-radio"
              :title="
                phone.primary
                  ? t('contacts.primaryNumber')
                  : t('contacts.makePrimary')
              "
            >
              <input
                class="ui-radio"
                type="radio"
                name="primary-phone"
                :checked="phone.primary"
                @change="setPrimary(index)"
              />
              <span>{{ t('contacts.primary') }}</span>
            </label>
            <button
              class="icon-button icon-button--quiet"
              type="button"
              :title="t('contacts.removeNumber')"
              :aria-label="t('contacts.removeNumber')"
              :disabled="draft.phones.length === 1"
              @click="removePhone(index)"
            >
              <Trash2 :size="17" />
            </button>
          </div>
          <button class="text-button" type="button" @click="addPhone">
            <Plus :size="16" />{{ t('contacts.addNumber') }}
          </button>
        </fieldset>

        <LineSelector
          v-if="lines?.length"
          v-model="draft.preferredLineID"
          :lines="lines"
          :label="t('contacts.preferredLine')"
          include-all
          all-value=""
          :all-label="t('contacts.followDefaultLine')"
          :all-description="t('contacts.followDefaultLineDescription')"
        />

        <label class="field">
          <span>{{ t('contacts.notes') }}</span>
          <textarea v-model="draft.notes" rows="3" />
        </label>
      </div>

      <footer class="editor-form__end">
        <p v-if="error" class="field-error" role="alert">{{ error }}</p>
        <div class="dialog-actions">
          <button class="secondary-button" type="button" :disabled="saving" @click="emit('close')">
            {{ t('common.cancel') }}
          </button>
          <button class="primary-button" type="submit" :disabled="!valid || saving">
            {{ saving ? t('common.saving') : t('common.save') }}
          </button>
        </div>
      </footer>
    </form>
  </OverlayDialog>
</template>

<style scoped>
/* The fields scroll where the window is low; how to save them, and why that failed, stays in sight. */
.editor-form {
  display: flex;
  min-height: 0;
  flex-direction: column;
}

.editor-form__fields {
  display: flex;
  flex-direction: column;
  gap: 18px;
  padding: 18px;
  overflow-y: auto;
}

.editor-form__end {
  flex: 0 0 auto;
  padding: 10px 18px 14px;
  border-top: 1px solid var(--border);
}

.editor-form__end .field-error {
  margin: 0 0 var(--space-2);
}

.phone-fields {
  display: flex;
  flex-direction: column;
  gap: 9px;
  padding: 0;
  border: 0;
}

.phone-fields legend {
  margin-bottom: 6px;
  color: var(--muted);
  font-size: var(--text-xs);
}

.phone-row {
  display: grid;
  align-items: center;
  grid-template-columns: 86px minmax(220px, 1fr) auto 38px;
  gap: var(--space-2);
}

.phone-row > input {
  min-width: 0;
  min-height: 40px;
  padding: 8px 10px;
  background: var(--surface);
  border: 1px solid var(--border-strong);
  border-radius: var(--radius-sm);
}

.phone-row__number {
  display: grid;
  min-width: 0;
  grid-template-columns: auto minmax(0, 1fr);
  gap: var(--space-2);
}

.phone-row__number > input {
  width: 100%;
  min-width: 0;
  min-height: 40px;
  padding: 8px 10px;
  background: var(--surface);
  border: 1px solid var(--border-strong);
  border-radius: var(--radius-sm);
}

.primary-radio {
  display: flex;
  align-items: center;
  gap: var(--space-1);
  color: var(--muted);
  font-size: var(--text-2xs);
}

.contact-favorite-toggle {
  display: flex;
  min-height: 48px;
  align-items: center;
  justify-content: space-between;
  gap: var(--space-4);
  border-bottom: 1px solid var(--border);
}

.contact-favorite-toggle > span {
  display: flex;
  align-items: center;
  gap: 9px;
}

@container (max-width: 560px) {
  .phone-row {
    grid-template-columns: minmax(0, 1fr) auto 34px;
  }

  .phone-row__label {
    grid-row: 1;
    grid-column: 1;
  }

  .phone-row__number {
    grid-row: 2;
    grid-column: 1 / -1;
  }

  .phone-row .primary-radio {
    grid-row: 1;
    grid-column: 2;
  }

  .phone-row .icon-button {
    grid-row: 1;
    grid-column: 3;
  }
}
</style>
