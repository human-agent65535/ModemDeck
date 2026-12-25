import { computed, reactive, readonly, watch } from 'vue'
import { ApiError } from '../api/types'
import type { ChangePasswordInput, SessionResponse } from '../api/types'
import {
  fixtureMode,
  gateway,
  rotateAuthenticationRequestScope,
  setAuthenticationRequiredHandler,
  setClientCSRFToken,
  setSessionCheck
} from '../api/client'
import { setSystemLanguage, translate } from '../i18n'
import { LocalizedError, userErrorMessage } from '../utils/errorMessage'
import { requestActiveCallRefresh } from './call'
import { releaseCallMediaForSessionEnd } from './callMedia'
import { answerConfirmation } from './confirmation'
import { resetDeviceConfigurationState } from './deviceConfiguration'
import { resetFeedback } from './feedback'
import { resetNetworkState } from './network'
import { resetRecordingState } from './recording'
import { resetUIState } from './ui'
import { resetWorkspaceState } from './workspace'

/** `unavailable`: the server did not say whether somebody is signed in. */
export type SessionStatus = 'unknown' | 'checking' | 'unavailable' | 'authenticated' | 'anonymous'

const state = reactive({
  status: (fixtureMode ? 'authenticated' : 'unknown') as SessionStatus,
  userID: fixtureMode ? 'user_admin' : '',
  username: fixtureMode ? 'fixture' : '',
  role: (fixtureMode ? 'admin' : '') as '' | 'admin' | 'member',
  profileContactID: '',
  iosPairingEnabled: fixtureMode,
  allowedLineIDs: [] as string[],
  setupRequired: false,
  setupCodeRequired: false,
  /** The session ended by itself, which the sign-in page says in its own language. */
  expired: false,
  error: ''
})

let inspection: Promise<void> | undefined
let sessionTerminationInProgress = false
let sessionInvalidatedDuringTermination = false

type AuthorizationScope = {
  userID: string
  role: string
  allowedLineIDs: readonly string[]
}

// A session without a valid role fails closed: the client never assumes
// administrator access the server did not state.
export function sessionRole(role: unknown): 'admin' | 'member' {
  return role === 'admin' ? 'admin' : 'member'
}

export function authorizationScopeChanged(
  current: AuthorizationScope,
  next: AuthorizationScope
): boolean {
  return authorizationScopeSignature(current) !== authorizationScopeSignature(next)
}

function authorizationScopeSignature(scope: AuthorizationScope): string {
  const lineIDs = Array.from(
    new Set(scope.allowedLineIDs.map(lineID => lineID.trim()).filter(Boolean))
  ).sort()
  return JSON.stringify([scope.userID.trim(), scope.role.trim(), lineIDs])
}

/** Nobody has chosen a language here. One that cannot be loaded leaves the page as it is. */
function speakLikeTheBrowser(): Promise<unknown> {
  return setSystemLanguage('auto').catch(() => undefined)
}

async function applySession(session: SessionResponse): Promise<boolean> {
  if (!session.authenticated) {
    const expired = state.status === 'authenticated'
    clearSession('', session.setup_required, session.setup_code_required)
    state.expired = expired
    // The first page is painted in it.
    await speakLikeTheBrowser()
    return false
  }

  if (state.status === 'authenticated' && state.userID !== (session.user_id || '')) {
    // Somebody else signed in in another tab. This page ends with its person, and starts
    // again even if a form holds unsaved input.
    clearSession()
    window.location.reload()
    return false
  }

  await setSystemLanguage(session.language)

  const nextScope = {
    userID: session.user_id || '',
    role: sessionRole(session.role),
    allowedLineIDs: session.allowed_line_ids || []
  }
  const reloadForAuthorizationChange =
    state.status === 'authenticated' &&
    authorizationScopeChanged(
      {
        userID: state.userID,
        role: state.role,
        allowedLineIDs: state.allowedLineIDs
      },
      nextScope
    )

  if (state.status !== 'authenticated' || reloadForAuthorizationChange) {
    rotateAuthenticationRequestScope()
    resetDeviceConfigurationState()
  }
  state.status = 'authenticated'
  state.userID = nextScope.userID
  state.username = session.username || ''
  state.role = nextScope.role
  state.profileContactID = session.profile_contact_id || ''
  state.iosPairingEnabled = session.ios_pairing_enabled
  state.allowedLineIDs = [...(session.allowed_line_ids || [])]
  state.setupRequired = false
  state.setupCodeRequired = false
  state.expired = false
  state.error = ''
  setClientCSRFToken(session.csrf_token)
  if (reloadForAuthorizationChange) window.location.reload()
  return true
}

