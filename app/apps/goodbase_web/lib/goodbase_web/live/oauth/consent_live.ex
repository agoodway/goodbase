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

  defp invalid_query?(query) do
    not is_map(query) or query["client_id"] in [nil, ""]
  end

  defp assign_consent(socket, user, query, original_redirect, identity_basis, consent_nonce) do
    case {Oauth.get_client(query["client_id"]), Oauth.fetch_account_resource(query["resource"])} do
      {%{} = client, {:ok, account}} ->
        assign_client_consent(
          socket,
          user,
          query,
          original_redirect,
          client,
          account,
          identity_basis,
          consent_nonce
        )

      _ ->
        redirect(socket, to: ~p"/")
    end
  end

  defp assign_client_consent(
         socket,
         user,
         query,
         original_redirect,
         client,
         account,
         identity_basis,
         consent_nonce
       ) do
    if match?({:ok, _}, GoodBase.MCP.connect_scope(user, account)) do
      assign_member_consent(
        socket,
        user,
        query,
        original_redirect,
        client,
        account,
        identity_basis,
        consent_nonce
      )
    else
      redirect(socket, to: ~p"/")
    end
  end

  defp assign_member_consent(
         socket,
         user,
         query,
         original_redirect,
         client,
         account,
         identity_basis,
         consent_nonce
       ) do
    redirect_uri = original_redirect || query["redirect_uri"]
    uris = List.wrap(client.redirect_uris)
    scopes = Oauth.requested_scopes(query["scope"])
    basis = identity_basis || Oauth.identity_basis(client)

    assign(socket,
      page_title: "Authorize application",
      query: query,
      original_redirect: original_redirect,
      client: client,
      client_name: client.name || "MCP client",
      identity_basis: basis,
      consent_nonce: consent_nonce,
      handle: user.email,
      account: account,
      resource: Oauth.account_mcp_url(account.slug),
      hostname: redirect_hostname(redirect_uri),
      scopes: scopes,
      loopback_only?: uris != [] and Enum.all?(uris, &Oauth.loopback_http?/1)
    )
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope}>
      <article
        id="oauth-consent"
        class="rounded-xl border border-base-300/60 bg-base-100"
        aria-labelledby="oauth-consent-title"
      >
        <header class="border-b border-base-300/40 px-5 py-4">
          <p class="text-xs font-medium uppercase tracking-wide text-base-content/50">
            Authorization request
          </p>
          <h1
            id="oauth-consent-title"
            class="mt-1 text-xl font-bold tracking-tight text-base-content"
          >
            Allow {@client_name} to access {@account.name}?
          </h1>
          <p id="oauth-consent-identity" class="mt-0.5 text-sm text-base-content/50">
            Signed in as <span class="font-medium text-base-content">{@handle}</span>
          </p>
        </header>

        <section id="oauth-consent-permissions" class="border-b border-base-300/40 px-5 py-4">
          <h2 class="text-xs font-medium uppercase tracking-wide text-base-content/50">
            Requested permissions
          </h2>
          <ul class="mt-3 space-y-3">
            <li
              :for={scope <- @scopes}
              id={"oauth-consent-permission-#{scope_dom_id(scope)}"}
              class="flex items-start gap-3"
            >
              <span class="flex h-7 w-7 shrink-0 items-center justify-center rounded-lg bg-primary/10">
                <.icon name={scope_icon(scope)} class="size-4 text-primary" />
              </span>
              <div class="min-w-0">
                <p class="text-sm font-semibold text-base-content">{scope_title(scope)}</p>
                <p class="text-sm text-base-content/60">{scope_description(scope)}</p>
                <code class="text-xs text-base-content/40">{scope}</code>
              </div>
            </li>
          </ul>
        </section>

        <section id="oauth-consent-details" class="border-b border-base-300/40 px-5 py-4">
          <h2 class="text-xs font-medium uppercase tracking-wide text-base-content/50">
            Connection details
          </h2>
          <dl class="mt-3 space-y-2 text-sm">
            <div id="oauth-consent-account" class="flex flex-wrap justify-between gap-x-4">
              <dt class="text-base-content/50">Account</dt>
              <dd class="font-medium text-base-content">{@account.name}</dd>
            </div>
            <div id="oauth-consent-resource" class="flex flex-wrap justify-between gap-x-4">
              <dt class="text-base-content/50">MCP destination</dt>
              <dd class="min-w-0 break-all"><code class="text-xs">{@resource}</code></dd>
            </div>
            <div
              :if={@hostname}
              id="oauth-consent-hostname"
              class="flex flex-wrap justify-between gap-x-4"
            >
              <dt class="text-base-content/50">Sends you back to</dt>
              <dd class="min-w-0 break-all"><code class="text-xs">{@hostname}</code></dd>
            </div>
          </dl>
        </section>

        <aside
          :if={@loopback_only?}
          id="oauth-consent-loopback-warning"
          class="flex items-start gap-3 border-b border-base-300/40 bg-warning/10 px-5 py-3"
          role="note"
        >
          <.icon name="hero-computer-desktop" class="mt-0.5 size-4 shrink-0 text-warning" />
          <p class="text-sm text-base-content/70">
            This is an application running on this computer. Only allow it if you started it.
          </p>
        </aside>

        <footer id="oauth-consent-actions" class="flex items-center justify-end gap-3 px-5 py-4">
          <button
            id="oauth-consent-deny"
            type="button"
            class="rounded-lg px-3.5 py-2 text-sm font-medium text-base-content/70 transition-colors hover:bg-base-200 hover:text-base-content"
            phx-click={JS.push("deny", loading: "#oauth-consent-actions button")}
            phx-disable-with="Denying..."
          >
            Deny
          </button>
          <.button
            id="oauth-consent-allow"
            variant="primary"
            phx-click={JS.push("allow", loading: "#oauth-consent-actions button")}
            phx-disable-with="Allowing..."
          >
            Allow access <.icon name="hero-arrow-right-mini" class="size-4" />
          </.button>
        </footer>
      </article>
    </Layouts.app>
    """
  end

  @impl true
  def handle_event("allow", _params, socket) do
    user = socket.assigns.current_scope.user
    query = socket.assigns.query
    account = socket.assigns.account

    if match?({:ok, _}, GoodBase.MCP.connect_scope(user, account)) and
         Oauth.valid_resource?(query["resource"]) do
      Consent.grant!(
        user,
        query["client_id"],
        socket.assigns.scopes,
        query["resource"],
        socket.assigns.identity_basis
      )

      {:noreply,
       redirect(socket, to: "/oauth/authorize?" <> URI.encode_query(authorize_query(socket)))}
    else
      {:noreply, redirect(socket, to: ~p"/")}
    end
  end

  def handle_event("deny", _params, socket) do
    query = socket.assigns.query
    redirect_uri = socket.assigns.original_redirect || query["redirect_uri"]
    client = socket.assigns.client

    with true <- Oauth.redirect_matches_client?(client, redirect_uri),
         url = access_denied_url(redirect_uri, query["state"]),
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

  defp scope_description("mcp:read"),
    do: "Use the tools that read this account's data."

  defp scope_description("mcp:write"),
    do: "Use the tools that change this account's data."

  defp scope_description(_), do: "Requested OAuth scope"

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

  defp access_denied_url(redirect_uri, state) when is_binary(redirect_uri) do
    params = %{"error" => "access_denied"}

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
