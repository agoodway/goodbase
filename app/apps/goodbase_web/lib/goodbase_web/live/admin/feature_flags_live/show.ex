defmodule GoodBaseWeb.Admin.FeatureFlagsLive.Show do
  @moduledoc """
  One feature flag and the accounts it is on for while it is off for everyone
  else. A superadmin adds an account by its slug and removes one from the list.

  An unknown or malformed id answers 404.
  """
  use GoodBaseWeb, :live_view

  alias GoodBase.Accounts
  alias GoodBase.FeatureFlags

  @impl true
  def mount(%{"id" => id}, _session, socket) do
    case FeatureFlags.get_flag(id) do
      {:ok, flag} ->
        {:ok,
         socket
         |> assign(page_title: flag.name, flag: flag)
         |> assign_form("")
         |> load_accounts()}

      {:error, :not_found} ->
        raise GoodBaseWeb.NotFoundError
    end
  end

  defp load_accounts(socket),
    do: assign(socket, :accounts, FeatureFlags.list_flag_accounts(socket.assigns.flag))

  defp assign_form(socket, slug, errors \\ []),
    do: assign(socket, :form, to_form(%{"slug" => slug}, as: :account, errors: errors))

  @impl true
  def handle_event("add", %{"account" => %{"slug" => slug}}, socket) when is_binary(slug) do
    slug = String.trim(slug)

    with %Accounts.Account{} = account <- Accounts.get_account_by_slug(slug),
         {:ok, account} <- FeatureFlags.add_account(socket.assigns.flag, account) do
      {:noreply,
       socket
       |> assign_form("")
       |> load_accounts()
       |> put_flash(:info, "#{socket.assigns.flag.name} is on for #{account.name}.")}
    else
      nil ->
        {:noreply, assign_form(socket, slug, slug: {"no account has this slug", []})}

      {:error, %Ecto.Changeset{}} ->
        {:noreply, flag_gone(socket)}
    end
  end

  def handle_event("remove", %{"id" => account_id}, socket) do
    :ok = FeatureFlags.remove_account(socket.assigns.flag, account_id)
    {:noreply, load_accounts(socket)}
  end

  # Forged or malformed events end here.
  def handle_event(_event, _params, socket), do: {:noreply, socket}

  defp flag_gone(socket) do
    socket
    |> put_flash(:error, "Flag not found.")
    |> push_navigate(to: ~p"/admin/feature-flags")
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.admin
      flash={@flash}
      current_scope={@current_scope}
      title="Feature flag"
      active={:feature_flags}
    >
      <:actions>
        <.link id="feature-flag-back" navigate={~p"/admin/feature-flags"} class="btn btn-ghost">
          <.icon name="hero-arrow-left" class="size-4" /> All flags
        </.link>
      </:actions>

      <div class="space-y-1">
        <p class="flex items-center gap-3">
          <span id="feature-flag-name" class="font-mono text-base">{@flag.name}</span>
          <span
            id="feature-flag-global-state"
            class={[
              "rounded-full px-2 py-0.5 text-xs font-medium",
              if(@flag.enabled,
                do: "bg-success/15 text-success",
                else: "bg-base-300/60 text-base-content/70"
              )
            ]}
          >
            {if @flag.enabled, do: "On for everyone", else: "Off for everyone else"}
          </span>
        </p>
        <p :if={@flag.description} class="text-sm text-base-content/70">{@flag.description}</p>
      </div>

      <div
        :if={@flag.enabled}
        id="feature-flag-on-notice"
        class="flex items-center gap-2 rounded-lg border border-info/40 bg-info/10 px-4 py-3 text-sm"
      >
        <.icon name="hero-information-circle" class="size-5 shrink-0 text-info" />
        This flag is on for every account, so the list below changes nothing until it is switched off.
      </div>

      <section class="space-y-3">
        <div>
          <h2 class="text-base font-semibold tracking-tight">Accounts</h2>
          <p class="mt-0.5 text-sm text-base-content/50">
            The flag is on for these accounts whatever its global state.
          </p>
        </div>

        <.form
          for={@form}
          id="feature-flag-account-form"
          phx-submit="add"
          class="flex flex-wrap items-start gap-x-3 rounded-xl border border-base-300/60 bg-base-100 px-5 pt-4 pb-2"
        >
          <div class="w-full max-w-xs">
            <.input
              field={@form[:slug]}
              placeholder="acme-corp"
              autocomplete="off"
              aria-label="Account slug"
            />
          </div>
          <.button id="add-feature-flag-account" variant="primary" phx-disable-with="Adding...">
            Add account
          </.button>
        </.form>

        <div
          :if={@accounts == []}
          id="feature-flag-accounts-empty"
          class="rounded-xl border border-base-300/60 bg-base-100 px-4 py-8 text-center text-sm text-base-content/60"
        >
          No accounts. Add one by its slug.
        </div>

        <div
          :if={@accounts != []}
          class="overflow-x-auto rounded-xl border border-base-300/60 bg-base-100"
        >
          <.table
            id="feature-flag-accounts"
            rows={@accounts}
            row_id={&"feature-flag-account-#{&1.id}"}
          >
            <:col :let={account} label="Account">
              <span class="font-medium">{account.name}</span>
            </:col>
            <:col :let={account} label="Slug">
              <span class="font-mono text-xs text-base-content/70">{account.slug}</span>
            </:col>
            <:action :let={account}>
              <.link
                id={"remove-feature-flag-account-#{account.id}"}
                phx-click="remove"
                phx-value-id={account.id}
                class="inline-flex items-center gap-1.5 text-sm font-normal text-base-content/60 transition-colors hover:text-error"
              >
                <.icon name="hero-x-mark-mini" class="size-3.5" /> Remove
              </.link>
            </:action>
          </.table>
        </div>
      </section>
    </Layouts.admin>
    """
  end
end
