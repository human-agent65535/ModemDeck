<script setup lang="ts">
import { useLoadFailure } from '../composables/useLoadFailure'

// Around the words that say in their place what could not be loaded. That somebody may not see it
// is no failure: it is said whatever becomes of the server, and not asked for again.
const props = defineProps<{ forbidden?: boolean }>()
const emit = defineEmits<{ retry: [] }>()
const quiet = useLoadFailure(() => !props.forbidden, () => emit('retry'))
</script>

<template>
  <slot v-if="!quiet" />
</template>
