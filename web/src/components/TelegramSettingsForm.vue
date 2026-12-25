<script setup lang="ts">
import { computed, nextTick, onMounted, ref, watch } from 'vue'
import { useUnsavedChangesGuard } from '../composables/useUnsavedChangesGuard'
import { useI18n } from 'vue-i18n'
import { useRoute, useRouter } from 'vue-router'
import {
  Bell,
  CardSim,
  KeyRound,
  LoaderCircle,
  MessageSquareText,
  PhoneMissed,
  Plus,
  Save,
  Send,
  Trash2,
  UsersRound,
  X
} from '@lucide/vue'
import type { LineSummary, TelegramUnit, UserAccount } from '../api/types'
import { telegramDraftReturnID } from '../utils/telegramDraft'
import { gateway } from '../api/client'
import { useInitialLoadBarrier } from '../composables/useInitialLoadBarrier'
import { requestConfirmation } from '../state/confirmation'
import { showError, showSuccess } from '../state/feedback'
import { sessionState } from '../state/session'
import {
  bootstrapResource,
  deleteTelegramUnit,
  lineKey,
  lineLabel,
  loadBootstrap,
  loadTelegramUnits,
  saveTelegramUnit,
  telegramResource
} from '../state/workspace'
import StatePanel from './StatePanel.vue'
import SelectControl from './SelectControl.vue'
import SettingsLineScopeList from './settings/SettingsLineScopeList.vue'
import SettingsLoadBoundary from './settings/SettingsLoadBoundary.vue'
import SettingsMasterDetail from './settings/SettingsMasterDetail.vue'
import SettingsResourceStatus from './settings/SettingsResourceStatus.vue'
import { forbiddenOrUserErrorMessage, userErrorMessage } from '../utils/errorMessage'

type TelegramScopeOption = {
  id: string
  label: string
  phoneNumber: string
  line?: LineSummary
}

const { t } = useI18n()
const route = useRoute()
const router = useRouter()
const selectedID = ref('')
const creating = ref(false)
const draftReturnID = ref('')
const displayName = ref('')
const enabled = ref(true)
const chatID = ref('')
const adminID = ref('')
const assignedUserID = ref('')
const allLines = ref(true)
const lineScopes = ref<string[]>([])
const incomingSMS = ref(true)
const missedCalls = ref(true)
const botToken = ref('')
const saving = ref(false)
const deleting = ref(false)
const saveError = ref('')
/** Which saved version of which bot a test message went out for, and what came of it. */
const testing = ref('')
const tested = ref<{ version: string; error: string }>()
const searchQuery = ref('')
const users = ref<UserAccount[]>([])
const { loading: initialLoading, waitFor: waitForInitialLoad } = useInitialLoadBarrier()
const mobileDetailOpen = computed(
  () => typeof route.query.bot === 'string' || route.query.newBot === '1'
)
const isAdmin = computed(() => sessionState.role === 'admin')
const currentSessionUser = computed<UserAccount>(() => ({
  id: sessionState.userID,
  username: sessionState.username,
  role: sessionState.role === 'admin' ? 'admin' : 'member',
  enabled: true,
  ios_pairing_enabled: sessionState.iosPairingEnabled,
  ios_pairing_has_credential: false,
  ios_pairing_paired: false,
  ios_pairing_device_count: 0,
  ios_pairing_pending: false,
  revision: 0,
  line_ids: [...sessionState.allowedLineIDs],
  created_at: '',
  updated_at: ''
}))
const availableUsers = computed(() =>
  isAdmin.value ? users.value : [currentSessionUser.value]
)
const assignedUserOptions = computed(() =>
  availableUsers.value.map(user => ({
    value: user.id,
    label: user.username,
    description: user.enabled ? '' : t('users.disabled')
  }))
)

const selectedUnit = computed(() =>
  telegramResource.data.find(unit => unit.id === selectedID.value)
)
const lines = computed(
  () => bootstrapResource.data?.line_catalog || bootstrapResource.data?.lines || []
)
const assignedUser = computed(() =>
  availableUsers.value.find(user => user.id === assignedUserID.value)
)
const inheritedLineIDs = computed(() => {
  if (!assignedUser.value) return []
  return assignedUser.value.line_ids
})

