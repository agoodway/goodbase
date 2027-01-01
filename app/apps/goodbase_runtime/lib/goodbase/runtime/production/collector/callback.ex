defmodule GoodBase.Runtime.Production.Collector.Callback do
  @moduledoc """
  Only the executing root process can associate a Repo completion. The
  process-local frame contains opaque links and a one-callback identity
  check. No socket or raw label travels with the frame. Only a captured
  unit's event also holds its membership, until that callback finishes.
  """

  alias GoodBase.Accounts.{Account, AccountUser, Scope, User}
  alias GoodBase.Runtime.Production.Access.Lease
  alias GoodBase.Runtime.Production.{Collector, Fields}
  alias GoodBase.Runtime.Production.Collector.{Breaker, Operation}
  alias GoodBase.Runtime.Production.EventBuffer.Admission
  alias Phoenix.LiveView.Socket

  @max_age System.convert_time_unit(60, :second, :native)
  @key {__MODULE__, :frame}
  @exception {__MODULE__, :exception}
  # The two lowercase hex digits of every byte, as one 16-bit integer.
  @hex 0..255
       |> Enum.map(&:binary.decode_unsigned(:binary.encode_hex(<<&1>>, :lowercase)))
       |> List.to_tuple()
  @compile {:inline, hex: 1}

  @doc "Check that this live collector opted the tenant into exact exception links."
  @spec available?(map()) :: boolean()
  def available?(%{deployment: deployment, account_id: id}) do
    table = :ets.lookup_element(Collector, :bindings, 2)

    case Admission.settings(table, id) do
      {:ok, _, %{failure: true, deployment: ^deployment, watch: watch}} ->
        Lease.current?(watch, id)

      _ ->
        false
    end
  rescue
    ArgumentError -> false
  end

  @doc "Resolve a local exception span before or after its Runtime terminal callback."
  @spec failure_reference(reference()) :: {:ok, map(), map()} | :error
  def failure_reference(span) when is_reference(span) do
    with %{failure: {^span, event}, subscription: {{table, bindings}, _, generation, _}} = frame <-
           Process.get(@key) || Process.delete(@exception),
         true <- System.monotonic_time() - frame.started <= @max_age,
         ^generation <- :ets.lookup_element(table, :breaker, 2),
         %{} = handle <- Admission.lookup(bindings, frame.ref),
         true <- Lease.current?(handle.watch, handle.account_id) do
      identity = %{
        runtime_id: handle.runtime_id,
        epoch: handle.epoch,
        root_id: frame.root,
        trigger_event_id: event
      }

      {:ok, Map.take(handle, [:deployment, :account_id]), identity}
    else
      _ -> :error
    end
  rescue
    ArgumentError -> :error
  end

  @doc "Projects synchronously at the source and isolates failures from the application."
  @spec handle(
          [atom()],
          map(),
          map(),
          {{:ets.tid(), :ets.tid()}, reference(), (-> integer())}
        ) :: :ok
  def handle([:goodbase, :operation, _] = event, measurements, metadata, config) do
    # Most operations run outside their unit's event and must not touch the breaker.
    case {metadata, Process.get(@key)} do
      {%{name: name}, %{operation: %{name: name}}} ->
        measure(event, measurements, metadata, config)

      _ ->
        :ok
    end
  end

  def handle(event, measurements, metadata, config),
    do: measure(event, measurements, metadata, config)

  # A tracked event returns its frame so the elapsed time lands in the same
  # Process.put. The terminal records the root's total in the window it entered.
  defp measure(event, measurements, metadata, {{table, _} = tables, ref, clock}) do
    start = clock.()
    {generation, mode, bucket} = Breaker.enter(table, start)
    sub = {tables, ref, generation, mode}

    case dispatch(event, measurements, metadata, sub) do
      {:frame, frame} ->
        Process.put(@key, %{frame | runtime_ns: frame.runtime_ns + clock.() - start})

      {:terminal, frame} ->
        Breaker.record(bucket, frame.runtime_ns + clock.() - start)

      _ ->
        :ok
    end

    :ok
  catch
    _, _ ->
      Process.delete(@key)
      :ok
  end

  defp dispatch([:phoenix, source, :handle_event, :start], _, metadata, sub) do
    Process.delete(@exception)
    discard(Process.delete(@key), sub)

    with {:ok, account, identity} <- authenticate(source, metadata),
         {_, user, member, _, _, _, _, _} = identity,
         true <- Fields.uuid?(user) and Fields.uuid?(member) do
      start(account, identity, sub, 3)
    end
  end

  defp dispatch([:phoenix, source, :handle_event, phase], measurements, metadata, sub)
       when phase in [:stop, :exception] do
    case current(Process.delete(@key), sub) do
      {:ok, frame, handle} ->
        finish({frame, handle}, source, phase, measurements, metadata)
        {:terminal, frame}

      {:error, :evicted} ->
        lose_context(source, metadata, sub, 3)

      _ ->
        :ignore
    end
  end

  defp dispatch(
         [:goodbase, :repo, :query],
         measurements,
         %{type: :ecto_sql_query, repo: GoodBase.Repo} = metadata,
         sub
       ) do
    with {:ok, frame, handle} <- current(Process.get(@key), sub) do
      stage(frame, handle, {:query, measurements, metadata})
      {:frame, frame}
    end
  end

  # The frame keeps its sequence: an operation is evidence, not a history event.
  defp dispatch([:goodbase, :operation, phase], measurements, metadata, sub) do
    frame = Process.get(@key)

    with {:ok, _, handle} <- current(frame, sub) do
      operation =
        if current_lease?(handle) do
          Operation.observe(frame.operation, phase, measurements, metadata)
        end

      {:frame, %{frame | operation: operation}}
    end
  end

  defp dispatch(_, _, _, _), do: :ignore

  # The writer can evict an idle account between the lookup and its first use.
  # Such a handle refuses everything, so bind the account again.
  defp start(_, _, _, 0), do: :ignore

  defp start(account, identity, {{_, bindings}, _, _, mode} = sub, attempts) do
    with {:ok, handle} <- Admission.fetch(bindings, account),
         :ok <- select_root(mode, handle),
         {:ok, frame} <- open(handle, identity, sub) do
      {:frame, frame}
    else
      {:error, :evicted} -> start(account, identity, sub, attempts - 1)
      _ -> :ignore
    end
  end

  defp open(%{ref: ref} = handle, identity, sub) do
    <<root::binary-size(16), span::binary-size(16), emitter::binary-size(16),
      failure::binary-size(16)>> = identifiers(ref)

    root = id(:root, root)
    action = action(identity)

    frame = %{
      subscription: sub,
      ref: ref,
      root: root,
      span: id(:span, span),
      emitter: id(:emitter, emitter),
      proof: proof(root, identity),
      failure: if(handle.failure, do: {elem(identity, 0), id(:failure, failure)}),
      operation: arm(handle, action, identity),
      seq: 1,
      started: System.monotonic_time(),
      runtime_ns: 0
    }

    with :ok <- stage(frame, handle, {action, :start, nil, nil}), do: {:ok, frame}
  end

  defp arm(handle, {_, module, event}, {_, user, member, _, _, _, _, _}) do
    with {_, _} = operation <- Admission.captured(handle, {module, event}),
         true <- current_lease?(handle) do
      Operation.arm(operation, {handle.account_id, user, member})
    else
      _ -> nil
    end
  end

  defp current_lease?(handle), do: Lease.current?(handle.watch, handle.account_id)

  defp select_root(:open, handle), do: reject(handle, :overload)

  defp select_root(:probe, handle),
    do: if(Admission.probe?(handle), do: :ok, else: reject(handle, :sampling))

  defp select_root(:closed, _), do: :ok

  defp reject(handle, reason) do
    with :ok <- Admission.charge(handle, reason), do: :ignore
  end

  defp stage(frame, handle, input, operation \\ nil) do
    {{table, _}, _, generation, mode} = frame.subscription
    producer = {:collector, frame, handle.anchor_us, input}
    active? = fn -> :ets.lookup_element(table, :breaker, 2, nil) == generation end
    Admission.admit(handle, frame.root, producer, {mode, active?}, operation)
  end

  defp finish({frame, handle}, source, phase, measurements, metadata) do
    with {:ok, account, identity} <- authenticate(source, metadata),
         true <- account == handle.account_id and frame.proof == proof(frame.root, identity),
         %{duration: duration} when is_integer(duration) and duration >= 0 <- measurements do
      handler_us = :erlang.convert_time_unit(duration, :native, :microsecond)
      id = if phase == :exception and not is_nil(frame.failure), do: elem(frame.failure, 1)
      input = {action(identity), phase, handler_us, id}

      operation =
        if frame.operation && current_lease?(handle),
          do: Operation.supplement(frame.operation, handler_us)

      result = stage(frame, handle, input, operation)

      if result == :ok and not is_nil(id) do
        Process.put(@exception, Map.take(frame, [:subscription, :ref, :root, :started, :failure]))
      end
    else
      _ -> Admission.charge(handle, :context_lost)
    end
  end

  # A callback that outlived its account's idle binding still lost its evidence.
  defp lose_context(_, _, _, 0), do: :ignore

  defp lose_context(source, metadata, {{_, bindings}, _, _, _} = sub, attempts) do
    with {:ok, account, _} <- authenticate(source, metadata),
         {:ok, handle} <- Admission.fetch(bindings, account),
         {:error, :evicted} <- Admission.charge(handle, :context_lost) do
      lose_context(source, metadata, sub, attempts - 1)
    else
      _ -> :ignore
    end
  end

  # When its binding is gone the frame stays, so that the terminal, which names
  # the account, can report the loss.
  defp current(
         %{subscription: {{_, bindings} = tables, ref, previous, _}} = frame,
         {tables, ref, generation, mode} = sub
       ) do
    case Admission.lookup(bindings, frame.ref) do
      nil ->
        {:error, :evicted}

      handle ->
        cond do
          previous != generation or mode == :open ->
            Process.delete(@key)
            reject(handle, :overload)

          System.monotonic_time() - frame.started > @max_age ->
            Process.delete(@key)
            Admission.charge(handle, :context_lost)

          true ->
            {:ok, %{frame | seq: frame.seq + 1, subscription: sub}, handle}
        end
    end
  end

  defp current(nil, _), do: :ignore

  defp current(_, _) do
    Process.delete(@key)
    :ignore
  end

  defp discard(nil, _), do: :ok

  defp discard(previous, sub) do
    with {:ok, _, handle} <- current(previous, sub), do: Admission.charge(handle, :context_lost)
  end

  defp authenticate(
         source,
         %{
           telemetry_span_context: span,
           event: event,
           socket: %Socket{
             root_pid: root,
             parent_pid: nil,
             transport_pid: transport,
             view: view,
             assigns: assigns
           }
         } = metadata
       )
       when root == self() and is_pid(transport) and is_reference(span) and is_atom(view) and
              not is_nil(view) and byte_size(event) in 1..96 do
    with {:ok, account, user, member} <- membership(assigns),
         target when not is_nil(target) <- target(source, view, metadata) do
      {:ok, account, {span, user, member, transport, source, view, target, event}}
    end
  end

  defp authenticate(_, _), do: :ignore

  defp membership(
         %{
           current_account: %Account{id: account, status: :active},
           current_scope: %Scope{
             account: %Account{id: account, status: :active},
             user: %User{id: user, confirmed_at: %NaiveDateTime{}},
             account_user: %AccountUser{
               id: member,
               account_id: account,
               user_id: user,
               locked_at: nil
             },
             impersonator: nil,
             admin_api_key: nil,
             service_account: nil,
             service_credential: nil,
             execution: nil
           }
         } = assigns
       )
       when byte_size(user) == 36 and byte_size(member) == 36 do
    if consistent?(assigns, user, member, account),
      do: {:ok, account, user, member},
      else: :ignore
  end

  defp membership(_), do: :ignore

  defp consistent?(assigns, user, member, account) do
    (not Map.has_key?(assigns, :current_user) or match?(%User{id: ^user}, assigns.current_user)) and
      (not Map.has_key?(assigns, :current_account_user) or
         match?(
           %AccountUser{id: ^member, user_id: ^user, account_id: ^account, locked_at: nil},
           assigns.current_account_user
         ))
  end

  defp target(:live_view, view, _), do: view

  defp target(:live_component, _, %{component: component})
       when is_atom(component) and not is_nil(component),
       do: component

  defp target(_, _, _), do: nil

  # Matching here instead of calling String.replace_prefix/3 keeps another module's
  # code out of a start or stop that runs with cold caches. finish/5 calls :erlang
  # directly for the same reason.
  defp action({_, _, _, _, source, _, target, event}) do
    case Atom.to_string(target) do
      "Elixir." <> name -> {source, name, event}
      name -> {source, name, event}
    end
  end

  # Amortize the random draw across callbacks in one LiveView. Each handle
  # consumes 128 fresh bits. Never reuse a batch after a binding change.
  # The batch stays raw, so a refill does not pay to encode later callbacks' IDs.
  # The tag keeps a hex batch left by an older version of this module from being
  # read as raw bytes, which would halve the random bits in each handle.
  defp identifiers(ref) do
    key = {__MODULE__, :identifiers}

    batch =
      case Process.delete(key) do
        {:raw, ^ref, bytes} -> bytes
        _ -> :crypto.strong_rand_bytes(512)
      end

    <<ids::binary-size(64), rest::binary>> = batch
    if rest != "", do: Process.put(key, {:raw, ref, rest})
    ids
  end

  # A literal prefix lets each ID be built in one fixed-size allocation.
  for {kind, prefix} <- [root: "root_", span: "sp_", emitter: "em_", failure: "ev_"] do
    defp id(unquote(kind), <<a, b, c, d, e, f, g, h, i, j, k, l, m, n, o, p>>) do
      <<unquote(prefix), hex(a)::16, hex(b)::16, hex(c)::16, hex(d)::16, hex(e)::16, hex(f)::16,
        hex(g)::16, hex(h)::16, hex(i)::16, hex(j)::16, hex(k)::16, hex(l)::16, hex(m)::16,
        hex(n)::16, hex(o)::16, hex(p)::16>>
    end
  end

  defp hex(byte), do: elem(@hex, byte)

  defp proof(root, identity), do: :crypto.hash(:sha256, [root, :erlang.term_to_binary(identity)])
end
