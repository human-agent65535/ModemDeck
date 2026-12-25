<script setup lang="ts">
import { onBeforeUnmount, onMounted, ref } from 'vue'
import { useI18n } from 'vue-i18n'
import { LoaderCircle, RefreshCw } from '@lucide/vue'
import { inspectSession } from '../state/session'

// Stands in for every page until the server says who is signed in.
const ASK_AGAIN_MS = 3_000

const { t } = useI18n()
const asking = ref(false)
let timer: ReturnType<typeof setInterval> | undefined

async function askAgain(): Promise<void> {
  asking.value = true
  await inspectSession()
  asking.value = false
}

onMounted(() => {
  timer = setInterval(() => void inspectSession(), ASK_AGAIN_MS)
})
onBeforeUnmount(() => clearInterval(timer))
</script>

<template>
  <main class="login-page">
    <section class="login-panel" aria-labelledby="unreachable-title">
      <div class="login-brand" aria-label="ModemDeck">
        <span>M</span>
        <strong>ModemDeck</strong>
      </div>
      <header role="alert">
        <h1 id="unreachable-title">{{ t('auth.unreachable') }}</h1>
        <p>{{ t('auth.unreachableHint') }}</p>
      </header>
      <button class="primary-button login-submit" type="button" :disabled="asking" @click="askAgain">
        <LoaderCircle v-if="asking" class="spin" :size="18" />
        <RefreshCw v-else :size="18" />
        {{ t('common.retry') }}
      </button>
    </section>
  </main>
</template>
