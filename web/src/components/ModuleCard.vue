<script setup lang="ts">
import {
  AudioLines,
  CardSim,
  CircleAlert,
  CircleCheck,
  LoaderCircle,
  MessageSquareText,
  Phone,
  PhoneCall,
  RadioTower,
  Trash2
} from '@lucide/vue'
import { computed } from 'vue'
import { useI18n } from 'vue-i18n'
import type { Device, LineSummary, NetworkLineStatus } from '../api/types'
import { lineIsOccupied } from '../state/call'
import { lineHasCallControl, lineKey, lineLabel } from '../state/workspace'
import {
  isRegisteredNetwork,
  operatorFacts,
  registrationStateLabel
} from '../utils/operatorNetwork'
import { accessTechnologyLabel } from '../utils/radioAccess'
import SensitiveValue from './SensitiveValue.vue'
import SignalBars from './SignalBars.vue'
import { trafficLineState } from './trafficLineState'

const { t } = useI18n()
const props = withDefaults(
  defineProps<{
    line: LineSummary
    device?: Device
    selected?: boolean
    defaultLine?: boolean
    actions?: boolean
    selectable?: boolean
    deletable?: boolean
    deletePending?: boolean
    recovering?: boolean
    flightMode?: boolean
    runtime?: NetworkLineStatus
  }>(),
  {
    device: undefined,
    selected: false,
    defaultLine: false,
    actions: false,
    selectable: true,
    deletable: false,
    deletePending: false,
    recovering: false,
    flightMode: undefined,
    runtime: undefined
  }
)

const emit = defineEmits<{
  select: []
  makeDefault: []
  delete: []
}>()

const moduleOnly = computed(() => props.line.module_only === true)
const signal = computed(
  () =>
    props.recovering || props.device?.present === false
      ? null
      : props.line.signal_quality ?? props.device?.signal_quality ?? null
)
const flightMode = computed(
  () =>
    !moduleOnly.value &&
    (props.flightMode ??
      (props.line.radio_desired_enabled_known
        ? !props.line.radio_desired_enabled
        : false))
)
const radioWaitingForRegistration = computed(
  () =>
    !props.recovering &&
    !flightMode.value &&
    props.line.radio_desired_enabled_known &&
    props.line.radio_desired_enabled &&
    ['disabled', 'disabling', 'enabling', 'initializing'].includes(
      (props.line.state || '').trim().toLocaleLowerCase()
    )
)
const online = computed(
  () =>
    !props.recovering &&
    !flightMode.value &&
    !radioWaitingForRegistration.value &&
    isRegisteredNetwork(props.line)
)
const model = computed(
  () => props.line.model || props.device?.model || t('lines.unknownModel')
)
const equipmentIdentifier = computed(
  () => props.line.device_imei || props.device?.imei || ''
)
const networkFacts = computed(() =>
  operatorFacts(
    props.recovering || flightMode.value || radioWaitingForRegistration.value
      ? {
          ...props.line,
          state: 'disabled',
          registration_state_known: false,
          roaming: false
        }
      : props.line,
    '—',
    key => t(key)
  ).filter(fact => fact.value !== '—')
)
const stateLabel = computed(() => {
  if (props.recovering) return t('device.radioRecovering')
  if (moduleOnly.value && props.device?.present === false) {
    return t('device.disconnected')
  }
  if (moduleOnly.value && !props.device?.sim_inserted) return t('device.noCard')
  if (flightMode.value) return t('device.flightMode')
  if (radioWaitingForRegistration.value) return t('device.radioRecovering')
  const state = (props.line.state || '').toLocaleLowerCase()
  let label = props.line.state || t('lines.unknownState')
  if (state === 'connected') label = t('lines.connected')
  if (state === 'registered') label = t('lines.registered')
  if (state === 'enabled') label = t('lines.enabled')
  if (state === 'searching') label = t('lines.searching')
  if (state === 'disabled') label = t('lines.disabled')
  if (state === 'locked') label = t('lines.simLocked')
  if (state === 'failed') label = t('lines.failed')
  if (['failed', 'locked', 'disabled'].includes(state)) return label
  return registrationStateLabel(props.line, label, key => t(key))
})
const dataConnection = computed(() => {
  if (!props.runtime) return null
  return trafficLineState(props.runtime)
})
const lineBusy = computed(() => {
  return lineIsOccupied(lineKey(props.line))
})
const accessTechnology = computed(() => {
  if (
    flightMode.value ||
    props.recovering ||
    radioWaitingForRegistration.value ||
    props.device?.present === false
  ) {
    return ''
  }
  return accessTechnologyLabel(props.line.access_technologies)
})
</script>

