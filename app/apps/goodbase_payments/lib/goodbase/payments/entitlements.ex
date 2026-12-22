defmodule GoodBase.Payments.Entitlements do
  @moduledoc """
  Local entitlement and paywall checks backed by mirrored billing state and
  `GoodBase.Payments.Catalog`.

  Never calls Stripe on the request path. Products check plan access here or
  rely on the assigned `GoodBase.AccountProfiles` profile and `GoodBase.Usage`
  limits synchronized by `GoodBase.Payments.Sync`.
  """

  alias GoodBase.Payments
  alias GoodBase.Payments.{Catalog, Status}

  @doc """
  Returns `true` when `account_id` currently has paid subscription access at
  `opts[:now]` (default `DateTime.utc_now/0`).
  """
  @spec access?(String.t(), keyword()) :: boolean()
  def access?(account_id, opts \\ []) when is_binary(account_id) do
    config = Keyword.get_lazy(opts, :config, &Payments.config/0)
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
    grace_days = Keyword.get(config, :past_due_grace_days, 7)

    account_id
    |> Payments.live_subscription()
    |> Status.access?(now, past_due_grace_days: grace_days)
  end

  @doc """
  Returns the effective plan key for `account_id`: the active paid subscription's
  `plan_key` when `access?/2` is `true`, otherwise the configured `:free_plan`
  key (or `nil`).
  """
  @spec plan_key(String.t(), keyword()) :: String.t() | nil
  def plan_key(account_id, opts \\ []) when is_binary(account_id) do
    config = Keyword.get_lazy(opts, :config, &Payments.config/0)
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
    grace_days = Keyword.get(config, :past_due_grace_days, 7)

    case Payments.live_subscription(account_id) do
      %{plan_key: key} = sub when is_binary(key) ->
        if Status.access?(sub, now, past_due_grace_days: grace_days) do
          key
        else
          free_plan_key(config)
        end

      _ ->
        free_plan_key(config)
    end
  end

  @doc """
  Returns `true` when `account_id`'s effective plan key matches `plan_or_plans`
  (a string, atom, or list of strings/atoms).
  """
  @spec on_plan?(String.t(), String.t() | atom() | [String.t() | atom()], keyword()) :: boolean()
  def on_plan?(account_id, plan_or_plans, opts \\ []) when is_binary(account_id) do
    allowed =
      plan_or_plans
      |> List.wrap()
      |> Enum.map(&to_string/1)

    case plan_key(account_id, opts) do
      nil -> false
      current -> current in allowed
    end
  end

  @doc """
  Checks whether `account_id` satisfies a paywall requirement:

  - `:active` — any subscription granting paid-plan access (`access?/2`)
  - `{:plan, key}` / `[plan: key]` / `[plans: keys]` — effective plan matches
    one of the given plan keys
  """
  @spec entitled?(String.t(), :active | {:plan, String.t() | atom()} | keyword(), keyword()) ::
          boolean()
  def entitled?(account_id, requirement, opts \\ [])

  def entitled?(account_id, :active, opts) when is_binary(account_id) do
    access?(account_id, opts)
  end

  def entitled?(account_id, {:plan, plan}, opts) when is_binary(account_id) do
    on_plan?(account_id, plan, opts)
  end

  def entitled?(account_id, req_opts, opts) when is_binary(account_id) and is_list(req_opts) do
    cond do
      Keyword.has_key?(req_opts, :plans) ->
        on_plan?(account_id, Keyword.fetch!(req_opts, :plans), opts)

      Keyword.has_key?(req_opts, :plan) ->
        on_plan?(account_id, Keyword.fetch!(req_opts, :plan), opts)

      true ->
        access?(account_id, opts)
    end
  end

  defp free_plan_key(config) do
    case Catalog.free_plan(config) do
      %{key: key} -> key
      nil -> nil
    end
  end
end
