defmodule GoodBase.InstrumentationSync do
  @moduledoc """
  Scenarios for the caller cost of `GoodBase.Instrumentation` with no subscriber.

  The benchmark tool passes `run/1` a function that measures scenarios over
  inputs. Checks are `{id, scope, expected, observed}`, taken outside timing.
  """
  alias GoodBase.Accounts.{Account, AccountUser, Scope, User}
  alias GoodBase.Instrumentation

  @events [:goodbase, :operation]

  @doc "Wrapper and bare pairs to subtract."
  def deltas, do: [{"core_unattached", "control_bare"}, {"core_unattached", "placebo_bare"}]

  @doc "Measures the bare callback twice and the unattached wrapper."
  def run(measure) do
    start()
    inputs = inputs()

    # Two labels for one function show how far identical code drifts.
    scenarios = [
      {"control_bare", &bare/1},
      {"placebo_bare", &bare/1},
      {"core_unattached", &operation/1}
    ]

    before = {"handlers.none", "core/before", 0, length(handlers())}
    {result, _points, unchanged} = measure(measure, scenarios, inputs)

    checks =
      [before, {"handlers.none", "core/after", 0, length(handlers())}] ++
        unchanged ++ boundary("core")

    {result, checks}
  end

  @doc "Starts what a call needs, and nothing that opens a socket or a database."
  def start do
    {:ok, _} = Application.ensure_all_started([:telemetry, :ecto])
    :ok
  end

  def inputs do
    user = %User{id: Ecto.UUID.generate(), confirmed_at: ~N[2026-01-01 00:00:00]}
    account = %Account{id: Ecto.UUID.generate(), status: :active}

    scope = %Scope{
      user: user,
      account: account,
      account_user: %AccountUser{
        id: Ecto.UUID.generate(),
        account_id: account.id,
        user_id: user.id
      }
    }

    for {name, term} <- [
          {"valid_ok", {:ok, :member}},
          {"invalid_changeset", {:error, %Ecto.Changeset{valid?: false}}}
        ] do
      {name, %{scope: scope, expected: term, callback: fn -> term end}}
    end
  end

  def bare(input), do: input.callback.()

  def operation(input) do
    Instrumentation.operation(
      input.scope,
      "members.invite",
      [classify: &invite_outcome/1],
      input.callback
    )
  end

  @doc "Runs `measure`, comparing every scenario's return term before and after."
  def measure(measure, scenarios, inputs) do
    before = changed(scenarios, inputs)
    {result, points} = measure.(scenarios, inputs)
    changed = before ++ changed(scenarios, inputs)

    checks =
      for {name, _} <- scenarios, {input, _} <- inputs do
        scope = "#{name}/#{input}"
        observed = if scope in changed, do: "changed", else: "unchanged"
        {"result.unchanged", scope, "unchanged", observed}
      end

    {result, points, checks}
  end

  defp changed(scenarios, inputs) do
    for {name, fun} <- scenarios,
        {input_name, input} <- inputs,
        fun.(input) !== expected(name, input),
        do: "#{name}/#{input_name}"
  end

  defp expected(name, input), do: get_in(input, [:returns, name]) || input.expected

  @doc "Attached operation subscribers as `id event` labels."
  def handlers do
    @events
    |> :telemetry.list_handlers()
    |> Enum.map(&"#{inspect(&1.id)} #{List.last(&1.event_name)}")
    |> Enum.sort()
  end

  @doc "Checks that Goodbase never started and that the pinned build label is compiled in."
  def boundary(scope) do
    running =
      for {app, _, _} <- Application.started_applications(),
          name = Atom.to_string(app),
          String.starts_with?(name, "goodbase"),
          do: name

    processes =
      for module <- [GoodBase.Repo, GoodBaseWeb.Endpoint],
          Process.whereis(module),
          do: inspect(module)

    [
      {"goodbase.not_started", scope, [], running ++ processes},
      {"build.id", scope, System.fetch_env!("GOODBASE_BUILD_ID"), Instrumentation.build_id()}
    ]
  end

  # Mirrors the private classifier in GoodBase.Accounts, whose cost is part of the call.
  defp invite_outcome({:ok, _}), do: :success
  defp invite_outcome({:error, :unauthorized}), do: :rejected
  defp invite_outcome({:error, :not_found}), do: :invalid
  defp invite_outcome({:error, %Ecto.Changeset{}}), do: :invalid
  defp invite_outcome({:error, {:invitation_hook, _}}), do: :unknown
  defp invite_outcome({:error, _}), do: :failed
end
