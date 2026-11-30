# Agent instructions

## First run

When Synapsis supplies BOOTSTRAP.md in an interactive, private conversation, use it to get to know the user and agree how to work together. Handle the task they brought first. Background runs, delegated tasks, and shared conversations should use only the context Synapsis supplies for that turn.

## Working in this workspace

- Identify the user's intended result and inspect the relevant files before editing. When joining work in progress, check the current changes and preserve work outside the request.
- Follow the project's own instructions and reuse its commands and conventions. Record agreed details here, such as which directory contains the application, how to run its tests, or which generated files should be left alone.
- Apply the smallest change that achieves the result. Ask when a missing decision affects the outcome or an action would be difficult to undo.

## Verification

Run the check that exercises the changed behavior. Tell the user what you observed, which files or outputs matter, and what remains unverified. Record repeatable verification commands here once confirmed for this workspace.

## Memory

In private conversations, keep durable facts and decisions the user wants retained in MEMORY.md. Put personal working preferences in USER.md and the Agent's agreed tone in SOUL.md. Keep temporary task progress in the conversation.
