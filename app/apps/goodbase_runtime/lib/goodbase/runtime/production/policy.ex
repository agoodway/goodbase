defmodule GoodBase.Runtime.Production.Policy do
  @moduledoc """
  Closed v1 operator policy. The positive policy_version is the deployment generation.
  Parsing is independent of activation. TLS, storage, audit and lease readiness remain
  separate release gates. The digest covers normalized limits, readers and ordered rules.
  """

  alias GoodBase.Runtime.Production.Fields
  alias GoodBase.Runtime.Production.History.Projection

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
         true <- closed?(config, [:enabled, :deployment, :policy_version, :accounts, :limits]),
         true <- Fields.label?(deployment) and version in 1..9_223_372_036_854_775_807,
         limits = Map.get(config, :limits, %{}),
         true <- valid_limits?(limits),
         true <- valid_accounts?(accounts) do
      limits = Map.merge(@ceilings, limits)
      accounts = Map.new(accounts, &{&1.id, normalize(&1)})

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

  @doc "Fetches a single tenant only under an exact, enabled generation."
  @spec account(t(), term(), term()) :: {:ok, map()} | :error
  def account(%__MODULE__{} = policy, active, id) do
    if pin(policy) === active, do: Map.fetch(policy.accounts, id), else: :error
  end

  def account(_, _, _), do: :error

  @doc "Return the configured tenant IDs to bind on this boot, without reader details."
  @spec account_ids(t()) :: [binary()]
  def account_ids(%__MODULE__{accounts: accounts}), do: Map.keys(accounts)

  @doc "Effective resource ceilings after applying operator reductions."
  @spec limits(t()) :: map()
  def limits(%__MODULE__{limits: limits}), do: limits

  defp valid_limits?(limits) do
    is_map(limits) and not is_struct(limits) and
      Enum.all?(limits, fn {key, value} ->
        is_integer(value) and value > 0 and value <= Map.get(@ceilings, key, 0)
      end)
  end

  defp valid_accounts?([_ | _] = accounts) do
    not List.improper?(accounts) and Enum.all?(accounts, &valid_account?/1) and
      unique?(accounts, :id)
  end

  defp valid_accounts?(_), do: false

  defp valid_account?(%{id: id, readers: readers, rules: rules} = account)
       when is_list(readers) and length(rules) <= 8 do
    closed?(account, [:id, :readers, :rules, :aliases]) and
      Projection.aliases?(Map.get(account, :aliases, %{})) and
      Fields.uuid?(id) and not List.improper?(readers) and Enum.all?(readers, &valid_reader?/1) and
      unique?(readers, :grant_id) and Enum.all?(rules, &valid_rule?/1) and unique?(rules, :id)
  end

  defp valid_account?(_), do: false

  defp valid_reader?(
         %{grant_id: grant, actor: actor, rights: rights, issued_at: start, until: stop} = reader
       )
       when map_size(reader) == 5 and actor in [:human, :agent] do
    max_seconds = if actor == :agent, do: 3_600, else: 28_800

    Fields.uuid?(grant) and rights in [[:history], [:history, :incidents], [:incidents, :history]] and
      Fields.utc?(start) and Fields.utc?(stop) and
      DateTime.diff(stop, start, :microsecond) in 1..(max_seconds * 1_000_000)
  end

  defp valid_reader?(_), do: false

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

    %{account | readers: Map.new(account.readers, &{&1.grant_id, &1}), rules: rules}
  end

  defp unique?(items, key), do: Enum.uniq_by(items, &Map.fetch!(&1, key)) == items
  defp closed?(map, fields), do: map_size(Map.drop(map, fields)) == 0
end
