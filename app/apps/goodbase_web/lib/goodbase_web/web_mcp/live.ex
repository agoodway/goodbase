defmodule GoodBaseWeb.WebMCP.Live do
  @moduledoc """
  Opts an account LiveView into acknowledged WebMCP discovery, read and reviewed write events.
  """

  use Phoenix.Component
  import GoodBaseWeb.Components.Actions, only: [button: 1]
  import GoodBaseWeb.Components.Forms, only: [form_actions: 1]
  alias GoodBase.{Accounts, Authorization, WebMCP}
  alias GoodBase.Accounts.Scope
  alias Phoenix.LiveView

  @doc """
  Attach once during mount, after loading the authenticated account scope.
  Only tools named by the page and permitted at event time can run.
  """
  @spec attach(LiveView.Socket.t(), [String.t()], keyword()) :: LiveView.Socket.t()
  def attach(socket, allowed_names, opts \\ []) when is_list(allowed_names) do
    writes = Keyword.get(opts, :writes, [])
    socket = socket |> assign(:webmcp_review, nil) |> clear_on_patch(writes)

    LiveView.attach_hook(socket, __MODULE__, :handle_event, fn
      "webmcp:list", input, socket ->
        reply =
          if input == %{},
            do: WebMCP.list(current_scope(socket), allowed_names, writes),
            else: %{"tools" => []}

        {:halt, reply, socket}

      "webmcp:call", input, socket ->
        {name, args} = request(input)
        current = socket.assigns.webmcp_review
        available = if pending?(current), do: [], else: writes

        {reply, proposal} =
          WebMCP.request(current_scope(socket), allowed_names, available, name, args)

        {:halt, reply, assign(socket, :webmcp_review, proposal || current)}

      event, input, socket when event in ["webmcp:confirm", "webmcp:cancel"] ->
        {:halt, decide(socket, event, input, writes)}

      _, _, socket ->
        {:cont, socket}
    end)
  end

  defp clear_on_patch(%{router: nil} = socket, _), do: socket
  defp clear_on_patch(socket, []), do: socket

  defp clear_on_patch(socket, _) do
    LiveView.attach_hook(socket, __MODULE__, :handle_params, fn _, _, socket ->
      {:cont, assign(socket, :webmcp_review, nil)}
    end)
  end

  defp pending?(%{expires: expires}), do: System.monotonic_time(:second) < expires
  defp pending?(_), do: false

  defp decide(
         %{assigns: %{webmcp_review: %{id: id} = pending}} = socket,
         event,
         %{"token" => id},
         writes
       ) do
    case event do
      "webmcp:cancel" ->
        assign(socket, :webmcp_review, nil)

      "webmcp:confirm" ->
        result = WebMCP.confirm(current_scope(socket), writes, pending)
        assign(socket, :webmcp_review, if(result["ok"], do: :submitted, else: :failed))
    end
  end

  defp decide(socket, _, _, _), do: socket

  attr :pending, :any, required: true

  @doc "Renders the server-owned values and a separate human submission form."
  @spec review(map()) :: Phoenix.LiveView.Rendered.t()
  def review(assigns) do
    ~H"""
    <div aria-live="polite">
      <form :if={is_map(@pending)} id="webmcp-review" phx-submit="webmcp:confirm" class="space-y-3">
        <h2>Review changes for {@pending.account}</h2>
        <p>{@pending.tool.description} ({@pending.tool.name})</p>
        <pre class="whitespace-pre-wrap break-all">{Jason.encode!(@pending.args, pretty: true)}</pre>
        <input type="hidden" name="token" value={@pending.id} />
        <p>Submit within two minutes or cancel this request.</p>
        <.form_actions>
          <.button
            type="button"
            id="webmcp-cancel"
            phx-click="webmcp:cancel"
            phx-value-token={@pending.id}
          >Cancel</.button>
          <.button type="submit" variant="primary" phx-disable-with="Submitting">Submit</.button>
        </.form_actions>
      </form>
      <p :if={@pending == :submitted}>Submitted</p>
      <p :if={@pending == :failed}>Could not submit. Check the current values before trying again.</p>
    </div>
    """
  end

  defp request(%{"name" => name, "args" => args} = input) when map_size(input) == 2,
    do: {name, args}

  defp request(%{"name" => name}), do: {name, nil}
  defp request(_), do: {nil, nil}

  defp current_scope(socket) do
    with nil <- socket.assigns[:impersonation],
         %Scope{impersonator: nil, execution: nil, user: %{superadmin: false}} = original <-
           socket.assigns[:current_scope],
         {:membership, id} <- Scope.principal(original),
         %{superadmin: false} = user <- Accounts.get_user(original.user.id),
         %{} = account <- Accounts.get_account(original.account.id),
         {:ok, scope} <- Authorization.load_scope(Scope.for_user(user), account),
         {:membership, ^id} <- Scope.principal(scope) do
      scope
    else
      _ -> nil
    end
  end
end
