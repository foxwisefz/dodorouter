defmodule DodoRouter.Pipelines.Sentence do
  @moduledoc "Identify a speakable opening while retaining its exact position in the writer output."

  def first(text) do
    Regex.scan(~r/[.!?。！？؟]+["'”’»)]*(?=\s|$)|[。！？؟]|\n/u, text, return: :index)
    |> Enum.find_value(fn [{at, size}] ->
      prefix = binary_part(text, 0, at + size)

      spoken =
        Regex.replace(~r/^\s*[a-zA-Z][a-zA-Z0-9_-]{0,39}:\s*/u, prefix, "") |> String.trim()

      if Regex.match?(~r/[\p{L}\p{N}]/u, spoken) and
           not Regex.match?(~r/\b(?:Mr|Mrs|Ms|Dr|Prof|Sr|Jr|St|e\.g|i\.e)\.$/iu, spoken),
         do: prefix
    end)
  end
end