const scopeOptions = computed<TelegramScopeOption[]>(() => {
  const inherited = new Set(inheritedLineIDs.value)
  const options: TelegramScopeOption[] = lines.value.flatMap(line => {
    const id = lineKey(line)
    return id && inherited.has(id)
      ? [{
          id,
          label: lineLabel(line),
          phoneNumber: line.phone_number.trim(),
          line
        }]
      : []
  })
  for (const scope of lineScopes.value) {
    if (!options.some(option => option.id === scope)) {
      options.push({
        id: scope,
        label: t('telegram.unknownLine'),
        phoneNumber: ''
      })
    }
  }
  return options
})
const lineScopeOptions = computed(() =>
  scopeOptions.value.map(option => ({
    id: option.id,
    label: option.label,
    details: option.phoneNumber || t('lines.cellularLine'),
    line: option.line
  }))
)

function scopedLine(scopeID: string): LineSummary | undefined {
  return lines.value.find(line => lineKey(line) === scopeID)
}

function unitScopeSummary(unit: TelegramUnit): string {
  const summary = unit.all_assigned_lines
    ? t('telegram.allAssignedLines')
    : unit.line_scopes
    .map(scopeID => {
      const line = scopedLine(scopeID)
      if (!line) return t('telegram.unknownLine')
      const label = lineLabel(line)
      const phoneNumber = line.phone_number.trim()
      return phoneNumber ? `${label} · ${phoneNumber}` : label
    })
    .join(t('common.listSeparator'))
  return t('telegram.userScopeSummary', {
    user: unit.assigned_username || t('telegram.unknownUser'),
    lines: summary
  })
}

const normalizedSearch = computed(() => searchQuery.value.trim().toLocaleLowerCase())
const filteredTelegramUnits = computed(() => {
  if (!normalizedSearch.value) return telegramResource.data
  return telegramResource.data.filter(unit =>
    [
      unit.display_name,
      unit.bot_username,
      unit.chat_id,
      unit.assigned_username,
      unitScopeSummary(unit)
    ].some(value => (value || '').toLocaleLowerCase().includes(normalizedSearch.value))
  )
})

const tokenConfigured = computed(() => selectedUnit.value?.token_configured === true)
const validationError = computed(() => {
  if (!displayName.value.trim()) return t('telegram.enterName')
  if (!chatID.value.trim()) return t('telegram.enterChatID')
  if (!adminID.value.trim()) return t('telegram.enterAdminID')
  if (creating.value && !botToken.value.trim()) return t('telegram.tokenRequired')
  if (!assignedUserID.value) {
    return t('telegram.selectUser')
  }
  if (
    !allLines.value &&
    lineScopes.value.length === 0
  ) {
    return t('telegram.selectLine')
  }
  return ''
})

function formSignature(): string {
  return JSON.stringify([
    displayName.value.trim(),
    enabled.value,
    chatID.value.trim(),
    adminID.value.trim(),
    assignedUserID.value,
    allLines.value ? 'all' : [...new Set(lineScopes.value)].sort(),
    incomingSMS.value,
    missedCalls.value,
    botToken.value.trim()
  ])
}
const appliedForm = ref(formSignature())
const formChanged = computed(() => formSignature() !== appliedForm.value)
const savedVersion = computed(() => {
  const unit = selectedUnit.value
  return unit && !creating.value && !formChanged.value ? `${unit.id}:${unit.revision}` : ''
})
const testResult = computed(() =>
  tested.value?.version === savedVersion.value ? tested.value : undefined
)
// Choosing another entry or leaving Settings asks before an edit is thrown away.
const confirmDiscardChanges = useUnsavedChangesGuard(
  () => !saving.value && formChanged.value
)

function applyUnit(unit?: TelegramUnit): void {
  const scopes = [...new Set(unit?.line_scopes || [])]
  displayName.value = unit?.display_name || ''
  enabled.value = unit?.enabled ?? true
  chatID.value = unit?.chat_id || ''
  adminID.value = unit?.admin_id || ''
  assignedUserID.value =
    unit?.assigned_user_id ||
    (isAdmin.value
      ? users.value.find(
          user => user.id === sessionState.userID && user.enabled
        )?.id || users.value.find(user => user.enabled)?.id
      : sessionState.userID) ||
    ''
  allLines.value = unit ? unit.all_assigned_lines : true
  lineScopes.value = unit?.all_assigned_lines ? [] : scopes
  incomingSMS.value = unit?.incoming_sms ?? true
  missedCalls.value = unit?.missed_calls ?? true
  botToken.value = ''
  saveError.value = ''
  appliedForm.value = formSignature()
}

watch(
  selectedUnit,
  unit => {
    if (!creating.value) applyUnit(unit)
  },
  { immediate: true }
)

watch(
  () => telegramResource.status,
  status => {
    if (status !== 'ready' || creating.value) return
    if (!selectedUnit.value && telegramResource.data[0]) {
      selectedID.value = telegramResource.data[0].id
    }
  },
  { immediate: true }
)

