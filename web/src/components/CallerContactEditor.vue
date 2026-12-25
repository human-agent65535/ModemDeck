<script setup lang="ts">
import { ref } from 'vue'
import { useI18n } from 'vue-i18n'
import type { ContactInput } from '../api/types'
import { showSuccess } from '../state/feedback'
import {
  bootstrapResource,
  contactPhoneRegion,
  defaultLineID,
  saveContact
} from '../state/workspace'
import { userErrorMessage } from '../utils/errorMessage'
import ContactEditor from './ContactEditor.vue'

defineProps<{
  open: boolean
  number: string
  lineId: string
}>()
const emit = defineEmits<{ close: [] }>()
const { t } = useI18n()
const saving = ref(false)
const error = ref('')

function close(): void {
  error.value = ''
  emit('close')
}

async function save(input: ContactInput): Promise<void> {
  saving.value = true
  error.value = ''
  try {
    await saveContact(input)
    close()
    showSuccess(t('common.saved'))
  } catch (cause) {
    error.value = userErrorMessage(cause, t('contacts.saveFailed'))
  } finally {
    saving.value = false
  }
}
</script>

<template>
  <ContactEditor
    :open="open"
    :initial-phone="number"
    :initial-phone-region="contactPhoneRegion(lineId)"
    :lines="bootstrapResource.data?.lines"
    :default-line-id="defaultLineID"
    :saving="saving"
    :error="error"
    @close="close"
    @save="save"
  />
</template>
