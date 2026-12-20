defmodule GoodBase.Runtime.Production.TenantGrant do
  @moduledoc """
  Pure decisions over trusted projections from AUTH and the policy store.
  Never accept these maps from a transport. AUTH must resolve fresh facts at
  dispatch and delivery and require the same grant both times. No grant here
  authenticates a caller, proves freshness, or authorizes skipping the ledger.
  """

  alias GoodBase.Runtime.Production.{Fields, Policy}

  @type reader :: %{
          deployment: binary(),
          account_id: binary(),
          grant_id: binary(),
          grant_generation: pos_integer(),
          token_expires_at: DateTime.t(),
          member_id: binary(),
          operation: :nodes | :observations | :observation | :incidents | :incident,
          reason: :incident | :investigation | :verification,
          runtime_id: binary() | nil
        }
  @type principal :: %{
          kind: :oauth_api_grant,
          account_id: binary(),
          member_id: binary(),
          grant_id: binary(),
          grant_generation: pos_integer(),
          account_active: true,
          member_active: true,
          confirmed: true,
          status: :active,
          impersonating: false,
          scopes: [binary()],
          expires_at: DateTime.t(),
          inspect: true,
          incidents: boolean()
        }
  @type trigger :: %{
          deployment: binary(),
          account_id: binary(),
          runtime_id: binary(),
          rule_id: binary(),
          observation_id: binary(),
          trigger_event_id: binary(),
          link: :off | :local_performance | :existing
        }
  @type grant ::
          %{
            binding: reader(),
            actor: :human | :agent,
            policy: Policy.pin(),
            issued_at: DateTime.t(),
            expires_at: DateTime.t()
          }
          | %{binding: trigger(), actor: :system, policy: Policy.pin()}

  @doc """
  Binds a request to the identity that authenticated it.

  The access token's expiry travels with the binding because the OAuth grant
  itself never expires.
  """
  @spec bind(map(), principal()) :: map()
  def bind(request, principal) do
    request
    |> Map.merge(Map.take(principal, [:account_id, :member_id, :grant_id, :grant_generation]))
    |> Map.put(:token_expires_at, principal.expires_at)
  end

  @doc "Intersects the bound identity, OAuth grant, member permissions and operator rights."
  @spec read(Policy.t(), Policy.pin(), reader(), principal(), DateTime.t()) ::
          {:ok, grant()} | {:error, :forbidden}
  def read(policy, active, request, principal, now) do
    with true <- bound?(request, principal),
         {:ok, account} <- Policy.account(policy, active, request.account_id),
         true <- request.deployment == active.deployment,
         {:ok, reader} <- Map.fetch(account.readers, request.grant_id),
         true <- current?(reader, principal.expires_at, now),
         true <- permitted?(request, reader, principal) do
      {:ok,
       %{
         binding: request,
         actor: reader.actor,
         policy: active,
         issued_at: reader.issued_at,
         expires_at: Enum.min([reader.until, principal.expires_at], DateTime)
       }}
    else
      _ -> {:error, :forbidden}
    end
  end

  defp bound?(
         %{
           account_id: account,
           grant_id: grant,
           grant_generation: generation,
           token_expires_at: expiry,
           member_id: member,
           deployment: _,
           runtime_id: _,
           operation: _,
           reason: reason
         } = request,
         %{
           kind: :oauth_api_grant,
           account_id: account,
           grant_id: grant,
           grant_generation: generation,
           member_id: member,
           account_active: true,
           member_active: true,
           confirmed: true,
           status: :active,
           impersonating: false,
           scopes: ["api:read"],
           expires_at: expiry,
           inspect: true,
           incidents: incidents
         } = principal
       )
       when map_size(request) == 9 and map_size(principal) == 14 and is_boolean(incidents) do
    Fields.uuid?(member) and is_integer(generation) and generation > 0 and
      reason in [:incident, :investigation, :verification]
  end

  defp bound?(_, _), do: false

  defp current?(reader, expiry, now) do
    Fields.utc?(now) and Fields.utc?(expiry) and DateTime.compare(reader.issued_at, now) != :gt and
      DateTime.before?(now, reader.until) and DateTime.before?(now, expiry)
  end

  defp permitted?(%{operation: :nodes, runtime_id: nil}, _, _), do: true

  defp permitted?(%{operation: op, runtime_id: id}, _, _)
       when op in [:observations, :observation],
       do: Fields.id?(id, "ri_")

  defp permitted?(%{operation: op, runtime_id: nil}, reader, principal)
       when op in [:incidents, :incident],
       do: principal.incidents and :incidents in reader.rights

  defp permitted?(_, _, _), do: false

  @doc """
  Confines a matched rule to its exact trigger and allowed link. CAPTURE owns
  predicate evaluation and must compare this binding again at seal and attach.
  """
  @spec capture(Policy.t(), Policy.pin(), trigger(), map()) ::
          {:ok, grant()} | {:error, :forbidden}
  def capture(
        policy,
        active,
        %{
          deployment: deployment,
          account_id: id,
          runtime_id: boot,
          rule_id: rule_id,
          observation_id: observation,
          trigger_event_id: event,
          link: link
        } = trigger,
        %{account_id: id, active: true} = account_status
      )
      when map_size(trigger) == 7 and map_size(account_status) == 2 do
    with {:ok, account} <- Policy.account(policy, active, id),
         true <- deployment == active.deployment,
         true <-
           Fields.id?(boot, "ri_") and Fields.id?(event, "ev_") and observation?(observation),
         %{link: ^link} <- Enum.find(account.rules, &(&1.id == rule_id)) do
      {:ok, %{binding: trigger, actor: :system, policy: active}}
    else
      _ -> {:error, :forbidden}
    end
  end

  def capture(_, _, _, _), do: {:error, :forbidden}

  defp observation?(<<"obs_", epoch::binary-size(32), "_", trial::binary-size(32)>>),
    do: Fields.id?(epoch, "") and Fields.id?(trial, "")

  defp observation?(_), do: false

  @doc """
  Rechecks a scoped sealed-row header at database time. Storage must already
  have applied both tenant predicates before counting or fetching any rows.
  Stored incidents retain their origin independently of the current live boot.
  """
  @spec visible(grant(), Policy.pin(), binary(), map() | nil, DateTime.t()) ::
          :ok | {:error, :not_found}
  def visible(
        %{
          actor: actor,
          binding: %{account_id: account, deployment: deployment} = binding,
          policy: active,
          issued_at: start,
          expires_at: stop
        },
        %{enabled: true, deployment: deployment} = active,
        id,
        %{
          id: id,
          account_id: account,
          deployment: deployment,
          state: :sealed,
          projection: "prod-v1",
          expires_at: expiry,
          runtime_id: boot,
          kind: kind
        },
        now
      )
      when actor in [:human, :agent] do
    if target?(binding, kind, boot, id) and Fields.utc?(start) and Fields.utc?(stop) and
         current?(%{issued_at: start, until: stop}, expiry, now) do
      :ok
    else
      {:error, :not_found}
    end
  end

  def visible(_, _, _, _, _), do: {:error, :not_found}

  defp target?(%{operation: op, runtime_id: boot}, :observation, boot, id)
       when op in [:observations, :observation], do: observation?(id)

  defp target?(%{operation: op, runtime_id: nil}, :incident, boot, id)
       when op in [:incidents, :incident], do: Fields.id?(boot, "ri_") and Fields.id?(id, "inc_")

  defp target?(_, _, _, _), do: false
end