watch(
  [
    displayName,
    enabled,
    chatID,
    adminID,
    assignedUserID,
    allLines,
    lineScopes,
    incomingSMS,
    missedCalls,
    botToken
  ],
  () => {
    saveError.value = ''
  },
  { deep: true }
)

function setAllLines(): void {
  allLines.value = true
  lineScopes.value = []
}

function selectAllLines(): void {
  if (allLines.value && lineScopes.value.length === 0) return
  setAllLines()
}

function toggleLineScope(lineID: string, checked: boolean): void {
  const scopes = checked
    ? [...new Set([...lineScopes.value, lineID])]
    : lineScopes.value.filter(scope => scope !== lineID)

  lineScopes.value = scopes
  allLines.value = scopes.length === 0
}

function normalizedLineScopes(): string[] {
  const scopes = [...new Set(lineScopes.value.filter(Boolean))]
  if (allLines.value || scopes.length === 0) {
    setAllLines()
    return []
  }
  allLines.value = false
  lineScopes.value = scopes
  return scopes
}

function changeAssignedUser(userID: string): void {
  assignedUserID.value = userID
  setAllLines()
}

async function selectUnit(id: string): Promise<void> {
  if (saving.value || deleting.value) return
  if (creating.value || selectedID.value !== id) {
    if (!(await confirmDiscardChanges())) return
    discardDraft(id)
  } else if (formChanged.value) return
  void router.push({
    name: 'settings',
    params: { section: 'telegram' },
    query: { ...route.query, bot: id, newBot: undefined }
  })
}

async function startCreate(): Promise<void> {
  if (saving.value || deleting.value) return
  if (!(await confirmDiscardChanges())) return
  if (!creating.value) {
    draftReturnID.value = selectedUnit.value?.id || telegramResource.data[0]?.id || ''
  }
  creating.value = true
  selectedID.value = '__telegram-bot-draft__'
  applyUnit()
  void router.push({
    name: 'settings',
    params: { section: 'telegram' },
    query: { ...route.query, bot: undefined, newBot: '1' }
  })
}

function discardDraft(nextID?: string): string {
  const returnID = telegramDraftReturnID(telegramResource.data, draftReturnID.value, nextID)

  creating.value = false
  draftReturnID.value = ''
  selectedID.value = returnID
  applyUnit(telegramResource.data.find(unit => unit.id === returnID))
  return returnID
}

function cancelCreate(): void {
  if (!creating.value || saving.value || deleting.value) return
  const returnID = discardDraft()
  void router.replace({
    name: 'settings',
    params: { section: 'telegram' },
    query: { ...route.query, bot: returnID || undefined, newBot: undefined }
  })
}

async function submit(): Promise<void> {
  if (saving.value || deleting.value || validationError.value) return
  saving.value = true
  saveError.value = ''
  const current = selectedUnit.value
  const about = `bot:${current?.id || 'new'}`
  try {
    const unit = await saveTelegramUnit(
      {
        display_name: displayName.value,
        enabled: enabled.value,
        chat_id: chatID.value,
        admin_id: adminID.value,
        assigned_user_id: assignedUserID.value,
        line_scopes: normalizedLineScopes(),
        incoming_sms: incomingSMS.value,
        missed_calls: missedCalls.value,
        ...(botToken.value.trim() ? { bot_token: botToken.value.trim() } : {}),
        ...(current ? { revision: current.revision } : {})
      },
      current?.id
    )
    creating.value = false
    draftReturnID.value = ''
    selectedID.value = unit.id
    applyUnit(unit)
    await nextTick()
    await router.replace({
      name: 'settings',
      params: { section: 'telegram' },
      query: { ...route.query, bot: unit.id, newBot: undefined }
    })
    showSuccess(t('telegram.saved'), about)
  } catch (error) {
    saveError.value = forbiddenOrUserErrorMessage(
      error,
      t('telegram.saveFailed'),
      t('telegram.updateForbidden')
    )
    showError(saveError.value, about)
  } finally {
    saving.value = false
  }
}

async function sendTestMessage(): Promise<void> {
  const version = savedVersion.value
  if (!version || testing.value === version) return
  testing.value = version
  tested.value = undefined
  let error = ''
  try {
    await gateway.testTelegramUnit(selectedID.value)
  } catch (cause) {
    error = userErrorMessage(cause, t('runtime.requestFailed'))
  }
  // Another bot may be waiting for its own answer by now.
  if (testing.value === version) testing.value = ''
  tested.value = { version, error }
}

