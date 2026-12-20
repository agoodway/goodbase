defmodule GoodBaseWeb.Admin.ApiKeysLive do
  @moduledoc """
  Installation-wide admin API keys for the signed-in superadmin (`/admin/api-keys`).

  Keys are installation-only by default and call `superadmin: true` API actions
  without an account membership. When opted into cross-account access at
  creation, a key may also call supported account API actions by passing
  `X-Goodbase-Account: <slug>` on each request.
  """
  use GoodBaseWeb, :live_view

  alias GoodBase.Accounts
  alias GoodBase.Accounts.AdminApiKey
  alias GoodBase.Oauth.ScopeCatalog
  alias GoodBaseWeb.Format

  @scope_options [
    {"api:read", "Read", "Call read endpoints"},
    {"api:write", "Write", "Call endpoints that change data"}
  ]

  @expiry_options [
    {"In 30 days", "30"},
    {"In 90 days", "90"},
    {"In 1 year", "365"}
  ]
  @expiry_days %{"30" => 30, "90" => 90, "365" => 365}
  @default_expiry "30"

  @impl true
  def mount(_params, _session, socket) do
    {:ok, assign(socket, new_token: nil, revoke_key: nil)}
  end

  @impl true
  def handle_params(_params, _url, socket) do
    socket = load_keys(socket)

    case socket.assigns.live_action do
      :index ->
        {:noreply, assign(socket, page_title: "API keys")}

      :new ->
        {:noreply,
         assign(socket,
           page_title: "New admin API key",
           form: to_form(new_changeset(%{}), as: :api_key),
           expires_in: @default_expiry,
           scopes: ["api:read"],
           cross_account: false
         )}
    end
  end

  defp load_keys(socket) do
    assign(socket, :api_keys, Accounts.list_admin_keys(socket.assigns.current_scope))
  end

  defp new_changeset(params) do
    AdminApiKey.changeset(%AdminApiKey{}, params)
  end

  @impl true
  def handle_event("validate", %{"api_key" => %{} = params}, socket) do
    expires_in =
      if Map.has_key?(@expiry_days, params["expires_in"]),
        do: params["expires_in"],
        else: @default_expiry

    scopes = checked_scopes(params["scopes"])
    cross_account = params["cross_account"] == "true"

    attrs = %{
      name: params["name"],
      scopes: scopes,
      cross_account: cross_account,
      expires_at: expires_at(Map.fetch!(@expiry_days, expires_in))
    }

    form = attrs |> new_changeset() |> Map.put(:action, :validate) |> to_form(as: :api_key)

    {:noreply,
     assign(socket,
       form: form,
       expires_in: expires_in,
       scopes: scopes,
       cross_account: cross_account
     )}
  end

  def handle_event("save", %{"api_key" => %{} = params}, socket) do
    expires_in = params["expires_in"] || @default_expiry
    scopes = checked_scopes(params["scopes"])
    cross_account = params["cross_account"] == "true"

    with {:ok, days} <- Map.fetch(@expiry_days, expires_in),
         attrs = %{
           name: params["name"],
           scopes: scopes,
           cross_account: cross_account,
           expires_at: expires_at(days)
         },
         {:ok, {_api_key, token}} <-
           Accounts.create_admin_key(socket.assigns.current_scope, attrs) do
      {:noreply,
       socket
       |> assign(:new_token, token)
       |> push_patch(to: ~p"/admin/api-keys")}
    else
      {:error, %Ecto.Changeset{} = changeset} ->
        {:noreply,
         assign(socket,
           form: to_form(changeset, as: :api_key),
           expires_in: expires_in,
           scopes: scopes,
           cross_account: cross_account
         )}

      {:error, :unauthorized} ->
        {:noreply,
         socket
         |> put_flash(:error, "Superadmin access is required to create an admin API key.")
         |> push_patch(to: ~p"/admin/api-keys")}

      # An expiry the form does not offer.
      :error ->
        {:noreply, socket}
    end
  end

  def handle_event("dismiss_token", _params, socket) do
    {:noreply, assign(socket, :new_token, nil)}
  end

  def handle_event("ask_revoke", %{"id" => id}, socket) when is_binary(id) do
    {:noreply, assign(socket, :revoke_key, Enum.find(socket.assigns.api_keys, &(&1.id == id)))}
  end

  def handle_event("cancel_revoke", _params, socket) do
    {:noreply, assign(socket, :revoke_key, nil)}
  end

  def handle_event("revoke", %{"id" => id}, socket) do
    socket = assign(socket, :revoke_key, nil)

    case Accounts.revoke_admin_key(socket.assigns.current_scope, id) do
      {:ok, _api_key} ->
        {:noreply, socket |> load_keys() |> put_flash(:info, "Admin API key revoked.")}

      {:error, :unauthorized} ->
        {:noreply, put_flash(socket, :error, "Superadmin access is required.")}

      _ ->
        {:noreply, put_flash(socket, :error, "API key not found.")}
    end
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  defp checked_scopes(scopes) when is_list(scopes),
    do:
      Enum.filter(AdminApiKey.scopes(), &(&1 in scopes)) ++
        Enum.reject(scopes, &(&1 in ["" | AdminApiKey.scopes()]))

  defp checked_scopes(_scopes), do: []

  defp access_label(scopes) do
    case Enum.sort(scopes) do
      ["api:read"] -> "Read only"
      ["api:write"] -> "Write only"
      ["api:read", "api:write"] -> "Read and write"
      other -> Enum.join(other, ", ")
    end
  end

  defp expires_at(days), do: DateTime.add(DateTime.utc_now(:second), days, :day)

  defp status(%AdminApiKey{status: :revoked}), do: :revoked

  defp status(%AdminApiKey{expires_at: expires_at}) do
    if DateTime.after?(expires_at, DateTime.utc_now()), do: :active, else: :expired
  end

  @impl true
  def render(assigns) do
    assigns =
      assign(assigns,
        expiry_options: @expiry_options,
        scope_options: ScopeCatalog.key_options(:admin_api_key, @scope_options)
      )

    ~H"""
    <Layouts.admin
      flash={@flash}
      current_scope={@current_scope}
      title="API keys"
      active={:api_keys}
    >
      <:actions>
        <.button
          id="new-admin-api-key"
          patch={~p"/admin/api-keys/new"}
          variant="primary"
          size="sm"
          icon="hero-plus-mini"
        >
          New key
        </.button>
      </:actions>

      <div id="admin-api-keys-page" class="space-y-6">
        <p class="text-sm text-muted">
          Your installation-wide keys for calling superadmin API endpoints without an account
          membership. Opt-in cross-account keys also reach supported account endpoints with an
          explicit
          <.tag>X-Goodbase-Account</.tag>
          header.
          <.text_link id="admin-api-docs-link" href={~p"/api/v1/docs"}>API reference</.text_link>
        </p>

        <.table
          id="admin-api-keys"
          rows={@api_keys}
          row_id={&"admin-api-keys-#{&1.id}"}
          empty={@api_keys == []}
        >
          <:empty_state>
            <.empty_state id="admin-api-keys-empty" icon="hero-key" title="No admin API keys yet">
              Create a key for installation-wide automation without joining an account.
              <:actions>
                <.button patch={~p"/admin/api-keys/new"} variant="primary" size="sm">
                  New key
                </.button>
              </:actions>
            </.empty_state>
          </:empty_state>
          <:col :let={key} label="Name"><span class="font-medium">{key.name}</span></:col>
          <:col :let={key} label="Access">{access_label(key.scopes)}</:col>
          <:col :let={key} label="Accounts">
            <.status_badge
              id={"admin-api-key-accounts-#{key.id}"}
              kind={if(key.cross_account, do: "warning", else: "neutral")}
            >
              {if(key.cross_account, do: "All active accounts", else: "Installation only")}
            </.status_badge>
          </:col>
          <:col :let={key} label="Key">
            <.tag>{key.token_prefix}…</.tag>
          </:col>
          <:col :let={key} label="Status">
            <.status_badge id={"admin-api-key-status-#{key.id}"} kind={status_kind(status(key))}>
              {status_label(status(key))}
            </.status_badge>
          </:col>
          <:col :let={key} label="Last used">
            <span class="font-mono text-xs">{Format.timestamp(key.last_used_at, empty: "Never")}</span>
          </:col>
          <:col :let={key} label="Expires">
            <span class="font-mono text-xs">{Format.timestamp(key.expires_at)}</span>
          </:col>
          <:action :let={key}>
            <.button
              :if={status(key) == :active}
              id={"revoke-admin-#{key.id}"}
              type="button"
              variant="ghost"
              size="sm"
              icon="hero-no-symbol-mini"
              phx-click="ask_revoke"
              phx-value-id={key.id}
              aria-label={"Revoke #{key.name}"}
            >
              Revoke
            </.button>
          </:action>
        </.table>
      </div>
    </Layouts.admin>

    <.confirm_dialog
      :if={@revoke_key}
      id="revoke-admin-key"
      title="Revoke admin API key"
      confirm_label="Revoke key"
      on_confirm={JS.push("revoke", value: %{id: @revoke_key.id})}
      on_cancel="cancel_revoke"
    >
      Anything using <strong>{@revoke_key.name}</strong> stops working at once. This cannot be undone.
    </.confirm_dialog>

    <.editor_dialog
      :if={@live_action == :new}
      id="admin-api-key-modal"
      title="New admin API key"
      on_cancel={JS.patch(~p"/admin/api-keys")}
    >
      <.form for={@form} id="admin-api-key-form" phx-change="validate" phx-submit="save">
        <.input
          field={@form[:name]}
          type="text"
          label="Name"
          placeholder="Webhook automation"
          required
        />
        <.choice_group
          id="admin-api-key-scopes"
          legend="Access"
          name="api_key[scopes][]"
          options={
            for {value, label, hint} <- @scope_options,
                do: %{
                  id: "admin_api_key_scopes_#{String.replace(value, ":", "_")}",
                  value: value,
                  label: label,
                  description: hint
                }
          }
          selected={@scopes}
          allow_empty
          hint="Read and write scopes are checked independently on every request."
          errors={Enum.map(@form[:scopes].errors, &("Access " <> translate_error(&1)))}
        />
        <div class="space-y-2 mb-3">
          <.input
            field={@form[:cross_account]}
            type="checkbox"
            label="Allow access to all active accounts"
          />
          <.notice
            id="admin-api-key-cross-account-warning"
            kind={if(@cross_account, do: "warning", else: "info")}
          >
            No account membership is required. When enabled, this key can call supported account
            endpoints for any active account by sending
            <.tag>X-Goodbase-Account: &lt;slug&gt;</.tag>
            on each request. This cannot be changed
            after creation.
          </.notice>
        </div>
        <.input
          type="select"
          id="admin_api_key_expires_in"
          name="api_key[expires_in]"
          label="Expires"
          options={@expiry_options}
          value={@expires_in}
        />
        <.dialog_actions>
          <.button patch={~p"/admin/api-keys"} variant="ghost">Cancel</.button>
          <.button variant="primary" phx-disable-with="Creating...">Create key</.button>
        </.dialog_actions>
      </.form>
    </.editor_dialog>

    <.editor_dialog
      :if={@new_token}
      id="admin-api-key-token-modal"
      title="Your new admin API key"
      on_cancel="dismiss_token"
    >
      <.notice kind="warning" class="mb-4">Copy it now. It is not shown again.</.notice>
      <div class="flex items-start gap-2">
        <div class="min-w-0 flex-1">
          <.input
            id="admin-api-key-token"
            name="admin_api_key_token"
            value={@new_token}
            readonly
            aria-label="Admin API key"
            class="ui-input font-mono"
          />
        </div>
        <.copy_button
          id="copy-admin-api-key-token"
          value={@new_token}
          label="Copy the key"
          class="mt-2"
        />
      </div>
      <.dialog_actions>
        <.button id="dismiss-admin-api-key-token" variant="primary" phx-click="dismiss_token">
          Done
        </.button>
      </.dialog_actions>
    </.editor_dialog>
    """
  end

  defp status_kind(:active), do: "primary"
  defp status_kind(:revoked), do: "error"
  defp status_kind(:expired), do: "neutral"

  defp status_label(status), do: status |> Atom.to_string() |> String.capitalize()
end
