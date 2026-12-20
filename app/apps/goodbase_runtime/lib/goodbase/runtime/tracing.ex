defmodule GoodBase.Runtime.Tracing do
  @moduledoc "Opt-in local trace composition for one supervised recorder generation."

  alias GoodBase.Runtime.{BuildManifest, Local, ProcessRefs, SourceIndex}
  alias GoodBase.Runtime.Observation.{Attachments, Views}
  alias GoodBase.Runtime.Observation.Recorder.Service
  alias GoodBase.Runtime.Tracing.{Backend, Manager}

  @doc "Bind the capability, recorder sink and manager from the same trusted startup options."
  @spec composition() :: map()
  def composition do
    opts = Application.get_env(:goodbase_runtime, __MODULE__, [])

    with true <- Keyword.keyword?(opts) and Local.build?(),
         {:ok, config} <- Keyword.validate(opts, [:enabled, :applications]),
         true <- config[:enabled] == true,
         apps when is_list(apps) and apps != [] <- config[:applications],
         true <- Enum.all?(apps, &is_atom/1) and Backend.supported?(),
         index = index(apps),
         true <- map_size(index.modules) > 0 do
      enabled(index)
    else
      _ -> %{features: [], observation: [], children: []}
    end
  end

  defp index(apps) do
    SourceIndex.new(
      trusted_apps: apps,
      selected_apps: Application.get_env(:goodbase, :active_apps, []),
      repo_root: BuildManifest.roots(),
      build_root: Path.expand("../..", Application.app_dir(:goodbase_runtime))
    )
  end

  defp enabled(index) do
    fence = :atomics.new(1, [])
    modules = MapSet.new(index.modules, fn {_, {_, module}} -> module end)
    eligible = &eligible?(&1, modules)

    manager = [
      enabled: true,
      fence: fence,
      index: index,
      sink: Attachments,
      recorder: Attachments,
      eligible?: eligible
    ]

    %{
      features: [{"trace.v1", Manager}],
      observation: [
        store: [trace_sink: Attachments],
        attachments: [target?: &target?(&1, &2, eligible), fence: fence, finalize_us: 250_000]
      ],
      children: [{Manager, manager}]
    }
  end

  # proc_lib workers (including connected LiveViews) publish the callback MFA.
  # Never retrieve the entire process dictionary or infer ownership from a name.
  defp eligible?(pid, modules) do
    case :erlang.process_info(pid, :initial_call) do
      {:initial_call, {:proc_lib, _, _}} ->
        case :erlang.process_info(pid, {:dictionary, :"$initial_call"}) do
          {_, {module, _, _}} -> MapSet.member?(modules, module)
          _ -> false
        end

      {:initial_call, {module, _, _}} ->
        MapSet.member?(modules, module)

      _ ->
        false
    end
  end

  defp target?(view, ref, eligible) do
    with {:ok, service} <- Service.current(),
         ctx = %{profile: :dev_local, identity: service, grants: MapSet.new(["inspection.v1"])},
         {:ok, pid} <- ProcessRefs.resolve(ctx, ref),
         true <- eligible.(pid) do
      is_nil(view) or Views.bound?(service.views, service.epoch, view, pid)
    else
      _ -> false
    end
  end
end
