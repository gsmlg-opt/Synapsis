import test from 'node:test'
import assert from 'node:assert/strict'
import React from 'react'
import { renderToStaticMarkup } from 'react-dom/server'
import { DmIcon } from '@duskmoon-dev/components/icon'
import { copyIcon, copiedIcon, steerIcon, queueRemoveIcon, messageActionIcons, contextIcons } from '../src/chat-icons.ts'

test('chat icons consume eleven original definitions through the public renderer', () => {
  const icons = [copyIcon, copiedIcon, steerIcon, queueRemoveIcon, ...messageActionIcons.values(), ...Object.values(contextIcons)]
  assert.equal(new Set(icons.map(icon => icon.id)).size, 11)
  for (const icon of icons) {
    assert.deepEqual(icon.viewBox, [0, 0, 24, 24])
    const rendered = renderToStaticMarkup(React.createElement(DmIcon, { icon, size: 16 }))
    assert.match(rendered, /viewBox="0 0 24 24"/)
    assert.match(rendered, /stroke="currentColor"/)
    assert.match(rendered, /fill="none"/)
    assert.match(rendered, /aria-hidden="true"/)
    assert.ok(rendered.includes('data-icon="' + icon.id + '"'))
  }
})

test('queue deletion and heartbeat dismissal keep different semantics', () => {
  assert.equal(queueRemoveIcon.id, 'ui:trash')
  assert.equal(messageActionIcons.get('dismiss_heartbeat')?.id, 'ui:close')
  assert.equal(messageActionIcons.get('retry_message')?.id, 'ui:refresh')
  assert.equal(messageActionIcons.get('regenerate')?.id, 'ui:refresh')
  assert.equal(contextIcons.agent.id, 'ui:agent')
  assert.equal(contextIcons.session.id, 'ui:chat')
  assert.equal(contextIcons.access.id, 'ui:shield')
  assert.equal(messageActionIcons.get('unknown_action'), undefined)
})
