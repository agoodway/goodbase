defmodule GoodBase.Runtime.Verification.Sample.Projection do
  @moduledoc false

  alias GoodBase.Runtime.Contract.Fields
  alias GoodBase.Runtime.Observation.{Schema, Store}
  alias GoodBase.Runtime.Verification.Evaluator.Input
  alias GoodBase.Runtime.Verification.Fact

  @doc "Checks that the observation ID embeds the supplied recorder epoch."
  def observation?(id, "ep_" <> hex = epoch),
    do: Schema.id?(epoch, "ep_") and Schema.id?(id, "obs_" <> hex <> "_")

  def observation?(_, _), do: false

  @doc "Accepts 1 to 64 ASCII letters, digits, dots, underscores or hyphens."
  def label?(s), do: is_binary(s) and Regex.match?(~r/\A[a-zA-Z0-9_.-]{1,64}\z/, s)

  @doc "Binds metrics to a revision and capture settings, using cut times when either root endpoint is missing."
  def build(ctx, read, start, stop, metrics, equality) do
    cut = read.revision.cut
    repos = if :db in cut.coverage.enabled, do: Map.get(ctx, :repos, ["GoodBase.Repo"]), else: []
    {first, last} = times(ctx, cut, start, stop, read.rows)

    %{
      "worktree_id" => ctx.identity.worktree_id,
      "runtime_id" => cut.runtime_id,
      "epoch" => cut.epoch,
      "observation_id" => cut.observation_id,
      "revision" => read.revision.id,
      "root_id" => start["root_id"],
      "root_event_id" => start["event_id"],
      "process_id" => nil,
      "view_id" => start["view_id"],
      "emitter_id" => start["emitter_id"],
      "span_id" => start["span_id"],
      "started_at" => first,
      "ended_at" => last,
      "repos" => repos,
      "metrics" => metrics,
      "examined" => read.examined,
      "environment" => environment(ctx, cut, repos, equality),
      "build_id" => ctx.identity[:build_id]
    }
  end

  defp times(_, _, %{"at" => first}, %{"at" => last}, _), do: {first, last}

  defp times(ctx, cut, _, _, rows) do
    case anchor(ctx, cut.epoch, rows) do
      nil -> {nil, nil}
      us -> {utc(us + cut.bounds.open_us), utc(us + cut.bounds.seal_us)}
    end
  end

  defp anchor(_, _, [%{payload: e} | _]) do
    {:ok, at, 0} = DateTime.from_iso8601(e["at"])
    DateTime.to_unix(at, :microsecond) - e["mono_us"]
  end

  defp anchor(%{anchor_utc: at}, _, []), do: DateTime.to_unix(at, :microsecond)

  defp anchor(_, epoch, []) do
    case Store.ingress() do
      {:ok, %{epoch: ^epoch, anchor_utc: at}} -> DateTime.to_unix(at, :microsecond)
      _ -> nil
    end
  end

  defp utc(us), do: DateTime.from_unix!(us, :microsecond) |> DateTime.to_iso8601()

  defp environment(ctx, cut, repos, equality) do
    db = Map.get_lazy(ctx, :db_profile, &db_profile/0)

    if db && ctx.identity[:environment] do
      %{
        "environment" => ctx.identity.environment,
        "otp" => System.otp_release(),
        "elixir" => System.version(),
        "db_profile" => db,
        "capture" => %{
          "scope" => if(cut.selector == :window, do: "window.v1", else: "connected-event.v1"),
          "trace" => trace(cut.coverage.trace),
          "equality" => equality,
          "repos" => repos
        }
      }
    end
  end

  defp db_profile do
    config = Application.get_env(:goodbase, GoodBase.Repo, [])
    size = config[:pool_size]

    if is_integer(size) and size > 0 do
      case config[:pool] do
        Ecto.Adapters.SQL.Sandbox -> "postgres.sandbox.#{size}"
        pool when pool in [nil, DBConnection.ConnectionPool] -> "postgres.pool.#{size}"
        _ -> nil
      end
    end
  end

  defp trace(:clear), do: "off"
  defp trace(:active), do: "on"
  defp trace(_), do: "unknown"

  @doc "Summarizes scan limits, missing evidence and unavailable build metadata for the response."
  def gaps(data) do
    codes = for {_, metric} <- data["metrics"], g <- metric["gaps"], do: g["code"]

    for {section, code, true} <- [
          {"observation", "scan_limit", "scan_limit" in codes},
          {"observation", "unavailable",
           is_nil(data["environment"]) or Enum.any?(codes, &(&1 != "scan_limit"))},
          {"build_id", "unavailable", is_nil(data["build_id"])}
        ],
        do: %{"section" => section, "code" => code, "count" => nil}
  end

  @doc "Checks the sample schema, metric bounds and consistency of root identifiers and timestamps."
  def valid?(data) do
    Fields.object?(data, %{
      "worktree_id" => &Fields.id?(:worktree, &1),
      "runtime_id" => &Fields.id?(:runtime, &1),
      "epoch" => &Schema.id?(&1, "ep_"),
      "observation_id" => &observation?(&1, data["epoch"]),
      "revision" => &Schema.id?(&1, "rev_"),
      "root_id" => &optional_id?(&1, "root_"),
      "root_event_id" => &optional_id?(&1, "ev_"),
      "process_id" => &(is_nil(&1) or Fields.id?(:process, &1)),
      "view_id" => &optional_id?(&1, "lv_"),
      "emitter_id" => &optional_id?(&1, "em_"),
      "span_id" => &optional_id?(&1, "sp_"),
      "started_at" => &optional_time?/1,
      "ended_at" => &optional_time?/1,
      "repos" => &repos?/1,
      "metrics" => &metrics?/1,
      "examined" => &(&1 in 0..10_000),
      "environment" => &environment?(&1, data["repos"]),
      "build_id" => &build_id?/1
    }) and consistent?(data)
  end

  defp optional_id?(id, prefix), do: is_nil(id) or Schema.id?(id, prefix)
  defp optional_time?(value), do: is_nil(value) or Input.timestamp?(value)
  defp repos?(repos), do: Fields.list?(repos, 64, &label?/1) and repos == Enum.uniq(repos)
  defp build_id?(nil), do: true
  defp build_id?(s), do: is_binary(s) and Regex.match?(~r/\A[a-zA-Z0-9_.-]{1,128}\z/, s)

  defp metrics?(metrics) when map_size(metrics) == 6 do
    Enum.all?(metrics, fn
      {_, %{"gaps" => gaps, "refs" => refs}} ->
        Fields.list?(refs, 2, &is_map/1) and Fields.list?(gaps, 256, &is_map/1)

      _ ->
        false
    end) and Fact.validate_set(metrics) == :ok
  end

  defp metrics?(_), do: false

  defp consistent?(data) do
    count = data["metrics"]["observation.roots"]["value"]
    first = data["started_at"]
    last = data["ended_at"]
    pinned = is_binary(first) and is_binary(last) and first <= last

    (pinned or (is_nil(first) and is_nil(last) and is_nil(count))) and
      Enum.all?(
        ~w(root_id root_event_id span_id emitter_id),
        &(is_binary(data[&1]) == (count == 1))
      )
  end

  defp environment?(nil, _), do: true

  defp environment?(%{"capture" => capture} = env, repos) when map_size(env) == 5 do
    Enum.all?(~w(environment otp elixir db_profile), &label?(env[&1])) and
      Fields.object?(capture, %{
        "scope" => &(&1 in ~w(window.v1 connected-event.v1)),
        "trace" => &(&1 in ~w(on off unknown)),
        "equality" => &is_boolean/1,
        "repos" => &(&1 == repos)
      })
  end

  defp environment?(_, _), do: false
end
