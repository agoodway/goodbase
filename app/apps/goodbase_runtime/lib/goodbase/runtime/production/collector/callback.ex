defmodule GoodBase.Runtime.Production.Collector.Callback do
  @moduledoc """
  Only the executing root process can associate a Repo completion. The
  process-local frame contains opaque links and a one-callback identity
  check. No socket, raw label or membership travels with the frame.
  """

  alias GoodBase.Accounts.{Account, AccountUser, Scope, User}
  alias GoodBase.Runtime.Observation.Emitter.Context
  alias GoodBase.Runtime.Observation.Repo
  alias GoodBase.Runtime.Production.{Collector, EventBuffer, Fields}
  alias GoodBase.Runtime.Production.Collector.Breaker
  alias GoodBase.Runtime.Production.EventBuffer.Admission
  alias Phoenix.LiveView.Socket

  @max_age System.convert_time_unit(60, :second, :native)
  @key {__MODULE__, :frame}
  @exception {__MODULE__, :exception}

  @doc "Check that this live collector opted the tenant into exact exception links."
  @spec available?(map()) :: boolean()
  def available?(%{deployment: deployment, account_id: id}) do
    with [{_, ref, _}] <- :ets.lookup(Collector, id),
         [{_, %{failure_lease: pid}, %{deployment: ^deployment}}] when is_pid(pid) <-
           :ets.lookup(Collector, ref) do
      Process.alive?(pid)
    else
      _ -> false
    end
  rescue
    ArgumentError -> false
  end

  @doc "Resolve a local exception span before or after its Runtime terminal callback."
  @spec failure_reference(reference()) :: {:ok, map(), map()} | :error
  def failure_reference(span) when is_reference(span) do
    with %{failure: {^span, event}, subscription: {table, _, generation, _}} = frame <-
           Process.get(@key) || Process.delete(@exception),
         true <- System.monotonic_time() - frame.started <= @max_age,
         ^generation <- :ets.lookup_element(table, :breaker, 2),
         [{_, %{failure_lease: lease}, context}] <- :ets.lookup(table, frame.ref),
         true <- Process.alive?(lease) do
      identity = %{
        runtime_id: context.runtime_id,
        epoch: context.epoch,
        root_id: frame.root,
        trigger_event_id: event
      }

      {:ok, Map.take(context, [:deployment, :account_id]), identity}
    else
      _ -> :error
    end
  rescue
    ArgumentError -> :error
  end

  @doc "Projects synchronously at the source and isolates failures from the application."
  @spec handle([atom()], map(), map(), {:ets.tid(), reference(), (-> integer())}) :: :ok
  def handle(event, measurements, metadata, {table, ref, clock}) do
    start = clock.()
    {generation, mode, bucket} = Breaker.enter(table, start)
    sub = {table, ref, generation, mode}

    if dispatch(event, measurements, metadata, sub) == :measured do
      Breaker.sample(bucket, clock.() - start)
    end

    :ok
  catch
    _, _ ->
      Process.delete(@key)
      :ok
  end

  defp dispatch([:phoenix, source, :handle_event, :start], _, metadata, {table, _, _, mode} = sub) do
    Process.delete(@exception)
    discard(Process.delete(@key), sub)

    with {:ok, account, identity, attrs} <- authenticate(source, metadata),
         [{_, ref, probe}] <- :ets.lookup(table, account),
         [{_, binding, context}] <- :ets.lookup(table, ref),
         root = Context.id("root_"),
         context = Map.put(context, :root_id, root),
         :ok <- select_root(mode, probe, binding, context) do
      frame = %{
        subscription: sub,
        ref: ref,
        root: root,
        span: Context.id("sp_"),
        emitter: Context.id("em_"),
        proof: proof(root, identity),
        failure:
          if(binding.failure_lease, do: {metadata.telemetry_span_context, Context.id("ev_")}),
        seq: 1,
        started: System.monotonic_time()
      }

      result =
        stage(sub, binding, context, fn ->
          live(frame, binding, source, "start", attrs)
        end)

      if result == :ok, do: Process.put(@key, frame)
      :measured
    end
  end

  defp dispatch([:phoenix, source, :handle_event, phase], measurements, metadata, sub)
       when phase in [:stop, :exception] do
    with {:ok, frame, binding, context} <- current(Process.delete(@key), sub) do
      finish({frame, binding, context}, source, phase, measurements, metadata)
      :measured
    end
  end

  defp dispatch(
         [:goodbase, :repo, :query],
         measurements,
         %{type: :ecto_sql_query, repo: GoodBase.Repo} = metadata,
         sub
       ) do
    with {:ok, frame, binding, context} <- current(Process.get(@key), sub) do
      Process.put(@key, frame)
      stage(sub, binding, context, fn -> query(frame, binding, measurements, metadata) end)
      :measured
    end
  end

  defp dispatch(_, _, _, _), do: :ignore

  defp select_root(:open, _, binding, context), do: reject(binding, context, :overload)

  defp select_root(:probe, counter, binding, context) do
    if rem(:atomics.add_get(counter, 1, 1), 2) == 1,
      do: :ok,
      else: reject(binding, context, :sampling)
  end

  defp select_root(:closed, _, _, _), do: :ok

  defp reject(binding, context, reason) do
    Admission.record_loss(binding.token, context, reason)
    :ignore
  end

  defp stage({table, _, generation, mode}, binding, context, producer) do
    active? = fn -> :ets.lookup_element(table, :breaker, 2, nil) == generation end
    Admission.stage(binding.token, context, producer, {mode, active?})
  end

  defp finish({frame, binding, context}, source, phase, measurements, metadata) do
    with {:ok, account, identity, attrs} <- authenticate(source, metadata),
         true <- account == context.account_id and frame.proof == proof(frame.root, identity),
         %{duration: duration} when is_integer(duration) and duration >= 0 <- measurements do
      result =
        stage(frame.subscription, binding, context, fn ->
          live(frame, binding, source, Atom.to_string(phase), attrs)
          |> Map.put("duration_us", System.convert_time_unit(duration, :native, :microsecond))
        end)

      if result == :ok and phase == :exception and not is_nil(frame.failure) do
        Process.put(@exception, Map.take(frame, [:subscription, :ref, :root, :started, :failure]))
      end
    else
      _ -> EventBuffer.record_loss(binding, context, :context_lost)
    end
  end

  defp current(
         %{subscription: {table, ref, previous, _}} = frame,
         {table, ref, generation, mode} = sub
       ) do
    case :ets.lookup(table, frame.ref) do
      [{_, binding, context}] ->
        context = Map.put(context, :root_id, frame.root)

        cond do
          previous != generation or mode == :open ->
            Process.delete(@key)
            reject(binding, context, :overload)

          System.monotonic_time() - frame.started > @max_age ->
            Process.delete(@key)
            EventBuffer.record_loss(binding, context, :context_lost)

          true ->
            {:ok, %{frame | seq: frame.seq + 1, subscription: sub}, binding, context}
        end

      [] ->
        Process.delete(@key)
    end
  end

  defp current(_, _), do: :ignore

  defp discard(nil, _), do: :ok

  defp discard(previous, sub) do
    with {:ok, _, binding, context} <- current(previous, sub) do
      EventBuffer.record_loss(binding, context, :context_lost)
    end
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
         {key, target} <- target(source, view, metadata) do
      name = String.replace_prefix(Atom.to_string(target), "Elixir.", "")
      identity = {span, user, member, transport, source, view, target, event}
      {:ok, account, identity, %{key => name, "connected" => true, "event" => event}}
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
       ) do
    if Fields.uuid?(user) and Fields.uuid?(member) and consistent?(assigns, user, member, account),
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

  defp target(:live_view, view, _), do: {"view", view}

  defp target(:live_component, _, %{component: component})
       when is_atom(component) and not is_nil(component),
       do: {"component", component}

  defp target(_, _, _), do: :ignore

  defp proof(root, identity), do: :crypto.hash(:sha256, [root, :erlang.term_to_binary(identity)])

  defp live(frame, binding, source, phase, attrs) do
    kind = if source == :live_view, do: "lv.event", else: "lv.component_event"

    id =
      if phase == "exception" and not is_nil(frame.failure),
        do: elem(frame.failure, 1),
        else: Context.id("ev_")

    Map.merge(base(frame, binding, id), %{
      "kind" => kind,
      "phase" => phase,
      "attrs" => attrs,
      "evidence" => "root",
      "span_id" => frame.span
    })
  end

  defp query(frame, binding, measurements, metadata) do
    {:ok, attrs, duration, flags, :disabled} = Repo.project(measurements, metadata, :disabled)

    event =
      Map.merge(base(frame, binding, Context.id("ev_")), %{
        "kind" => "db.query",
        "phase" => "point",
        "attrs" => Map.delete(attrs, "repo"),
        "evidence" => "scoped",
        "parent_span_id" => frame.span,
        "span_id" => Context.id("sp_"),
        "flags" => flags
      })

    if duration, do: Map.put(event, "duration_us", duration), else: event
  end

  defp base(frame, binding, id) do
    elapsed = Context.now(%{ingress: binding})

    %{
      "event_id" => id,
      "root_id" => frame.root,
      "emitter_id" => frame.emitter,
      "emitter_seq" => Integer.to_string(frame.seq),
      "mono_us" => elapsed,
      "at" => binding.anchor_utc |> DateTime.add(elapsed, :microsecond) |> DateTime.to_iso8601()
    }
  end
end
