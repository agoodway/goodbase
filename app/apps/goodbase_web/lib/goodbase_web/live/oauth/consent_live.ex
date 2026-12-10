defmodule GoodBaseWeb.Oauth.ConsentLive do
  @moduledoc """
  Consent screen for an account MCP OAuth client. Not an account picker.
  """

  use GoodBaseWeb, :live_view

  alias GoodBase.Oauth
  alias GoodBase.Oauth.Consent

  @impl true
  def mount(_params, session, socket) do
    {:ok, load_consent(socket, session)}
  end

  defp load_consent(socket, session) do
    query = session["oauth_authorize_params"] || %{}
    original_redirect = session["oauth_original_redirect_uri"]
    identity_basis = session["oauth_identity_basis"]
    consent_nonce = session["oauth_consent_nonce"]
    user = current_user(socket)
    socket = assign(socket, :authorize_path, authorize_path(session["oauth_authorize_path"]))

    cond do
      is_nil(user) ->
        redirect(socket, to: ~p"/users/log-in")

      invalid_query?(query) ->
        redirect(socket, to: ~p"/")

      true ->
        assign_consent(socket, user, query, original_redirect, identity_basis, consent_nonce)
    end
  end

  defp current_user(socket) do
    case socket.assigns[:current_scope] do
      %{user: user} -> user
      _ -> nil
    end
  end

  defp authorize_path("/oauth/authorize" = path), do: path
  defp authorize_path("/admin/oauth/authorize" = path), do: path

  defp authorize_path("/accounts/" <> rest = path) do
    if String.match?(rest, ~r{\A[a-z0-9-]+/oauth/authorize\z}), do: path, else: "/oauth/authorize"
  end

  defp authorize_path(_), do: "/oauth/authorize"

  defp invalid_query?(query) do
    not is_map(query) or query["client_id"] in [nil, ""]
  end

  defp assign_consent(socket, user, query, original_redirect, identity_basis, consent_nonce) do
    case {Oauth.get_client(query["client_id"]), Oauth.fetch_resource(query["resource"])} do
      {%{} = client, {:ok, target}} ->
        assign_target_consent(
          socket,
          user,
          query,
          original_redirect,
          client,
          target,
          identity_basis,
          consent_nonce
        )

      _ ->
        redirect(socket, to: ~p"/")
    end
  end

  defp assign_target_consent(
         socket,
         user,
         query,
         original_redirect,
         client,
         target,
         identity_basis,
         consent_nonce
       ) do
    if authorized_for_target?(user, target) do
      assign_authorized_consent(
        socket,
        user,
        query,
        original_redirect,
        client,
        target,
        identity_basis,
        consent_nonce
      )
    else
      redirect(socket, to: ~p"/")
    end
  end

  defp authorized_for_target?(user, {:account, account}),
    do: match?({:ok, _}, GoodBase.MCP.connect_scope(user, account))

  defp authorized_for_target?(user, :admin),
    do: match?({:ok, _}, GoodBase.MCP.connect_admin_scope(user))

  defp assign_authorized_consent(
         socket,
         user,
         query,
         original_redirect,
         client,
         target,
         identity_basis,
         consent_nonce
       ) do
    redirect_uri = original_redirect || query["redirect_uri"]
    uris = List.wrap(client.redirect_uris)
    scopes = Oauth.requested_scopes(query["scope"])
    basis = identity_basis || Oauth.identity_basis(client)

    {account, resource, admin?} =
      case target do
        {:account, account} -> {account, Oauth.account_mcp_url(account.slug), false}
        :admin -> {nil, Oauth.admin_mcp_url(), true}
      end

    assign(socket,
      page_title: "Authorize application",
      query: query,
      original_redirect: original_redirect,
      client: client,
      client_name: client.name || "MCP client",
      identity_basis: basis,
      consent_nonce: consent_nonce,
      handle: user.email,
      target: target,
      account: account,
      admin?: admin?,
      resource: resource,
      hostname: redirect_hostname(redirect_uri),
      scopes: scopes,
      loopback_only?: uris != [] and Enum.all?(uris, &Oauth.loopback_http?/1)
    )
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope}>
      <article id="oauth-consent" class="space-y-4" aria-labelledby="oauth-consent-title">
        <.header icon="hero-shield-check">
          <span id="oauth-consent-title">
            <%= if @admin? do %>
              Allow {@client_name} to access installation admin tools?
            <% else %>
              Allow {@client_name} to access {@account.name}?
            <% end %>
          </span>
          <:subtitle>
            <span id="oauth-consent-identity">
              Signed in as <span class="font-medium text-base-content">{@handle}</span>
            </span>
          </:subtitle>
        </.header>

        <.panel id="oauth-consent-permissions" title="Requested permissions" icon="hero-key">
          <ul class="space-y-4">
            <li
              :for={scope <- @scopes}
              id={"oauth-consent-permission-#{scope_dom_id(scope)}"}
              class="flex items-start gap-3"
            >
              <span class="ui-header-icon size-7 sm:size-7">
                <.icon name={scope_icon(scope)} class="size-4" />
              </span>
              <div class="min-w-0 space-y-1">
                <p class="text-sm font-semibold">{scope_title(scope)}</p>
                <p class="text-sm text-muted">{scope_description(scope, @admin?)}</p>
                <.tag>{scope}</.tag>
              </div>
            </li>
          </ul>
        </.panel>

        <.panel id="oauth-consent-details" title="Connection details" icon="hero-link">
          <.list>
            <:item :if={@admin?} title="Access level">
              <span id="oauth-consent-admin" class="font-medium">
                Installation admin (superadmin)
              </span>
            </:item>
            <:item :if={not @admin?} title="Account">
              <span id="oauth-consent-account" class="font-medium">{@account.name}</span>
            </:item>
            <:item title="MCP destination">
              <code id="oauth-consent-resource" class="break-all">{@resource}</code>
            </:item>
            <:item :if={@hostname} title="Sends you back to">
              <code id="oauth-consent-hostname" class="break-all">{@hostname}</code>
            </:item>
          </.list>
        </.panel>

        <.notice
          :if={@loopback_only?}
          id="oauth-consent-loopback-warning"
          kind="warning"
          role="note"
        >
          This is an application running on this computer. Only allow it if you started it.
        </.notice>

        <div id="oauth-consent-actions">
          <.form_actions>
            <.button
              id="oauth-consent-deny"
              type="button"
              variant="ghost"
              phx-click={JS.push("deny", loading: "#oauth-consent-actions button")}
              phx-disable-with="Denying..."
            >
              Deny
            </.button>
            <.button
              id="oauth-consent-allow"
              type="button"
              variant="primary"
              phx-click={JS.push("allow", loading: "#oauth-consent-actions button")}
              phx-disable-with="Allowing..."
            >
              Allow access <.icon name="hero-arrow-right-mini" class="size-4" />
            </.button>
          </.form_actions>
        </div>
      </article>
    </Layouts.app>
    """
  end

  @impl true
  def handle_event("allow", _params, socket) do
    user = socket.assigns.current_scope.user
    query = socket.assigns.query
    target = socket.assigns.target

    if authorized_for_target?(user, target) and Oauth.valid_resource?(query["resource"]) do
      Consent.grant!(
        user,
        query["client_id"],
        socket.assigns.scopes,
        query["resource"],
        socket.assigns.identity_basis
      )

      {:noreply,
       redirect(socket,
         to: socket.assigns.authorize_path <> "?" <> URI.encode_query(authorize_query(socket))
       )}
    else
      {:noreply, redirect(socket, to: ~p"/")}
    end
  end

  def handle_event("deny", _params, socket) do
    query = socket.assigns.query
    redirect_uri = socket.assigns.original_redirect || query["redirect_uri"]
    client = socket.assigns.client

    with true <- Oauth.redirect_matches_client?(client, redirect_uri),
         url = access_denied_url(redirect_uri, query["state"], issuer(socket)),
         true <- Oauth.client_redirect_url?(url) do
      {:noreply, redirect(socket, external: external_destination(url))}
    else
      _ -> {:noreply, redirect(socket, to: ~p"/")}
    end
  end

  # LiveView accepts a plain string only for http(s); a native-app scheme
  # that passed client_redirect_url?/1 (e.g. cursor://) goes as {scheme, rest}.
  defp external_destination(url) do
    if String.starts_with?(url, ["http://", "https://"]) do
      url
    else
      [scheme, rest] = String.split(url, ":", parts: 2)
      {scheme, rest}
    end
  end

  defp authorize_query(socket) do
    query = socket.assigns.query

    query =
      case socket.assigns.consent_nonce do
        nonce when is_binary(nonce) and nonce != "" -> Map.put(query, "consent_ok", nonce)
        _ -> query
      end

    case socket.assigns.original_redirect do
      uri when is_binary(uri) -> Map.put(query, "redirect_uri", uri)
      _ -> query
    end
  end

  defp scope_dom_id(scope) when is_binary(scope), do: String.replace(scope, ":", "-")

  defp scope_title("mcp:read"), do: "Read through MCP"
  defp scope_title("mcp:write"), do: "Write through MCP"
  defp scope_title(scope), do: scope

  defp scope_description("mcp:read", true),
    do: "Use the tools that read installation-wide admin data."

  defp scope_description("mcp:write", true),
    do: "Use the tools that change installation-wide admin data."

  defp scope_description("mcp:read", false),
    do: "Use the tools that read this account's data."

  defp scope_description("mcp:write", false),
    do: "Use the tools that change this account's data."

  defp scope_description(_, _), do: "Requested OAuth scope"

  defp scope_icon("mcp:write"), do: "hero-play"
  defp scope_icon(_scope), do: "hero-eye"

  defp redirect_hostname(uri) when is_binary(uri) do
    case URI.parse(uri) do
      %URI{host: host, port: port} when is_binary(host) and host != "" ->
        if is_integer(port), do: "#{host}:#{port}", else: host

      _ ->
        nil
    end
  end

  defp redirect_hostname(_), do: nil

  # RFC 9207: the issuer of the server whose authorize endpoint the client called.
  defp issuer(socket) do
    case socket.assigns.authorize_path do
      "/admin/oauth/authorize" -> Oauth.admin_issuer()
      "/accounts/" <> rest -> rest |> String.split("/") |> hd() |> Oauth.account_issuer()
      _ -> Oauth.issuer()
    end
  end

  defp access_denied_url(redirect_uri, state, issuer) when is_binary(redirect_uri) do
    params = %{"error" => "access_denied", "iss" => issuer}

    params =
      if is_binary(state) and state != "", do: Map.put(params, "state", state), else: params

    uri = URI.parse(redirect_uri)
    extra = URI.encode_query(params)

    query =
      case uri.query do
        nil -> extra
        existing -> existing <> "&" <> extra
      end

    URI.to_string(%{uri | query: query})
  end
end
