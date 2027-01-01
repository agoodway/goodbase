defmodule GoodBase.Instrumentation do
  @moduledoc """
  Business operations emit `[:goodbase, :operation, phase]` with `:start`
  (system_time) and either `:stop` or `:exception` (monotonic duration).
  Both measurements use native time units. Terminal events describe the
  callback, not a later commit or delivery. Subscribers run synchronously.

  Match `version: 1` and the operation's semantic `revision` before aggregating.
  Match start and terminal events by `operation_id`; a killed process can leave
  an unmatched start. Only server-generated request IDs are trusted for
  `correlation_id`. Never use these IDs as metric labels.

  Use constant dotted names, never customer input. A classifier sees the
  original return value locally. Only the outcome leaves this boundary.
  """
  alias GoodBase.Accounts.{Account, AccountUser, Scope, User}
  alias GoodBase.Release.Protocol

  @context {__MODULE__, :context}
  @dispatch {__MODULE__, :dispatch}
  @outcomes [:success, :accepted, :invalid, :rejected, :cancelled, :failed, :unknown]

  @doc """
  Every outcome a `:stop` event can carry, in a stable order. Classifiers must
  return one of them; anything else becomes `:unknown`. `:exception` events
  carry `:exception` instead, which subscribers add themselves.
  """
  @spec outcomes() :: [atom(), ...]
  def outcomes, do: @outcomes

  @doc "The enclosing invocation on this process, if any."
  @spec current_operation_id() :: String.t() | nil
  def current_operation_id, do: Process.get(@context)[:operation_id]

  @doc """
  Whether `operation_id` is the current operation on this process and is
  attributed to this membership.

  This is attribution, never authorization: `true` grants nothing. It compares
  the scope as the caller loaded it, without a query. The account must be active
  and the membership unlocked in that scope, but either may have changed since.
  The user may be unconfirmed; check `confirmed_at` yourself if it matters.

  Subscribers can call it while handling the operation's own events. Only the
  innermost operation counts, so a member who switches accounts in a nested
  operation matches the inner membership until that operation ends.

  An operation whose scope carries an impersonator, admin API key, service
  account, service credential or internal execution matches no membership. Nor
  does any operation nested in it, even one given a fresh member scope, until
  the privileged operation returns or fails. A `nil` scope matches nothing
  itself but does not block the operations nested in it.

  The context belongs to one process. Operations in a task or job start without
  the enclosing operation, and so without its block.
  """
  @spec current_scope_matches?(String.t(), Ecto.UUID.t(), Ecto.UUID.t(), Ecto.UUID.t()) ::
          boolean()
  def current_scope_matches?(operation_id, account_id, user_id, membership_id) do
    match?(
      %{operation_id: ^operation_id, identity: {^account_id, ^user_id, ^membership_id}},
      Process.get(@context)
    )
  end

  @doc "The bounded build label shared by operation events and their aggregates."
  @spec build_id() :: String.t()
  def build_id, do: label(Protocol.build_id()) || "unknown"

  @doc "Measure one invocation, optionally using `:classify` and a positive semantic `:revision`."
  @spec operation(Scope.t() | nil, String.t(), keyword(), (-> result)) :: result when result: var
  @spec operation(Scope.t() | nil, String.t(), (-> result)) :: result when result: var
  def operation(scope, name, opts \\ [], fun) do
    if Process.get(@dispatch) do
      fun.()
    else
      parent = Process.get(@context)
      metadata = metadata(scope, name, opts, parent)
      blocked? = parent[:blocked?] == true or privileged?(scope)

      # The identity and block stay here. All of `metadata` reaches subscribers.
      Process.put(@context, %{
        operation_id: metadata.operation_id,
        impersonating?: metadata.impersonating?,
        blocked?: blocked?,
        identity: if(not blocked?, do: identity(scope))
      })

      try do
        measure(metadata, opts, fun)
      after
        if parent, do: Process.put(@context, parent), else: Process.delete(@context)
      end
    end
  end

  defp privileged?(%Scope{
         impersonator: nil,
         admin_api_key: nil,
         service_account: nil,
         service_credential: nil,
         execution: nil
       }),
       do: false

  defp privileged?(nil), do: false
  defp privileged?(_), do: true

  defp identity(%Scope{
         account: %Account{id: account, status: :active},
         user: %User{id: user},
         account_user: %AccountUser{
           id: membership,
           account_id: account,
           user_id: user,
           locked_at: nil
         }
       })
       when is_binary(account) and is_binary(user) and is_binary(membership),
       do: {account, user, membership}

  defp identity(_), do: nil

  defp measure(metadata, opts, fun) do
    dispatch(fn -> emit(:start, %{system_time: System.system_time()}, metadata) end)
    start = System.monotonic_time()

    try do
      fun.()
    catch
      kind, reason ->
        stack = __STACKTRACE__
        timing = %{duration: System.monotonic_time() - start}

        dispatch(fn ->
          emit(:exception, timing, Map.merge(metadata, %{kind: kind, outcome: :exception}))
        end)

        :erlang.raise(kind, reason, stack)
    else
      result ->
        timing = %{duration: System.monotonic_time() - start}

        dispatch(fn ->
          outcome = classify(opts, result)
          emit(:stop, timing, Map.put(metadata, :outcome, outcome))
        end)

        result
    end
  end

  defp dispatch(fun) do
    Process.put(@dispatch, true)

    try do
      fun.()
    after
      Process.delete(@dispatch)
    end
  end

  defp emit(phase, measurements, metadata) do
    :telemetry.execute([:goodbase, :operation, phase], measurements, metadata)
  end

  defp classify(opts, result) do
    classifier = Keyword.get(opts, :classify, &default_outcome/1)

    case classifier.(result) do
      outcome when outcome in @outcomes -> outcome
      _ -> invalid_classifier()
    end
  catch
    _, _ -> invalid_classifier()
  end

  defp invalid_classifier do
    emit(:classifier_error, %{count: 1}, %{})
    :unknown
  end

  defp default_outcome(:ok), do: :success
  defp default_outcome({:ok, _}), do: :success
  defp default_outcome(_), do: :unknown

  defp metadata(scope, name, opts, parent) do
    revision = Keyword.get(opts, :revision, 1)

    %{
      version: 1,
      name: operation_name(name),
      revision: if(is_integer(revision) and revision in 1..2_147_483_647, do: revision, else: 1),
      operation_id: Ecto.UUID.generate(),
      parent_operation_id: parent[:operation_id],
      correlation_id: correlation_id(:logger.get_process_metadata()),
      build_id: build_id(),
      impersonating?: Scope.impersonating?(scope) or parent[:impersonating?] == true
    }
  end

  defp correlation_id(%{request_id: id, goodbase_correlation_id: id}), do: label(id)
  defp correlation_id(_), do: nil

  defguardp name_char(c) when c in ?a..?z or c in ?0..?9 or c == ?_

  @doc "Whether events carry this name as given. Any other name is recorded as `other`."
  @spec operation_name?(term()) :: boolean()
  def operation_name?(<<c, rest::binary>> = name) when byte_size(name) <= 80 and name_char(c),
    do: valid_tail?(rest)

  def operation_name?(_), do: false

  defp operation_name(name), do: if(operation_name?(name), do: name, else: "other")

  defp valid_tail?(<<>>), do: true
  defp valid_tail?(<<c, rest::binary>>) when name_char(c), do: valid_tail?(rest)
  defp valid_tail?(<<?., c, rest::binary>>) when name_char(c), do: valid_tail?(rest)
  defp valid_tail?(_), do: false

  defp label(value) when is_binary(value) and byte_size(value) in 1..128 do
    if valid_label?(value), do: value
  end

  defp label(_), do: nil

  defp valid_label?(<<>>), do: true

  defp valid_label?(<<c, rest::binary>>) when name_char(c) or c in ?A..?Z or c in ~c".:@+-",
    do: valid_label?(rest)

  defp valid_label?(_), do: false
end