<template>
  <article
    class="module-card"
    :class="{ 'is-selected': selected }"
  >
    <div
      class="module-card__main"
      :class="{ 'is-selectable': selectable }"
    >
      <button
        class="module-card__select-action"
        type="button"
        :aria-label="t('lines.configureModule', { label: lineLabel(line) })"
        :aria-pressed="selected"
        :disabled="!selectable || recovering"
        @click="emit('select')"
      />
      <header>
        <span class="module-card__icon"><RadioTower :size="19" /></span>
        <span class="module-card__identity">
          <strong>{{ lineLabel(line) }}</strong>
          <small>
            <i :class="{ 'is-online': online }" />
            {{ stateLabel }}
          </small>
        </span>
        <span
          v-if="!recovering && lineBusy"
          class="module-card__call-status"
        >
          <PhoneCall :size="13" />
          {{ t('calls.lineInUse') }}
        </span>
        <span
          v-if="!recovering && dataConnection && dataConnection.kind !== 'idle'"
          class="module-card__data-status"
          :class="`is-${dataConnection.kind}`"
        >
          <CircleCheck v-if="dataConnection.kind === 'connected'" :size="13" />
          <CircleAlert v-else :size="13" />
          {{ t(dataConnection.labelKey) }}
        </span>
      </header>

      <dl class="module-card__facts">
        <div
          v-for="fact in networkFacts"
          :key="fact.id"
          class="module-card__operator-fact"
        >
          <dt>{{ fact.label }}</dt>
          <dd>{{ fact.value }}</dd>
        </div>
        <div class="module-card__signal-fact">
          <dt>{{ t('lines.signal') }}</dt>
          <dd class="module-card__signal-value">
            <SignalBars :value="signal" :flight-mode="flightMode" />
            <span>
              {{
                flightMode
                  ? t('device.flightMode')
                  : signal === null
                    ? '—'
                    : `${signal}%`
              }}
            </span>
          </dd>
        </div>
        <div class="module-card__technology-fact">
          <dt>{{ t('device.accessTechnology') }}</dt>
          <dd class="module-card__technology">{{ accessTechnology || '—' }}</dd>
        </div>
        <div class="module-card__model-fact">
          <dt>{{ t('lines.model') }}</dt>
          <dd>{{ model }}</dd>
        </div>
        <div class="module-card__imei-fact is-code">
          <dt>IMEI</dt>
          <dd>
            <SensitiveValue
              class="module-card__sensitive"
              :value="equipmentIdentifier"
              label="IMEI"
            />
          </dd>
        </div>
      </dl>

    </div>

    <footer class="module-card__footer">
      <div class="module-card__capabilities" :aria-label="t('lines.moduleCapabilities')">
        <span
          :class="{ 'is-enabled': lineHasCallControl(line) }"
          :title="t('lines.callControl')"
          :aria-label="t('lines.callControl')"
          role="img"
        >
          <Phone :size="14" />
          {{ t('lines.callControl') }}
        </span>
        <span
          v-if="line.capabilities?.media === true"
          class="is-enabled"
          :title="t('lines.voiceCalling')"
          :aria-label="t('lines.voiceCalling')"
          role="img"
        >
          <AudioLines :size="14" />
          {{ t('lines.voiceCalling') }}
        </span>
        <span
          :class="{ 'is-enabled': line.capabilities?.messaging }"
          title="SMS"
          aria-label="SMS"
          role="img"
        >
          <MessageSquareText :size="14" />
          SMS
        </span>
        <span
          :class="{ 'is-enabled': line.capabilities?.sim }"
          title="SIM"
          aria-label="SIM"
          role="img"
        >
          <CardSim :size="14" />
          SIM
        </span>
      </div>

      <div v-if="deletable" class="module-card__actions">
        <button
          class="module-card__delete-action"
          type="button"
          :title="t('device.deleteModule')"
          :aria-label="t('device.deleteModule')"
          :disabled="deletePending || recovering"
          @click="emit('delete')"
        >
          <LoaderCircle v-if="deletePending" class="spin" :size="16" />
          <Trash2 v-else :size="16" />
          <span>{{ t('common.delete') }}</span>
        </button>
      </div>
      <div v-else-if="actions && !moduleOnly" class="module-card__actions">
        <button
          class="module-card__default-action"
          type="button"
          :title="defaultLine ? t('lines.currentDefaultLine') : t('lines.setDefaultLine')"
          :aria-label="defaultLine ? t('lines.currentDefaultLine') : t('lines.setDefaultLine')"
          :aria-pressed="defaultLine"
          :disabled="defaultLine || recovering"
          @click="emit('makeDefault')"
        >
          <CircleCheck :size="16" />
          <span>{{ defaultLine ? t('lines.defaultLine') : t('lines.setAsDefault') }}</span>
        </button>
      </div>
      <span
        v-else-if="defaultLine"
        class="module-card__default-status"
        :title="t('lines.currentDefaultLine')"
        :aria-label="t('lines.currentDefaultLine')"
      >
        <CircleCheck :size="16" />
        {{ t('lines.defaultLine') }}
      </span>
    </footer>
  </article>
