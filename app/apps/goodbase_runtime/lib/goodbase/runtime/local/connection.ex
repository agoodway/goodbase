defmodule GoodBase.Runtime.Local.Connection do
  @moduledoc """
  A single passive exchange. The connection owns the socket and can cancel
  dispatch independently of the facade's own deadline and admission control.
  """

  alias GoodBase.Runtime.Contract.Envelope
  alias GoodBase.Runtime.Contract.Fields
  alias GoodBase.Runtime.Contract.Frame
  alias GoodBase.Runtime.Contract.Request

  @io_ms 250

  @doc "Transfer the accepted socket to a linked, single-use connection."
  @spec start_link(:socket.socket(), map(), function()) :: pid()
  def start_link(socket, identity, dispatch) do
    deadline = now() + @io_ms

    pid =
      spawn_link(fn ->
        receive do
          :serve -> serve(socket, identity, dispatch, deadline)
        end
      end)

    case :socket.setopt(socket, :otp, :controlling_process, pid) do
      :ok ->
        send(pid, :serve)

      _ ->
        Process.exit(pid, :kill)
        :socket.close(socket)
    end

    pid
  end

  @doc "Only an immediately available, valid frame can be answered without a slot."
  @spec reject(:socket.socket(), map()) :: :ok
  def reject(socket, identity) do
    with {:ok, request} <- read(socket, :immediate),
         {:ok, _} <- Request.validate(request, identity) do
      send_error(socket, identity, request, :busy, now(), 0)
    end

    :ok
  after
    :socket.close(socket)
  end

  defp serve(socket, identity, dispatch, deadline) do
    with {:ok, request} <- read(socket, deadline),
         {:select, _} <- :socket.recv(socket, 1, :nowait) do
      route(socket, identity, request, dispatch)
    end
  after
    :socket.close(socket)
  end

  defp read(socket, deadline) do
    with {:ok, header} <- :socket.recv(socket, 4, remaining(deadline)),
         {:ok, size} <- Frame.body_length(:request, header),
         {:ok, body} when byte_size(body) == size <-
           :socket.recv(socket, size, remaining(deadline)),
         true <- deadline == :immediate or now() <= deadline do
      Frame.decode_body(:request, body)
    end
  end

  defp route(socket, identity, request, dispatch) do
    start = now()

    cond do
      not Fields.id?(:worktree, request["worktree_id"]) or
          not Fields.id?(:runtime, request["runtime_id"]) ->
        send_error(socket, identity, request, :invalid_request, start)

      request["worktree_id"] != identity.worktree_id ->
        send_error(socket, identity, request, :identity_mismatch, start)

      request["runtime_id"] != identity.runtime_id ->
        send_error(socket, identity, request, :stale_instance, start)

      true ->
        run(socket, identity, request, dispatch, start)
    end
  end

  defp run(socket, identity, request, dispatch, start) do
    deadline =
      case request["budget_ms"] do
        ms when ms in 1..1000 -> start + ms
        _ -> start + 1000
      end

    caller = self()
    worker = spawn_link(fn -> send(caller, {self(), response(dispatch, request, identity)}) end)

    receive do
      {:"$socket", ^socket, _, _} ->
        cancel(worker)

      {^worker, result} ->
        if now() < deadline do
          write(socket, identity, request, result, start)
        else
          send_error(socket, identity, request, :timeout, start)
        end
    after
      remaining(deadline) ->
        cancel(worker)
        send_error(socket, identity, request, :timeout, start)
    end
  end

  defp cancel(worker) do
    monitor = Process.monitor(worker)
    Process.unlink(worker)
    Process.exit(worker, :kill)

    receive do
      {:DOWN, ^monitor, :process, ^worker, _} -> :ok
    end
  end

  defp response(dispatch, request, identity) do
    operation = request["operation"]

    case dispatch.(request) do
      {:ok,
       %{"ok" => true, "operation" => ^operation, "runtime_id" => runtime, "worktree_id" => tree} =
           envelope}
      when runtime == identity.runtime_id and tree == identity.worktree_id ->
        Frame.encode(:response, envelope)

      {:error, %{"ok" => false, "data" => nil} = envelope} ->
        Frame.encode(:response, envelope)

      _ ->
        {:error, :invalid_projection}
    end
  catch
    _, _ -> {:error, :internal}
  end

  defp write(socket, _, _, {:ok, frame}, _), do: :socket.send(socket, frame, @io_ms)

  defp write(socket, identity, request, {:error, reason}, start),
    do: send_error(socket, identity, request, reason, start)

  defp send_error(socket, identity, request, reason, start, timeout \\ @io_ms) do
    meta =
      Map.merge(identity, %{
        captured_at: DateTime.utc_now(:millisecond) |> DateTime.to_iso8601(),
        duration_ms: now() - start
      })

    with {:error, envelope} when is_map(envelope) <-
           Envelope.failure(request["operation"], meta, reason),
         {:ok, frame} <- Frame.encode(:response, envelope) do
      :socket.send(socket, frame, timeout)
    end
  end

  defp now, do: System.monotonic_time(:millisecond)
  defp remaining(:immediate), do: 0
  defp remaining(deadline), do: max(deadline - now(), 0)
end
