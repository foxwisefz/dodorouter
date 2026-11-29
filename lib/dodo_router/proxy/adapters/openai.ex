defmodule DodoRouter.Proxy.Adapters.OpenAI do
  @moduledoc """
  Adapter for OpenAI API.

  Supports GPT-4o, GPT-4.1, o1, o3, and other OpenAI models.
  """

  use DodoRouter.Proxy.Adapter.Registry,
    slug: "openai",
    display_name: "OpenAI",
    key_slugs: ["openai"],
    key_generation_url: "https://platform.openai.com/api-keys",
    endpoints: %{
      "openai" => "https://api.openai.com/v1"
    },
    color: "green",
    short_description: "GPT-4o, o1, o3 models"

  alias DodoRouter.Proxy.Adapters.OpenAICompatible

  @base_url "https://api.openai.com/v1"
  @opts [provider: "openai", reasoning_format: :openai]

  @impl true
  def call(request, step, api_key, client_headers \\ []) do
    OpenAICompatible.call(
      request,
      step,
      api_key,
      @base_url,
      [client_headers: client_headers] ++ @opts
    )
  end

  @impl true
  def stream(request, step, api_key, send_chunk, client_headers \\ []) do
    OpenAICompatible.stream(
      request,
      step,
      api_key,
      send_chunk,
      @base_url,
      [client_headers: client_headers] ++ @opts
    )
  end

  @doc false
  def request_headers(api_key, client_headers),
    do: OpenAICompatible.build_headers(api_key, client_headers: client_headers)

  @doc false
  def build_request_body(request, step),
    do: OpenAICompatible.build_request_body(request, step, @opts)
end