</template>

<style scoped>
.module-card {
  position: relative;
  display: flex;
  height: 100%;
  min-width: 0;
  flex-direction: column;
  container-type: inline-size;
  overflow: hidden;
  background: var(--surface);
  border: 1px solid var(--border);
  border-radius: var(--radius-sm);
  transition:
    border-color var(--motion-base) var(--ease-standard),
    box-shadow var(--motion-base) var(--ease-standard),
    background var(--motion-base) var(--ease-standard);
}

.module-card.is-selected {
  border-color: var(--accent);
  background: var(--surface-selected);
  box-shadow:
    inset 4px 0 0 var(--accent),
    0 0 0 1px var(--accent);
}

.module-card__main {
  position: relative;
  display: grid;
  width: 100%;
  min-width: 0;
  flex: 1 1 auto;
  align-content: start;
  gap: var(--space-3);
  padding: 15px;
  color: inherit;
  text-align: left;
  background: transparent;
  cursor: pointer;
}

.module-card__main.is-selectable:hover {
  background: var(--surface-hover);
}

.module-card.is-selected .module-card__main:hover {
  background: var(--surface-selected);
}

.module-card__select-action {
  position: absolute;
  z-index: 1;
  inset: 0;
  width: 100%;
  height: 100%;
  padding: 0;
  background: transparent;
  border-radius: 0;
  cursor: pointer;
}

.module-card__select-action:disabled {
  cursor: default;
}

.module-card__select-action:focus-visible {
  outline: 2px solid var(--accent);
  outline-offset: -3px;
}

.module-card__sensitive {
  position: relative;
  z-index: 2;
}

.module-card header {
  display: flex;
  min-width: 0;
  align-items: flex-start;
  gap: 10px;
}

.module-card__icon {
  display: grid;
  width: 34px;
  height: 34px;
  flex: 0 0 34px;
  place-items: center;
  color: var(--blue);
  background: var(--blue-soft);
  border-radius: var(--radius-sm);
}

.module-card__identity {
  display: flex;
  min-width: 0;
  flex: 1;
  flex-direction: column;
  gap: 3px;
}

.module-card__identity strong,
.module-card__identity small {
  overflow: hidden;
  text-overflow: ellipsis;
  white-space: nowrap;
}

.module-card__identity strong {
  font-size: var(--text-base);
}

.module-card__identity small {
  display: flex;
  align-items: center;
  gap: 5px;
  color: var(--muted);
  font-size: var(--text-xs);
}

.module-card__identity i {
  width: 7px;
  height: 7px;
  flex: 0 0 7px;
  background: var(--faint);
  border-radius: 50%;
}

.module-card__identity i.is-online {
  background: var(--success);
}

.module-card__data-status {
  display: inline-flex;
  flex: 0 0 auto;
  align-items: center;
  gap: 3px;
  color: var(--muted);
  font-size: var(--text-xs);
  font-weight: var(--weight-strong);
  padding: 3px 6px;
  background: var(--surface-subtle);
  border-radius: var(--radius-xs);
}

.module-card__call-status {
  display: inline-flex;
  flex: 0 0 auto;
  align-items: center;
  gap: 3px;
  padding: 3px 6px;
  color: var(--accent-strong);
  font-size: var(--text-xs);
  font-weight: var(--weight-strong);
  background: var(--accent-soft);
  border-radius: var(--radius-xs);
}

.module-card__data-status.is-connected {
  color: var(--accent-strong);
  background: var(--accent-soft);
}

.module-card__data-status.is-error {
  color: var(--danger);
  background: var(--danger-soft);
}

.module-card__facts {
  display: grid;
  grid-template-columns: repeat(2, minmax(0, 1fr));
  grid-template-rows: minmax(35px, auto) auto auto;
  gap: 10px 14px;
  margin: 0;
  padding: var(--space-3);
  background: var(--surface-sunken);
  border: 0;
  border-radius: var(--radius-sm);
}