async function remove(): Promise<void> {
  const unit = selectedUnit.value
  if (!unit || deleting.value || saving.value) return
  const confirmed = await requestConfirmation({
    title: t('telegram.deleteConfirmTitle'),
    message: t('telegram.deleteConfirmMessage', { name: unit.display_name }),
    confirmLabel: t('common.delete'),
    tone: 'danger'
  })
  if (!confirmed) return

  deleting.value = true
  saveError.value = ''
  try {
    await deleteTelegramUnit(unit)
    selectedID.value = telegramResource.data[0]?.id || ''
    creating.value = false
    if (!selectedID.value) applyUnit()
    await router.replace({
      name: 'settings',
      params: { section: 'telegram' },
      query: { ...route.query, bot: undefined, newBot: undefined }
    })
  } catch (error) {
    saveError.value = forbiddenOrUserErrorMessage(
      error,
      t('telegram.deleteFailed'),
      t('telegram.deleteForbidden')
    )
  } finally {
    deleting.value = false
  }
}

function syncSelectionFromRoute(): void {
  if (
    telegramResource.status !== 'ready' ||
    saving.value ||
    deleting.value
  ) {
    return
  }
  if (route.query.newBot === '1') {
    if (!creating.value) {
      draftReturnID.value = selectedUnit.value?.id || telegramResource.data[0]?.id || ''
      creating.value = true
      selectedID.value = '__telegram-bot-draft__'
      applyUnit()
    }
    return
  }
  if (typeof route.query.bot === 'string') {
    const unit = telegramResource.data.find(candidate => candidate.id === route.query.bot)
    if (!unit) return
    creating.value = false
    draftReturnID.value = ''
    selectedID.value = unit.id
    applyUnit(unit)
    return
  }
  if (creating.value) discardDraft()
  else applyUnit(selectedUnit.value)
}

watch(
  [() => route.query.bot, () => route.query.newBot],
  syncSelectionFromRoute
)

onMounted(() => {
  void waitForInitialLoad([
    () => loadTelegramUnits(),
    () => loadBootstrap(),
    async () => {
      if (!isAdmin.value) return
      users.value = await gateway.listUsers()
    }
  ]).then(() => {
    syncSelectionFromRoute()
    applyUnit(selectedUnit.value)
  })
})

</script>

