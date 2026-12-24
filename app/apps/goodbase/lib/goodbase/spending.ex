defmodule GoodBase.Spending do
  @moduledoc """
  Shared provider exposure in integer USD nanodollars. Paid dispatch requires an explicit operation registry and enablement. See `docs/features/spending.md` for controls and recovery contracts.
  """
  import Ecto.Query
  alias GoodBase.Accounts.Scope
  alias GoodBase.Repo

  alias GoodBase.Spending.{
    Access,
    Call,
    Control,
    Execution,
    Gate,
    Ledger,
    Maintenance,
    Settlement,
    Window
  }

  @type result(value) :: {:ok, value} | {:error, atom()}
  @type receipt :: %{
          id: Ecto.UUID.t(),
          state: String.t(),
          revision: pos_integer(),
          period: Date.t(),
          units: map()
        }
  @type policy :: %{
          target: String.t(),
          revision: non_neg_integer(),
          window: String.t() | nil,
          limits: %{optional(String.t()) => non_neg_integer()},
          paused: boolean(),
          used: %{optional(String.t()) => integer()},
          reset_at: DateTime.t() | nil
        }
  @doc "Pins one execution to an authorized durable origin UUID."
  @spec open(Scope.t(), String.t(), Ecto.UUID.t()) :: result(Ecto.UUID.t())
  def open(scope, operation, origin), do: open(scope, operation, origin, nil)

  @doc "Requires an exact server-configured authority for delegated operations."
  @spec open(Scope.t(), String.t(), Ecto.UUID.t(), module() | nil) :: result(Ecto.UUID.t())
  def open(scope, operation, origin, authority),
    do: safe(fn -> Gate.open(scope, operation, origin, authority) end)

  @doc "Reserves and claims once. A duplicate only returns the current receipt."
  @spec call(Scope.t(), Ecto.UUID.t(), term(), term()) ::
          {:ok, term(), receipt()} | {:existing, receipt()} | {:error, atom(), map()}
  def call(scope, id, effect, request) do
    case safe(&Repo.in_transaction?/0) do
      true -> {:error, :transaction, %{}}
      false -> reserve(scope, id, effect, request)
      {:error, reason} -> {:error, reason, %{}}
    end
  end

  defp reserve(scope, id, effect, request) do
    case safe(fn -> Gate.reserve(scope, id, effect, request) end) do
      {:ok, {:reserved, call}} -> dispatch(scope, call, request)
      {:ok, existing} -> existing
      {:error, reason} -> denial(reason)
    end
  end

  defp dispatch(scope, call, request) do
    case safe(fn -> Gate.claim(scope, call, request) end) do
      {:ok, {sending, op}} ->
        send_once(sending, op, request)

      {:error, reason} ->
        safe(fn -> Settlement.cancel(call.id) end)
        denial(reason)
    end
  end

  defp denial({:period_limit, key, reset, window}) do
    safe(fn -> Ledger.alert("denied/" <> key) end)
    reason = if window == "daily", do: :daily_limit, else: :period_limit
    {:error, reason, %{reset_at: reset, window: window}}
  end

  defp denial(reason), do: {:error, reason, %{}}

  defp send_once(call, op, request) do
    result =
      safe(fn ->
        op.adapter.send_once(
          request,
          Map.merge(op.policy, %{maximum: call.quote["maximum"], timeout: op.timeout}),
          call.id
        )
      end)

    case safe(fn -> Settlement.finalize(call, result) end) do
      {:ok, {_, :unknown}} -> {:error, :uncertain, %{id: call.id}}
      {:ok, {final, outcome}} -> {:ok, outcome, Ledger.receipt(final)}
      _ -> {:error, :uncertain, %{id: call.id}}
    end
  end

  @doc "Returns a safe account receipt."
  @spec receipt(Scope.t(), Ecto.UUID.t()) :: result(receipt())
  def receipt(scope, id) do
    safe(fn ->
      Access.member(scope, "spending:view", fn fresh ->
        fetch_receipt(fresh, id)
      end)
    end)
  end

  defp fetch_receipt(fresh, id) do
    case Repo.one(from c in account_calls(fresh), where: c.id == ^id) do
      nil -> {:error, :not_found}
      call -> {:ok, Ledger.receipt(call)}
    end
  end

  @doc "Inclusive UTC dates, up to 31 days. Categories are disjoint."
  @spec usage(Scope.t(), map()) :: result(map())
  def usage(scope, %{from: %Date{} = first, to: %Date{} = last}) do
    if Date.diff(last, first) in 0..30 do
      safe(fn ->
        Access.member(scope, "spending:view", &summarize(&1, first, last))
      end)
    else
      {:error, :invalid}
    end
  end

  def usage(_, _), do: {:error, :invalid}

  defp summarize(fresh, first, last) do
    rows =
      Repo.all(
        from c in account_calls(fresh),
          where: c.period >= ^first and c.period <= ^last,
          select: {c.state, c.units}
      )

    totals =
      Enum.reduce(rows, %{}, fn {state, units}, acc ->
        k = if state in ["reserved", "sending"], do: "held", else: state
        Map.update(acc, k, units, &Ledger.add(&1, units))
      end)

    {:ok, %{as_of: Ledger.now(), totals: totals}}
  end

  defp account_calls(scope),
    do:
      from(c in Call,
        join: e in Execution,
        on: c.execution_id == e.id,
        where: e.account_id == ^scope.account.id
      )

  @doc """
  Creates or revises a control. Revision zero means unconfigured.

  Pass `window: "daily" | "weekly" | "monthly"` to choose the UTC period the
  limits cover. Omitting it keeps the control's current window, and a new
  control starts daily. Only an installation administrator may change a window.
  """
  @spec set_policy(Scope.t(), String.t(), non_neg_integer(), map(), String.t(), keyword()) ::
          result(pos_integer())
  def set_policy(actor, target, revision, limits, reason, opts \\ []) do
    change =
      case Keyword.fetch(opts, :window) do
        {:ok, window} -> %{limits: limits, window: window}
        :error -> %{limits: limits}
      end

    safe(fn -> Access.edit(actor, target, revision, change, reason) end)
  end

  @doc """
  Reads the control on `target`: its limits, window, paused flag and revision,
  the exposure counted so far in the current UTC period (`used`, including held
  and uncertain calls), and `reset_at`, when that period ends.

  An installation administrator may read any target. A member with
  `spending:view` may read `account/<id>`, `operation/<id>/<name>` and
  `rule/<id>/<rule>` for their current account. A target with no control reads
  as revision zero with empty limits, `window: nil` and `reset_at: nil`; pass
  the revision to `set_policy/6` or `pause/5`.
  """
  @spec policy(Scope.t(), String.t()) :: result(policy())
  def policy(scope, target),
    do: safe(fn -> Access.view(scope, target, fn -> read_policy(target) end) end)

  defp read_policy(target) do
    case Repo.get(Control, target) do
      nil ->
        {:ok,
         %{
           target: target,
           revision: 0,
           window: nil,
           limits: %{},
           paused: false,
           used: %{},
           reset_at: nil
         }}

      control ->
        bucket = Window.bucket(control, DateTime.to_date(Ledger.now()))
        {_, reset_at} = Window.reset(bucket)

        used =
          Repo.one(from b in "spending_buckets", where: b.key == ^bucket, select: b.exposure)

        {:ok,
         %{
           target: target,
           revision: control.revision,
           window: control.window,
           limits: control.limits,
           paused: control.paused,
           used: used || %{},
           reset_at: reset_at
         }}
    end
  end

  @doc "Serializes a stop or resume against dispatch."
  @spec pause(Scope.t(), String.t(), non_neg_integer(), boolean(), String.t()) ::
          result(pos_integer())
  def pause(actor, target, revision, paused, reason),
    do: safe(fn -> Access.edit(actor, target, revision, %{paused: paused}, reason) end)

  @doc "Applies authoritative per-call evidence or conservatively estimates the full hold."
  @spec resolve(
          Scope.t(),
          Ecto.UUID.t(),
          pos_integer(),
          :estimate | :unbilled | {:confirmed, map()},
          String.t(),
          String.t()
        ) :: result(receipt())
  def resolve(actor, id, revision, decision, evidence, reason),
    do: safe(fn -> Settlement.resolve(actor, id, revision, decision, evidence, reason) end)

  @default_enabled Mix.env() == :test

  @doc "Returns whether paid dispatch is enabled. Off by default outside tests."
  @spec enabled?() :: boolean()
  def enabled? do
    Keyword.get(Application.get_env(:goodbase, __MODULE__, []), :enabled, @default_enabled) ==
      true
  end

  @doc "Cancels expired reservations and marks overdue sends uncertain."
  @spec sweep() :: result(non_neg_integer())
  def sweep, do: safe(&Settlement.sweep/0)

  @doc "Leases one due uncertain call and looks up its idempotency key outside locks."
  @spec reconcile() :: result(:idle | :pending | :settled)
  def reconcile, do: outside(&Maintenance.reconcile/0)

  @doc "Leases one alert for the configured operator sink. Delivery is at least once."
  @spec deliver_alert() :: result(:idle | :delivered)
  def deliver_alert, do: outside(&Maintenance.deliver/0)

  @doc "Checks journal deltas and pauses on drift. Optional rebuild leaves admission paused."
  @spec verify(Scope.t(), boolean(), String.t()) :: result(:balanced | {:paused, pos_integer()})
  def verify(actor, repair?, reason),
    do: safe(fn -> Maintenance.verify(actor, repair?, reason) end)

  defp outside(fun) do
    if Repo.in_transaction?(), do: {:error, :transaction}, else: safe(fun)
  end

  defp safe(fun) do
    fun.()
  rescue
    Ecto.Query.CastError -> {:error, :not_found}
    _ -> {:error, :unavailable}
  catch
    :exit, _ -> {:error, :unavailable}
  end
end
