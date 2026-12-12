defmodule DodoRouter.Traces.Experiment do
  @moduledoc "Saved measurements and log references for one text fork. Never stores request bodies."
  use Ecto.Schema
  import Ecto.Query
  alias DodoRouter.{Accounts.Scope, Logs.RequestLog, Repo, Routers.Router, Traces.Fork}

  @primary_key {:id, :binary_id, autogenerate: true}
  schema "conversation_experiments" do
    field :user_id, :binary_id
    field :router_ids, {:array, :binary_id}
    field :session_id, :string
    field :mode, :string
    field :name, :string
    field :model, :string
    field :result, :map
    timestamps(type: :utc_datetime_usec, updated_at: false)
  end

  def run(%Scope{user: user} = scope, session, logs, target, allowed) do
    name = if is_nil(target[:name]), do: "", else: target[:name]
    mode = if is_nil(target[:mode]), do: "independent", else: target[:mode]

    cond do
      not is_binary(name) or byte_size(name) > 120 ->
        {:error, "Use a name up to 120 bytes."}

      mode not in ["independent", "stateful"] ->
        {:error, "Choose independent or stateful replay."}

      true ->
        with {:ok, result} <-
               Fork.run(scope, session, logs, Map.put(target, :mode, mode), allowed) do
          ids =
            Repo.all(
              from l in RequestLog,
                where: l.id in ^logs and l.router_id in ^allowed,
                select: l.router_id
            )

          row = %__MODULE__{
            user_id: user.id,
            session_id: session,
            router_ids: Enum.uniq(ids),
            name: if(String.trim(name) == "", do: target.model, else: String.trim(name)),
            mode: mode,
            model: target.model,
            result: result |> Jason.encode!() |> Jason.decode!()
          }

          if length(ids) == length(logs) do
            saved = Repo.insert!(row)
            {:ok, Map.put(result, :experiment_id, saved.id)}
          else
            {:error, "Source logs changed. Check replay logs before retrying."}
          end
        end
    end
  end

  defp visible(%Scope{user: user}, allowed) do
    owned =
      Repo.all(from r in Router, where: r.user_id == ^user.id and r.id in ^allowed, select: r.id)

    from e in __MODULE__,
      where:
        e.user_id == ^user.id and
          fragment("? <@ ?", e.router_ids, type(^owned, {:array, :binary_id})),
      order_by: [desc: e.inserted_at, desc: e.id]
  end

  def list(scope, allowed, limit, offset) do
    from(e in visible(scope, allowed),
      limit: ^limit,
      offset: ^offset,
      select: map(e, [:id, :session_id, :mode, :name, :model, :inserted_at])
    )
    |> Repo.all()
  end

  def recent_results(scope, allowed) do
    from(e in visible(scope, allowed),
      limit: 25,
      select: map(e, [:id, :session_id, :mode, :name, :model, :inserted_at, :result])
    )
    |> Repo.all()
  end

  def get(scope, allowed, id) do
    with {:ok, uuid} <- Ecto.UUID.cast(id),
         %__MODULE__{} = e <- Repo.get(visible(scope, allowed), uuid) do
      {:ok, Map.take(e, [:id, :session_id, :mode, :name, :model, :inserted_at, :result])}
    else
      _ -> {:error, "Experiment unavailable."}
    end
  end

  # Keep completions out of the experiment index, MCP summaries and initial page.
  def replies(%Scope{user: user}, %{"comparisons" => pairs}) do
    ids = for row <- pairs, field <- ["original_id", "replay_id"], id = row[field], do: id

    Repo.all(
      from l in RequestLog,
        join: r in Router,
        on: r.id == l.router_id,
        where:
          r.user_id == ^user.id and l.id in ^ids and
            fragment("octet_length(?) <= 262144", l.response_body),
        select: %{id: l.id, response_body: l.response_body}
    )
    |> Map.new(fn log ->
      text = DodoRouter.Logs.SessionInsights.response(log)
      {log.id, text && String.slice(text, 0, 500)}
    end)
  end

  def recent(%Scope{user: user}, query) do
    term = "%" <> String.replace(query, ["\\", "%", "_"], &("\\" <> &1)) <> "%"

    Repo.all(
      from l in RequestLog,
        join: r in Router,
        on: l.router_id == r.id,
        where:
          r.user_id == ^user.id and not is_nil(l.session_id) and is_nil(l.replayed_from_id) and
            l.call_type not in ["speech", "realtime"] and not is_nil(l.request_body) and
            (ilike(l.session_id, ^term) or ilike(l.session_name, ^term) or ilike(r.slug, ^term)),
        order_by: [desc: l.inserted_at],
        limit: 100,
        select: %{
          id: l.id,
          session: l.session_id,
          name: l.session_name,
          router: r.slug,
          model: l.final_model,
          at: l.inserted_at
        }
    )
  end

  def batch(scope, rows, selected, target, allowed)
      when is_list(selected) and length(selected) in 1..10 do
    matches = Enum.filter(rows, &(&1.id in selected))

    if length(matches) == length(selected) do
      runs =
        matches
        |> Enum.group_by(& &1.session, & &1.id)
        |> Enum.map(fn {session, logs} ->
          {session, run(scope, session, logs, target, allowed)}
        end)

      pairs =
        for {_, {:ok, run}} <- runs,
            c <- run.comparisons,
            c.replay_status in ["success", "fallback"] and
              c.original_status in ["success", "fallback"],
            is_integer(c.original_latency_ms) and is_integer(c.replay_latency_ms),
            do: c.replay_latency_ms - c.original_latency_ms

      {:ok,
       %{
         runs: runs,
         faster: Enum.count(pairs, &(&1 < 0)),
         slower: Enum.count(pairs, &(&1 > 0)),
         measured: length(pairs)
       }}
    else
      {:error, "Select distinct requests from these results."}
    end
  end

  def batch(_, _, _, _, _), do: {:error, "Choose 1 to 10 requests in total."}
end
