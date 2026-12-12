defmodule DodoRouter.Traces.Headers do
  @moduledoc "Local span context on proxy requests. Never store raw handshake headers."
  @keys ~w(x-dodo-span-id x-dodo-parent-span-id x-dodo-cause-id x-dodo-track)

  def encode(headers) do
    case for({key, value} <- headers, key in @keys, do: [key, value]) do
      [] -> nil
      pairs -> Jason.encode!(pairs)
    end
  end

  def read(raw) do
    case Jason.decode(raw || "") do
      {:ok, pairs} when is_list(pairs) ->
        for [key, value] <- pairs,
            key in @keys,
            is_binary(value),
            byte_size(value) in 1..255,
            into: %{},
            do: {key, value}

      _ ->
        %{}
    end
  end
end
