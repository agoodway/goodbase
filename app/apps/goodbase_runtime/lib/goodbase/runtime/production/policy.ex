defmodule GoodBase.Runtime.Production.Policy do
  @moduledoc """
  Closed v1 operator policy. The positive policy_version is the deployment generation.
  Parsing is independent of activation. TLS, storage, audit and lease readiness remain
  separate release gates. The policy decides what is recorded, never who may read it.
  The digest covers normalized limits, aliases, ordered
  rules and the IDs of captured units. No units and an omitted list share a digest.

  `accounts` is a list of accounts with their own settings, or `:all`. Under
  `:all` every account shares the settings written beside it.

  `capture` lists units from the feature catalog and the triggers that keep an
  example of each. Put it beside `accounts: :all` or in one account's settings:

      capture: %{"members.add" => [slow_ms: 750, exceptions: true]}

  `slow_ms` takes 250 through 5,000 and `exceptions` a boolean. An omitted
  trigger is off. Validation expands it, sorted by unit ID with slow before
  exception, into the rules `slow.<unit>` and `exception.<unit>` and the
  `capture_units` they need, then hashes the result. A settings block holds
  at most eight rules after expansion, and uses either `capture` or `rules`
  with optional `capture_units`, never both.

  `capture_units` is the explicit form. It lists units whose operation is kept
  beside the page event that ran it, and rules create the incidents:

      aliases: %{{"MyAppWeb.CheckoutLive", "place"} => "orders.checkout"},
      capture_units: ["orders.checkout"]

  A captured unit's page events are its catalog `entrypoints` and the aliases
  named after it. An alias for the same page event overrides the catalog.
  Entry points are resolved after hashing, so a build that changes them never
  changes the digest. A unit that isn't in the catalog, runs more than one
  operation, has no page event, or names a module that isn't a LiveView or
  component makes the policy invalid, and the log names the unit. A captured
  unit that no rule can match is logged as a warning.
  """

  require Logger

  alias GoodBase.Features
  alias GoodBase.Features.Catalog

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

  @settings [:rules, :aliases, :capture_units, :capture]
  @triggers [:slow_ms, :exceptions]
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
         {:ok, accounts} <- accounts(accounts, config),
         {:ok, captured} <- capture(accounts) do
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
         accounts: captured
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

  @doc """
  The operation to keep for each captured action in an account from `account/3`.
  A captured action is always its unit's ID.
  """
  @spec captures(map()) :: %{optional(binary()) => Catalog.key()}
  def captures(%{captures: captures}), do: captures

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

  defp block(%{capture: capture} = settings) do
    if Map.has_key?(settings, :rules) or Map.has_key?(settings, :capture_units) do
      problem(
        "capture can't be combined with rules or capture_units in one settings block. Use capture alone, or rules with optional capture_units"
      )
    else
      with {:ok, expanded} <- expand(capture),
           do: settings |> Map.delete(:capture) |> Map.merge(expanded) |> block()
    end
  end

  defp block(settings) do
    if valid_settings?(settings), do: {:ok, normalize(settings)}, else: :error
  end

  # The shorthand becomes the explicit form before hashing, so both agree.
  defp expand(capture) when is_map(capture) and not is_struct(capture) do
    capture
    |> Enum.sort()
    |> Enum.reduce_while({[], []}, fn {unit, options}, {units, rules} ->
      case triggers(unit, options) do
        {:ok, new} -> {:cont, {[unit | units], rules ++ new}}
        {:error, message} -> {:halt, message}
      end
    end)
    |> case do
      {_, rules} when length(rules) > @max_rules ->
        problem(
          "capture makes #{length(rules)} rules, more than the #{@max_rules} one settings block allows. Capture fewer units, or turn a trigger off"
        )

      {units, rules} ->
        {:ok, %{rules: rules, capture_units: Enum.reverse(units)}}

      message ->
        problem(message)
    end
  end

  defp expand(other) do
    problem(
      "capture is #{inspect(other, limit: 5)}. Use a map such as %{\"members.add\" => [slow_ms: 750, exceptions: true]}"
    )
  end

  defp triggers(unit, options) do
    cond do
      not Fields.label?(unit) or not Fields.label?("exception." <> unit) ->
        {:error,
         "capture names #{inspect(unit, limit: 5)}, which is not a unit ID. Use one mix goodbase.units prints, such as \"members.add\""}

      not Keyword.keyword?(options) ->
        {:error,
         "capture #{inspect(unit)} is #{inspect(options, limit: 5)}. Use a keyword list such as [slow_ms: 750, exceptions: true]"}

      message = option_problem(Keyword.keys(options), options) ->
        {:error, "capture #{inspect(unit)} " <> message}

      true ->
        rules(unit, options)
    end
  end

  defp option_problem(keys, options) do
    cond do
      unknown = Enum.find(keys, &(&1 not in @triggers)) ->
        "has the unknown setting #{inspect(unknown)}. Use slow_ms, exceptions or both"

      Enum.uniq(keys) != keys ->
        "sets #{inspect(keys -- Enum.uniq(keys))} twice. Set each once"

      not match?(ms when ms in 250..5_000, Keyword.get(options, :slow_ms, 250)) ->
        "slow_ms is #{inspect(options[:slow_ms])}. Use a whole number of milliseconds from 250 through 5000"

      not is_boolean(Keyword.get(options, :exceptions, false)) ->
        "exceptions is #{inspect(options[:exceptions])}. Use true or false"

      true ->
        nil
    end
  end

  defp rules(unit, options) do
    slow = for ms <- List.wrap(options[:slow_ms]), do: slow_rule(unit, ms)

    exception =
      if options[:exceptions],
        do: [%{id: "exception." <> unit, kind: :liveview_exception, action: unit}],
        else: []

    case slow ++ exception do
      [] ->
        {:error,
         "capture #{inspect(unit)} turns on no trigger. Set slow_ms, exceptions: true or both"}

      rules ->
        {:ok, rules}
    end
  end

  defp slow_rule(unit, ms),
    do: %{id: "slow." <> unit, kind: :slow_liveview, action: unit, threshold_ms: ms}

  defp problem(message) do
    Logger.error("Runtime policy: " <> message)
    :error
  end

  defp valid_settings?(%{rules: rules} = settings) when length(rules) <= @max_rules do
    closed?(settings, @settings) and
      units?(Map.get(settings, :capture_units, [])) and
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

  defp units?(units) do
    is_list(units) and not List.improper?(units) and Enum.all?(units, &Fields.label?/1) and
      Enum.uniq(units) == units
  end

  # The digest covers what the operator wrote. What the running build's catalog
  # says about a unit is added afterwards, so a deployment never changes the digest.
  defp capture({:all, settings}) do
    with {:ok, settings} <- capture_settings(settings), do: {:ok, {:all, settings}}
  end

  defp capture(accounts) do
    Enum.reduce_while(accounts, {:ok, %{}}, fn {id, settings}, {:ok, acc} ->
      case capture_settings(settings) do
        {:ok, settings} -> {:cont, {:ok, Map.put(acc, id, settings)}}
        :error -> {:halt, :error}
      end
    end)
  end

  defp capture_settings(settings) do
    units = Map.get(settings, :capture_units, [])
    aliases = Map.get(settings, :aliases, %{})
    catalog = if units != [], do: Features.catalog()

    units
    |> Enum.reduce_while({:ok, %{}, %{}}, fn id, {:ok, captures, events} ->
      case operation(catalog, id, aliases) do
        {:ok, operation, entrypoints} ->
          mapped = Map.new(entrypoints, &{&1, id})
          {:cont, {:ok, Map.put(captures, id, operation), Map.merge(events, mapped)}}

        {:error, problem} ->
          Logger.error("Runtime policy: captured unit #{inspect(id)} #{problem}")
          {:halt, :error}
      end
    end)
    |> case do
      {:ok, captures, events} ->
        Enum.each(units, &warn_unmatched(&1, settings.rules))
        settings = Map.put(settings, :captures, captures)
        aliases = Map.merge(events, aliases)
        {:ok, if(aliases == %{}, do: settings, else: Map.put(settings, :aliases, aliases))}

      :error ->
        :error
    end
  end

  # An exception rule without an action matches every unit.
  defp warn_unmatched(id, rules) do
    unless Enum.any?(rules, &(Map.get(&1, :action, id) == id)) do
      Logger.warning(
        "Runtime policy: captured unit #{inspect(id)} has no rule with action #{inspect(id)}, so no incident keeps its operation. Add a :slow_liveview or :liveview_exception rule for it, or use capture"
      )
    end
  end

  # A captured unit's page events are its aliases and the catalog entry points
  # that no alias overrides. Returns those entry points as alias keys.
  defp operation(catalog, id, aliases) do
    case Catalog.fetch_unit(catalog, id) do
      {:ok, %{operations: [_, _ | _]}} ->
        {:error, "runs more than one operation, so an example can't say which one it measured"}

      {:ok, %{operations: [operation]} = unit} ->
        page_events(unit, operation, aliases)

      :error ->
        {:error, "is not a unit in this build. Run mix goodbase.units to list them"}
    end
  end

  defp page_events(%{id: id} = unit, operation, aliases) do
    explicit = for {event, ^id} <- aliases, do: event

    declared =
      for {module, event} <- Map.get(unit, :entrypoints, []),
          key = {name(module), event},
          not is_map_key(aliases, key),
          do: key

    cond do
      explicit == [] and declared == [] ->
        {:error,
         "has no page event. Add entrypoints: [{MyAppWeb.PageLive, \"save\"}] to the unit, or an alias with the unit's ID, such as {\"MyAppWeb.PageLive\", \"save\"} => #{inspect(id)}. Only LiveViews and their components can be captured"}

      stale = Enum.find(explicit, &(not page_event?(&1))) ->
        {:error,
         "has the alias #{inspect(stale)}, but that module isn't a LiveView or component with handle_event/3 in this build"}

      stale = Enum.find(declared, &(not page_event?(&1))) ->
        {:error,
         "declares the entry point #{inspect(stale)}, but that module isn't a LiveView or component with handle_event/3 in this build. Fix the unit's entrypoints, or remove the unit from the policy"}

      true ->
        {:ok, operation, declared}
    end
  end

  defp name(module) do
    case Atom.to_string(module) do
      "Elixir." <> name -> name
      name -> name
    end
  end

  # The names come from the operator's policy, which is read once at boot.
  # sobelow_skip ["DOS.ModuleConcat"]
  defp page_event?({module, _}) do
    module = Module.concat([module])
    Code.ensure_loaded?(module) and function_exported?(module, :handle_event, 3)
  end

  defp normalize(%{capture_units: []} = account),
    do: account |> Map.delete(:capture_units) |> normalize()

  defp normalize(%{capture_units: units} = account) when units != [] do
    account
    |> Map.delete(:capture_units)
    |> normalize()
    |> Map.put(:capture_units, Enum.sort(units))
  end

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
