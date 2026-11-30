import { h, render } from "preact"
import { useMemo, useState } from "preact/hooks"

type ModelOption = {
  value: string
  label: string
}

type ProviderOption = ModelOption & {
  children: ModelOption[]
}

type AgentModelPickerProps = {
  id: string
  options: ProviderOption[]
  initialProvider: string
  initialModel: string
  providerInputId: string
  modelInputId: string
  stateInputId: string
}

function parseOptions(raw: string | undefined): ProviderOption[] {
  if (!raw) return []

  try {
    const parsed = JSON.parse(raw)
    return Array.isArray(parsed)
      ? parsed.map(normalizeProviderOption).filter(isProviderOption)
      : []
  } catch {
    return []
  }
}

function normalizeProviderOption(option: unknown): ProviderOption | null {
  if (!option || typeof option !== "object") return null

  const record = option as Record<string, unknown>
  const value = normalizeText(record.value)
  if (!value) return null

  const children = Array.isArray(record.children)
    ? record.children.map(normalizeModelOption).filter(isModelOption)
    : []

  return {
    value,
    label: normalizeText(record.label) || value,
    children,
  }
}

function normalizeModelOption(option: unknown): ModelOption | null {
  if (!option || typeof option !== "object") return null

  const record = option as Record<string, unknown>
  const value = normalizeText(record.value)
  if (!value) return null

  return {
    value,
    label: normalizeText(record.label) || value,
  }
}

function isProviderOption(option: ProviderOption | null): option is ProviderOption {
  return option !== null
}

function isModelOption(option: ModelOption | null): option is ModelOption {
  return option !== null
}

function normalizeText(value: unknown): string {
  return typeof value === "string" ? value.trim() : ""
}

export function initialSelection(_options: ProviderOption[], provider: string, model: string) {
  // Persisted defaults can outlive catalog/provider availability. Keep their
  // identity until the user explicitly chooses a configured replacement.
  return { provider, model }
}

function modelOptions(options: ProviderOption[], provider: string): ModelOption[] {
  return options.find((option) => option.value === provider)?.children || []
}

function AgentModelPicker({
  id,
  options,
  initialProvider,
  initialModel,
  providerInputId,
  modelInputId,
  stateInputId,
}: AgentModelPickerProps) {
  const initial = useMemo(
    () => initialSelection(options, initialProvider, initialModel),
    [initialModel, initialProvider, options]
  )
  const [provider, setProvider] = useState(initial.provider)
  const [model, setModel] = useState(initial.model)
  const models = modelOptions(options, provider)
  const stateValue = JSON.stringify({ provider, model })

  const selectClass =
    "w-full rounded-md border border-outline-variant bg-surface-container-low px-3 py-2 text-sm text-on-surface outline-none transition-colors focus:border-primary focus:ring-2 focus:ring-primary/20 disabled:cursor-not-allowed disabled:opacity-60"

  function changeProvider(nextProvider: string) {
    const nextModels = modelOptions(options, nextProvider)
    const nextModel = nextModels.some((option) => option.value === model)
      ? model
      : nextModels[0]?.value || ""

    setProvider(nextProvider)
    setModel(nextProvider ? nextModel : "")
  }

  return h("div", { class: "grid grid-cols-1 gap-3 sm:grid-cols-2" }, [
    h("input", {
      id: providerInputId,
      key: "provider-hidden",
      type: "hidden",
      name: "agent[provider]",
      value: provider,
    }),
    h("input", {
      id: modelInputId,
      key: "model-hidden",
      type: "hidden",
      name: "agent[model]",
      value: model,
    }),
    h("input", {
      id: stateInputId,
      key: "state-hidden",
      type: "hidden",
      name: "agent[provider_model_state]",
      value: stateValue,
    }),
    h("label", { key: "provider", class: "block" }, [
      h("span", { class: "sr-only" }, "Provider"),
      h(
        "select",
        {
          id: `${id}-provider`,
          class: selectClass,
          value: provider,
          onChange: (event: Event) =>
            changeProvider((event.currentTarget as HTMLSelectElement).value),
        },
        [
          h("option", { value: "" }, "Provider"),
          provider && !options.some((option) => option.value === provider)
            ? h("option", { value: provider, disabled: true }, `${provider} (unavailable)`)
            : null,
          ...options.map((option) =>
            h("option", { key: option.value, value: option.value }, option.label)
          ),
        ]
      ),
    ]),
    h("label", { key: "model", class: "block" }, [
      h("span", { class: "sr-only" }, "Model"),
      h(
        "select",
        {
          id: `${id}-model`,
          class: selectClass,
          value: model,
          disabled: !provider || models.length === 0,
          onChange: (event: Event) => setModel((event.currentTarget as HTMLSelectElement).value),
        },
        [
          h("option", { value: "" }, "Model"),
          model && !models.some((option) => option.value === model)
            ? h("option", { value: model, disabled: true }, `${model} (unavailable)`)
            : null,
          ...models.map((option) =>
            h("option", { key: option.value, value: option.value }, option.label)
          ),
        ]
      ),
    ]),
  ])
}

export const AgentModelPickerHook = {
  mounted(this: any) {
    this.agentModelPickerAgentId = this.el.dataset.agentId || ""
    this.agentModelPickerOptions = this.el.dataset.options || ""
    this.renderPicker()
    this.handleEvent("agent:model-options", ({ options }: { options: ProviderOption[] }) => {
      const encoded = JSON.stringify(options)
      if (encoded !== this.agentModelPickerOptions) {
        this.agentModelPickerOptions = encoded
        this.el.dataset.options = encoded
        this.renderPicker()
      }
    })
  },

  updated(this: any) {
    const agentId = this.el.dataset.agentId || ""

    const options = this.el.dataset.options || ""

    if (agentId !== this.agentModelPickerAgentId || options !== this.agentModelPickerOptions) {
      this.agentModelPickerAgentId = agentId
      this.agentModelPickerOptions = options
      this.renderPicker()
    }
  },

  destroyed(this: any) {
    render(null, this.el)
  },

  renderPicker(this: any) {
    if (!this.agentModelPickerRendered) {
      this.el.replaceChildren()
      this.agentModelPickerRendered = true
    }

    render(
      h(AgentModelPicker, {
        key: this.agentModelPickerAgentId,
        id: this.el.id,
        options: parseOptions(this.el.dataset.options),
        initialProvider: normalizeText(this.el.dataset.provider),
        initialModel: normalizeText(this.el.dataset.model),
        providerInputId: this.el.dataset.providerInput || "agent-provider-hidden",
        modelInputId: this.el.dataset.modelInput || "agent-model-hidden",
        stateInputId: this.el.dataset.stateInput || "agent-provider-model-state",
      }),
      this.el
    )
  },
} as any
