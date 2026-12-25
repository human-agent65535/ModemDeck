<script setup lang="ts">
import { computed, ref } from 'vue'
import { useI18n } from 'vue-i18n'
import { useRoute, useRouter } from 'vue-router'
import { ChevronDown, Eye, EyeOff, LoaderCircle, LogIn, UserRoundPlus } from '@lucide/vue'
import { login, sessionState, setup as setupAdministrator } from '../state/session'
import { userErrorMessage } from '../utils/errorMessage'
import {
  minimumPasswordCharacters,
  passwordCharacterCount
} from '../utils/password'

const route = useRoute()
const router = useRouter()
const { t } = useI18n()
const username = ref('')
const password = ref('')
const showPassword = ref(false)
const confirmation = ref('')
const setupCode = ref('')
const submitting = ref(false)
const submitError = ref('')
const isSetup = computed(() => sessionState.setupRequired)
const isSetupCodeRequired = computed(
  () => isSetup.value && sessionState.setupCodeRequired
)
const visibleError = computed(() =>
  submitError.value || sessionState.error || (sessionState.expired ? t('auth.sessionExpired') : '')
)
const visibleNotice = computed(() =>
  !isSetup.value && route.query.passwordChanged === '1' && !visibleError.value
    ? t('auth.passwordChanged')
    : ''
)

function destination(): string {
  const redirect = route.query.redirect
  if (
    typeof redirect === 'string' &&
    redirect.startsWith('/') &&
    !redirect.startsWith('//') &&
    redirect !== '/login'
  ) {
    return redirect
  }
  return '/'
}

async function submit(): Promise<void> {
  const normalizedUsername = username.value.trim()
  if (!normalizedUsername || !password.value) {
    submitError.value = isSetup.value
      ? t('auth.enterSetupCredentials')
      : t('auth.enterCredentials')
    return
  }
  if (
    isSetup.value &&
    passwordCharacterCount(password.value) < minimumPasswordCharacters
  ) {
    submitError.value = t('auth.setupPasswordTooShort', {
      count: minimumPasswordCharacters
    })
    return
  }
  if (isSetup.value && password.value !== confirmation.value) {
    submitError.value = t('auth.passwordMismatch')
    return
  }
  const normalizedSetupCode = setupCode.value.trim()
  if (isSetupCodeRequired.value && !normalizedSetupCode) {
    submitError.value = t('auth.enterSetupCode')
    return
  }

  submitting.value = true
  submitError.value = ''
  try {
    if (isSetup.value) {
      await setupAdministrator(
        normalizedUsername,
        password.value,
        normalizedSetupCode
      )
    } else {
      await login(normalizedUsername, password.value)
    }
    await router.replace(destination())
  } catch (error) {
    submitError.value = userErrorMessage(
      error,
      isSetup.value ? t('auth.setupFailed') : t('auth.loginFailed')
    )
  } finally {
    submitting.value = false
  }
}
</script>

