defmodule GoodBase.Setup do
  @moduledoc """
  Setup checklists contributed by optional apps and plugins.

  Providers implement `GoodBase.Setup.Provider` and register with
  `config :goodbase, :setup_providers, key: Module`. Each provider runs in its
  own task with a 5 second timeout (`config :goodbase, GoodBase.Setup,
  provider_timeout: ms`); a crash or timeout becomes one `:error` step and never
  stops the report.

  `refresh/0` saves the latest result of every step, so `banner_pending/0` can
  count remote steps without making remote calls.
  """

  import Ecto.Query

  alias GoodBase.Accounts.Scope
  alias GoodBase.Repo
  alias GoodBase.Setup.{Result, Step}

  @pending_statuses [:todo, :blocked, :error]
  @default_timeout 5_000

  @type report :: [%{key: atom(), label: String.t(), steps: [Step.t()]}]

  @doc "Runs every provider's checks. Pass `remote: false` to skip remote calls."
  @spec report(keyword()) :: report()
  def report(opts \\ []) do
    opts = Keyword.put_new(opts, :remote, true)
    providers = providers()
    timeout = timeout()

    tasks = Enum.map(providers, fn {_key, mod} -> Task.async(fn -> safe_steps(mod, opts) end) end)

    providers
    |> Enum.zip(Task.yield_many(tasks, timeout: timeout, on_timeout: :kill_task))
    |> Enum.map(fn {{key, mod}, {_task, result}} ->
      steps =
        case result do
          {:ok, steps} -> steps
          nil -> [error_step("Check timed out after #{timeout} ms")]
        end

      %{key: key, label: safe_label(key, mod), steps: steps}
    end)
  end

  @doc "Required steps whose status needs attention, tagged with their provider key."
  @spec pending([map()]) :: [{atom(), Step.t()}]
  def pending(report) do
    for %{key: key, steps: steps} <- report,
        %Step{required: true, status: status} = step <- steps,
        status in @pending_statuses,
        do: {key, step}
  end

  @doc """
  Performs one `:auto` step as `scope`, which must be a superadmin. The step
  must be marked `:auto` in the provider's latest `steps/1`.
  """
  @spec run(Scope.t(), atom(), String.t(), map()) ::
          :ok | {:error, :unauthorized | :unknown_step | term()}
  def run(scope, provider_key, step_id, params) do
    with :ok <- authorize(scope),
         {:ok, mod} <- fetch_provider(provider_key),
         :ok <- auto_step(mod, step_id) do
      mod.run(scope, step_id, params)
    end
  end

  @doc "Runs `report(remote: true)`, saves every step, and returns the report."
  @spec refresh() :: [map()]
  def refresh do
    report = report(remote: true)
    now = DateTime.utc_now()

    rows =
      for %{key: key, steps: steps} <- report,
          {step, position} <- Enum.with_index(steps) do
        %{
          provider: Atom.to_string(key),
          step_id: step.id,
          label: step.label,
          position: position,
          status: step.status,
          detail: step.detail,
          required: step.required,
          checked_at: now
        }
      end

    Repo.transaction(fn ->
      if rows != [] do
        Repo.insert_all(Result, rows,
          on_conflict: {:replace_all_except, [:provider, :step_id]},
          conflict_target: [:provider, :step_id]
        )
      end

      Repo.delete_all(from r in Result, where: r.checked_at != ^now)
    end)

    report
  end

  @doc "The last saved report and when it ran; `checked_at` is nil before the first run."
  @spec cached() :: %{checked_at: DateTime.t() | nil, report: [map()]}
  def cached do
    rows = Repo.all(from r in Result, order_by: [r.provider, r.position])
    by_provider = Enum.group_by(rows, & &1.provider)

    report =
      for {key, mod} <- providers(), saved = by_provider[Atom.to_string(key)] do
        %{key: key, label: safe_label(key, mod), steps: Enum.map(saved, &to_step/1)}
      end

    checked_at = rows |> Enum.map(& &1.checked_at) |> Enum.max(DateTime, fn -> nil end)
    %{checked_at: checked_at, report: report}
  end

  @doc """
  `report(remote: false)` with each `:unknown` step replaced by its latest saved
  status, then `pending/1`. A remote step with no saved row stays `:unknown`.
  Never makes a remote call.
  """
  @spec banner_pending() :: [{atom(), Step.t()}]
  def banner_pending do
    saved =
      Map.new(Repo.all(Result), &{{&1.provider, &1.step_id}, &1})

    report(remote: false)
    |> Enum.map(fn %{key: key, steps: steps} = entry ->
      %{entry | steps: Enum.map(steps, &merge_saved(&1, saved[{Atom.to_string(key), &1.id}]))}
    end)
    |> pending()
  end

  defp merge_saved(%Step{status: :unknown} = step, %Result{} = row),
    do: %{step | status: row.status, detail: row.detail}

  defp merge_saved(step, _row), do: step

  defp to_step(%Result{} = row) do
    %Step{
      id: row.step_id,
      label: row.label,
      status: row.status,
      detail: row.detail,
      required: row.required
    }
  end

  defp providers do
    for {key, mod} <- Application.get_env(:goodbase, :setup_providers, []),
        mod not in [nil, false],
        do: {key, mod}
  end

  defp timeout do
    :goodbase
    |> Application.get_env(__MODULE__, [])
    |> Keyword.get(:provider_timeout, @default_timeout)
  end

  defp safe_steps(mod, opts) do
    case mod.steps(opts) do
      steps when is_list(steps) ->
        if Enum.all?(steps, &is_struct(&1, Step)),
          do: steps,
          else: [error_step("Check returned invalid steps")]

      _other ->
        [error_step("Check returned invalid steps")]
    end
  rescue
    e -> [error_step("Check crashed: #{Exception.message(e) |> String.slice(0, 200)}")]
  catch
    kind, reason -> [error_step("Check crashed: #{inspect({kind, reason}, limit: 5)}")]
  end

  defp safe_label(key, mod) do
    mod.label()
  rescue
    _ -> Atom.to_string(key)
  catch
    _, _ -> Atom.to_string(key)
  end

  defp error_step(detail),
    do: %Step{id: "provider", label: "Provider check", status: :error, detail: detail}

  defp authorize(scope) do
    if Scope.superadmin?(scope), do: :ok, else: {:error, :unauthorized}
  end

  defp fetch_provider(key) do
    case List.keyfind(providers(), key, 0) do
      {^key, mod} -> {:ok, mod}
      nil -> {:error, :unknown_step}
    end
  end

  defp auto_step(mod, step_id) do
    if Enum.any?(safe_steps(mod, remote: true), &(&1.id == step_id and &1.action == :auto)),
      do: :ok,
      else: {:error, :unknown_step}
  end
end
