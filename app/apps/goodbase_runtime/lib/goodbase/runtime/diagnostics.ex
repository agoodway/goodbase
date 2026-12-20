defmodule GoodBase.Runtime.Diagnostics do
  @moduledoc """
  Local report handler. Runs in the existing dispatch worker and reads only
  the principal's sealed observation. Equality is opt-in on the trusted
  observation context as well as the frozen capture policy.
  """

  alias GoodBase.Runtime.BuildManifest
  alias GoodBase.Runtime.Diagnostics.Enrichment.Sources
  alias GoodBase.Runtime.Diagnostics.Report.{Projection, Schema}
  alias GoodBase.Runtime.Observation
  alias GoodBase.Runtime.Observation.{Reader, Store}
  alias GoodBase.Runtime.SourceIndex

  @doc """
  Prepare verified entries for Observation.children/1 before capture. Configure
  :goodbase_runtime, GoodBase.Runtime.Diagnostics with :trusted_apps. An
  explicit :manifest replaces the automatic local build records.
  """
  @spec source_options() :: keyword()
  def source_options do
    entries =
      case source_index() do
        nil ->
          %{}

        index ->
          Sources.prepare_manifest(index)
      end

    [source_entries: entries]
  end

  @doc "Identify the compiled core snapshot only when using automatic evidence."
  @spec build_id() :: String.t() | nil
  def build_id do
    opts = Application.get_env(:goodbase_runtime, __MODULE__, [])

    if Keyword.keyword?(opts) and is_list(opts[:trusted_apps]) and
         :goodbase_web in opts[:trusted_apps] and
         :goodbase_web in Application.get_env(:goodbase, :active_apps, []) and
         not Keyword.has_key?(opts, :manifest) do
      elem(BuildManifest.snapshot(), 0)
    end
  end

  defp source_index do
    opts = Application.get_env(:goodbase_runtime, __MODULE__, [])

    with true <- Keyword.keyword?(opts),
         apps when is_list(apps) and apps != [] <- opts[:trusted_apps],
         manifest when map_size(manifest) > 0 <-
           Keyword.get_lazy(opts, :manifest, fn -> elem(BuildManifest.snapshot(), 1) end) do
      SourceIndex.new(
        trusted_apps: apps,
        selected_apps: Application.get_env(:goodbase, :active_apps, []),
        repo_root: BuildManifest.roots(),
        build_root: Path.expand("../..", Application.app_dir(:goodbase_runtime)),
        manifest: manifest
      )
    else
      _ -> nil
    end
  end

  @doc "Operations registered under diagnostics.v1."
  @spec operations() :: [String.t()]
  def operations, do: ["diagnose"]

  @doc "Accepts a sealed revision handle, never a traversal token."
  @spec normalize(term(), term()) :: {:ok, map()} | {:error, atom()}
  def normalize("diagnose", %{"observation_id" => obs} = params) when map_size(params) <= 4 do
    params = Map.put_new(params, "limit", 10)

    if Schema.observation?(obs) and params["limit"] in 1..50 and
         Map.drop(params, ~w(observation_id revision focus limit)) == %{} and
         optional?(params, "revision", ["rev_"]) and optional?(params, "focus", ["ev_", "root_"]) do
      {:ok, params}
    else
      {:error, :invalid_request}
    end
  end

  def normalize(_, _), do: {:error, :invalid_request}

  defp optional?(params, key, prefixes) do
    not Map.has_key?(params, key) or Enum.any?(prefixes, &Observation.Schema.id?(params[key], &1))
  end

  @doc "Checks the closed public report before envelope encoding."
  @spec valid?(term(), term()) :: boolean()
  def valid?("diagnose", data), do: Schema.valid?(data)
  def valid?(_, _), do: false

  @doc "Revalidates the authorized revision after reduction and presentation."
  @spec handle(map(), String.t(), map()) :: {:ok, map(), list()} | {:error, atom()}
  def handle(
        %{profile: :dev_local, principal: principal, grants: grants} = ctx,
        "diagnose",
        params
      )
      when principal in [:in_vm, :same_uid] do
    with true <- MapSet.member?(grants, "diagnostics.v1"),
         {:ok, params} <- normalize("diagnose", params),
         :ok <- timely(ctx),
         {:ok, cut_ctx} <- context(ctx),
         {:ok, snapshot} <-
           Reader.read(cut_ctx, params["observation_id"], params["revision"], 10_000),
         {:ok, anchor} <- anchor(snapshot.revision.cut.epoch),
         :ok <- timely(ctx),
         {:ok, report, gaps} <-
           Projection.build(snapshot, params, anchor, options(ctx, cut_ctx)),
         :ok <- Reader.check(cut_ctx, snapshot.revision),
         :ok <- timely(ctx) do
      {:ok, report, gaps}
    else
      false -> {:error, :access_denied}
      error -> error
    end
  end

  def handle(_, _, _), do: {:error, :access_denied}

  defp options(ctx, cut_ctx) do
    index = Map.get_lazy(ctx, :source_index, &source_index/0)

    [
      build_id: get_in(ctx, [:identity, :build_id]),
      equality: cut_ctx[:equality] === true,
      paths: not is_nil(index),
      source_index: index,
      standalone: ctx[:standalone] === true
    ]
  end

  defp context(ctx) do
    case Map.get(ctx, :observation_context, Observation) do
      fun when is_function(fun, 1) ->
        fun.(ctx)

      module ->
        if Code.ensure_loaded?(module) and function_exported?(module, :context, 1),
          do: module.context(ctx),
          else: {:error, :unavailable}
    end
  end

  defp timely(ctx) do
    if System.monotonic_time(:millisecond) < ctx.deadline_ms, do: :ok, else: {:error, :timeout}
  end

  defp anchor(epoch) do
    case Store.ingress() do
      {:ok, %{epoch: ^epoch, anchor_utc: anchor}} -> {:ok, anchor}
      _ -> {:error, :recorder_restarted}
    end
  end
end
