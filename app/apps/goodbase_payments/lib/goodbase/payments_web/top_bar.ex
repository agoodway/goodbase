defmodule GoodBase.PaymentsWeb.TopBar do
  @moduledoc """
  Dashboard top-bar widget showing dunning alerts when an account's subscription
  is `:past_due`, `:unpaid`, or `:paused`.

  Register via:

      config :goodbase_web, :dashboard_top_bar,
        payments: {GoodBase.PaymentsWeb.TopBar, :billing_banner}
  """
  use GoodBase.PaymentsWeb, :html

  alias GoodBase.Authorization
  alias GoodBase.Payments.Queries

  @doc """
  Renders a compact billing alert in the dashboard top bar when the active
  account is `:past_due`, `:unpaid`, or `:paused` and the viewer has
  `billing:view`. Renders nothing otherwise.
  """
  @spec billing_banner(map()) :: Phoenix.LiveView.Rendered.t()
  def billing_banner(assigns) do
    banner = resolve_banner(assigns[:current_scope], assigns[:current_account])
    assigns = assign(assigns, :banner, banner)

    ~H"""
    <.link
      :if={@banner && @banner.kind == :past_due && @banner.external?}
      id="payments-top-bar-past-due"
      href={@banner.href}
      aria-label="Payment failed, pay invoice"
      title="Payment failed, pay invoice"
      class="inline-flex h-7 items-center gap-1.5 rounded-sm border border-error/60 bg-error/10 px-2 text-xs font-medium text-base-content transition-colors hover:bg-error/20 sm:px-2.5"
    >
      <.icon name="hero-exclamation-triangle-mini" class="size-3.5 shrink-0 text-error" />
      <span class="hidden whitespace-nowrap sm:inline">Payment failed, pay invoice</span>
    </.link>
    <.link
      :if={@banner && @banner.kind == :past_due && not @banner.external?}
      id="payments-top-bar-past-due"
      navigate={@banner.href}
      aria-label="Payment failed, pay invoice"
      title="Payment failed, pay invoice"
      class="inline-flex h-7 items-center gap-1.5 rounded-sm border border-error/60 bg-error/10 px-2 text-xs font-medium text-base-content transition-colors hover:bg-error/20 sm:px-2.5"
    >
      <.icon name="hero-exclamation-triangle-mini" class="size-3.5 shrink-0 text-error" />
      <span class="hidden whitespace-nowrap sm:inline">Payment failed, pay invoice</span>
    </.link>
    <.link
      :if={@banner && @banner.kind == :paused}
      id="payments-top-bar-paused"
      navigate={@banner.href}
      aria-label="Plan paused"
      title="Plan paused"
      class="inline-flex h-7 items-center gap-1.5 rounded-sm border border-warning/60 bg-warning/10 px-2 text-xs font-medium text-base-content transition-colors hover:bg-warning/20 sm:px-2.5"
    >
      <.icon name="hero-pause-circle-mini" class="size-3.5 shrink-0 text-warning" />
      <span class="hidden whitespace-nowrap sm:inline">Plan paused</span>
    </.link>
    """
  end

  defp resolve_banner(scope, %{id: account_id, slug: slug})
       when is_map(scope) and is_binary(account_id) and is_binary(slug) do
    if Authorization.can?(scope, "billing:view") do
      account_id
      |> Queries.top_bar_banner_state()
      |> banner_for_state(slug)
    else
      nil
    end
  end

  defp resolve_banner(_scope, _account), do: nil

  defp banner_for_state(%{status: :past_due, hosted_invoice_url: url}, _slug)
       when is_binary(url) and url != "" do
    %{kind: :past_due, href: url, external?: true}
  end

  defp banner_for_state(%{status: :past_due}, slug) do
    %{kind: :past_due, href: "/dashboard/accounts/#{slug}/billing", external?: false}
  end

  defp banner_for_state(%{status: status}, slug) when status in [:unpaid, :paused] do
    %{kind: :paused, href: "/dashboard/accounts/#{slug}/billing", external?: false}
  end

  defp banner_for_state(_state, _slug), do: nil
end
