defmodule GoodBase.Payments.Portal do
  @moduledoc """
  Creates short-lived Stripe Customer Portal sessions (`POST /v1/billing_portal/sessions`)
  with `flow_data` deep links that return straight to `/dashboard/accounts/:slug/billing`.

  Every call requires `billing:manage` via `Authorization.permission_transaction/3`
  and refuses impersonated scopes.
  """

  alias GoodBase.Accounts.{Account, Scope}
  alias GoodBase.Authorization
  alias GoodBase.Payments
  alias GoodBase.Payments.{Audit, Customers, PriceCache}

  @type flow ::
          :home
          | :payment_method_update
          | :customer_update
          | :subscription_update
          | :subscription_update_confirm
          | :subscription_cancel
          | :subscription_pause

  @doc """
  Creates a Stripe Customer Portal session for `scope.account`.

  Options:
  - `:flow` — `:home` (default), `:payment_method_update`, `:customer_update`,
    `:subscription_update`, `:subscription_update_confirm`, `:subscription_cancel`,
    or `:subscription_pause`
  - `:return_url` — override redirect URL (defaults to `/dashboard/accounts/:slug/billing`)
  - `:price_id` / `:lookup_key` / `:quantity` — target item update for `:subscription_update_confirm` (single-item subscriptions only)
  - `:retention_coupon` — optional coupon ID for `:subscription_cancel` retention offer
  - `:configuration` — optional Stripe Portal configuration ID (`bpc_...`)
  - `:provider` — `GoodBase.Payments.Provider` override
  """
  @spec create_session(Scope.t(), flow(), keyword()) ::
          {:ok, %{id: String.t(), url: String.t()}} | {:error, term()}
  def create_session(scope, flow \\ :home, opts \\ [])

  def create_session(%Scope{impersonator: %{}}, _flow, _opts), do: {:error, :unauthorized}

  def create_session(%Scope{account: %Account{} = account} = scope, flow, opts) do
    provider = Keyword.get_lazy(opts, :provider, &Payments.provider/0)

    return_url =
      Keyword.get_lazy(opts, :return_url, fn ->
        GoodBaseWeb.Endpoint.url() <> "/dashboard/accounts/#{account.slug}/billing"
      end)

    with {:ok, flow_data} <-
           Authorization.permission_transaction(scope, "billing:manage", fn _resolved ->
             build_flow_data(flow, account.id, return_url, opts)
           end),
         {:ok, customer} <- Customers.ensure_customer(scope, opts) do
      submit_portal_session(scope, customer, flow, flow_data, return_url, provider, opts)
    end
  end

  def create_session(_scope, _flow, _opts), do: {:error, :unauthorized}

  @doc """
  Returns `true` when `subscription` can be updated via Stripe's Customer Portal
  `subscription_update` deep link (live subscriptions without metered items).
  """
  @spec can_update_subscription?(GoodBase.Payments.Subscription.t() | nil) :: boolean()
  def can_update_subscription?(%{items: items}) when is_list(items) do
    not Enum.any?(items, &(&1.role == :metered))
  end

  def can_update_subscription?(_), do: false

  defp submit_portal_session(scope, customer, flow, flow_data, return_url, provider, opts) do
    params =
      %{
        customer: customer.provider_customer_id,
        return_url: return_url
      }
      |> maybe_put(:flow_data, flow_data)
      |> maybe_put(:configuration, Keyword.get(opts, :configuration))

    req_opts = Keyword.take(opts, [:secret_key, :api_version, :base_url, :req_options])

    with {:ok, %{"id" => id, "url" => url}} <- provider.create_portal_session(params, req_opts) do
      Audit.portal_opened(scope, id, %{flow: flow})
      {:ok, %{id: id, url: url}}
    end
  end

  defp build_flow_data(:home, _account_id, _return_url, _opts), do: {:ok, nil}

  defp build_flow_data(:payment_method_update, _account_id, return_url, _opts) do
    {:ok, %{type: "payment_method_update", after_completion: redirect_completion(return_url)}}
  end

  defp build_flow_data(:customer_update, _account_id, return_url, _opts) do
    {:ok, %{type: "customer_update", after_completion: redirect_completion(return_url)}}
  end

  defp build_flow_data(:subscription_update, account_id, return_url, _opts) do
    with {:ok, sub} <- require_live_subscription(account_id),
         :ok <- ensure_portal_updatable(sub) do
      {:ok,
       %{
         type: "subscription_update",
         subscription_update: %{subscription: sub.provider_subscription_id},
         after_completion: redirect_completion(return_url)
       }}
    end
  end

  defp build_flow_data(:subscription_update_confirm, account_id, return_url, opts) do
    with {:ok, sub} <- require_live_subscription(account_id),
         {:ok, item} <- require_single_item(sub),
         {:ok, price_id} <- resolve_target_price_id(opts) do
      quantity = Keyword.get(opts, :quantity, item.quantity || 1)

      {:ok,
       %{
         type: "subscription_update_confirm",
         subscription_update_confirm: %{
           subscription: sub.provider_subscription_id,
           items: [%{id: item.provider_item_id, price: price_id, quantity: quantity}]
         },
         after_completion: redirect_completion(return_url)
       }}
    end
  end

  defp build_flow_data(:subscription_cancel, account_id, return_url, opts) do
    with {:ok, sub} <- require_live_subscription(account_id) do
      cancel_params =
        %{subscription: sub.provider_subscription_id}
        |> maybe_put_retention(Keyword.get(opts, :retention_coupon))

      {:ok,
       %{
         type: "subscription_cancel",
         subscription_cancel: cancel_params,
         after_completion: redirect_completion(return_url)
       }}
    end
  end

  defp build_flow_data(:subscription_pause, account_id, return_url, _opts) do
    with {:ok, sub} <- require_live_subscription(account_id) do
      {:ok,
       %{
         type: "subscription_pause",
         subscription_pause: %{subscription: sub.provider_subscription_id},
         after_completion: redirect_completion(return_url)
       }}
    end
  end

  defp build_flow_data(_other, _account_id, _return_url, _opts), do: {:error, :invalid_flow}

  defp require_live_subscription(account_id) do
    case Payments.live_subscription(account_id) do
      nil -> {:error, :no_active_subscription}
      sub -> {:ok, sub}
    end
  end

  defp ensure_portal_updatable(sub) do
    if can_update_subscription?(sub), do: :ok, else: {:error, :metered_subscription_not_supported}
  end

  defp require_single_item(%{items: [item]}), do: {:ok, item}
  defp require_single_item(_sub), do: {:error, :multi_item_subscription}

  defp resolve_target_price_id(opts) do
    cond do
      is_binary(opts[:price_id]) and opts[:price_id] != "" ->
        {:ok, opts[:price_id]}

      is_binary(opts[:lookup_key]) ->
        case PriceCache.fetch(opts[:lookup_key]) do
          {:ok, %{id: id}} -> {:ok, id}
          :error -> {:error, :price_not_cached}
        end

      true ->
        {:error, :missing_price_id}
    end
  end

  defp redirect_completion(return_url) do
    %{type: "redirect", redirect: %{return_url: return_url}}
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp maybe_put_retention(map, nil), do: map
  defp maybe_put_retention(map, ""), do: map

  defp maybe_put_retention(map, coupon) when is_binary(coupon) do
    Map.put(map, :retention, %{type: "coupon_offer", coupon_offer: %{coupon: coupon}})
  end
end
