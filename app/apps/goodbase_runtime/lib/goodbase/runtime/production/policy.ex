defmodule GoodBase.Runtime.Production.Policy do
  @moduledoc """
  Closed v1 operator policy. The positive policy_version is the deployment generation.
  Parsing is independent of activation. TLS, storage, audit and lease readiness remain
  separate release gates. The policy decides what is recorded, never who may read it.
  The digest covers normalized limits, aliases and ordered rules.

  `accounts` is a list of accounts with their own settings, or `:all`. Under
  `:all` every account shares the settings written beside it.
  """

  alias GoodBase.Runtime.Production.EventBuffer.Projection
  alias GoodBase.Runtime.Production.Fields

  @ceilings %{
    history_seconds: 60,
    account_events: 1_000,
    account_bytes: 2_097_152,
    node_events: 10_000,
    node_bytes: 8_388_608,
    event_bytes: 1_024,
    node_roots: 1_000,
    account_events_per_second: 200,
    node_events_per_second: 2_000,
    pending_candidates: 128,
    node_captures: 4,
    account_captures: 1,
    account_captures_per_hour: 6,
    deployment_captures_per_hour: 60,
    incident_events: 100,
    incident_bytes: 49_152,
    retention_seconds: 86_400,
    account_incidents: 50,
    account_storage_bytes: 3_145_728,
    deployment_incidents: 500,
    deployment_storage_bytes: 31_457_280,
    grant_reads_per_minute: 30,
    account_reads_per_minute: 60,
    deployment_reads_per_minute: 240,
    account_reads: 2,
    node_reads: 8,
    read_ms: 2_000,
    node_ms: 1_000,
    response_bytes: 65_536,
    attachment_workers: 2,
    attachment_ms: 500,
    sweep_batch: 100
  }

  @settings [:rules, :aliases]
  @max_rules 8

  @enforce_keys [:deployment, :generation, :digest, :limits, :accounts]
  defstruct @enforce_keys
  @opaque t :: %__MODULE__{}
  @type pin :: %{deployment: binary(), generation: pos_integer(), digest: binary(), enabled: true}

  @doc "Validates operator keywords. Missing configuration leaves the profile disabled."
  @spec parse(term()) :: :disabled | {:ok, t()} | {:error, :invalid_policy}
  def parse(nil), do: :disabled
  def parse([]), do: :disabled
  def parse(enabled: false), do: :disabled

  def parse(options) do
    with true <- Keyword.keyword?(options),
         config = Map.new(options),
         true <- map_size(config) == length(options),
         %{enabled: true, deployment: deployment, policy_version: version, accounts: accounts} <-
           config,
         true <- closed?(config, keys(accounts)),
         true <- Fields.label?(deployment) and version in 1..9_223_372_036_854_775_807,
         limits = Map.get(config, :limits, %{}),
         true <- valid_limits?(limits),
         {:ok, accounts} <- accounts(accounts, config) do
      limits = Map.merge(@ceilings, limits)

      bytes =
        :erlang.term_to_binary({:v1, deployment, version, limits, accounts}, [:deterministic])

      digest = Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)

      {:ok,
       %__MODULE__{
         deployment: deployment,
         generation: version,
         digest: digest,
         limits: limits,
         accounts: accounts
       }}
    else
      _ -> {:error, :invalid_policy}
    end
  end

  @doc "Returns the expected database binding for a validated policy."
  @spec pin(t()) :: pin()
  def pin(%__MODULE__{} = policy) do
    %{
      deployment: policy.deployment,
      generation: policy.generation,
      digest: policy.digest,
      enabled: true
    }
  end

  @doc "Fetches the parsed policy passed to a production service at startup."
  @spec fetch(keyword()) :: {:ok, t()} | :error
  def fetch(opts) do
    case Keyword.fetch(opts, :policy) do
      {:ok, %__MODULE__{}} = result -> result
      _ -> :error
    end
  end

  @doc """
  Fetches a single tenant only under an exact, enabled generation. A policy for
  all accounts returns its shared settings for any canonical ID. Whether that
  account exists and is active is the caller's own check.
  """
  @spec account(t(), term(), term()) :: {:ok, map()} | :error
  def account(%__MODULE__{} = policy, active, id) do
    if pin(policy) === active, do: fetch_account(policy.accounts, id), else: :error
  end

  def account(_, _, _), do: :error

  defp fetch_account({:all, settings}, id) do
    if Fields.uuid?(id), do: {:ok, Map.put(settings, :id, id)}, else: :error
  end

  defp fetch_account(accounts, id), do: Map.fetch(accounts, id)

  @doc """
  Every distinct set of settings a node must know before an event arrives: one
  under `:all` for a policy that records all accounts, else one per listed ID.
  """
  @spec settings(t()) :: [{:all | binary(), map()}]
  def settings(%__MODULE__{accounts: {:all, settings}}), do: [{:all, settings}]
  def settings(%__MODULE__{accounts: accounts}), do: Map.to_list(accounts)

  @doc "Effective resource ceilings after applying operator reductions."
  @spec limits(t()) :: map()
  def limits(%__MODULE__{limits: limits}), do: limits

  defp valid_limits?(limits) do
    is_map(limits) and not is_struct(limits) and
      Enum.all?(limits, fn {key, value} ->
        is_integer(value) and value > 0 and value <= Map.get(@ceilings, key, 0)
      end)
  end

  defp keys(:all), do: @settings ++ keys(nil)
  defp keys(_), do: [:enabled, :deployment, :policy_version, :accounts, :limits]

  defp accounts(:all, config) do
    with {:ok, settings} <- block(Map.take(config, @settings)), do: {:ok, {:all, settings}}
  end

  defp accounts([_ | _] = accounts, _) do
    if not List.improper?(accounts) and Enum.all?(accounts, &account?/1) and
         unique?(accounts, :id),
       do: Enum.reduce_while(accounts, {:ok, %{}}, &listed/2),
       else: :error
  end

  defp accounts(_, _), do: :error

  defp account?(account), do: is_map(account) and Fields.uuid?(Map.get(account, :id))

  defp listed(%{id: id} = account, {:ok, acc}) do
    case block(Map.delete(account, :id)) do
      {:ok, settings} -> {:cont, {:ok, Map.put(acc, id, Map.put(settings, :id, id))}}
      :error -> {:halt, :error}
    end
  end

  defp block(settings) do
    if valid_settings?(settings), do: {:ok, normalize(settings)}, else: :error
  end

  defp valid_settings?(%{rules: rules} = settings) when length(rules) <= @max_rules do
    closed?(settings, @settings) and
      Projection.aliases?(Map.get(settings, :aliases, %{})) and
      Enum.all?(rules, &valid_rule?/1) and unique?(rules, :id)
  end

  defp valid_settings?(_), do: false

  defp valid_rule?(%{kind: :slow_liveview, id: id, action: action} = rule) do
    closed?(rule, [:kind, :id, :action, :threshold_ms, :link]) and
      Fields.label?(id) and Fields.label?(action) and
      Map.get(rule, :threshold_ms, 750) in 250..5_000 and
      Map.get(rule, :link, :off) in [:off, :local_performance]
  end

  defp valid_rule?(%{kind: :liveview_exception, id: id} = rule) do
    closed?(rule, [:kind, :id, :action, :link]) and Fields.label?(id) and
      (not Map.has_key?(rule, :action) or Fields.label?(rule.action)) and
      Map.get(rule, :link, :off) in [:off, :existing]
  end

  defp valid_rule?(_), do: false

  defp normalize(account) do
    rules =
      Enum.map(account.rules, fn
        %{kind: :slow_liveview} = rule -> Map.merge(%{threshold_ms: 750, link: :off}, rule)
        rule -> Map.put_new(rule, :link, :off)
      end)

    %{account | rules: rules}
  end

  defp unique?(items, key), do: Enum.uniq_by(items, &Map.fetch!(&1, key)) == items
  defp closed?(map, fields), do: map_size(Map.drop(map, fields)) == 0
end
