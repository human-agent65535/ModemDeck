/**
 * Whether a key belongs to the text that an input method is composing. Safari tells of the one that
 * ends it only after that end, with 229 for its code.
 */
export function isComposing(event: KeyboardEvent): boolean {
  return event.isComposing || event.keyCode === 229
}

/** Whether a key pressed there is meant as text. */
export function editableTarget(target: EventTarget | null): boolean {
  const element = target as HTMLElement | null
  return Boolean(
    element?.isContentEditable ||
    element?.closest?.('input, textarea, select, [contenteditable="true"]')
  )
}
