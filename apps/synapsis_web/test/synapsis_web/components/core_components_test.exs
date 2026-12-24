defmodule SynapsisWeb.CoreComponentsTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  test "permission requests show the shield alert alongside the tool name" do
    html =
      render_component(&SynapsisWeb.CoreComponents.permission_card/1,
        tool: "file_write",
        tool_use_id: "pending-tool"
      )

    assert html =~ ~s(data-icon="ui:shield-alert")
    assert html =~ "file_write"
    refute html =~ "data-icon-missing"
  end
end
