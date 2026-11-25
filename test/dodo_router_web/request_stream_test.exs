defmodule DodoRouterWeb.RequestStreamTest do
  use ExUnit.Case, async: true

  alias DodoRouterWeb.RequestStream
  alias Phoenix.LiveView

  test "refreshing the newest requests keeps a surviving row in the DOM" do
    socket =
      %LiveView.Socket{private: %{lifecycle: %LiveView.Lifecycle{}}}
      |> LiveView.stream(:logs, [])

    rows = [%{id: "new"}, %{id: "focused", favorite: true}]
    result = RequestStream.refresh(socket, :logs, ["focused", "expired"], rows)
    patch = result.assigns.streams.logs

    # A stream reset detaches even surviving nodes and drops keyboard focus.
    refute patch.reset?
    assert patch.deletes == ["logs-expired"]
    assert Enum.any?(patch.inserts, &match?({"logs-focused", 1, %{favorite: true}, _, _}, &1))
  end
end
