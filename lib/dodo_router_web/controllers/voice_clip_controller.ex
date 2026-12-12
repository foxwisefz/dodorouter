defmodule DodoRouterWeb.VoiceClipController do
  use DodoRouterWeb, :controller
  alias DodoRouter.Logs.VoiceClip

  def show(conn, %{"id" => id, "side" => side}) do
    conn =
      conn
      |> put_resp_header("cache-control", "private, no-store")
      |> put_resp_header("cross-origin-resource-policy", "same-origin")

    case VoiceClip.get(conn.assigns.current_scope, id, side) do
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
