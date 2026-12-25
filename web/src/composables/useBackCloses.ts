import { nextTick, onBeforeUnmount, watch } from 'vue'
import { useRouter } from 'vue-router'

/**
 * Back first closes what lies over the page, and the page stays.
 *
 * While something does, the history holds one more entry for the same page, marked `overPage`.
 * It stays there when that was closed otherwise; going back from it then leaves the page at once.
 */
export function useBackCloses(topmost: () => (() => void) | undefined): void {
  const router = useRouter()
  const { history } = router.options
  const marked = (): boolean => Boolean(history.state.overPage)
  let here = marked()

  function hold(): void {
    if (!topmost() || marked()) return
    const { path, query, hash } = router.currentRoute.value
    void router.push({ path, query, hash, force: true, state: { overPage: true } })
  }

  async function onMove(direction: string): Promise<void> {
    const left = here
    here = marked()
    if (!left || here || direction === 'forward') return
    const close = topmost()
    if (!close) {
      router.back()
      return
    }
    close()
    await nextTick()
    hold()
  }

  watch(() => Boolean(topmost()), hold)
  const stops = [
    history.listen((_to, _from, { direction }) => void onMove(direction)),
    router.afterEach(() => { here = marked() })
  ]
  onBeforeUnmount(() => stops.forEach(stop => stop()))
}
