defmodule GoodBase.PaymentsWeb.RequireSubscription do
  @moduledoc """
  LiveView `on_mount` hook and Plug paywall backed by
  `GoodBase.Payments.Entitlements`.

  ## LiveView usage

      on_mount {GoodBase.PaymentsWeb.RequireSubscription, :active}
      on_mount {GoodBase.PaymentsWeb.RequireSubscription, plans: ["team", "scale"]}

  ## Plug usage

      plug GoodBase.PaymentsWeb.RequireSubscription, requirement: :active
      plug GoodBase.PaymentsWeb.RequireSubscription, plan: "scale"
      plug GoodBase.PaymentsWeb.RequireSubscription, plans: ["team", "scale"]
      plug GoodBase.PaymentsWeb.RequireSubscription, requirement: [plans: ["team", "scale"]]

  Unentitled accounts are redirected to `/dashboard/accounts/:account_slug/billing`
  when the viewer holds `billing:view`, or to `/dashboard/accounts/:account_slug`
  with an actionable message otherwise. Raises `ArgumentError` if mounted or
  called before `:current_account` is loaded.
  """

  @behaviour Plug

  import Phoenix.Controller, only: [put_flash: 3, redirect: 2]
  import Plug.Conn, only: [halt: 1]

  alias GoodBase.Authorization
  alias GoodBase.Payments.Entitlements
  alias Phoenix.LiveView

  @default_message "An active subscription is required to access this feature."
  @contact_admin_suffix " Contact an account owner or admin to update billing."

  @doc "LiveView `on_mount` callback checking `GoodBase.Payments.Entitlements.entitled?/2`."
  @spec on_mount(
          :active | {:plan, String.t() | atom()} | keyword(),
          map(),
          map(),
          LiveView.Socket.t()
        ) :: {:cont, LiveView.Socket.t()} | {:halt, LiveView.Socket.t()}
  def on_mount(requirement, _params, _session, socket) do
    case socket.assigns[:current_account] do
      %{id: account_id, slug: slug} when is_binary(account_id) and is_binary(slug) ->
        if Entitlements.entitled?(account_id, requirement) do
          {:cont, socket}
        else
          {path, message} =
            denial_redirect(socket.assigns[:current_scope], slug, @default_message)

          socket =
            socket
            |> LiveView.put_flash(:error, message)
            |> LiveView.redirect(to: path)

          {:halt, socket}
        end

      _ ->
        raise ArgumentError,
              "GoodBase.PaymentsWeb.RequireSubscription needs an account: " <>
                "run it after :load_account_context"
    end
  end

  @impl Plug
  @doc """
  Initializes plug options.

  Accepts `:requirement` (default `:active`), `:plan`, `:plans`, and `:message`.
  Raises `ArgumentError` on unknown or conflicting keys.
  """
  @spec init(keyword()) :: keyword()
  def init(opts) when is_list(opts) do
    validated = Keyword.validate!(opts, [:requirement, :plan, :plans, :message])
    requirement = resolve_plug_requirement!(validated)

    [
      requirement: requirement,
      message: Keyword.get(validated, :message, @default_message)
    ]
  end

  @impl Plug
  @doc "Redirects unentitled account requests to billing (or account home without `billing:view`)."
  @spec call(Plug.Conn.t(), keyword()) :: Plug.Conn.t()
  def call(conn, opts) do
    case conn.assigns[:current_account] do
      %{id: account_id, slug: slug} when is_binary(account_id) and is_binary(slug) ->
        if Entitlements.entitled?(account_id, Keyword.fetch!(opts, :requirement)) do
          conn
        else
          {path, message} =
            denial_redirect(conn.assigns[:current_scope], slug, Keyword.fetch!(opts, :message))

          conn
          |> put_flash(:error, message)
          |> redirect(to: path)
          |> halt()
        end

      _ ->
        raise ArgumentError,
              "GoodBase.PaymentsWeb.RequireSubscription needs an account: " <>
                "run it after :load_account"
    end
  end

  defp resolve_plug_requirement!(opts) do
    provided =
      [:requirement, :plan, :plans]
      |> Enum.filter(&Keyword.has_key?(opts, &1))

    case provided do
      [] ->
        :active

      [:requirement] ->
        Keyword.fetch!(opts, :requirement)

      [:plan] ->
        {:plan, Keyword.fetch!(opts, :plan)}

      [:plans] ->
        [plans: Keyword.fetch!(opts, :plans)]

      multiple ->
        raise ArgumentError,
              "GoodBase.PaymentsWeb.RequireSubscription accepts at most one of " <>
                ":requirement, :plan, or :plans, got: #{inspect(multiple)}"
    end
  end

  defp denial_redirect(scope, slug, message) do
    if is_map(scope) and Authorization.can?(scope, "billing:view") do
      {"/dashboard/accounts/#{slug}/billing", message}
    else
      {"/dashboard/accounts/#{slug}", message <> @contact_admin_suffix}
    end
  end
end
