defmodule GoodBaseWeb.ApiKeysLive do
  @moduledoc """
  The signed-in member's API keys for the current account.

  Needs `api_keys:manage`. A member sees and revokes only their own keys: a
  key acts as the member who made it. A new key's token is shown once, right
  after it is created, and is never readable again.
  """
  use GoodBaseWeb, :live_view

  alias GoodBase.Accounts
  alias GoodBase.Accounts.ApiKey

  on_mount {GoodBaseWeb.UserAuth, {:require_permission, "api_keys:manage"}}

  @expiry_options [
    {"Never", ""},
    {"In 30 days", "30"},
    {"In 90 days", "90"},
    {"In 1 year", "365"}
  ]
  @expiry_days %{"" => nil, "30" => 30, "90" => 90, "365" => 365}

  @impl true
  def mount(_params, _session, socket) do
    {:ok, assign(socket, active_nav: :api_keys, new_token: nil)}
  end

  @impl true
  def handle_params(_params, _url, socket) do
    path = keys_path(socket.assigns.current_account)
    socket = socket |> assign(:keys_path, path) |> load_keys()

    case socket.assigns.live_action do
      :index ->
        {:noreply, assign(socket, page_title: "API keys", breadcrumbs: [%{label: "API keys"}])}

      :new ->
        {:noreply,
         assign(socket,
           page_title: "New API key",
           breadcrumbs: [%{label: "API keys", to: path}, %{label: "New API key"}],
           form: to_form(ApiKey.changeset(%ApiKey{}, %{})),
           expires_in: ""
         )}
    end
  end

  defp load_keys(socket) do
    assign(socket, :api_keys, Accounts.list_api_keys(membership(socket)))
  end

  defp membership(socket), do: socket.assigns.current_scope.account_user

  defp keys_path(account), do: ~p"/dashboard/accounts/#{account.slug}/api-keys"

  @impl true
  def handle_event("save", %{"api_key" => %{} = params}, socket) do
    expires_in = params["expires_in"] || ""

    with {:ok, days} <- Map.fetch(@expiry_days, expires_in),
         attrs = %{
           name: params["name"],
           type: params["type"] || "public",
           expires_at: expires_at(days)
         },
         {:ok, {_api_key, token}} <- Accounts.create_api_key(membership(socket), attrs) do
      {:noreply, socket |> assign(:new_token, token) |> push_patch(to: socket.assigns.keys_path)}
    else
      {:error, %Ecto.Changeset{} = changeset} ->
        {:noreply, assign(socket, form: to_form(changeset), expires_in: expires_in)}

      # An expiry the form does not offer.
      :error ->
        {:noreply, socket}
    end
  end

  def handle_event("dismiss_token", _params, socket) do
    {:noreply, assign(socket, :new_token, nil)}
  end

  def handle_event("revoke", %{"id" => id}, socket) do
    with {:ok, api_key} <- Accounts.get_api_key(membership(socket), id),
         {:ok, _api_key} <- Accounts.revoke_api_key(api_key) do
      {:noreply, socket |> load_keys() |> put_flash(:info, "API key revoked.")}
    else
      _ -> {:noreply, put_flash(socket, :error, "API key not found.")}
    end
  end

  # Forged or malformed events end here.
  def handle_event(_event, _params, socket), do: {:noreply, socket}

  defp expires_at(nil), do: nil
  defp expires_at(days), do: DateTime.add(DateTime.utc_now(:second), days, :day)

  defp status(%ApiKey{status: :revoked}), do: :revoked

  defp status(%ApiKey{expires_at: %DateTime{} = expires_at}) do
    if DateTime.compare(expires_at, DateTime.utc_now()) == :gt, do: :active, else: :expired
  end

  defp status(%ApiKey{}), do: :active

  defp format_time(nil), do: "Never"
  defp format_time(%DateTime{} = at), do: Calendar.strftime(at, "%Y-%m-%d %H:%M UTC")

  @impl true
  def render(assigns) do
    assigns = assign(assigns, :expiry_options, @expiry_options)

    ~H"""
    <div id="api-keys-page" class="space-y-6">
      <div class="flex items-end justify-between gap-4">
        <div>
          <h1 class="text-xl font-bold tracking-tight text-base-content">API keys</h1>
          <p class="mt-0.5 text-sm text-base-content/50">
            Your keys for calling the API as yourself in this account.
            <.link id="api-docs-link" href={~p"/api/v1/docs"} class="link">API reference</.link>
          </p>
        </div>
        <.button id="new-api-key" patch={"#{@keys_path}/new"}>
          <.icon name="hero-plus-mini" class="size-4" /> New key
        </.button>
      </div>

      <div
        :if={@api_keys == []}
        id="api-keys-empty"
        class="rounded-xl border border-base-300/60 bg-base-100 px-4 py-12 text-center"
      >
        <.icon name="hero-key" class="mx-auto mb-2 size-8 text-base-content/30" />
        <p class="text-sm text-base-content/60">You have no API keys in this account yet.</p>
      </div>

      <div
        :if={@api_keys != []}
        class="overflow-x-auto rounded-xl border border-base-300/60 bg-base-100"
      >
        <.table id="api-keys" rows={@api_keys} row_id={&"api-keys-#{&1.id}"}>
          <:col :let={key} label="Name"><span class="font-medium">{key.name}</span></:col>
          <:col :let={key} label="Access">
            {if key.type == :private, do: "Read and write", else: "Read only"}
          </:col>
          <:col :let={key} label="Key">
            <code class="rounded bg-base-200 px-1.5 py-0.5 text-xs">{key.token_prefix}…</code>
          </:col>
          <:col :let={key} label="Status">
            <.status_badge id={"api-key-status-#{key.id}"} status={status(key)} />
          </:col>
          <:col :let={key} label="Last used">
            <span class="text-xs">{format_time(key.last_used_at)}</span>
          </:col>
          <:col :let={key} label="Expires">
            <span class="text-xs">{format_time(key.expires_at)}</span>
          </:col>
          <:action :let={key}>
            <.link
              :if={status(key) == :active}
              id={"revoke-#{key.id}"}
              phx-click="revoke"
              phx-value-id={key.id}
              data-confirm="Revoke this key? Anything using it stops working at once. This cannot be undone."
              class="inline-flex items-center gap-1.5 text-sm text-base-content/60 transition-colors hover:text-error"
            >
              <.icon name="hero-no-symbol-mini" class="size-3.5" /> Revoke
            </.link>
          </:action>
        </.table>
      </div>
    </div>

    <div
      :if={@live_action == :new}
      id="api-key-modal"
      class="modal modal-open"
      role="dialog"
      aria-modal="true"
      aria-labelledby="api-key-modal-title"
      phx-window-keydown={JS.patch(@keys_path)}
      phx-key="escape"
    >
      <div class="modal-box max-w-md rounded-xl border border-base-300/60 bg-base-100 shadow-xl">
        <h2 id="api-key-modal-title" class="text-lg font-bold">New API key</h2>
        <.form for={@form} id="api-key-form" phx-submit="save" class="mt-4">
          <.input field={@form[:name]} type="text" label="Name" placeholder="Deploy script" required />
          <.input
            field={@form[:type]}
            type="select"
            label="Access"
            options={[{"Read only", "public"}, {"Read and write", "private"}]}
          />
          <.input
            type="select"
            id="api_key_expires_in"
            name="api_key[expires_in]"
            label="Expires"
            options={@expiry_options}
            value={@expires_in}
          />
          <div class="modal-action">
            <.link patch={@keys_path} class="btn btn-ghost">Cancel</.link>
            <.button variant="primary" phx-disable-with="Creating...">Create key</.button>
          </div>
        </.form>
      </div>
      <.link patch={@keys_path} class="modal-backdrop" aria-label="close">close</.link>
    </div>

    <div
      :if={@new_token}
      id="api-key-token-modal"
      class="modal modal-open"
      role="dialog"
      aria-modal="true"
      aria-labelledby="api-key-token-title"
      phx-window-keydown="dismiss_token"
      phx-key="escape"
    >
      <div class="modal-box max-w-lg rounded-xl border border-base-300/60 bg-base-100 shadow-xl">
        <h2 id="api-key-token-title" class="text-lg font-bold">Your new API key</h2>
        <div class="alert alert-warning mt-3">
          <.icon name="hero-exclamation-triangle" class="size-5 shrink-0" />
          <span class="text-sm">Copy it now. It is not shown again.</span>
        </div>
        <div class="mt-4 flex items-center gap-2">
          <input
            id="api-key-token"
            type="text"
            value={@new_token}
            readonly
            aria-label="API key"
            class="input w-full font-mono text-sm"
          />
          <button
            id="copy-api-key-token"
            type="button"
            phx-hook=".CopyToken"
            data-copy-target="#api-key-token"
            class="btn btn-square btn-ghost"
            aria-label="Copy the key"
          >
            <.icon name="hero-clipboard-document" class="size-5" />
          </button>
        </div>
        <div class="modal-action">
          <.button id="dismiss-api-key-token" variant="primary" phx-click="dismiss_token">
            Done
          </.button>
        </div>
      </div>
    </div>

    <script :type={Phoenix.LiveView.ColocatedHook} name=".CopyToken">
      export default {
        mounted() {
          this.el.addEventListener("click", () => {
            const target = document.querySelector(this.el.dataset.copyTarget)
            if (!target) return
            const flash = (cls) => {
              this.el.classList.add(cls)
              setTimeout(() => this.el.classList.remove(cls), 2000)
            }
            navigator.clipboard.writeText(target.value).then(
              () => flash("text-success"),
              () => { target.select(); flash("text-error") }
            )
          })
        }
      }
    </script>
    """
  end

  attr :id, :string, required: true
  attr :status, :atom, required: true

  defp status_badge(assigns) do
    ~H"""
    <span
      id={@id}
      class={[
        "badge badge-sm",
        @status == :active && "badge-success",
        @status == :revoked && "badge-error",
        @status == :expired && "badge-ghost"
      ]}
    >
      {@status |> Atom.to_string() |> String.capitalize()}
    </span>
    """
  end
end