.module-card__facts div {
  min-width: 0;
}

.module-card__operator-fact {
  grid-row: 1;
}

.module-card__signal-fact {
  grid-area: 2 / 1;
}

.module-card__technology-fact {
  grid-area: 2 / 2;
}

.module-card__model-fact {
  grid-area: 3 / 1;
}

.module-card__imei-fact {
  grid-area: 3 / 2;
}

.module-card dt {
  display: inline-flex;
  align-items: center;
  gap: var(--space-1);
  color: var(--muted);
  font-size: var(--text-xs);
  font-weight: var(--weight-strong);
}

.module-card dd {
  margin: 3px 0 0;
  overflow-wrap: anywhere;
  font-size: var(--text-xs);
  line-height: 1.35;
}

.module-card .is-code dd {
  font-family: ui-monospace, SFMono-Regular, Menlo, Consolas, monospace;
}

.module-card__signal-value {
  display: flex;
  align-items: center;
  gap: 5px;
}

.module-card__technology {
  color: var(--accent-strong);
  font-weight: var(--weight-strong);
}

.module-card__footer {
  display: flex;
  min-height: 48px;
  flex: 0 0 auto;
  flex-wrap: wrap;
  align-items: center;
  gap: var(--space-1) var(--space-2);
  padding: 6px 10px;
  background: color-mix(in srgb, var(--surface) 88%, transparent);
  border-top: 1px solid var(--border);
}

.module-card.is-selected .module-card__footer {
  background: var(--surface-selected);
}

.module-card__capabilities {
  display: flex;
  min-width: 0;
  flex-wrap: wrap;
  align-items: center;
  gap: var(--space-1) var(--space-2);
}

.module-card__capabilities > span {
  display: inline-flex;
  align-items: center;
  gap: var(--space-1);
  color: var(--muted);
  font-size: var(--text-xs);
  white-space: nowrap;
}

.module-card__capabilities > span.is-enabled {
  color: var(--accent-strong);
}

.module-card__actions {
  display: flex;
  min-width: 0;
  align-items: center;
  justify-content: flex-end;
  gap: var(--space-1);
  margin-left: auto;
}

.module-card__default-action,
.module-card__delete-action,
.module-card__default-status {
  display: inline-flex;
  min-width: 0;
  height: 34px;
  align-items: center;
  justify-content: center;
  gap: 5px;
  color: var(--accent-strong);
  font-size: var(--text-xs);
  font-weight: var(--weight-strong);
  white-space: nowrap;
}

.module-card__default-action {
  padding: 0 8px;
  background: var(--surface);
  border: 1px solid var(--border-strong);
  border-radius: var(--radius-xs);
  cursor: pointer;
}

.module-card__delete-action {
  padding: 0 8px;
  color: var(--danger);
  background: var(--surface);
  border: 1px solid color-mix(in srgb, var(--danger) 42%, var(--border));
  border-radius: var(--radius-xs);
  cursor: pointer;
}

.module-card__delete-action:hover:not(:disabled) {
  background: var(--danger-soft);
  border-color: var(--danger);
}

.module-card__delete-action:disabled {
  cursor: wait;
  opacity: 0.65;
}

.module-card__default-action:hover:not(:disabled) {
  background: var(--surface-hover);
  border-color: var(--accent);
}

.module-card__default-action:disabled {
  color: var(--accent-strong);
  cursor: default;
  opacity: 1;
  background: var(--accent-soft);
  border-color: color-mix(in srgb, var(--accent) 48%, var(--border));
}

.module-card__default-status {
  padding: 0 4px;
  margin-left: auto;
}

.module-card__actions .icon-button {
  width: 34px;
  height: 34px;
  flex: 0 0 34px;
}

@container (max-width: 350px) {
  .module-card__main {
    padding-inline: var(--space-3);
  }

  .module-card__footer {
    gap: 5px;
    padding-inline: var(--space-2);
  }

  .module-card__capabilities {
    gap: 6px;
  }

  .module-card__default-action {
    padding-inline: 6px;
  }
}

@media (max-width: 640px) {
  .module-card__capabilities {
    gap: var(--space-1);
  }

  .module-card__capabilities > span {
    width: 30px;
    height: 30px;
    flex: 0 0 30px;
    justify-content: center;
    gap: 0;
    font-size: 0;
  }

  .module-card__capabilities > span :deep(svg) {
    width: 18px;
    height: 18px;
  }

  .module-card__default-action,
  .module-card__delete-action,
  .module-card__default-status {
    width: 34px;
    padding: 0;
    gap: 0;
    font-size: 0;
  }
}

</style>