<template>
  <SettingsLoadBoundary
    :loading="
      initialLoading ||
      telegramResource.status === 'loading' ||
      telegramResource.status === 'idle'
    "
    :forbidden="telegramResource.status === 'forbidden'"
    :error="telegramResource.status === 'error'"
    :loading-title="t('telegram.loading')"
    loading-shape="master-detail"
    :has-selection="mobileDetailOpen"
    :forbidden-title="t('telegram.viewForbidden')"
    :error-title="t('telegram.loadFailed')"
    :detail="telegramResource.error"
    retryable
    @retry="loadTelegramUnits(true)"
  >
  <SettingsMasterDetail
    :label="t('telegram.bots')"
    :sidebar-title="t('telegram.bots')"
    :sidebar-description="t('telegram.count', { count: telegramResource.data.length })"
    v-model:search-query="searchQuery"
    :search-placeholder="t('telegram.searchBots')"
    :detail-open="mobileDetailOpen"
    :detail-key="creating ? '__telegram_bot_draft__' : selectedID"
  >
    <template #sidebar-action>
      <button
        class="icon-button"
        type="button"
        :title="t('telegram.newBot')"
        :aria-label="t('telegram.newTelegramBot')"
        @click="startCreate"
      >
        <Plus :size="18" />
      </button>
    </template>
    <template #sidebar>
      <div v-if="telegramResource.data.length === 0 && !creating" class="telegram-unit-empty">
        {{ t('telegram.empty') }}
      </div>
      <button
        v-if="creating"
        class="settings-resource-row telegram-unit-row is-selected"
        type="button"
        aria-current="true"
      >
        <span class="telegram-unit-row__icon" aria-hidden="true">
          <Send :size="18" />
        </span>
        <span class="telegram-unit-row__copy">
          <span class="telegram-unit-row__topline">
            <strong>{{ displayName.trim() || t('telegram.unnamed') }}</strong>
            <span class="telegram-unit-row__state is-draft">
              {{ t('telegram.unsaved') }}
            </span>
          </span>
          <small>Telegram Bot</small>
          <span class="telegram-unit-row__scope">
            <UsersRound :size="13" aria-hidden="true" />
            {{ assignedUser?.username || t('telegram.selectUser') }}
          </span>
        </span>
      </button>
      <button
        v-for="unit in filteredTelegramUnits"
        :key="unit.id"
        class="settings-resource-row telegram-unit-row"
        :class="{ 'is-selected': !creating && unit.id === selectedID }"
        type="button"
        @click="selectUnit(unit.id)"
      >
        <span class="telegram-unit-row__icon" aria-hidden="true">
          <Send :size="18" />
        </span>
        <span class="telegram-unit-row__copy">
          <span class="telegram-unit-row__topline">
            <strong>{{ unit.display_name }}</strong>
            <SettingsResourceStatus
              :disabled="!unit.effective_enabled"
              :label="t('lines.disabled')"
            />
          </span>
          <small>{{ unit.bot_username ? `@${unit.bot_username}` : unit.chat_id }}</small>
          <span class="telegram-unit-row__scope" :title="unitScopeSummary(unit)">
            <UsersRound :size="13" aria-hidden="true" />
            {{ unitScopeSummary(unit) }}
          </span>
        </span>
      </button>
      <StatePanel
        v-if="
          !creating &&
          telegramResource.data.length > 0 &&
          filteredTelegramUnits.length === 0
        "
        state="empty"
        :title="t('telegram.noMatchingBots')"
      />
    </template>

    <section class="telegram-unit-editor">
      <StatePanel
        v-if="!creating && !selectedUnit"
        state="empty"
        :title="t('telegram.selectOrCreate')"
      />
      <form v-else class="settings-form" @submit.prevent="submit">
        <div class="telegram-form-heading">
          <span class="telegram-form-heading__icon" aria-hidden="true">
            <Send :size="19" />
          </span>
          <span class="telegram-form-heading__copy">
            <h3>
              {{ displayName.trim() || (creating ? t('telegram.newBot') : t('telegram.unnamed')) }}
            </h3>
            <small>Telegram Bot</small>
          </span>
          <label class="compact-switch">
            <span>{{ t('telegram.enabled') }}</span>
            <input
              class="ui-switch ui-switch--compact"
              v-model="enabled"
              type="checkbox"
              role="switch"
              :disabled="saving || deleting"
            />
          </label>
        </div>

        <section class="telegram-editor-section telegram-bot-identity">
          <header class="telegram-editor-section__heading">
            <span class="telegram-editor-section__icon" aria-hidden="true">
              <KeyRound :size="17" />
            </span>
            <h4>{{ t('telegram.botSettings') }}</h4>
          </header>
          <div class="settings-form-grid">
            <label class="field">
              <span>{{ t('telegram.name') }}</span>
              <input
                v-model="displayName"
                type="text"
                autocomplete="off"
                :disabled="saving || deleting"
              />
            </label>
            <label class="field">
              <span>Chat ID</span>
              <input
                v-model="chatID"
                type="text"
                autocomplete="off"
                :disabled="saving || deleting"
              />
              <small>{{ t('telegram.chatIDHint') }}</small>
            </label>
            <label class="field">
              <span>{{ t('telegram.allowedUserID') }}</span>
              <input
                v-model="adminID"
                type="text"
                autocomplete="off"
                :disabled="saving || deleting"
              />
              <small>{{ t('telegram.userIDHint') }}</small>
            </label>
            <label class="field">
              <span>Bot token</span>
              <input
                v-model="botToken"
                type="password"
                autocomplete="new-password"
                :placeholder="tokenConfigured ? t('telegram.configured') : ''"
                :disabled="saving || deleting"
              />
              <small>{{ t('telegram.tokenHint') }}</small>
            </label>
          </div>
          <div class="telegram-test">
            <button
              class="secondary-button"
              type="button"
              :disabled="!savedVersion || testing === savedVersion || saving || deleting"
              @click="sendTestMessage"
            >
              <LoaderCircle v-if="testing && testing === savedVersion" class="spin" :size="16" />
              <Send v-else :size="16" />
              <span>{{ t('telegram.sendTest') }}</span>
            </button>
            <span role="status">
              <template v-if="!savedVersion">{{ t('telegram.saveFirst') }}</template>
              <span v-else-if="testResult?.error" class="field-error">{{ testResult.error }}</span>
              <template v-else-if="testResult">{{ t('telegram.testSent') }}</template>
            </span>
          </div>
        </section>

        <section v-if="isAdmin" class="telegram-editor-section telegram-access-source">
          <header class="telegram-editor-section__heading">
            <span class="telegram-editor-section__icon" aria-hidden="true">
              <UsersRound :size="17" />
            </span>
            <h4>{{ t('telegram.botOwner') }}</h4>
          </header>
          <label class="field telegram-user-select">
            <span>{{ t('telegram.assignedUser') }}</span>
            <SelectControl
              :model-value="assignedUserID"
              :options="assignedUserOptions"
              :label="t('telegram.assignedUser')"
              :placeholder="t('telegram.selectUser')"
              :disabled="saving || deleting"
              @change="changeAssignedUser"
            />
            <small>{{ t('telegram.botOwnerDescription') }}</small>
          </label>
        </section>

        <fieldset class="telegram-options">
          <legend class="sr-only">{{ t('telegram.notifications') }}</legend>
          <header class="telegram-editor-section__heading">
            <span class="telegram-editor-section__icon" aria-hidden="true">
              <Bell :size="17" />
            </span>
            <h4>{{ t('telegram.notifications') }}</h4>
          </header>
          <div class="telegram-event-options">
            <label :class="{ 'is-selected': incomingSMS }">
              <span class="telegram-event-option__icon" aria-hidden="true">
                <MessageSquareText :size="18" />
              </span>
              <strong>{{ t('telegram.incomingSMS') }}</strong>
              <input
                class="ui-check"
                v-model="incomingSMS"
                type="checkbox"
                :disabled="saving || deleting"
              />
            </label>
            <label :class="{ 'is-selected': missedCalls }">
              <span class="telegram-event-option__icon" aria-hidden="true">
                <PhoneMissed :size="18" />
              </span>
              <strong>{{ t('telegram.missedCalls') }}</strong>
              <input
                class="ui-check"
                v-model="missedCalls"
                type="checkbox"
                :disabled="saving || deleting"
              />
            </label>
          </div>
        </fieldset>

        <fieldset class="telegram-options telegram-line-scopes">
          <legend class="sr-only">{{ t('telegram.lineScope') }}</legend>
          <header class="telegram-editor-section__heading">
            <span class="telegram-editor-section__icon" aria-hidden="true">
              <CardSim :size="17" />
            </span>
            <h4>
              {{ t('telegram.userLines') }}
            </h4>
          </header>
          <SettingsLineScopeList
            :options="lineScopeOptions"
            :selected-ids="lineScopes"
            :all-selected="allLines"
            :all-label="t('telegram.allAssignedLines')"
            :all-description="t('telegram.allAssignedLinesDescription')"
            :disabled="saving || deleting"
            @select-all="selectAllLines"
            @toggle-line="toggleLineScope"
          />
          <p v-if="assignedUser && inheritedLineIDs.length === 0" class="telegram-scope-empty">
            {{ t('telegram.userHasNoLines') }}
          </p>
        </fieldset>

        <footer class="settings-form-actions">
          <button
            v-if="creating"
            class="secondary-button"
            type="button"
            :disabled="saving || deleting"
            @click="cancelCreate"
          >
            <X :size="16" />
            <span>{{ t('common.cancel') }}</span>
          </button>
          <button
            v-else-if="selectedUnit"
            class="danger-button"
            type="button"
            :disabled="saving || deleting"
            @click="remove"
          >
            <LoaderCircle v-if="deleting" class="spin" :size="16" />
            <Trash2 v-else :size="16" />
            <span>{{ t('common.delete') }}</span>
          </button>
          <span v-else />

          <div class="settings-form-feedback">
            <p v-if="validationError && formChanged" class="field-error" role="alert">{{ validationError }}</p>
            <p v-else-if="saveError" class="field-error" role="alert">{{ saveError }}</p>
            <p v-else-if="!creating && formChanged" class="settings-form-actions__dirty">
              {{ t('common.unsavedChanges') }}
            </p>
          </div>

          <button
            class="primary-button"
            type="submit"
            :disabled="
              saving ||
              deleting ||
              Boolean(validationError) ||
              (!creating && !formChanged)
            "
          >
            <LoaderCircle v-if="saving" class="spin" :size="17" />
            <Save v-else :size="17" />
            <span>{{ t('telegram.saveBot') }}</span>
          </button>
        </footer>
      </form>
    </section>
  </SettingsMasterDetail>
  </SettingsLoadBoundary>
