defmodule GoodBaseWeb.ServiceAccountCredentialComponent do
  @moduledoc """
  The credentials of a service account: the table on its page, the form that
  creates one and the dialog that shows its secret once.

  There are two kinds: an API key, sent with every request, and an OAuth client,
  which exchanges its ID and secret for short-lived access tokens. OAuth clients
  are offered only while `GoodBase.Oauth.enabled?/0`.

  Function components only; the page owns the state and handles the events.
  """
  use GoodBaseWeb, :html

  import GoodBaseWeb.ServiceAccountFormComponent, only: [form_error: 1]
  import GoodBaseWeb.ServiceAccountPermissionsComponent, only: [names: 1]

  alias GoodBase.{MCP, Oauth}
  alias GoodBase.Oauth.ScopeCatalog
  alias GoodBase.ServiceAccounts.Credential
  alias GoodBaseWeb.Format
  alias Phoenix.LiveView.Rendered

  @scope_options [
    {"api:read", "API read", "Call read endpoints"},
    {"api:write", "API write", "Call endpoints that change data"},
    {"mcp:read", "MCP read", "Call the MCP tools that read data"},
    {"mcp:write", "MCP write", "Call the MCP tools that change data"}
  ]
  @expiry_options [{"In 30 days", "30"}, {"In 90 days", "90"}, {"In 1 year", "365"}]

  @doc "The credential kind for a choice the form offers now, or `:error`."
  @spec kind(term()) :: {:ok, :api_key | :oauth_client} | :error
  def kind("api_key"), do: {:ok, :api_key}
  def kind("oauth_client"), do: if(Oauth.enabled?(), do: {:ok, :oauth_client}, else: :error)
  def kind(_choice), do: :error

  @doc "Whether the form offers the expiry `choice` for this `kind` of credential."
  @spec expiry_offered?(:api_key | :oauth_client, term()) :: boolean()
  def expiry_offered?(kind, choice), do: List.keymember?(expiry_options(kind), choice, 1)

  @doc """
  The expiry time for a choice the form offers for this `kind`, or `:error`.
  It is `nil` for a credential that never expires.
  """
  @spec expires_at(:api_key | :oauth_client, term()) :: {:ok, DateTime.t() | nil} | :error
  def expires_at(kind, choice) do
    cond do
      not expiry_offered?(kind, choice) -> :error
      choice == "never" -> {:ok, nil}
      true -> {:ok, DateTime.add(DateTime.utc_now(), String.to_integer(choice), :day)}
    end
  end

  defp expiry_options(:api_key), do: @expiry_options
  defp expiry_options(:oauth_client), do: @expiry_options ++ [{"Never", "never"}]

  @doc "What a credential of this `kind` is called."
  @spec kind_label(:api_key | :oauth_client) :: String.t()
  def kind_label(:api_key), do: "API key"
  def kind_label(:oauth_client), do: "OAuth client"

  @doc """
  What `secret_dialog/1` shows of a new credential besides its secret: its name
  and kind, and for an OAuth client its ID and how to request a token for each
  endpoint of the account that its scopes fit.
  """
  @spec created(Credential.t(), String.t()) :: map()
  def created(%Credential{} = credential, account_slug) do
    %{
      name: credential.name,
      kind: credential.kind,
      client_id: credential.oauth_client_id,
      token_requests: token_requests(credential, account_slug)
    }
  end

  defp token_requests(%{kind: :api_key}, _slug), do: []

  defp token_requests(credential, slug) do
    mcp = if MCP.enabled_for?(credential.account_id), do: Oauth.mcp_scopes(), else: []

    for {target, title, resource, allowed} <- [
          {"api", "API token request", Oauth.api_url(), Oauth.api_scopes()},
          {"mcp", "MCP token request", Oauth.account_mcp_url(slug), mcp}
        ],
        [_ | _] = scopes <- [Enum.filter(credential.scopes, &(&1 in allowed))] do
      %{target: target, title: title, command: command(credential, resource, scopes)}
    end
  end

  # Takes the secret from a variable, so it stays out of the shell's history.
  defp command(credential, resource, scopes) do
    """
    curl #{quoted(Oauth.issuer() <> "/oauth/token")} \\
      --user "#{credential.oauth_client_id}:$CLIENT_SECRET" \\
      --data-urlencode 'grant_type=client_credentials' \\
      --data-urlencode #{quoted("resource=" <> resource)} \\
      --data-urlencode #{quoted("scope=" <> Enum.join(scopes, " "))}\
    """
  end

  defp quoted(text), do: "'" <> String.replace(text, "'", "'\\''") <> "'"

  @doc """
  Renders the credentials of `service`. With `can_manage`, each active one has a
  Revoke button that sends `ask_revoke_key` with the credential's `id`.
  """
  @spec credentials_table(map()) :: Rendered.t()
  attr :service, :map, required: true
  attr :credentials, :list, required: true
  attr :can_manage, :boolean, required: true

  def credentials_table(assigns) do
    ~H"""
    <.table
      id="service-account-keys"
      rows={@credentials}
      row_id={&"service-key-#{&1.id}"}
      empty={@credentials == []}
    >
      <:empty_state>
        <.empty_state id="service-account-keys-empty" icon="hero-key" title="No credentials">
          An API key or OAuth client lets a script or service call the API as this service account.
        </.empty_state>
      </:empty_state>
      <:col :let={key} label="Name">
        <div class="min-w-0 text-right md:text-left">
          <div class="font-medium wrap-anywhere">{key.name}</div>
          <div class="text-xs text-muted">{kind_label(key.kind)}</div>
        </div>
      </:col>
      <:col :let={key} label="Access">{Enum.join(key.scopes, ", ")}</:col>
      <:col :let={key} label="Identifier">
        <div class="flex min-w-0 flex-col items-end gap-1 md:items-start">
          <span :if={key.oauth_client_id} class="flex min-w-0 items-center gap-1">
            <code class="min-w-0 text-right text-xs break-all md:text-left">{key.oauth_client_id}</code>
            <.copy_button
              id={"copy-service-key-client-id-#{key.id}"}
              value={key.oauth_client_id}
              label={"Copy the client ID of #{key.name}"}
            />
          </span>
          <.tag>{key.secret_prefix}…</.tag>
        </div>
      </:col>
      <:col :let={key} label="Status">
        <.status_badge id={"service-key-status-#{key.id}"} kind={status_kind(status(key, @service))}>
          {status_label(status(key, @service))}
        </.status_badge>
      </:col>
      <:col :let={key} label="Last used">
        <span class="font-mono text-xs">{Format.timestamp(key.last_used_at, empty: "Never")}</span>
      </:col>
      <:col :let={key} label="Expires">
        <span class="font-mono text-xs">{Format.timestamp(key.expires_at, empty: "Never")}</span>
      </:col>
      <:action :let={key}>
        <.button
          :if={@can_manage and Credential.active?(key)}
          id={"revoke-service-key-#{key.id}"}
          type="button"
          variant="ghost"
          size="sm"
          icon="hero-no-symbol-mini"
          phx-click={JS.push("ask_revoke_key", value: %{id: key.id})}
          aria-label={"Revoke #{key.name}"}
        >
          Revoke
        </.button>
      </:action>
    </.table>
    """
  end

  defp status(%{status: :revoked}, _service), do: :revoked

  defp status(key, service) do
    cond do
      not Credential.active?(key) -> :expired
      key.kind == :oauth_client and not Oauth.enabled?() -> :paused
      service.status != :active -> :paused
      true -> :active
    end
  end

  defp status_kind(:active), do: "primary"
  defp status_kind(:revoked), do: "error"
  defp status_kind(_), do: "neutral"

  defp status_label(status), do: status |> Atom.to_string() |> String.capitalize()

  @doc """
  Renders the form for a new credential, with the fields of `kind`, or, when `missing` lists
  permissions of the service account that the member does not hold, why they
  cannot create one. Sends `change_credential` and `save_credential`.
  """
  @spec credential_form(map()) :: Rendered.t()
  attr :kind, :atom, required: true, values: [:api_key, :oauth_client]
  attr :form, :map, required: true
  attr :scopes, :list, required: true
  attr :missing, :list, required: true
  attr :error, :string, default: nil
  attr :patch, :string, required: true

  def credential_form(%{missing: [_ | _]} = assigns) do
    ~H"""
    <.notice id="service-account-missing-permissions" kind="error">
      <:title>You cannot create a credential for this service account</:title>
      A credential lets its holder use every permission of the service account, so you need to hold
      them all. Ask an owner to create it, or to give you: <.names names={@missing} />
    </.notice>
    <.dialog_actions>
      <.button patch={@patch} variant="primary">Back</.button>
    </.dialog_actions>
    """
  end

  def credential_form(assigns) do
    assigns =
      assign(assigns,
        oauth?: Oauth.enabled?(),
        expiry_options: expiry_options(assigns.kind),
        scope_options: ScopeCatalog.key_options(:service_credential, @scope_options)
      )

    ~H"""
    <.form
      for={@form}
      id="service-account-key-form"
      phx-change="change_credential"
      phx-submit="save_credential"
    >
      <.form_error message={@error} />
      <.choice_group
        :if={@oauth?}
        id="service-key-kind"
        type="radio"
        legend="Type"
        name="credential[kind]"
        options={[
          %{
            id: "service-key-kind-api-key",
            value: "api_key",
            label: kind_label(:api_key),
            description: "One token, sent with every request"
          },
          %{
            id: "service-key-kind-oauth-client",
            value: "oauth_client",
            label: kind_label(:oauth_client),
            description: "An ID and secret, exchanged for short-lived access tokens"
          }
        ]}
        selected={to_string(@kind)}
        errors={for {:kind, error} <- @form.errors, do: translate_error(error)}
      />
      <.input field={@form[:name]} type="text" label="Name" placeholder="Deploy script" required />
      <.choice_group
        id="service-key-scopes"
        legend="Access"
        name="credential[scopes][]"
        options={
          for {value, label, hint} <- @scope_options,
              do: %{
                id: "service-key-scope-#{String.replace(value, ~r/[^A-Za-z0-9]+/, "-")}",
                value: value,
                label: label,
                description: hint
              }
        }
        selected={@scopes}
        allow_empty
        hint={scopes_hint(@kind)}
        errors={for {:scopes, error} <- @form.errors, do: "Access " <> translate_error(error)}
      />
      <.input field={@form[:expires_in]} type="select" label="Expires" options={@expiry_options} />
      <.dialog_actions>
        <.button patch={@patch} variant="ghost">Cancel</.button>
        <.button variant="primary" phx-disable-with="Creating...">
          {if @kind == :oauth_client, do: "Create client", else: "Create key"}
        </.button>
      </.dialog_actions>
    </.form>
    """
  end

  defp scopes_hint(:api_key) do
    "The key also needs the permissions an endpoint or tool asks for, which come from the " <>
      "service account."
  end

  defp scopes_hint(:oauth_client) do
    "The most an access token may ask for. The client also needs the permissions an endpoint " <>
      "or tool asks for, which come from the service account."
  end

  @doc """
  Renders the dialog that shows a new credential's `secret`, with what
  `created/2` made of the credential. The page keeps the secret only for the
  render that opens the dialog, so nothing else the page updates may be passed
  here.
  """
  @spec secret_dialog(map()) :: Rendered.t()
  attr :created, :map, required: true
  attr :secret, :string, required: true
  attr :patch, :string, required: true

  def secret_dialog(assigns) do
    ~H"""
    <.editor_dialog
      id="service-account-secret-modal"
      title={"New #{kind_label(@created.kind)}"}
      on_cancel={JS.patch(@patch)}
    >
      <.notice kind="warning" class="mb-4">
        Copy the {if @created.client_id, do: "secret", else: "key"} for
        <strong class="wrap-anywhere">{@created.name}</strong>
        now. It is not shown again.
      </.notice>
      <.copy_field
        :if={@created.client_id}
        id="service-account-client-id"
        label="Client ID"
        value={@created.client_id}
        copy_label="Copy the client ID"
      />
      <.copy_field
        id="service-account-secret"
        label={if @created.client_id, do: "Client secret", else: "API key"}
        value={@secret}
        copy_label={if @created.client_id, do: "Copy the client secret", else: "Copy the key"}
      />
      <div :if={@created.token_requests != []} class="mt-4 space-y-3">
        <p class="text-sm text-muted">
          To get an access token, run <code>read -rs CLIENT_SECRET</code>
          in bash or zsh, paste the secret and press Enter. Then run the request for the endpoint
          you want to call.
        </p>
        <.code_block
          :for={request <- @created.token_requests}
          id={"service-account-token-request-#{request.target}"}
          title={request.title}
          copy={request.command}
          copy_label={"Copy the #{request.title}"}
        >
          <:source>{request.command}</:source>
        </.code_block>
      </div>
      <p
        :if={@created.client_id && @created.token_requests == []}
        id="service-account-no-token-request"
        class="mt-4 text-sm text-muted"
      >
        No endpoint that is turned on accepts these scopes, so this client cannot get an access
        token yet.
      </p>
      <.dialog_actions>
        <.button id="dismiss-service-account-secret" variant="primary" patch={@patch}>Done</.button>
      </.dialog_actions>
    </.editor_dialog>
    """
  end

  attr :id, :string, required: true
  attr :label, :string, required: true
  attr :value, :string, required: true
  attr :copy_label, :string, required: true

  defp copy_field(assigns) do
    ~H"""
    <div class="flex items-end gap-2">
      <div class="min-w-0 flex-1">
        <.input
          id={@id}
          name={String.replace(@id, "-", "_")}
          label={@label}
          value={@value}
          readonly
          autocomplete="off"
          class="ui-input font-mono"
        />
      </div>
      <.copy_button id={"copy-#{@id}"} value={@value} label={@copy_label} class="mb-6" />
    </div>
    """
  end
end