export function clearSession(
  message = '',
  setupRequired = false,
  setupCodeRequired = false
): void {
  if (fixtureMode) return
  void speakLikeTheBrowser()
  state.expired = false
  if (state.status === 'anonymous') {
    state.setupRequired = setupRequired
    state.setupCodeRequired = setupCodeRequired
    state.error = message
    return
  }
  rotateAuthenticationRequestScope()
  state.status = 'anonymous'
  state.userID = ''
  state.username = ''
  state.role = ''
  state.profileContactID = ''
  state.iosPairingEnabled = false
  state.allowedLineIDs = []
  state.setupRequired = setupRequired
  state.setupCodeRequired = setupCodeRequired
  state.error = message
  setClientCSRFToken()
  resetWorkspaceState()
  resetFeedback()
  resetDeviceConfigurationState()
  resetNetworkState()
  resetRecordingState()
  resetUIState()
  answerConfirmation(false)
}

setAuthenticationRequiredHandler(() => {
  if (sessionTerminationInProgress) {
    sessionInvalidatedDuringTermination = true
    return
  }
  if (state.status !== 'authenticated') return
  clearSession()
  state.expired = true
})

setSessionCheck(async () => {
  if (state.status === 'authenticated') await refreshSession()
})

export const sessionState = readonly(state)
export const isAuthenticated = computed(() => state.status === 'authenticated')
export const isAdministrator = computed(() => state.role === 'admin')

export async function refreshSession(): Promise<boolean> {
  if (fixtureMode) return true
  return applySession(await gateway.getSession())
}

export function setSessionProfileContact(contactID: string): void {
  state.profileContactID = contactID.trim()
}

/** Asks the server who is signed in. */
export async function inspectSession(): Promise<void> {
  if (fixtureMode) {
    await setSystemLanguage('auto')
    return
  }
  if (state.status === 'unknown') state.status = 'checking'
  inspection ??= gateway
    .getSession()
    .then(async session => { await applySession(session) })
    .catch(async () => {
      state.status = 'unavailable'
      await speakLikeTheBrowser()
    })
    .finally(() => {
      inspection = undefined
    })
  await inspection
}

/** Whether somebody is signed in, as soon as the server says so. */
export async function ensureSession(): Promise<boolean> {
  if (state.status === 'unknown' || state.status === 'checking') await inspectSession()
  if (state.status === 'unavailable') {
    await new Promise<void>(resolve => {
      const stop = watch(() => state.status, status => {
        if (status === 'unavailable') return
        stop()
        resolve()
      }, { flush: 'sync' })
    })
  }
  return state.status === 'authenticated'
}

export async function login(username: string, password: string): Promise<void> {
  if (fixtureMode) return

  rotateAuthenticationRequestScope()
  state.status = 'checking'
  state.error = ''
  try {
    const session = await gateway.login({ username, password })
    if (!(await applySession(session))) {
      throw new LocalizedError(translate('auth.invalidCredentials'))
    }
  } catch (error) {
    const message = userErrorMessage(error, translate('auth.loginFailed'))
    clearSession(message)
    throw error
  }
}

export async function setup(
  username: string,
  password: string,
  setupCode: string
): Promise<void> {
  if (fixtureMode) return

  const setupCodeRequired = state.setupCodeRequired
  rotateAuthenticationRequestScope()
  state.status = 'checking'
  state.error = ''
  try {
    const session = await gateway.setup({ username, password, setup_code: setupCode })
    if (!(await applySession(session))) {
      throw new LocalizedError(translate('auth.setupFailed'))
    }
  } catch (error) {
    const message = userErrorMessage(error, translate('auth.setupFailed'))
    clearSession(message, true, setupCodeRequired)
    throw error
  }
}

async function terminateSession(operation: () => Promise<void>): Promise<void> {
  sessionTerminationInProgress = true
  sessionInvalidatedDuringTermination = false
  rotateAuthenticationRequestScope()
  try {
    await releaseCallMediaForSessionEnd()
    await operation()
    clearSession()
  } catch (error) {
    if (
      sessionInvalidatedDuringTermination ||
      (error instanceof ApiError && error.status === 401)
    ) {
      clearSession()
      return
    }
    void requestActiveCallRefresh()
    throw error
  } finally {
    sessionTerminationInProgress = false
    sessionInvalidatedDuringTermination = false
  }
}

export async function logout(): Promise<void> {
  if (fixtureMode) return
  await terminateSession(() => gateway.logout())
}

export async function changePassword(input: ChangePasswordInput): Promise<void> {
  if (fixtureMode) return
  await terminateSession(() => gateway.changePassword(input))
}
