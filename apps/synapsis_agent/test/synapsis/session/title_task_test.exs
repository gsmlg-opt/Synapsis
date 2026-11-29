defmodule Synapsis.Session.TitleTaskTest do
  use ExUnit.Case, async: false
  alias Synapsis.Session.{Store, Titles, TitleStore, Worker}
  alias Synapsis.Session.Worker.Titles, as: TitleTask

  defmodule ControlledClient do
    def generate(input, generation_id) do
      test = Application.fetch_env!(:synapsis_provider, :title_test_owner)
      send(test, {:title_http_started, self(), input, generation_id})

      receive do
        {:complete_title, title} -> {:ok, title}
      after
        5_000 -> {:error, :timeout}
      end
    end
  end

  setup do
    id = Ecto.UUID.generate()
    event_id = Ecto.UUID.generate()
    session = %Synapsis.Session{id: id, agent: "title-agent", title_source: "provisional"}
    :ok = Store.put_meta(id, Synapsis.Session.to_meta(session))
    :ok = Titles.initialize(id, nil)
    {:ok, projected} = Titles.project(Synapsis.Session.to_meta(session))
    session = Synapsis.Session.from_meta(projected)

    :ok =
      Store.commit_turn(id, 0, %{id: event_id, role: "user"}, Synapsis.Session.to_meta(session))

    previous = Application.get_env(:synapsis_provider, :title_client)
    Application.put_env(:synapsis_provider, :title_client, ControlledClient)
    Application.put_env(:synapsis_provider, :title_test_owner, self())

    on_exit(fn ->
      if previous,
        do: Application.put_env(:synapsis_provider, :title_client, previous),
        else: Application.delete_env(:synapsis_provider, :title_client)

      Application.delete_env(:synapsis_provider, :title_test_owner)
      Store.delete_session(id)
    end)

    %{
      id: id,
      data: %Worker{session_id: id, session: session},
      candidate: %{source_ref: %{event_id: event_id, turn_index: 0}, input: "Build title support"}
    }
  end

  test "title task leaves main runtime state available and broadcasts both topics", %{
    data: data,
    candidate: candidate,
    id: id
  } do
    Phoenix.PubSub.subscribe(Synapsis.PubSub, "session:#{id}")
    Phoenix.PubSub.subscribe(Synapsis.PubSub, "agent:title-agent:sessions")
    main = make_ref()
    data = TitleTask.start(%{data | runtime_run_id: main, runtime_active: true}, candidate)
    assert data.runtime_run_id == main
    assert data.runtime_active
    assert_receive {:title_http_started, http, "Build title support", _}
    assert_receive {:title_claimed, token, _}
    assert token == data.title_owner
    # Normal append while HTTP waits preserves the title generation.
    :ok =
      Store.commit_turn(
        id,
        1,
        %{id: Ecto.UUID.generate(), role: "user"},
        Synapsis.Session.to_meta(data.session)
      )

    send(http, {:complete_title, "Title support"})
    assert_receive {"session_title_updated", %{title: "Title support", title_source: "auto"}}
    assert_receive {"session_title_updated", %{title: "Title support"}}
    assert {:ok, {:ok, _}} = Task.yield(data.title_task, 5_000)

    assert {:ok, %{title: "Title support"}} =
             Titles.project(Synapsis.Session.to_meta(data.session))

    Process.cancel_timer(data.title_timer)
    settled = %{data | title_task: nil, title_timer: nil}
    assert TitleTask.start(settled, candidate).title_task == nil
  end

  test "manual result wins while request is pending and cancels owned task", %{
    data: data,
    candidate: candidate,
    id: id
  } do
    data = TitleTask.start(data, candidate)
    assert_receive {:title_http_started, http, _, _}
    assert_receive {:title_claimed, token, claimed}
    data = %{data | title_claimed: claimed}
    assert token == data.title_owner
    {:ok, manual} = Titles.manual(id, "Chosen manually")
    event = manual |> Map.put(:session_id, id) |> Map.put(:title_incarnation, manual.incarnation)
    data = TitleTask.updated(data, event)
    refute Process.alive?(http)
    assert data.title_task == nil
    assert data.session.title_source == "manual"
    assert {:error, :stale} = TitleStore.finish(id, claimed, {:ok, "Late result"})
    assert {:error, :ineligible} = Titles.claim(id, candidate.source_ref)
  end

  test "image-only, control commands and empty input do not consume the attempt", %{id: id} do
    assert :ineligible = Titles.select_input("")
    assert :ineligible = Titles.select_input(<<255>>)
    assert :ineligible = Titles.select_input(" /reset ")
    assert {:ok, "/home/gao/foo"} = Titles.select_input("/home/gao/foo")
    assert :ineligible = Titles.select_input("a" <> String.duplicate("\u0301", 5_000))
    assert {:ok, selected} = Titles.select_input(String.duplicate("👨‍👩‍👧‍👦", 2_500))
    assert String.valid?(selected)
    assert byte_size(selected) <= 8_192
    assert String.length(selected) <= 2_000
    assert {:ok, %{value: %{auto_attempted: false}}} = TitleStore.snapshot(id)
  end

  test "stop before title_claimed is handled fences a committed claim", %{
    data: data,
    candidate: candidate,
    id: id
  } do
    data = TitleTask.start(data, candidate)
    assert_receive {:title_http_started, http, _, _}
    # The claim notification remains in the mailbox. The Worker has no claim cached.
    assert data.title_claimed == nil
    assert %{title_task: nil} = TitleTask.stop(data)
    refute Process.alive?(http)
    TitleStore.cancel_pending(id, "interrupted")
    assert {:ok, %{value: %{generation: %{status: "failed"}}}} = TitleStore.snapshot(id)
  end

  test "delayed old task cannot claim a reused identity even when source ID was copied", %{
    data: data,
    candidate: candidate,
    id: id
  } do
    :ok = Store.delete_session(id)
    :ok = Store.put_meta(id, Synapsis.Session.to_meta(data.session))
    :ok = Titles.initialize(id, nil)

    :ok =
      Store.commit_turn(
        id,
        0,
        %{id: candidate.source_ref.event_id, role: "user"},
        Synapsis.Session.to_meta(data.session)
      )

    delayed = TitleTask.start(data, candidate)
    assert {:ok, {:error, :ineligible}} = Task.yield(delayed.title_task, 5_000)
    Process.cancel_timer(delayed.title_timer)
    refute_receive {:title_http_started, _, _, _}

    assert {:ok, %{value: %{auto_attempted: false, generation: %{status: "idle"}}}} =
             TitleStore.snapshot(id)
  end
end
