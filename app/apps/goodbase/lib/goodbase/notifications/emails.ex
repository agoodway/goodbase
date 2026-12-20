defmodule GoodBase.Notifications.Emails do
  @moduledoc """
  Sends the immediate email of one notification, at most once.

  A send first takes the row's lease (`email_lease_until`, 120 seconds) with
  an update that only matches a row with no terminal marker, a free lease and
  fewer than 5 provider attempts, so duplicate jobs and the sweep cannot send
  twice. It then checks, at send time:

    * an unconfirmed email address is skipped (`:unconfirmed_email`);
    * a row older than 24 hours is skipped (`:expired`);
    * `email_enabled: false` in config skips it (`:email_disabled`);
    * a recipient who is no longer a member, a kind that left the catalog,
      or a kind whose permission the recipient no longer holds is skipped
      (`:ineligible`). The row stays in the inbox.

  Otherwise it counts the attempt and calls the mailer. Success sets
  `email_sent_at`. A failure frees the lease to be retried, until the fifth
  attempt marks the row failed.

  Emits `[:goodbase, :notifications, :email, :stop]` with the account id,
  kind and outcome.
  """

  import Ecto.Query
  import Swoosh.Email, only: [header: 3]

  require Logger

  alias GoodBase.Accounts.{Scope, User}
  alias GoodBase.Authorization
  alias GoodBase.EmailTemplates
  alias GoodBase.EmailTemplates.Liquid
  alias GoodBase.Mailer
  alias GoodBase.Notifications
  alias GoodBase.Notifications.{Catalog, Notification}
  alias GoodBase.Repo

  @lease_seconds 120
  @max_attempts 5
  @max_age_hours 24

  @type outcome :: :sent | :skipped | :failed | :already_done

  @doc "The most provider attempts a row gets (5)."
  @spec max_attempts() :: pos_integer()
  def max_attempts, do: @max_attempts

  @doc """
  Sends the immediate email of notification `id`. `{:error, :send_failed}`
  means the job should retry.
  """
  @spec deliver(String.t()) :: {:ok, outcome()} | {:error, :send_failed}
  def deliver(id) do
    now = DateTime.utc_now()

    case take_lease(id, now) do
      nil -> {:ok, :already_done}
      notification -> notification |> Repo.preload([:account, :user]) |> send_or_skip(now)
    end
  end

  defp take_lease(id, now) do
    lease_until = DateTime.add(now, @lease_seconds, :second)

    from(n in Notification,
      where: n.id == ^id and n.email == :immediate,
      where: is_nil(n.email_sent_at),
      where: is_nil(n.email_failed_at),
      where: is_nil(n.email_skipped_at),
      where: n.email_attempts < @max_attempts,
      where: is_nil(n.email_lease_until) or n.email_lease_until < ^now,
      select: n
    )
    |> Repo.update_all(set: [email_lease_until: lease_until])
    |> case do
      {1, [notification]} -> notification
      {0, []} -> nil
    end
  end

  defp send_or_skip(notification, now) do
    outcome =
      case check(notification, now) do
        {:ok, scope} -> send_email(notification, scope)
        {:skip, reason} -> skip(notification, reason)
      end

    result_outcome =
      case outcome do
        {:ok, outcome} -> outcome
        {:error, :send_failed} -> :retry
      end

    :telemetry.execute(
      [:goodbase, :notifications, :email, :stop],
      %{count: 1},
      %{account_id: notification.account_id, kind: notification.kind, outcome: result_outcome}
    )

    outcome
  end

  defp check(%Notification{user: %User{} = user} = notification, now) do
    cond do
      is_nil(user.confirmed_at) ->
        {:skip, :unconfirmed_email}

      DateTime.diff(now, notification.inserted_at, :hour) >= @max_age_hours ->
        {:skip, :expired}

      Notifications.config(:email_enabled, true) != true ->
        {:skip, :email_disabled}

      true ->
        eligible_scope(notification)
    end
  end

  @doc false
  @spec eligible_scope(Notification.t()) :: {:ok, Scope.t()} | {:skip, :ineligible}
  def eligible_scope(%{account_id: nil} = n) do
    if match?({:ok, %{scope: :system}}, Catalog.fetch(n.kind)),
      do: {:ok, Scope.for_user(n.user)},
      else: {:skip, :ineligible}
  end

  def eligible_scope(notification) do
    with {:ok, %{scope: :account} = kind} <- Catalog.fetch(notification.kind),
         {:ok, scope} <-
           Authorization.load_scope(Scope.for_user(notification.user), notification.account),
         true <- kind.permission == nil or Authorization.can?(scope, kind.permission) do
      {:ok, scope}
    else
      _ -> {:skip, :ineligible}
    end
  end

  defp skip(notification, reason) do
    finish(notification, email_skipped_at: DateTime.utc_now(), email_skip_reason: reason)
    {:ok, :skipped}
  end

  defp send_email(notification, scope) do
    {1, _} =
      from(n in Notification, where: n.id == ^notification.id)
      |> Repo.update_all(inc: [email_attempts: 1])

    attempts = notification.email_attempts + 1

    case notification |> build(scope) |> Mailer.deliver() do
      {:ok, _metadata} ->
        finish(notification, email_sent_at: DateTime.utc_now())
        {:ok, :sent}

      {:error, reason} ->
        Logger.warning(
          "notification email failed id=#{notification.id} attempt=#{attempts} " <>
            "reason=#{inspect(reason_tag(reason))}"
        )

        if attempts >= @max_attempts do
          finish(notification, email_failed_at: DateTime.utc_now())
          {:ok, :failed}
        else
          finish(notification, [])
          {:error, :send_failed}
        end
    end
  end

  defp reason_tag(reason) when is_atom(reason), do: reason
  defp reason_tag({tag, _}) when is_atom(tag), do: tag
  defp reason_tag(_reason), do: :error

  defp finish(notification, set) do
    from(n in Notification, where: n.id == ^notification.id)
    |> Repo.update_all(set: [email_lease_until: nil] ++ set)
  end

  @doc """
  Builds the email of `notification` for its recipient's `scope` from the
  `notifications:immediate` template. Its `notification.subject` and
  `notification.text` come from the source's `render_email/2` when it has
  one, otherwise from the rendered title, body and link. The settings and
  unsubscribe footer and the `List-Unsubscribe` headers follow the template.
  """
  @spec build(Notification.t(), Scope.t()) :: Swoosh.Email.t()
  def build(%Notification{account_id: nil} = n, scope) do
    rendered = Notifications.render(n, scope)
    kind = Catalog.fetch!(n.kind)

    parts =
      EmailTemplates.render(kind.email_template || "notifications:immediate", %{
        "account" => %{"name" => ""},
        "kind" => %{"name" => n.kind, "label" => kind.label},
        "notification" => %{
          "subject" => rendered.title,
          "text" => rendered.body || rendered.title,
          "title" => rendered.title,
          "body" => rendered.body,
          "url" => rendered.path
        }
      })

    EmailTemplates.email(scope.user.email, parts)
  end

  def build(%Notification{} = notification, %Scope{} = scope) do
    links = Notifications.config(:links, nil)

    unsubscribe =
      links.unsubscribe_url(notification.user_id, notification.account_id, notification.kind)

    rendered = Notifications.render(notification, scope)
    url = rendered.path && links.absolute_url(rendered.path)
    source = Catalog.source_for(notification.kind)

    %{subject: subject, text: text} =
      if function_exported?(source, :render_email, 2),
        do: source.render_email(notification, scope),
        else: default_content(rendered, url)

    label =
      case Catalog.fetch(notification.kind) do
        {:ok, kind} -> kind.label
        :error -> notification.kind
      end

    settings = links.settings_url(scope.account)

    footer = """


    --
    You get this email because of your notification settings in #{scope.account.name}.
    Change them: #{settings}
    Stop these emails: #{unsubscribe}
    """

    html_footer =
      ~s(<hr><p>You get this email because of your notification settings in ) <>
        ~s(#{Liquid.escape(scope.account.name)}. <a href="#{Liquid.escape(settings)}">) <>
        ~s(Change them</a> or <a href="#{Liquid.escape(unsubscribe)}">stop these emails</a>.</p>\n)

    parts =
      (Catalog.fetch!(notification.kind).email_template || "notifications:immediate")
      |> GoodBase.Templates.render(
        %{
          "account" => %{"name" => scope.account.name},
          "kind" => %{"name" => notification.kind, "label" => label},
          "notification" => %{
            "subject" => subject,
            "text" => text,
            "title" => rendered.title,
            "body" => rendered.body,
            "url" => url
          }
        },
        account_id: notification.account_id
      )
      |> EmailTemplates.append_footer(footer, html_footer)

    scope.user.email
    |> EmailTemplates.email(parts)
    |> header("List-Unsubscribe", "<#{unsubscribe}>")
    |> header("List-Unsubscribe-Post", "List-Unsubscribe=One-Click")
  end

  defp default_content(rendered, url) do
    text =
      [rendered.title, rendered.body, url]
      |> Enum.reject(&is_nil/1)
      |> Enum.join("\n\n")

    %{subject: rendered.title, text: text}
  end
end
