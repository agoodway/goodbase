defmodule GoodBase.EmailTemplates do
  @moduledoc """
  Email facade over `GoodBase.Templates` for sending transactional and
  notification emails via `GoodBase.Mailer`, appending non-removable footers,
  and managing the installation's HTML email layout (`GoodBase.EmailTemplates.Layout`).

  Send an email template with:

      GoodBase.EmailTemplates.deliver("accounts:login_link", user.email, %{
        "user" => %{"email" => user.email},
        "url" => url
      })
  """
  import Swoosh.Email, except: [from: 2]

  alias GoodBase.Accounts.User
  alias GoodBase.EmailTemplates.Layout
  alias GoodBase.EmailTemplates.Template, as: LegacyEmailTemplate
  alias GoodBase.{Mailer, Templates}
  alias GoodBase.Templates.{Catalog, Override, Template}

  @type parts :: %{subject: String.t(), text_body: String.t(), html_body: String.t() | nil}

  @doc "The telemetry event emitted when an overridden part falls back to its default."
  @spec fallback_event() :: [atom()]
  defdelegate fallback_event(), to: Templates

  @doc """
  Renders email template `key` with `variables` and sends it to `recipient`.
  Returns `{:ok, email}` or the mailer's error. Raises `ArgumentError` for a
  key outside the catalog.
  """
  @spec deliver(String.t(), Swoosh.Email.Recipient.t(), map()) ::
          {:ok, Swoosh.Email.t()} | {:error, term()}
  @spec deliver(String.t(), Swoosh.Email.Recipient.t(), map(), keyword()) ::
          {:ok, Swoosh.Email.t()} | {:error, term()}
  def deliver(key, recipient, variables, opts \\ []) do
    email =
      email(
        recipient,
        Templates.render(key, variables, Keyword.take(opts, [:account_id])),
        Keyword.delete(opts, :account_id)
      )

    with {:ok, _metadata} <- Mailer.deliver(email), do: {:ok, email}
  end

  @doc "An email to `recipient` with rendered `parts`, from the configured sender."
  @spec email(Swoosh.Email.Recipient.t(), parts()) :: Swoosh.Email.t()
  @spec email(Swoosh.Email.Recipient.t(), parts(), keyword()) :: Swoosh.Email.t()
  def email(recipient, parts, opts \\ []) do
    new()
    |> to(recipient)
    |> Swoosh.Email.from(Mailer.default_from())
    |> subject(parts.subject)
    |> text_body(parts.text_body)
    |> then(&if(parts.html_body, do: html_body(&1, parts.html_body), else: &1))
    |> then(fn email -> Enum.reduce(opts, email, &apply_option/2) end)
  end

  defp apply_option({key, value}, email) when key in [:from, :reply_to, :cc, :bcc],
    do: apply(Swoosh.Email, key, [email, value])

  defp apply_option({:headers, values}, email),
    do: Enum.reduce(values, email, fn {k, v}, acc -> header(acc, k, v) end)

  defp apply_option({:attachments, values}, email),
    do: Enum.reduce(values, email, &attachment(&2, &1))

  defp apply_option({:provider_options, values}, email) do
    Enum.reduce(values, email, fn {k, v}, acc -> put_provider_option(acc, k, v) end)
  end

  @doc """
  Adds a footer a template cannot remove: `text` after the text body, and
  `html` (already escaped) before the HTML body's `</body>`, or after it.
  """
  @spec append_footer(parts(), String.t(), String.t()) :: parts()
  def append_footer(parts, text, html) do
    html_body =
      cond do
        is_nil(parts.html_body) ->
          nil

        parts.html_body =~ "</body>" ->
          String.replace(parts.html_body, "</body>", html <> "</body>", global: false)

        true ->
          parts.html_body <> html
      end

    %{parts | text_body: parts.text_body <> text, html_body: html_body}
  end

  @doc """
  Renders email template `key` with `variables`, using the override's parts
  where they render and the defaults elsewhere, wrapped in the HTML layout.
  """
  @spec render(String.t(), map()) :: parts()
  def render(key, variables) when is_map(variables) do
    Templates.render(key, variables)
  end

  @doc "Lists email templates (and any orphaned overrides) with their overrides."
  @spec list() :: [map()]
  def list do
    emails = Templates.list(kind: "email")
    orphans = Templates.list() |> Enum.filter(&is_nil(&1.template))
    emails ++ orphans
  end

  @doc "The template with `key` and its override, or `{:error, :not_found}`."
  @spec get(term()) :: {:ok, Template.t(), Override.t() | nil} | {:error, :not_found}
  defdelegate get(key), to: Templates

  @doc "The source an editor starts from for each part of `template`."
  @spec sources(Template.t() | LegacyEmailTemplate.t(), Override.t() | nil) :: %{
          atom() => String.t()
        }
  def sources(template, override),
    do: Templates.sources(Catalog.normalize_template(template), override)

  @doc "Returns a validated override changeset for `template`."
  @spec change(Template.t() | LegacyEmailTemplate.t(), Override.t() | nil, map()) ::
          Ecto.Changeset.t()
  def change(template, override, attrs \\ %{}),
    do: Templates.change(Catalog.normalize_template(template), override, attrs)

  @doc "Saves the override of `key` from `attrs`, as `user`."
  @spec save(String.t(), map(), User.t()) ::
          {:ok, Override.t() | nil} | {:error, Ecto.Changeset.t()} | {:error, :not_found}
  defdelegate save(key, attrs, user), to: Templates

  @doc "Deletes the override with `key`, if any."
  @spec reset(String.t()) :: :ok
  defdelegate reset(key), to: Templates

  @doc "Renders a preview of `template` with `changeset` and its sample."
  @spec preview(Template.t() | LegacyEmailTemplate.t(), Ecto.Changeset.t()) :: parts()
  def preview(template, changeset),
    do: Templates.preview(Catalog.normalize_template(template), changeset)

  @doc "Sends the preview of `changeset` to `user`, with `\"[Test]\"` before the subject."
  @spec send_test(Template.t() | LegacyEmailTemplate.t(), Ecto.Changeset.t(), User.t()) ::
          {:ok, Swoosh.Email.t()} | {:error, term()}
  def send_test(template, changeset, %User{} = user),
    do: template |> Catalog.normalize_template() |> preview(changeset) |> send_rendered_test(user)

  @doc false
  @spec send_rendered_test(parts(), User.t()) :: {:ok, Swoosh.Email.t()} | {:error, term()}
  def send_rendered_test(parts, %User{} = user) do
    email = email(user.email, %{parts | subject: "[Test] " <> parts.subject})

    with {:ok, _metadata} <- Mailer.deliver(email), do: {:ok, email}
  end

  @layout_preview_key "accounts:login_link"
  @layout_max_length 100_000

  @doc "The layout override, or `nil` when every HTML email uses the default layout."
  @spec get_layout() :: Override.t() | nil
  def get_layout, do: Templates.global_override(Layout.key())

  @doc "The layout source an editor starts from: the override's, else the default."
  @spec layout_source(Override.t() | nil) :: String.t()
  def layout_source(override), do: Override.part(override, :html_body) || Layout.default()

  @doc """
  A changeset of the layout override with `attrs` (only `"html_body"` is read).
  A source left blank or equal to the default produces empty `parts`. Any other
  must render in strict mode and output `{{ content }}`.
  """
  @spec change_layout(Override.t() | nil, map()) :: Ecto.Changeset.t()
  def change_layout(override, attrs \\ %{}) when is_map(attrs) do
    base = Override.changeset(override || %Override{key: Layout.key()}, %{})

    case fetch_layout_source(attrs) do
      :missing ->
        case Override.part(override, :html_body) do
          nil -> base
          existing -> validate_layout_source(base, existing)
        end

      {:ok, nil} ->
        Ecto.Changeset.put_change(base, :parts, %{})

      {:ok, source} when is_binary(source) ->
        validate_layout_source(base, source)

      {:ok, _non_binary} ->
        Ecto.Changeset.add_error(base, :html_body, "is invalid")
    end
  end

  defp fetch_layout_source(attrs) do
    cond do
      Map.has_key?(attrs, "html_body") -> {:ok, Map.get(attrs, "html_body")}
      Map.has_key?(attrs, :html_body) -> {:ok, Map.get(attrs, :html_body)}
      true -> :missing
    end
  end

  defp validate_layout_source(base, source) do
    cond do
      String.trim(source) == "" or Templates.same_source?(source, Layout.default()) ->
        Ecto.Changeset.put_change(base, :parts, %{})

      String.length(source) > @layout_max_length ->
        base
        |> Ecto.Changeset.put_change(:parts, %{"html_body" => source})
        |> Ecto.Changeset.add_error(
          :html_body,
          "should be at most %{count} character(s)",
          count: @layout_max_length,
          validation: :length,
          kind: :max,
          type: :string
        )

      message = Layout.error(source) ->
        base
        |> Ecto.Changeset.put_change(:parts, %{"html_body" => source})
        |> Ecto.Changeset.add_error(:html_body, message)

      true ->
        Ecto.Changeset.put_change(base, :parts, %{"html_body" => source})
    end
  end

  @doc """
  Saves the layout from `attrs`, as `user`. A layout equal to the default
  deletes the override, returning `{:ok, nil}`.
  """
  @spec save_layout(map(), User.t()) ::
          {:ok, Override.t() | nil} | {:error, Ecto.Changeset.t()}
  def save_layout(attrs, %User{} = user) do
    changeset = change_layout(get_layout(), attrs)
    parts = Ecto.Changeset.get_field(changeset, :parts) || %{}

    cond do
      not changeset.valid? ->
        {:error, %{changeset | action: :validate}}

      parts == %{} ->
        :ok = Templates.reset(Layout.key(), user)
        {:ok, nil}

      true ->
        Templates.persist(changeset, user)
    end
  end

  @doc """
  Renders the log-in link email with its sample in the layout of `changeset`
  (from `change_layout/2`), or the default layout while it has errors.
  """
  @spec preview_layout(Ecto.Changeset.t()) :: parts()
  def preview_layout(%Ecto.Changeset{} = changeset) do
    template = Catalog.fetch!(@layout_preview_key)

    layout_override =
      if changeset.valid? do
        Ecto.Changeset.apply_changes(changeset)
      else
        nil
      end

    Templates.preview(template, Templates.change(template, nil, %{}), template.sample,
      layout_override: layout_override
    )
  end

  @doc "Sends the layout preview of `changeset` to `user`, with `\"[Test]\"` before the subject."
  @spec send_layout_test(Ecto.Changeset.t(), User.t()) ::
          {:ok, Swoosh.Email.t()} | {:error, term()}
  def send_layout_test(changeset, %User{} = user),
    do: changeset |> preview_layout() |> send_rendered_test(user)
end
