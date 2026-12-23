import type { IconDefinition } from '@duskmoon-dev/icons'
import copyIcon from '@duskmoon-dev/icons/ui/copy'
import copiedIcon from '@duskmoon-dev/icons/ui/check'
import retryIcon from '@duskmoon-dev/icons/ui/refresh'
import editIcon from '@duskmoon-dev/icons/ui/edit'
import forkIcon from '@duskmoon-dev/icons/ui/git-branch'
import closeIcon from '@duskmoon-dev/icons/ui/close'
import steerIcon from '@duskmoon-dev/icons/ui/steer'
import queueRemoveIcon from '@duskmoon-dev/icons/ui/trash'
import agentIcon from '@duskmoon-dev/icons/ui/agent'
import sessionIcon from '@duskmoon-dev/icons/ui/chat'
import accessIcon from '@duskmoon-dev/icons/ui/shield'

export { copyIcon, copiedIcon, steerIcon, queueRemoveIcon }

// Business actions retain their distinct meaning; no global "remove" alias.
export const messageActionIcons = new Map<string, IconDefinition>([
  ['edit_message', editIcon],
  ['fork_message', forkIcon],
  ['retry_message', retryIcon],
  ['regenerate', retryIcon],
  ['dismiss_heartbeat', closeIcon],
])

export const contextIcons = {
  agent: agentIcon,
  session: sessionIcon,
  access: accessIcon,
} as const
