defmodule DodoRouterWeb.VoiceClipController do
  use DodoRouterWeb, :controller
  alias DodoRouter.Logs.VoiceClip

  def show(conn, %{"id" => id, "side" => side}) do
    respond(conn, VoiceClip.get(conn.assigns.current_scope, id, side))
  end

  def pipeline(conn, %{"id" => id, "run_id" => run_id}) do
    scope = conn.assigns.current_scope
    ids = Enum.map(DodoRouter.Routers.list_routers(scope.user), & &1.id)

    case DodoRouter.Pipelines.audio(scope, ids, id, run_id) do
      {:ok, wav} -> respond(conn, wav)
      _ -> respond(conn, nil)
    end
  end

  defp respond(conn, clip) do
    conn =
      conn
      |> put_resp_header("cache-control", "private, no-store")
      |> put_resp_header("cross-origin-resource-policy", "same-origin")

    case clip do
      nil ->
        send_resp(conn, 404, "")

      wav ->
        conn
        |> put_resp_header("content-type", "audio/wav")
        |> put_resp_header("accept-ranges", "bytes")
        |> serve(wav, get_req_header(conn, "range"))
    end
  end

  defp serve(conn, wav, []), do: send_resp(conn, 200, wav)

  defp serve(conn, wav, ranges) do
    size = byte_size(wav)

    with [range] <- ranges,
         [_, first, last] <- Regex.run(~r/\Abytes=(\d{0,12})-(\d{0,12})\z/, range),
         true <- first != "" or last != "",
         {start, stop} when start <= stop <- bounds(first, last, size) do
      conn
      |> put_resp_header("content-range", "bytes #{start}-#{stop}/#{size}")
      |> send_resp(206, binary_part(wav, start, stop - start + 1))
    else
      _ ->
        conn
        |> put_resp_header("content-range", "bytes */#{size}")
        |> send_resp(416, "")
    end
  end

  defp bounds("", suffix, size), do: {max(0, size - String.to_integer(suffix)), size - 1}
  defp bounds(first, "", size), do: {String.to_integer(first), size - 1}

  defp bounds(first, last, size),
    do: {String.to_integer(first), min(String.to_integer(last), size - 1)}
end
