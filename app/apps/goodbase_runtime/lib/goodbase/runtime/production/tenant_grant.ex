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
          grant_id: binary() | nil,
          grant_generation: pos_integer() | nil,
          token_expires_at: DateTime.t(),
          user_id: binary(),
          operation:
            :nodes | :observations | :observation | :incidents | :incident | :operation_examples,
          reason: :incident | :investigation | :verification,
          runtime_id: binary() | nil
        }
  @type principal :: %{
          kind: :superadmin_login | :superadmin_page,
          account_id: binary(),
          user_id: binary(),
          grant_id: binary() | nil,
          grant_generation: pos_integer() | nil,
          account_active: true,
          confirmed: true,
          superadmin: true,
          status: :active,
          impersonating: false,
          scopes: [binary()],
          expires_at: DateTime.t(),
          window: %{issued_at: DateTime.t(), until: DateTime.t()}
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
    |> Map.merge(Map.take(principal, [:account_id, :user_id, :grant_id, :grant_generation]))
    |> Map.put(:token_expires_at, principal.expires_at)
  end

  @doc """
  Intersects the bound superadmin, their approval window and the recorded accounts.

  An approved login may use every read. A page may read only retained evidence,
  because no live read is dispatched without a login to recheck.
  """
  @spec read(Policy.t(), Policy.pin(), reader(), principal(), DateTime.t()) ::
          {:ok, grant()} | {:error, :forbidden}
  def read(policy, active, request, principal, now) do
    with true <- bound?(request, principal),
         {:ok, _} <- Policy.account(policy, active, request.account_id),
         true <- request.deployment == active.deployment,
         %{window: window} = principal,
         true <- current?(window, principal.expires_at, now),
         true <- permitted?(request, principal.kind) do
      {:ok,
       %{
         binding: request,
         actor: if(principal.kind == :superadmin_page, do: :human, else: :agent),
         policy: active,
         issued_at: window.issued_at,
         expires_at: Enum.min([window.until, principal.expires_at], DateTime)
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
           user_id: user,
           deployment: _,
           runtime_id: _,
           operation: _,
           reason: reason
         } = request,
         %{
           account_id: account,
           grant_id: grant,
           grant_generation: generation,
           user_id: user,
           account_active: true,
           confirmed: true,
           superadmin: true,
           status: :active,
           impersonating: false,
           expires_at: expiry,
           window: _
         } = principal
       )
       when map_size(request) == 9 and map_size(principal) == 13 do
    Fields.uuid?(user) and credential?(principal) and
      reason in [:incident, :investigation, :verification]
  end

  defp bound?(_, _), do: false

  defp credential?(%{
         kind: :superadmin_login,
         grant_id: grant,
         grant_generation: generation,
         scopes: ["api:read"]
       }),
       do: Fields.uuid?(grant) and is_integer(generation) and generation > 0

  defp credential?(%{kind: :superadmin_page, grant_id: nil, grant_generation: nil, scopes: []}),
    do: true

  defp credential?(_), do: false

  defp current?(window, expiry, now) do
    Fields.utc?(now) and Fields.utc?(expiry) and DateTime.compare(window.issued_at, now) != :gt and
      DateTime.before?(now, window.until) and DateTime.before?(now, expiry)
  end

  defp permitted?(%{operation: :nodes, runtime_id: nil}, :superadmin_login), do: true

  defp permitted?(%{operation: op, runtime_id: id}, :superadmin_login)
       when op in [:observations, :observation],
       do: Fields.id?(id, "ri_")

  defp permitted?(%{operation: op, runtime_id: nil}, _) when op in [:incidents, :incident],
    do: true

  defp permitted?(%{operation: :operation_examples, reason: :investigation, runtime_id: nil}, _),
    do: true

  defp permitted?(_, _), do: false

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
          projection: projection,
          expires_at: expiry,
          runtime_id: boot,
          kind: kind
        },
        now
      )
      when actor in [:human, :agent] and
             (projection == "prod-v1" or (kind == :incident and projection == "prod-operation-v1")) do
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
       when op in [:incidents, :incident, :operation_examples],
       do: Fields.id?(boot, "ri_") and Fields.id?(id, "inc_")

  defp target?(_, _, _, _), do: false
end