</template>

<style scoped>
.telegram-form-heading__copy {
  display: flex;
  min-width: 0;
  flex-direction: column;
  gap: 2px;
}

.telegram-form-heading__copy h3 {
  margin: 0;
  color: var(--text);
  font-size: var(--text-base);
  font-weight: var(--weight-strong);
}

.telegram-form-heading__copy small {
  color: var(--muted);
  font-size: var(--text-2xs);
  font-weight: var(--weight-medium);
}

.telegram-unit-row {
  display: grid;
  min-height: 86px;
  align-items: center;
  grid-template-columns: 38px minmax(0, 1fr);
  gap: 10px;
  padding: 10px 12px;
}

.telegram-unit-row__icon {
  display: inline-flex;
  width: 36px;
  height: 36px;
  align-items: center;
  justify-content: center;
  color: var(--accent-strong);
  background: var(--accent-soft);
  border: 1px solid var(--accent-border);
  border-radius: 50%;
}

.telegram-unit-row__copy {
  display: flex;
  min-width: 0;
  flex-direction: column;
  gap: var(--space-1);
}

.telegram-unit-row__topline {
  display: flex;
  min-width: 0;
  align-items: center;
  justify-content: space-between;
  gap: var(--space-2);
}

.telegram-unit-row__topline > strong {
  min-width: 0;
  overflow: hidden;
  font-size: var(--text-sm);
  text-overflow: ellipsis;
  white-space: nowrap;
}

