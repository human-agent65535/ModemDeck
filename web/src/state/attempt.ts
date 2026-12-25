import { translate } from '../i18n'
import { LocalizedError, userErrorMessage } from '../utils/errorMessage'
import { showError, withdrawFeedback } from './feedback'

/**
 * Does what somebody asked for with something on the page. If it fails, a notice says what did not
 * work and why, until it has: where they asked for it may be out of sight, or gone, by then.
 */
export async function attempt(
  about: string,
  failure: string,
  action: () => Promise<unknown>
): Promise<boolean> {
  try {
    await action()
  } catch (error) {
    const reason = userErrorMessage(error, translate('runtime.requestFailed'))
    showError(error instanceof LocalizedError ? reason : `${failure} · ${reason}`, about)
    return false
  }
  withdrawFeedback(about)
  return true
}
