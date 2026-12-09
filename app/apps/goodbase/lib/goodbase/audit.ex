defmodule GoodBase.Audit do
  @moduledoc """
  Audit log, sent to [GoodAudit](https://goodaudit.dev) through `GoodauditEx`.

  `log/4` records who did what to which resource. It does not call GoodAudit
  itself: it enqueues `GoodBase.Audit.DeliverJob`, which sends the entry and
  retries until GoodAudit takes it. Call it inside the transaction of the change
  it records, so an entry goes out only when the change commits.

      Audit.log(scope, "invoice.voided", {"invoice", invoice.id},
        metadata: %{"number" => invoice.number}
      )

  The scope's user is the actor (`actor_id`) and its account, when loaded, the
  GoodAudit tenant (`external_tenant_id`). While the scope impersonates
  (`GoodBase.Accounts.Impersonation`), the actor is the person impersonating,
  and the entry's metadata gains `"impersonation"`: its `"id"`, `"kind"` and the
  `"target_user_id"` the change was made as. The client IP and user agent of the
  current request come from `put_request_info/1`, which the web layer calls for
  every request and connected LiveView.

  Audit logging is off until `:api_key` and `:base_url` are set (in production,
  `GOODAUDIT_API_KEY` and `GOODAUDIT_URL`); `log/4` then does nothing.

      config :goodbase, GoodBase.Audit,
        api_key: "sk_...",
        base_url: "https://goodaudit.example.com",
        req_options: []
  """

  alias GoodBase.Accounts.{Account, AccountUser, Scope, User}
  alias GoodBase.Audit.DeliverJob

  @request_key {__MODULE__, :request}
  @max_user_agent 512

  @type resource :: {String.t(), term()}
  @type actor :: Scope.t() | AccountUser.t()

  @doc """
  Records `action` on `resource`, a `{type, id}` pair, by `actor`.

  `actor` is a scope with a user, or a membership (the member acting in their
  own account). Returns `:ok`, also when audit logging is off. Raises when the
  entry cannot be enqueued, which rolls back the caller's transaction.

  ## Options

    * `:outcome` - `:success` (default) or `:failure`.
    * `:metadata` - a JSON-encodable map with string keys. Keep secrets out.
  """
  @spec log(actor(), String.t(), resource(), keyword()) :: :ok
  def log(actor, action, {resource_type, resource_id}, opts \\ [])
      when is_binary(action) and is_binary(resource_type) do
    if enabled?() do
      entry =
        actor
        |> actor_fields()
        |> Map.merge(%{
          "action" => action,
          "resource_type" => resource_type,
          "resource_id" => to_string(resource_id),
          "outcome" => outcome(Keyword.get(opts, :outcome, :success)),
          "metadata" => Map.merge(Keyword.get(opts, :metadata, %{}), impersonation(actor)),
          "timestamp" => DateTime.to_iso8601(DateTime.utc_now())
        })
        |> Map.merge(Process.get(@request_key, %{}))

      case PgFlow.enqueue(DeliverJob, %{"entry" => entry}) do
        {:ok, _run_id} -> :ok
        {:error, reason} -> raise "audit log entry not enqueued: #{inspect(reason)}"
      end
    else
      :ok
    end
  end

  defp actor_fields(%Scope{impersonator: %{user: %User{} = real}} = scope),
    do: actor_fields(%{scope | user: real, impersonator: nil})

  defp actor_fields(%Scope{user: %User{id: user_id}, account: account}) do
    case account do
      %Account{id: account_id} -> %{"actor_id" => user_id, "external_tenant_id" => account_id}
      nil -> %{"actor_id" => user_id}
    end
  end

  defp actor_fields(%AccountUser{user_id: user_id, account_id: account_id}),
    do: %{"actor_id" => user_id, "external_tenant_id" => account_id}

  defp impersonation(%Scope{impersonator: %{} = impersonator, user: %User{id: target_id}}) do
    %{
      "impersonation" => %{
        "id" => impersonator.impersonation_id,
        "kind" => to_string(impersonator.kind),
        "target_user_id" => target_id
      }
    }
  end

  defp impersonation(_actor), do: %{}

  defp outcome(:success), do: "success"
  defp outcome(:failure), do: "failure"

  @doc """
  Sets the client IP and user agent that `log/4` adds to entries made by the
  calling process. Blank values are left out.
  """
  @spec put_request_info(source_ip: String.t() | nil, user_agent: String.t() | nil) :: :ok
  def put_request_info(info) do
    request =
      for {key, value} <- [
            {"source_ip", info[:source_ip]},
            {"user_agent",
             info[:user_agent] && String.slice(info[:user_agent], 0, @max_user_agent)}
          ],
          value not in [nil, ""],
          into: %{},
          do: {key, value}

    Process.put(@request_key, request)
    :ok
  end

  @doc "Whether audit logging is configured."
  @spec enabled?() :: boolean()
  def enabled? do
    config = Application.get_env(:goodbase, __MODULE__, [])
    present?(config[:api_key]) and present?(config[:base_url])
  end

  defp present?(value), do: is_binary(value) and value != ""

  @doc """
  Sends an entry built by `log/4` to GoodAudit now. For `DeliverJob`.

  Returns `{:ok, id}` with GoodAudit's id for the entry, or GoodauditEx's error.
  """
  @spec deliver(map()) :: {:ok, String.t() | nil} | {:error, term()}
  def deliver(entry) when is_map(entry) do
    case GoodauditEx.create_audit_log(client(), entry) do
      # `data` is an inline object in GoodAudit's spec, so it stays a map.
      {:ok, %{data: %{"id" => id}}} -> {:ok, id}
      {:ok, _response} -> {:ok, nil}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  A `GoodauditEx` client for the configured GoodAudit, for calls this module
  does not wrap. PgFlow retries deliveries, so Req's own retries are off.
  """
  @spec client() :: GoodauditEx.Client.t()
  def client do
    config = Application.get_env(:goodbase, __MODULE__, [])

    GoodauditEx.client(
      base_url: config[:base_url],
      api_key: config[:api_key],
      req_options: Keyword.merge([retry: false], Keyword.get(config, :req_options, []))
    )
  end
end
