<script setup lang="ts">
import SkeletonBlock from '../SkeletonBlock.vue'
import LoadingSkeletonBoundary from './LoadingSkeletonBoundary.vue'

/** A number that stands in the line of text around it, whose height stays the same when it comes. */
defineProps<{ loading: boolean }>()
</script>

<template>
  <LoadingSkeletonBoundary :loading="loading">
    <template #skeleton><SkeletonBlock class="pending-number" /></template>
    <slot />
  </LoadingSkeletonBoundary>
</template>

<style scoped>
.pending-number {
  display: inline-block;
  width: 2em;
  height: 0.8em;
  vertical-align: middle;
}
</style>
