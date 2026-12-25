import { reactive } from 'vue'

export type FeedbackTone = 'success' | 'error' | 'info'

export type FeedbackItem = {
  id: number
  message: string
  tone: FeedbackTone
  /** What was tried. Whatever comes of it later takes the place of this. */
  about: string
}

export const feedbackState = reactive<{ items: FeedbackItem[] }>({
  items: []
})

let nextFeedbackID = 1
type FeedbackTimer = {
  handle?: ReturnType<typeof globalThis.setTimeout>
  remaining: number
  startedAt: number
}
const feedbackTimers = new Map<number, FeedbackTimer>()

function startTimer(id: number, timer: FeedbackTimer): void {
  timer.startedAt = Date.now()
  timer.handle = globalThis.setTimeout(() => dismissFeedback(id), timer.remaining)
}

export function dismissFeedback(id: number): void {
  const timer = feedbackTimers.get(id)
  if (timer?.handle) globalThis.clearTimeout(timer.handle)
  feedbackTimers.delete(id)
  feedbackState.items = feedbackState.items.filter(item => item.id !== id)
}

function dismissOutdated(outdated: (item: FeedbackItem) => boolean): void {
  for (const item of feedbackState.items.filter(outdated)) dismissFeedback(item.id)
}

/** For what has worked without a word: an earlier error about it is out of date. */
export function withdrawFeedback(about: string): void {
  dismissOutdated(item => item.about === about)
}

/** Hover or focus holds every toast so it can be read (WCAG 2.2.1); leaving resumes the countdown. */
export function pauseFeedback(): void {
  for (const timer of feedbackTimers.values()) {
    if (!timer.handle) continue
    globalThis.clearTimeout(timer.handle)
    timer.handle = undefined
    timer.remaining = Math.max(1200, timer.remaining - (Date.now() - timer.startedAt))
  }
}

export function resumeFeedback(): void {
  for (const [id, timer] of feedbackTimers) {
    if (!timer.handle) startTimer(id, timer)
  }
}

// Errors stay until dismissed: they usually need reading and acting on.
export function showFeedback(
  message: string,
  tone: FeedbackTone = 'success',
  duration = tone === 'error' ? 0 : 4200,
  about = ''
): number {
  const normalized = message.trim()
  if (!normalized) return 0

  dismissOutdated(item =>
    Boolean(about && item.about === about) || (item.message === normalized && item.tone === tone)
  )

  while (feedbackState.items.length >= 3) {
    const oldest = feedbackState.items[0]
    if (!oldest) break
    dismissFeedback(oldest.id)
  }

  const id = nextFeedbackID++
  feedbackState.items.push({ id, message: normalized, tone, about })
  if (duration > 0) {
    const timer: FeedbackTimer = { remaining: Math.max(1200, duration), startedAt: 0 }
    feedbackTimers.set(id, timer)
    startTimer(id, timer)
  }
  return id
}

export function showSuccess(message: string, about?: string): number {
  return showFeedback(message, 'success', undefined, about)
}

export function showError(message: string, about: string): number {
  return showFeedback(message, 'error', undefined, about)
}

export function resetFeedback(): void {
  for (const timer of feedbackTimers.values()) {
    if (timer.handle) globalThis.clearTimeout(timer.handle)
  }
  feedbackTimers.clear()
  feedbackState.items = []
}
