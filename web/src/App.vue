<script setup lang="ts">
import ApplicationUpdateBar from './components/ApplicationUpdateBar.vue'
import ConfirmationDialog from './components/ConfirmationDialog.vue'
import FeedbackHost from './components/FeedbackHost.vue'
import ServerUnreachable from './components/ServerUnreachable.vue'
import { sessionState } from './state/session'
</script>

<template>
  <ServerUnreachable v-if="sessionState.status === 'unavailable'" />
  <RouterView v-else v-slot="{ Component, route }">
    <Transition name="application-surface">
      <component
        :is="Component"
        :key="route.name === 'login' ? 'login' : 'application'"
      />
    </Transition>
  </RouterView>
  <ApplicationUpdateBar />
  <ConfirmationDialog />
  <FeedbackHost />
</template>
