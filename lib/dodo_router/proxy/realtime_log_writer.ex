defmodule DodoRouter.Proxy.RealtimeLogWriter do
  @moduledoc "Writes a socket's completed turns and subsequent transcript updates in arrival order."
  use GenServer
  require Logger

  def start do
    GenServer.start(__MODULE__, self())
  end

  def submit(writer, write) do
    GenServer.cast(writer, {:write, write})

    # Like BackgroundTask, finish the write within the sandbox owner's lifetime in tests.
    if Application.get_env(:dodo_router, :env) == :test do
      GenServer.call(writer, :flush)
    end
  end

  @impl true
  def init(owner), do: {:ok, Process.monitor(owner)}

  @impl true
  def handle_call(:flush, _from, monitor), do: {:reply, :ok, monitor}

  @impl true
  def handle_cast({:write, write}, monitor) do
    try do
      write.()
    catch
      _kind, _reason -> Logger.warning("Could not write OpenAI Realtime turn log")
    end

    {:noreply, monitor}
  end

  # All writes sent by this socket precede the monitor notification, so its
  # final transcript can finish persisting after the WebSocket closes.
  @impl true
  def handle_info({:DOWN, monitor, :process, _owner, _reason}, monitor),
    do: {:stop, :normal, monitor}

  @impl true
  def code_change(_vsn, state, _extra), do: {:ok, state}
end
