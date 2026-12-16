# Explicitly opt in. This sends four metered requests with public prompts.
if System.get_env("DODO_XAI_LIVE") == "1" do
  defmodule DodoRouterWeb.XAIParityTest do
    use DodoRouterWeb.ConnCase, async: false

    alias DodoRouter.{
      AccountsFixtures,
      ProvidersFixtures,
      RoutersFixtures,
      Routers,
      Repo,
      Logs.RequestLog
    }

    for {tool, stream, prompt} <- [
          {"x_search", false,
           "Use x_user_search to find the SpaceX account and x_keyword_search to find its latest post. Cite the post in one short sentence."},
          {"web_search", true,
           "Search the web for NASA Artemis. Cite one nasa.gov source in one short sentence."}
        ] do
      @tag timeout: 150_000
      test "direct and routed #{tool} (stream=#{stream})", %{conn: conn} do
        tool = unquote(tool)
        stream = unquote(stream)
        key = System.fetch_env!("X_AI")
        user = AccountsFixtures.user_fixture()
        {router, token} = RoutersFixtures.router_fixture(user)
        provider = ProvidersFixtures.provider_key_fixture(user, %{provider_slug: "xai"})
        ProvidersFixtures.seed_secrets_cache(user.id, provider.key_ref, key)
        model = System.get_env("DODO_XAI_MODEL", "grok-4.20-0309-non-reasoning")

        {:ok, _} =
          Routers.create_routing_step(router, %{
            provider: "xai",
            model: model,
            provider_key_id: provider.id
          })

        request = %{
          "model" => model,
          "input" => unquote(prompt),
          "tool_choice" => "required",
          "tools" => [%{"type" => tool}],
          "store" => false,
          "stream" => stream,
          "max_output_tokens" => 512
        }

        direct =
          Req.post!("https://api.x.ai/v1/responses",
            auth: {:bearer, key},
            json: request,
            retry: false,
            redirect: false,
            receive_timeout: 60000,
            decode_body: false
          )

        assert direct.status == 200, "Direct request returned HTTP #{direct.status}"
        {original, _} = decode(direct.body, stream)
        report("direct", original)

        conn =
          conn
          |> put_req_header("authorization", "Bearer " <> token)
          |> put_req_header("content-type", "application/json")
          |> post("/r/#{router.slug}/v1/responses", Jason.encode!(request))

        {routed, events} = decode(response(conn, 200), stream)
        report("routed", routed)
        log = Repo.one!(RequestLog)
        stored = Jason.decode!(log.response_body)
        assert Map.drop(stored, ["dodo_stream_events", "dodo_stream_events_truncated"]) == routed
        if stream, do: assert(stored["dodo_stream_events"] == events)
        assert Jason.decode!(hd(log.attempted_steps)["outbound_body"]) == request

        for body <- [original, routed] do
          assert body["status"] == "completed"

          assert Enum.any?(body["output"], fn item ->
                   item["type"] == tool <> "_call" or
                     (tool == "x_search" and item["type"] == "custom_tool_call" and
                        String.starts_with?(item["name"], "x_"))
                 end)

          details = body["usage"]["server_side_tool_usage_details"]
          assert is_integer(details["x_users_fetched"]) and is_integer(details["x_posts_fetched"])

          assert Enum.any?(body["output"], fn item ->
                   Enum.any?(item["content"] || [], fn part ->
                     Enum.any?(part["annotations"] || [], &(&1["type"] == "url_citation"))
                   end)
                 end)

          assert is_integer(body["usage"]["total_tokens"])
        end

        assert log.total_tokens == routed["usage"]["total_tokens"]

        assert log.tools_invoked ==
                 for(
                   item <- routed["output"],
                   item["type"] in ["web_search_call", "x_search_call", "custom_tool_call"],
                   do: item["name"] || String.replace_suffix(item["type"], "_call", "")
                 )

        evidence = DodoRouter.Logs.XAIResponses.read(log)
        assert evidence.citations != []

        for field <- ~w(x_users_fetched x_posts_fetched) do
          assert evidence.counters[field] ==
                   routed["usage"]["server_side_tool_usage_details"][field]
        end
      end
    end

    defp decode(body, false), do: {Jason.decode!(body), []}

    defp decode(body, true) do
      events =
        for "data:" <> line <- String.split(body, "\n"),
            {:ok, event} <- [Jason.decode(line)],
            do: event

      assert Enum.count(events, &(&1["type"] == "response.completed")) == 1
      {Enum.find(events, &(&1["type"] == "response.completed"))["response"], events}
    end

    defp report(label, body) do
      annotations =
        for item <- body["output"],
            part <- item["content"] || [],
            a <- part["annotations"] || [],
            do: a["type"]

      IO.inspect({Enum.map(body["output"], & &1["type"]), annotations, body["usage"]},
        label: label
      )
    end
  end
end