<template>
  <main class="login-page">
    <section class="login-panel" aria-labelledby="login-title">
      <div class="login-brand" aria-label="ModemDeck">
        <span>M</span>
        <strong>ModemDeck</strong>
      </div>
      <header>
        <h1 id="login-title">{{ isSetup ? t('auth.quickStart') : t('auth.title') }}</h1>
        <p v-if="isSetup">{{ t('auth.quickStartDescription') }}</p>
      </header>

      <form class="login-form" @submit.prevent="submit">
        <label v-if="isSetupCodeRequired" class="field">
          <span>{{ t('auth.setupCode') }}</span>
          <input
            v-model="setupCode"
            name="setup-code"
            type="text"
            autocomplete="one-time-code"
            autocapitalize="none"
            spellcheck="false"
            aria-describedby="login-setup-code-hint"
            :aria-invalid="Boolean(visibleError)"
            autofocus
            :disabled="submitting"
          />
          <small id="login-setup-code-hint">
            {{ t('auth.setupCodeHint') }}
            <code>sudo cat secrets/setup-code</code>
          </small>
        </label>

        <label class="field">
          <span>{{ t('auth.username') }}</span>
          <input
            v-model="username"
            name="username"
            type="text"
            autocomplete="username"
            autocapitalize="none"
            spellcheck="false"
            :aria-invalid="Boolean(visibleError)"
            :aria-describedby="visibleError ? 'login-error' : undefined"
            :autofocus="!isSetupCodeRequired"
            :disabled="submitting"
          />
        </label>

        <label class="field">
          <span>{{ t('auth.password') }}</span>
          <span class="login-password">
            <input
              v-model="password"
              name="password"
              :type="showPassword ? 'text' : 'password'"
              :autocomplete="isSetup ? 'new-password' : 'current-password'"
              :aria-invalid="Boolean(visibleError)"
              :aria-describedby="visibleError ? 'login-error' : undefined"
              :disabled="submitting"
            />
            <button
              class="icon-button"
              type="button"
              :title="showPassword ? t('account.hidePassword') : t('account.showPassword')"
              :aria-label="showPassword ? t('account.hidePassword') : t('account.showPassword')"
              :aria-pressed="showPassword"
              :disabled="submitting"
              @click="showPassword = !showPassword"
            >
              <EyeOff v-if="showPassword" :size="18" />
              <Eye v-else :size="18" />
            </button>
          </span>
        </label>

        <label v-if="isSetup" class="field">
          <span>{{ t('auth.confirmPassword') }}</span>
          <input
            v-model="confirmation"
            name="password-confirmation"
            type="password"
            autocomplete="new-password"
            :disabled="submitting"
          />
        </label>

        <p v-if="visibleError" id="login-error" class="login-error" role="alert">{{ visibleError }}</p>
        <p v-else-if="visibleNotice" class="login-notice" role="status">
          {{ visibleNotice }}
        </p>

        <button class="primary-button login-submit" type="submit" :disabled="submitting">
          <LoaderCircle v-if="submitting" class="spin" :size="18" />
          <UserRoundPlus v-else-if="isSetup" :size="18" />
          <LogIn v-else :size="18" />
          {{
            submitting
              ? isSetup
                ? t('auth.settingUp')
                : t('auth.loggingIn')
              : isSetup
                ? t('auth.completeSetup')
                : t('auth.login')
          }}
        </button>
      </form>

      <details v-if="!isSetup" class="login-forgot">
        <summary class="ui-disclosure-summary">
          {{ t('auth.forgotPassword') }}
          <ChevronDown class="ui-disclosure-summary__chevron" :size="14" aria-hidden="true" />
        </summary>
        <p>{{ t('auth.forgotMember') }}</p>
        <p>{{ t('auth.forgotAdministrator') }}</p>
        <code>sudo docker exec modemdeck-api modemdeck reset-admin-password</code>
      </details>
    </section>
  </main>
</template>

<style scoped>
.login-password {
  position: relative;
  display: block;
}

.login-password input {
  padding-right: 46px;
}

.login-panel code {
  display: block;
  margin-top: var(--space-1);
  padding: 6px var(--space-2);
  color: var(--text);
  font-size: var(--text-xs);
  overflow-wrap: anywhere;
  user-select: all;
  background: var(--surface-sunken);
  border-radius: var(--radius-xs);
}

.login-forgot {
  margin-top: var(--space-4);
  color: var(--muted);
  font-size: var(--text-xs);
  line-height: 1.5;
}

.login-forgot summary {
  display: flex;
  width: fit-content;
  align-items: center;
  gap: var(--space-1);
  margin-inline: auto;
  padding: var(--space-1);
  cursor: pointer;
}

.login-forgot p {
  margin-top: var(--space-2);
}

.login-password .icon-button {
  position: absolute;
  top: 50%;
  right: 4px;
  transform: translateY(-50%);
}
</style>
