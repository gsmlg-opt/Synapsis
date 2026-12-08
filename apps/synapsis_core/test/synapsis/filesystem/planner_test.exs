defmodule Synapsis.Filesystem.PlannerTest do
  use ExUnit.Case, async: true

  alias Synapsis.Filesystem.Planner

  @fixture Path.expand(
             "../../../../synapsis_agent/test/fixtures/openclaw/488631c/edit-plans.json",
             __DIR__
           )

  test "edit and write preserve the existing tool results" do
    fixture = @fixture |> File.read!() |> Formata.JSON.decode!()

    for row <- fixture["cases"] do
      operation = if row["kind"] == "edit", do: "edit", else: "write_diff"
      assert {:ok, actual} = Planner.plan(operation, row["input"])
      assert actual == row["result"], row["id"]
    end
  end
end
