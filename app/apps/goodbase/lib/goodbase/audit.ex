defmodule GoodBase.Audit do
  @moduledoc """
  Audit log with synchronous and queued sinks.

  Call `log/4` inside the transaction of the recorded change. Synchronous
  sinks write in that transaction. Each async sink gets a separate
  `GoodBase.Audit.DeliverJob` with independent retries.

      Audit.log(scope, "invoice.voided", {"invoice", invoice.id},
        metadata: %{"number" => invoice.number}
      )

  The scope's user is the actor (`actor_id`) and its account, when loaded, the
  GoodAudit tenant (`external_tenant_id`). While the scope impersonates
  (`GoodBase.Accounts.Impersonation`), the actor is the person impersonating,
  and the entry's metadata gains `"impersonation"`: its `"id"`, `"kind"` and the
  `"target_user_id"` the change was made as. An entry by a service account's
  own credential names it in `"credential"`, with its `"kind"` and `"id"`. The client IP and user agent of the
  current request come from `put_request_info/1`, which the web layer calls for
  every request and connected LiveView.

  The default cloud sink requires both `:api_key` and `:base_url`. A limited
  telemetry event is emitted even without a sink unless disabled explicitly.

      config :goodbase, GoodBase.Audit,
        api_key: "sk_...",
        base_url: "https://goodaudit.example.com",
        req_options: []
  """

  alias GoodBase.Accounts.{Account, AccountUser, AdminApiKey, Scope, User}
  alias GoodBase.Audit.Sinks.Multi
  alias GoodBase.Repo

  @request_key {__MODULE__, :request}
  @request_metadata_key {__MODULE__, :request_metadata}
  @max_user_agent 512

  @type resource :: {String.t(), term()}
  @type actor ::
          Scope.t()
          | AccountUser.t()
          | AdminApiKey.t()
          | {:system | :service, term()}
          | {:system | :service, term(), term()}

  @doc """
  Records `action` on `resource`, a `{type, id}` pair, by `actor`.

  Accepts a scope, membership, admin API key, or a system or service actor tuple.
  Returns `:ok` even without an active sink. Enqueue failures and synchronous
  sink errors raise to roll back the caller's transaction.

  ## Options

    * `:outcome` - `:success` (default) or `:failure`.
    * `:metadata` - a JSON-encodable map with string keys. Keep secrets out.
  """
  @spec log(actor(), String.t(), resource(), keyword()) :: :ok
  def log(actor, action, {resource_type, resource_id}, opts \\ [])
      when is_binary(action) and is_binary(resource_type) do
    sinks = Enum.filter(Multi.sinks(), & &1.enabled?())

    telemetry? =
      Application.get_env(:goodbase, __MODULE__, [])
      |> Keyword.get(:emit_telemetry_when_disabled, true)

    if sinks != [] or telemetry? do
      entry =
        actor
        |> actor_fields()
        |> Map.merge(%{
          "action" => action,
          "resource_type" => resource_type,
          "resource_id" => to_string(resource_id),
          "outcome" => outcome(Keyword.get(opts, :outcome, :success)),
          "metadata" =>
            Process.get(@request_metadata_key, %{})
            |> Map.merge(Keyword.get(opts, :metadata, %{}))
            |> Map.merge(impersonation(actor))
            |> Map.merge(admin_api_key(actor))
            |> Map.merge(credential(actor))
            |> principal_metadata(actor),
          "timestamp" => DateTime.to_iso8601(DateTime.utc_now())
        })
        |> Map.merge(Process.get(@request_key, %{}))

      Multi.deliver(sinks, entry)

      metadata = %{
        action: action,
        resource_type: resource_type,
        outcome: entry["outcome"],
        external_tenant_id: entry["external_tenant_id"],
        enabled_sinks_count: length(sinks)
      }

      Repo.after_commit(fn -> :telemetry.execute([:goodbase, :audit, :logged], %{}, metadata) end)
    end

    :ok
  end

  defp principal_metadata(metadata, actor) do
    metadata = Map.drop(metadata, [:principal_kind, "principal_kind"])

    case actor do
      %Scope{service_account: %{generation: gen}} ->
        metadata
        |> Map.drop([:service_generation])
        |> Map.merge(%{"principal_kind" => "service_account", "service_generation" => gen})

      %Scope{execution: %{}, account_user: %{id: id}} ->
        metadata
        |> Map.drop([:membership_id])
        |> Map.merge(%{"principal_kind" => "membership", "membership_id" => id})

      _ ->
        metadata
    end
  end

  defp actor_fields(%Scope{service_account: service} = scope) when not is_nil(service) do
    {:service_account, id, _} = Scope.principal(scope)

    %{
      "actor_type" => "service",
      "actor_id" => "service:" <> id,
      "external_tenant_id" => scope.account.id
    }
  end

  defp actor_fields({kind, id}) when kind in [:service, :system],
    do: actor_fields({kind, id, nil})

  defp actor_fields({kind, id, tenant}) when kind in [:service, :system, :api_key] do
    if kind == :service and match?({:ok, _}, Ecto.UUID.cast(to_string(id))),
      do: raise(ArgumentError, "UUID service actors require a service scope")

    actor = %{"actor_type" => to_string(kind), "actor_id" => "#{kind}:#{id}"}
    if tenant, do: Map.put(actor, "external_tenant_id", tenant), else: actor
  end

  defp actor_fields(%AdminApiKey{id: id}), do: actor_fields({:api_key, id, nil})

  defp actor_fields(%Scope{impersonator: %User{} = real} = scope),
    do: actor_fields(%{scope | user: real, impersonator: nil})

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

  defp impersonation(%Scope{
         impersonator: %{impersonation_id: id, kind: kind},
         user: %User{id: target_id}
       }) do
    %{
      "impersonation" => %{
        "id" => id,
        "kind" => to_string(kind),
        "target_user_id" => target_id
      }
    }
  end

  defp impersonation(%Scope{impersonator: %{}, user: %User{id: target_id}}),
    do: %{"impersonation" => %{"target_user_id" => target_id}}

  defp impersonation(_actor), do: %{}

  defp admin_api_key(%Scope{
         admin_api_key: %{id: key_id, cross_account: cross_account},
         user: %User{id: issuer_id},
         account: account
       }) do
    base = %{
      "api_key_id" => key_id,
      "issuer_user_id" => issuer_id,
      "cross_account" => cross_account
    }

    details =
      case account do
        %Account{id: account_id} -> Map.put(base, "target_account_id", account_id)
        nil -> base
      end

    %{"admin_api_key" => details}
  end

  defp admin_api_key(_actor), do: %{}

  defp credential(%Scope{service_credential: %{kind: kind, id: id}}),
    do: %{"credential" => %{"kind" => to_string(kind), "id" => id}}

  defp credential(_actor), do: %{}

  defp outcome(:success), do: "success"
  defp outcome(:failure), do: "failure"

  @doc """
  Sets the client IP and user agent that `log/4` adds to entries made by the
  calling process. Blank values are left out. Clears any per-request metadata
  from an earlier request on the same process.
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
    Process.delete(@request_metadata_key)
    :ok
  end

  @doc """
  Merges request-scoped string-keyed metadata (such as admin API key context)
  into audit entries emitted by the calling process. Never pass raw tokens or
  secrets.
  """
  @spec put_request_metadata(map()) :: :ok
  def put_request_metadata(metadata) when is_map(metadata) do
    current = Process.get(@request_metadata_key, %{})
    Process.put(@request_metadata_key, Map.merge(current, metadata))
    :ok
  end

  @doc "Whether audit logging is configured."
  @spec enabled?() :: boolean()
  def enabled?, do: Enum.any?(Multi.sinks(), & &1.enabled?())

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
