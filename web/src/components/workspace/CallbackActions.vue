<script setup lang="ts">
import { computed } from 'vue'
import { useI18n } from 'vue-i18n'
import { MessageSquareText, Phone } from '@lucide/vue'
import type { CallRecord } from '../../api/types'
import type { MessageComposeContext } from '../../router/messageRoute'
import { openDialerAndCall } from '../../state/ui'
import {
  attachedLineForKey,
  capabilityReason,
  communicationPeerName,
  CONTACT_NAME_FIRST,
  displayPhoneNumber
} from '../../state/workspace'
import { isContactPhoneCandidate } from '../../utils/communicationAddress'

// Calls whoever a call was with, or writes to them.
const props = defineProps<{
  call: Pick<CallRecord, 'direction' | 'display_name' | 'line_id' | 'remote_number'>
}>()
const emit = defineEmits<{ message: [to: MessageComposeContext] }>()
const { t } = useI18n()

const name = computed(() =>
  communicationPeerName(
    { number: props.call.remote_number, lineID: props.call.line_id, recordName: props.call.display_name },
    CONTACT_NAME_FIRST
  )
)
/** Whose number it is. A number alone is nobody's name. */
const knownName = computed(() =>
  name.value === displayPhoneNumber(props.call.remote_number, props.call.line_id) ? '' : name.value
)
const again = computed(() => props.call.direction === 'outgoing')
const callLabel = computed(() => t(again.value ? 'calls.callAgain' : 'dashboard.callBack'))
const dialUnavailable = computed(() => capabilityReason('dial'))
const messageUnavailable = computed(() => capabilityReason('message'))

function sendMessage(): void {
  const { line_id: lineID, remote_number: recipient } = props.call
  emit('message', { recipient, name: knownName.value, lineKey: attachedLineForKey(lineID) ? lineID : '' })
}
</script>

<template>
  <template v-if="isContactPhoneCandidate(call.remote_number)">
    <button
      class="workspace-detail-command workspace-detail-command--primary"
      type="button"
      :disabled="Boolean(dialUnavailable)"
      :title="dialUnavailable || callLabel"
      :aria-label="t(again ? 'calls.callAgainName' : 'calls.callBackName', { name })"
      @click="openDialerAndCall(call.remote_number, knownName, call.line_id)"
    >
      <Phone :size="17" />
      <span>{{ callLabel }}</span>
    </button>
    <button
      class="workspace-detail-command"
      type="button"
      :disabled="Boolean(messageUnavailable)"
      :title="messageUnavailable || t('messages.sendMessage')"
      :aria-label="t('calls.messageName', { name })"
      @click="sendMessage"
    >
      <MessageSquareText :size="17" />
      <span>{{ t('dashboard.message') }}</span>
    </button>
  </template>
</template>
