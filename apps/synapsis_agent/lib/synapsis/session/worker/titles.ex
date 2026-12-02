defmodule Synapsis.Session.Worker.Titles do
  @moduledoc false
  alias Synapsis.Session.Titles

  def start(
        %{
          title_task: nil,
          session: %{
            title_incarnation: incarnation,
            title_source: "provisional",
            title_auto_attempted: false
          }
        } = data,
        %{source_ref: source_ref, input: input}
      )
      when is_binary(incarnation) do
    id = data.session_id
    owner = self()
    token = make_ref()
    client = Application.get_env(:synapsis_provider, :title_client, Synapsis.Provider.TitleClient)

    case Task.Supervisor.async_nolink(Synapsis.Session.TitleTaskSupervisor, fn ->
           with {:ok, claimed} <- Titles.claim(id, source_ref, self(), incarnation) do
             send(owner, {:title_claimed, token, claimed})
             result = client.generate(input, claimed.generation.generation_id)
             Titles.finish(id, claimed, result)
           end
         end) do
      %Task{} = task ->
        %{
          data
          | session: %{data.session | title_auto_attempted: true},
            title_task: task,
            title_owner: token,
            title_claimed: nil,
            title_timer: Process.send_after(self(), {:title_timeout, task.ref}, 20_000)
        }
    end
  rescue
    RuntimeError ->
      reject(data, source_ref)
  catch
    :exit, _ -> reject(data, source_ref)
  end

  def start(data, _), do: data

  defp reject(data, source_ref) do
    id = data.session_id

    Task.Supervisor.start_child(Synapsis.Tool.TaskSupervisor, fn ->
      with {:ok, claimed} <- Titles.claim(id, source_ref, self(), data.session.title_incarnation),
           do: Titles.finish(id, claimed, {:error, :capacity})
    end)

    %{data | session: %{data.session | title_auto_attempted: true}}
  end

  def stop(data, reason \\ :cancelled) do
    if data.title_timer, do: Process.cancel_timer(data.title_timer)
    if data.title_task, do: Task.shutdown(data.title_task, :brutal_kill)

    id = data.session_id
    claimed = data.title_claimed

    Task.Supervisor.start_child(Synapsis.Tool.TaskSupervisor, fn ->
      if claimed do
        Titles.finish(id, claimed, {:error, reason})
      else
        Synapsis.Session.TitleStore.cancel_pending(
          id,
          if(reason == :timeout, do: "timeout", else: "interrupted")
        )
      end
    end)

    %{data | title_task: nil, title_timer: nil, title_claimed: nil, title_owner: nil}
  end

  def updated(data, %{session_id: id, title_revision: revision} = event) do
    incarnation = event[:title_incarnation] || event[:incarnation]

    cond do
      id != data.session_id or not is_binary(incarnation) or not is_integer(revision) ->
        data

      is_nil(data.session.title_incarnation) and is_binary(incarnation) ->
        owner = self()
        epoch = data.epoch

        Task.Supervisor.start_child(Synapsis.Tool.TaskSupervisor, fn ->
          with {:ok, projected} <- Titles.project(id, %{}),
               true <- projected[:title_incarnation] == incarnation do
            send(owner, {:title_cache_refresh, epoch, projected})
          end
        end)

        data

      incarnation == data.session.title_incarnation and
          revision > (data.session.title_revision || 0) ->
        data =
          if event.title_source == "manual" and match?(%Task{}, data.title_task),
            do: stop(data),
            else: data

        %{
          data
          | session:
              struct(
                data.session,
                Map.take(event, [:title, :title_source, :title_revision, :title_incarnation])
              )
        }

      true ->
        data
    end
  end
end
