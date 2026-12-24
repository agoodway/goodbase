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

  alias GoodBase.Accounts.{Scope, User}
  alias GoodBase.Repo
  alias GoodBase.Setup.{Result, Step}

  @pending_statuses [:todo, :blocked, :error]
  @default_timeout 5_000

  @type report :: [%{key: atom(), label: String.t(), steps: [Step.t()]}]

  @doc "Runs every provider's checks. Pass `remote: false` to skip remote calls."
  @spec report(keyword()) :: report()
  def report(opts \\ []) do
    check(providers(), Keyword.put_new(opts, :remote, true))
  end

  defp check([], _opts), do: []

  defp check(providers, opts) do
    timeout = timeout()
    {:ok, supervisor} = Task.Supervisor.start_link()

    try do
      tasks =
        for {_key, mod} <- providers,
            do: Task.Supervisor.async_nolink(supervisor, fn -> safe_steps(mod, opts) end)

      results = Task.yield_many(tasks, timeout: timeout, on_timeout: :kill_task)

      Enum.zip_with(providers, results, fn {key, mod}, {_task, result} ->
        steps =
          case result do
            {:ok, steps} -> steps
            {:exit, _} -> [error_step("Check crashed")]
            nil -> [error_step("Check timed out after #{timeout} ms")]
          end

        %{key: key, label: safe_label(key, mod), steps: steps}
      end)
    after
      Supervisor.stop(supervisor)
    end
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
         :ok <- auto_step(provider_key, mod, step_id) do
      run_provider(mod, scope, step_id, params)
    end
  end

  defp run_provider(mod, scope, step_id, params) do
    mod.run(scope, step_id, params)
  catch
    _, _ -> {:error, :provider_failed}
  end

  @doc "Runs `report(remote: true)`, saves every step, and returns the report."
  @spec refresh() :: [map()]
  def refresh do
    now = DateTime.utc_now()
    report = report(remote: true)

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
      Repo.query!("LOCK TABLE setup_check_results IN SHARE ROW EXCLUSIVE MODE")

      unless Repo.exists?(from r in Result, where: r.checked_at > ^now) do
        Repo.insert_all(Result, rows,
          on_conflict: {:replace_all_except, [:provider, :step_id]},
          conflict_target: [:provider, :step_id]
        )

        Repo.delete_all(from r in Result, where: r.checked_at != ^now)
      end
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
      provider = Atom.to_string(key)
      merged = Enum.map(steps, &merge_saved(&1, saved[{provider, &1.id}]))
      %{entry | steps: include_failure(merged, saved[{provider, "provider"}])}
    end)
    |> pending()
  end

  defp include_failure(steps, %Result{status: :error, label: "Provider check"} = failure) do
    if Enum.any?(steps, &(&1.id == failure.step_id)), do: steps, else: [to_step(failure) | steps]
  end

  defp include_failure(steps, _), do: steps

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
    steps = mod.steps(opts)

    if is_list(steps) and Enum.all?(steps, &valid_step?/1) and
         Enum.uniq_by(steps, & &1.id) == steps do
      steps
    else
      [error_step("Check returned invalid steps")]
    end
  rescue
    e -> [error_step("Check crashed: #{inspect(e.__struct__)}")]
  catch
    _, _ -> [error_step("Check crashed")]
  end

  defp valid_step?(%Step{} = step) do
    is_binary(step.id) and is_binary(step.label) and is_boolean(step.required) and
      (is_nil(step.detail) or is_binary(step.detail)) and
      step.status in [:done, :todo, :blocked, :error, :unknown] and
      (step.action in [nil, :auto] or match?({:link, path} when is_binary(path), step.action))
  end

  defp valid_step?(_), do: false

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
    if Scope.superadmin?(scope) and
         Repo.exists?(from u in User, where: u.id == ^scope.user.id and u.superadmin),
       do: :ok,
       else: {:error, :unauthorized}
  end

  defp fetch_provider(key) do
    case List.keyfind(providers(), key, 0) do
      {^key, mod} -> {:ok, mod}
      nil -> {:error, :unknown_step}
    end
  end

  defp auto_step(key, mod, step_id) do
    [%{steps: steps}] = check([{key, mod}], remote: true)

    if Enum.any?(
         steps,
         &(&1.id == step_id and &1.action == :auto and &1.status in @pending_statuses)
       ),
       do: :ok,
       else: {:error, :unknown_step}
  end
end