.telegram-unit-row__copy > small {
  overflow: hidden;
  color: var(--muted);
  font-size: var(--text-2xs);
  text-overflow: ellipsis;
  white-space: nowrap;
}

.telegram-unit-row__state {
  display: inline-flex;
  flex: 0 0 auto;
  align-items: center;
  gap: var(--space-1);
  color: var(--muted);
  font-size: var(--text-2xs);
  font-weight: var(--weight-strong);
}

.telegram-unit-row__state.is-draft {
  color: var(--accent-strong);
}

.telegram-unit-row__scope {
  display: inline-flex;
  min-width: 0;
  align-items: center;
  gap: 5px;
  overflow: hidden;
  color: var(--muted);
  font-size: var(--text-2xs);
  font-weight: var(--weight-strong);
  text-overflow: ellipsis;
  white-space: nowrap;
}

.telegram-unit-row__scope svg {
  flex: 0 0 auto;
}

.telegram-unit-editor {
  min-width: 0;
}

.telegram-unit-editor .settings-form {
  width: 100%;
  max-width: var(--settings-resource-editor-wide-max);
}

.telegram-form-heading {
  display: grid;
  min-height: 64px;
  align-items: center;
  grid-template-columns: 40px minmax(0, 1fr) auto;
  gap: 10px;
}

.telegram-form-heading__icon,
.telegram-editor-section__icon {
  display: inline-flex;
  align-items: center;
  justify-content: center;
  color: var(--accent-strong);
  background: var(--accent-soft);
  border: 1px solid var(--success-border);
  border-radius: var(--radius-sm);
}

.telegram-form-heading__icon {
  width: 36px;
  height: 36px;
}

.telegram-editor-section {
  min-width: 0;
  padding: 18px 0;
  border-top: 1px solid var(--border);
}

.telegram-bot-identity {
  border-top: 0;
}

.telegram-editor-section__heading {
  display: flex;
  min-width: 0;
  align-items: center;
  gap: 9px;
  margin-bottom: 14px;
}

.telegram-editor-section__icon {
  width: 30px;
  height: 30px;
  flex: 0 0 30px;
  border-radius: var(--radius-sm);
}

.telegram-editor-section__heading h4 {
  min-width: 0;
  flex: 1;
  margin: 0;
  color: var(--text);
  font-size: var(--text-sm);
  font-weight: var(--weight-strong);
}

.telegram-scope-save-state {
  display: inline-flex;
  flex: 0 0 auto;
  align-items: center;
  gap: 5px;
  color: var(--accent-strong);
  font-size: var(--text-2xs);
  font-weight: var(--weight-strong);
}

.telegram-bot-identity .settings-form-grid {
  gap: var(--space-4);
  padding: 0;
}

.telegram-bot-identity .field {
  min-width: 0;
}

.telegram-bot-identity .field > input {
  width: 100%;
  min-width: 0;
}

.telegram-bot-identity .field > small {
  font-size: var(--text-xs);
  line-height: var(--leading-xs);
}

.telegram-test {
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  gap: var(--space-2) var(--space-3);
  margin-top: var(--space-4);
  font-size: var(--text-sm);
}

.telegram-test > span {
  flex: 1 1 200px;
  color: var(--muted);
}

.telegram-access-options {
  display: grid;
  gap: 10px;
  grid-template-columns: repeat(2, minmax(0, 1fr));
}

.telegram-access-options > label {
  position: relative;
  display: grid;
  min-width: 0;
  min-height: 76px;
  align-items: center;
  gap: 10px;
  padding: 11px 12px;
  color: var(--muted);
  cursor: pointer;
  grid-template-columns: 22px minmax(0, 1fr) 18px;
  background: var(--surface);
  border: 1px solid var(--border);
  border-radius: var(--radius-sm);
}

