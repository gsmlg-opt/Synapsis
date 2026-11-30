defmodule SynapsisAgent.Application do
  @moduledoc false
  use Application

  @impl true
  def start(_type, _args) do
    children = [
      {Registry, keys: :unique, name: Synapsis.Session.Registry},
      {Registry, keys: :unique, name: Synapsis.Session.SupervisorRegistry},
      {Registry, keys: :unique, name: Synapsis.Session.TaskSupervisorRegistry},
      {Registry, keys: :unique, name: Synapsis.Agent.Registry},
      Synapsis.Session.DynamicSupervisor,
      {Task.Supervisor, name: Synapsis.Session.TitleTaskSupervisor, max_children: 4},
      {Registry, keys: :unique, name: Synapsis.Voice.Registry},
      {DynamicSupervisor, strategy: :one_for_one, name: Synapsis.Voice.Supervisor},
      Synapsis.Agent.Supervisor,
      Synapsis.Voice.DeviceCallRestorer,
      Synapsis.Browser.Host
    ]

    opts = [strategy: :rest_for_one, name: SynapsisAgent.Supervisor]
    Supervisor.start_link(children ++ Synapsis.Agent.Diagnostics.children(), opts)
  end
end
