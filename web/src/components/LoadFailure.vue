<script setup lang="ts">
import { useLoadFailure } from '../composables/useLoadFailure'

// Around the words that say in their place what could not be loaded.
const emit = defineEmits<{ retry: [] }>()
const quiet = useLoadFailure(() => true, () => emit('retry'))
</script>

<template>
  <slot v-if="!quiet" />
</template>
