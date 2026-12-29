defmodule SynapsisSamgita.PilotCredentials do
  @moduledoc "Only the execution host resolves the pilot publisher's credential."
  defdelegate github(), to: Synapsis.Samgita.SecretHub
end
