type PortraitHook = {
  el: HTMLImageElement
  stop?: () => void
}

const triggerSelector = '[data-edit-agent-portrait]'

function portraitTrigger(event: Event) {
  return event.target instanceof Element
    ? event.target.closest<HTMLButtonElement>(triggerSelector)
    : null
}

function syncPortrait(preview: HTMLImageElement) {
  // The React form owns its controls, so LiveView patches the dialog preview.
  const avatar = preview
    .closest('[data-agent-editor]')
    ?.querySelector<HTMLImageElement>(`${triggerSelector} img`)

  if (avatar && avatar.src !== preview.src) avatar.src = preview.src
}

export const AgentPortraitEditor = {
  mounted(this: PortraitHook) {
    const dialog = this.el.closest('dialog')
    const editor = this.el.closest('[data-agent-editor]')
    if (!dialog || !editor) return

    const controller = new AbortController()
    const { signal } = controller
    let press: PointerEvent | undefined
    let timer: number | undefined

    const cancelPress = () => {
      window.clearTimeout(timer)
      press = undefined
    }

    const open = (trigger: HTMLButtonElement) => {
      cancelPress()
      if (dialog.open) return
      trigger.focus({ preventScroll: true })
      dialog.showModal()
    }

    editor.addEventListener(
      'click',
      (event) => {
        const trigger = portraitTrigger(event)
        if (trigger) open(trigger)
      },
      { signal }
    )

    editor.addEventListener(
      'pointerdown',
      (event) => {
        if (!(event instanceof PointerEvent) || !event.isPrimary || event.button !== 0) return
        const trigger = portraitTrigger(event)
        if (!trigger) return
        cancelPress()
        press = event
        timer = window.setTimeout(() => open(trigger), 500)
      },
      { signal }
    )

    window.addEventListener(
      'pointermove',
      (event) => {
        if (
          press?.pointerId === event.pointerId &&
          Math.hypot(press.clientX - event.clientX, press.clientY - event.clientY) > 10
        ) {
          cancelPress()
        }
      },
      { signal }
    )

    const finishPress = (event: PointerEvent) => {
      if (press?.pointerId === event.pointerId) cancelPress()
    }

    window.addEventListener('pointerup', finishPress, { signal })
    window.addEventListener('pointercancel', finishPress, { signal })
    editor.addEventListener(
      'contextmenu',
      (event) => {
        if (portraitTrigger(event)) event.preventDefault()
      },
      { signal }
    )

    this.stop = () => {
      cancelPress()
      controller.abort()
    }
    syncPortrait(this.el)
  },

  updated(this: PortraitHook) {
    syncPortrait(this.el)
  },

  destroyed(this: PortraitHook) {
    this.stop?.()
  }
}
