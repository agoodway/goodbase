defmodule GoodBase.Runtime.Production.Incidents.Rules do
  @moduledoc "First-match predicates on trusted, committed production terminals."

  alias GoodBase.Runtime.Production.{Fields, Policy}

  @scope ~w(deployment account_id runtime_id epoch root_id observation_id release_id)a
  @common ~w(event_id seq mono_us triggered_at kind phase duration_us)a

  @doc "Validates origin, observation epoch, and the closed terminal before admission."
  @spec match_rule(Policy.t(), map()) :: {:ok, map()} | {:error, atom()}
  def match_rule(policy, %{account_id: id, deployment: deployment} = event) do
    with %{deployment: ^deployment} <- Policy.pin(policy),
         {:ok, account} <- Policy.account(policy, Policy.pin(policy), id),
         true <- origin?(event) and terminal?(event),
         rule when is_map(rule) <- Enum.find(account.rules, &matches?(&1, event)) do
      {:ok, rule}
    else
      nil -> {:error, :no_match}
      _ -> {:error, :invalid_trigger}
    end
  end

  def match_rule(_, _), do: {:error, :invalid_trigger}

  defp origin?(%{epoch: <<"ep_", hex::binary-size(32)>>} = e) do
    Fields.id?(e[:runtime_id], "ri_") and Fields.id?(e[:root_id], "root_") and
      Fields.id?(e.epoch, "ep_") and Fields.id?(e[:observation_id], "obs_" <> hex <> "_") and
      Fields.label?(e[:release_id])
  end

  defp origin?(_), do: false

  defp terminal?(%{kind: :handle_event, phase: phase, action: action} = e)
       when phase in [:stop, :exception] do
    valid_event?(e, [:action, :detail]) and (is_nil(action) or Fields.label?(action))
  end

  defp terminal?(_), do: false

  defp matches?(%{kind: :slow_liveview, action: a, threshold_ms: ms}, %{
         phase: :stop,
         action: a,
         duration_us: us
       })
       when is_integer(us), do: us >= ms * 1_000

  defp matches?(%{kind: :liveview_exception} = rule, %{phase: :exception, action: a}),
    do: Map.get(rule, :action, a) == a

  defp matches?(_, _), do: false

  @doc """
  Whether this terminal's private operation detail may be stored. The action must
  be a unit that the account captures.
  """
  @spec captured?(Policy.t(), map()) :: boolean()
  def captured?(policy, %{detail: _, account_id: id, action: action}) when is_binary(action) do
    case Policy.account(policy, Policy.pin(policy), id) do
      {:ok, account} -> is_map_key(Policy.captures(account), action)
      :error -> false
    end
  end

  def captured?(_, _), do: false

  @doc "Accepts only projected descendants of this exact tenant, boot and root."
  @spec child?(map(), map()) :: boolean()
  def child?(%{kind: :db_query, phase: :point} = e, terminal) do
    Map.take(e, @scope) == Map.take(terminal, @scope) and
      valid_event?(e, [:query_time_us, :shape]) and duration?(e[:query_time_us]) and
      (is_nil(e[:shape]) or e[:shape] in 1..1000)
  end

  def child?(%{kind: :handle_event, phase: :start} = e, terminal) do
    Map.take(e, @scope) == Map.take(terminal, @scope) and valid_event?(e, [])
  end

  def child?(_, _), do: false

  defp valid_event?(e, extra) do
    Map.drop(e, @scope ++ @common ++ extra) == %{} and Fields.id?(e[:event_id], "ev_") and
      e[:seq] in 1..9_223_372_036_854_775_807 and
      e[:mono_us] in -9_223_372_036_854_775_808..9_223_372_036_854_775_807 and
      Fields.utc?(e[:triggered_at]) and duration?(e[:duration_us])
  end

  defp duration?(us), do: is_nil(us) or us in 0..86_400_000_000
end