.telegram-access-options > label:hover {
  border-color: var(--border-strong);
}

.telegram-access-options > label.is-selected {
  color: var(--accent-strong);
  background: var(--accent-soft);
  border-color: var(--accent-border-strong);
}

.telegram-access-options input {
  position: absolute;
  width: 1px;
  height: 1px;
  margin: -1px;
  overflow: hidden;
  opacity: 0;
}

.telegram-access-options label:has(input:focus-visible) {
  outline: 3px solid color-mix(in srgb, var(--accent) 14%, transparent);
  outline-offset: 1px;
}

.telegram-access-options label > span {
  display: flex;
  min-width: 0;
  flex-direction: column;
  gap: 3px;
}

.telegram-access-options strong {
  color: var(--text);
  font-size: var(--text-xs);
}

.telegram-access-options small {
  color: var(--muted);
  font-size: var(--text-2xs);
  line-height: 1.35;
}

.telegram-user-select {
  display: grid;
  max-width: var(--settings-field-max);
  gap: 6px;
  margin-top: var(--space-3);
}

.telegram-user-select > small,
.telegram-scope-empty {
  color: var(--muted);
  font-size: var(--text-2xs);
}

.telegram-line-scopes > .field-error {
  margin: 10px 0 0;
}

.telegram-options {
  display: block;
  max-height: none;
  padding: 18px 0;
}

.telegram-options .telegram-editor-section__heading {
  margin-bottom: var(--space-3);
}

.telegram-event-options {
  display: grid;
  min-width: 0;
  grid-template-columns: repeat(2, minmax(0, 1fr));
  gap: 10px;
}

.telegram-event-options label {
  display: grid;
  min-width: 0;
  min-height: 52px;
  align-items: center;
  grid-template-columns: 32px minmax(0, 1fr) 18px;
  gap: 9px;
  padding: 8px 10px;
  background: var(--surface);
  border: 1px solid var(--border);
  border-radius: var(--radius-sm);
  cursor: pointer;
}

/* A checked option is marked by its border and tick, not a filled card, so selection
   stays distinct from the selected list row and navigation item. */
.telegram-event-options label:hover {
  border-color: var(--accent-border-strong);
}

.telegram-event-options label.is-selected {
  border-color: var(--accent);
}

.telegram-event-options label:has(input:focus-visible) {
  outline: 2px solid var(--accent);
  outline-offset: 2px;
}

.telegram-event-option__icon {
  display: inline-flex;
  width: 32px;
  height: 32px;
  align-items: center;
  justify-content: center;
  color: var(--accent-strong);
  background: var(--accent-soft);
  border-radius: 50%;
}

.telegram-event-options strong {
  min-width: 0;
  overflow: hidden;
  font-size: var(--text-xs);
  text-overflow: ellipsis;
  white-space: nowrap;
}

.telegram-event-options input {
  width: 16px;
  height: 16px;
  margin: 0;
}

.telegram-scope-empty {
  margin: 0;
  padding: var(--space-3);
  background: var(--surface-subtle);
  border: 1px dashed var(--border);
  border-radius: var(--radius-sm);
  grid-column: 1 / -1;
}

.settings-form-actions {
  margin-top: 0;
}

@media (max-width: 640px) {
  .telegram-unit-row {
    min-height: 78px;
  }

  .telegram-form-heading {
    min-height: 60px;
  }

  .telegram-bot-identity .settings-form-grid {
    grid-template-columns: minmax(0, 1fr);
  }

  .telegram-event-options,
  .telegram-access-options {
    grid-template-columns: minmax(0, 1fr);
  }
}

@container (max-width: 700px) {
  .telegram-bot-identity .settings-form-grid,
  .telegram-event-options {
    grid-template-columns: minmax(0, 1fr);
  }
}

@media (max-width: 420px) {
  .telegram-form-heading {
    grid-template-columns: 34px minmax(0, 1fr) auto;
    gap: var(--space-2);
  }

  .telegram-form-heading__icon {
    width: 32px;
    height: 32px;
  }

  .compact-switch {
    gap: 6px;
  }

  .compact-switch > span {
    position: absolute;
    width: 1px;
    height: 1px;
    padding: 0;
    margin: -1px;
    overflow: hidden;
    clip: rect(0, 0, 0, 0);
    white-space: nowrap;
    border: 0;
  }

  .settings-form-actions {
    grid-template-columns: auto minmax(0, 1fr) auto;
    gap: 6px;
  }
}
</style>
