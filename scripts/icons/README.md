# Original icon candidate pilot

This branch consumes an unpublished Duskmoon Web candidate. It is a local integration pilot, not a release dependency upgrade. The production package pins and lockfiles have not been advanced to a nonexistent version.

## Candidate setup

Build and synchronize the original icon packages in a local duskmoon-web checkout first. The candidate must contain Phoenix Original/Generated modules and built npm exports for @duskmoon-dev/icons and @duskmoon-dev/components/icon.

From this repository root:

~~~sh
export DUSKMOON_WEB_PATH=/absolute/path/to/duskmoon-web
node scripts/icons/use-candidate.mjs "$DUSKMOON_WEB_PATH" --check
node scripts/icons/use-candidate.mjs "$DUSKMOON_WEB_PATH" --link
~~~

The check reports the candidate checkout base SHA, whether it is dirty, the icon lock hash, and the exact package cohort. A dirty checkout is recorded with sourceCommit:null. The link action overrides local node_modules for the root and the listed application workspaces, preserves existing packages under .git, and links one React runtime and its types. It does not install, publish, or rewrite package.json or package lockfiles.

With DUSKMOON_WEB_PATH set, the umbrella Mix project overrides only duskmoon_phoenix to the candidate's Phoenix package. This is restricted to dev/test; production with the switch fails explicitly. The normal published dependency declarations stay unchanged. Resolve candidate dependencies in a prepared project environment, inspect any Mix lock changes, and run the focused commands below before accepting the pilot. Use a separate MIX_BUILD_PATH for candidate compilation.

~~~sh
MIX_BUILD_PATH=_build/icons-candidate mix deps.get
MIX_BUILD_PATH=_build/icons-candidate mix compile --warnings-as-errors
~~~

Restore local npm locations with:

~~~sh
node scripts/icons/use-candidate.mjs --restore
unset DUSKMOON_WEB_PATH
~~~

Restore does not revert the pilot source edits. Those edits require the new upstream interfaces; accepting them into a release requires a published, aligned Web cohort and a deliberate dependency update. Do not claim that the old published pins already supply these interfaces.

## Implemented scope

The React chat registry consumes eleven original definitions through individual @duskmoon-dev/icons/ui/* imports and the upstream DmIcon renderer. There is no copied SVG path registry and no local renderer fork.

| Chat meaning | Canonical ID |
| --- | --- |
| Copy / copied | ui:copy / ui:check |
| Edit message | ui:edit |
| Fork message | ui:git-branch |
| Retry / regenerate | ui:refresh |
| Dismiss heartbeat | ui:close |
| Steer queued prompt | ui:steer |
| Withdraw queued prompt | ui:trash |
| Composer agent / session / access | ui:agent / ui:chat / ui:shield |

Queue withdrawal and heartbeat dismissal deliberately use different icons. Existing button labels, action IDs, queue ownership, disabled states, submission admission and chat protocol behavior retain their current code paths. An unknown message action still uses its text label.

The candidate linker supplies the unpublished icons package as an explicit local dependency. Before release, add that direct package dependency at the same published Web version as components; do not infer a release version from this candidate.

## Deferred scope

Phoenix pages outside the React chat island, legacy dm_mdi callsites, tool result branding, provider trademarks, and unrelated custom SVGs are outside this pilot. No whole-repository icon migration is claimed.

## Verification

After linking the candidate:

~~~sh
node --experimental-strip-types --test packages/hooks/test/chat-icons.test.ts
~~~

Executed here: two tests render all eleven original definitions through the actual upstream React DmIcon using react-dom/server and check queue/dismiss/retry/context distinctions. Strict TypeScript checking passed for chat-icons.ts and react-chat.tsx with the linked candidate's React types. Candidate check/link, restoration and relinking were exercised.

Not executed for this application: the full hooks suite, application typecheck, Phoenix compilation/formatting, DuskmoonBundler assets, the managed Synapsis restart, /api/health, or browser chat behavior. A later isolated BEAM setup was used for upstream library checks only; no Synapsis service is running here. The existing AGENTS restart requirement remains an acceptance step for a prepared runtime; SSR evidence does not satisfy it.
