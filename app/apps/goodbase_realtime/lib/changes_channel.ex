defmodule GoodBase.Realtime.ChangesChannel do
  @moduledoc """
  Version 1 account-bound invalidations via AppChannel.

  Only a person signed in with OAuth may subscribe. The grant, membership and
  resource policy are checked on join and again before each delivery.
  """
  use Phoenix.Channel
  alias GoodBase.Accounts.Account
  alias GoodBase.Authorization
  alias GoodBase.Realtime
  alias GoodBaseWeb.ApiSocket
  alias GoodBaseWeb.AppChannel

  @impl true
  def join(topic, params, socket) do
    result = admit(topic, params, socket)

    outcome =
      case result do
        {:ok, _, _} -> :ok
        {:error, %{reason: reason}} -> reason
      end

    :telemetry.execute([:goodbase, :realtime, :join], %{count: 1}, %{outcome: outcome})
    result
  rescue
    _ -> error("unavailable")
  end

  defp principal(%{
         socket_auth: {:oauth, user, _},
         oauth_proof: %{user_id: user},
         bound_account_id: nil
       }),
       do: {:oauth, user}

  defp principal(_), do: nil

  defp admit(topic, params, socket) do
    with {:oauth, _} = identity <- principal(socket.assigns),
         :ok <- Realtime.Limits.admit(identity),
         true <- "api:read" in socket.assigns.scopes || :scope,
         %{"v" => 1, "account_id" => id} when map_size(params) == 2 and is_binary(id) <- params,
         {:ok, ^id} <- Ecto.UUID.cast(id),
         ["app", "changes", slug, name] <- String.split(topic, ":"),
         true <- Account.valid_slug?(slug),
         spec when is_list(spec) <- Realtime.resource(name),
         :ok <- Authorization.subscribe(id),
         :ok <- Phoenix.PubSub.subscribe(GoodBase.PubSub, Realtime.topic(id, name)),
         socket = assign(socket, :target, {id, slug, name}),
         {:ok, fresh} <- check(socket) do
      schedule()
      {:ok, %{v: 1}, assign(fresh, :pending, nil)}
    else
      :limited -> {:error, %{reason: "throttled", retry_after_ms: 60_000}}
      :scope -> error("insufficient_scope")
      %{"v" => v} when v !== 1 -> error("unsupported_version")
      :unavailable -> error("unavailable")
      _ -> error("not_found")
    end
  end

  defp error(reason), do: {:error, %{reason: reason}}

  defp check(socket) do
    started = System.monotonic_time()
    outcome = authorize(socket)

    :telemetry.execute(
      [:goodbase, :realtime, :authorization],
      %{duration: System.monotonic_time() - started},
      %{outcome: if(match?({:ok, _}, outcome), do: :ok, else: outcome)}
    )

    outcome
  end

  defp authorize(%{assigns: a} = socket) do
    {id, slug, name} = a.target

    with __MODULE__ <- AppChannel.channel_module("changes"),
         spec when is_list(spec) <- Realtime.resource(name),
         :account <- spec[:audience],
         permission when is_binary(permission) <- spec[:permission],
         {:ok, %{account: %{id: ^id, slug: ^slug}} = scope} <-
           ApiSocket.authorize_account(socket, id, permission),
         :ok <- Realtime.check_access(scope, name, spec) do
      {:ok, assign(socket, :account_scope, scope)}
    else
      {:error, :unavailable} -> :unavailable
      _ -> :denied
    end
  rescue
    _ -> :unavailable
  catch
    _, _ -> :unavailable
  end

  defp schedule do
    Process.send_after(
      self(),
      :verify,
      Application.get_env(:goodbase_realtime, :check_ms, 60_000) + :rand.uniform(10_000)
    )
  end

  @impl true
  def handle_in(_, _, socket), do: {:reply, error("not_found"), socket}

  @impl true
  def handle_info(msg, socket) do
    {:message_queue_len, n} = Process.info(self(), :message_queue_len)

    if n >= Application.get_env(:goodbase_realtime, :high_water, 100) do
      :telemetry.execute([:goodbase, :realtime, :overload], %{queue: n}, %{})
      {:stop, :normal, socket}
    else
      receive_hint(msg, socket.assigns.target, socket)
    end
  end

  defp receive_hint({:permissions_changed, id}, {id, _, _}, s), do: refresh(s, true)

  defp receive_hint(:verify, _, s) do
    schedule()
    refresh(s, false)
  end

  defp receive_hint({:invalidate, id, name}, {id, _, name}, %{assigns: %{pending: nil}} = s) do
    ref = make_ref()

    Process.send_after(
      self(),
      {:flush, ref},
      Application.get_env(:goodbase_realtime, :batch_ms, 100)
    )

    {:noreply, assign(s, :pending, ref)}
  end

  defp receive_hint({:flush, ref}, _, %{assigns: %{pending: ref}} = s), do: refresh(s, true)
  defp receive_hint(_, _, s), do: {:noreply, s}

  defp refresh(s, hint) do
    case check(s) do
      {:ok, fresh} when hint ->
        push(fresh, "invalidate", %{v: 1})
        {:noreply, assign(fresh, :pending, nil)}

      {:ok, fresh} ->
        {:noreply, fresh}

      :denied ->
        push(s, "access_revoked", %{v: 1})
        {:stop, :normal, s}

      :unavailable ->
        {:stop, :normal, s}
    end
  end
end
