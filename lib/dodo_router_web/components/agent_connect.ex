defmodule DodoRouterWeb.AgentConnect do
  use DodoRouterWeb, :html

  attr :base, :string, required: true

  def command(assigns) do
    assigns =
      assign(assigns, :command, "claude mcp add --transport http dodorouter #{assigns.base}/mcp")

    ~H"""
    <div class="mt-4 flex items-center gap-3 rounded-lg bg-base-200/70 px-3 py-2">
      <code class="flex-1 overflow-x-auto whitespace-nowrap font-mono text-xs">{@command}</code>
      <button
        type="button"
        class="btn btn-sm btn-ghost"
        id="copy-mcp-command"
        phx-hook="CopyButton"
        data-copy={@command}
      >
        Copy command
      </button>
    </div>
    <p class="mt-3 text-sm">
      In Claude Code, open <code>/mcp</code>
      to authorize DodoRouter. Ask it to list your routers to verify the connection.
    </p>
    <details class="mt-2 text-sm">
      <summary class="cursor-pointer text-primary">Other MCP clients</summary>
      <p class="mt-2">
        Choose a remote server with Streamable HTTP and OAuth. Enter <code>{@base}/mcp</code>
        and approve access in your browser.
      </p>
    </details>
    """
  end
end
