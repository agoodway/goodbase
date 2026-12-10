defmodule GoodBase.EmailTemplates do
  @moduledoc """
  The emails the installation sends, as Liquid templates superadmins can
  override at `/admin/email-templates`.

  Each template in the catalog (`GoodBase.EmailTemplates.Catalog`) has a
  built-in subject, text body and optional HTML body. An override
  (`GoodBase.EmailTemplates.Override`, at most one per key) replaces any of
  them; a part it leaves `nil` uses the default. The HTML body is a
  fragment: it is wrapped in the layout (`GoodBase.EmailTemplates.Layout`),
  which superadmins edit too. Send one with:

      GoodBase.EmailTemplates.deliver("accounts:login_link", user.email, %{
        "user" => %{"email" => user.email},
        "url" => url
      })

  Variables are a string-keyed map. Templates render in lax mode when an
  email is sent, so a missing variable renders empty. An overridden part
  that fails to render falls back to its default, and the override records
  the failure (`last_fallback_*`) and emits
  `[:goodbase, :email_templates, :render, :exception]` with the key, part
  and code, which the debug log captures. Saving an override first renders
  every part against the template's sample in strict mode, so a misspelled
  variable or filter is refused before it reaches anyone. Overrides and the
  layout are cached per key in `GoodBase.Cache` (TTL from the
  `cache:email_templates_ttl_seconds` app setting, default 5 minutes) and
  invalidated across nodes on save or reset.
  """
  import Ecto.Query
  import Swoosh.Email, except: [from: 2]

  alias GoodBase.Accounts.User
  alias GoodBase.{Cache, Mailer, Repo, Settings}
  alias GoodBase.EmailTemplates.{Catalog, Layout, Liquid, Override, Template}

  @type parts :: %{subject: String.t(), text_body: String.t(), html_body: String.t() | nil}

  @fallback_event [:goodbase, :email_templates, :render, :exception]

  @doc "The telemetry event emitted when an overridden part falls back to its default."
  @spec fallback_event() :: [atom()]
  def fallback_event, do: @fallback_event

  ## Sending

  @doc """
  Renders template `key` with `variables` and sends it to `recipient`.
  Returns `{:ok, email}` or the mailer's error. Raises `ArgumentError` for a
  key outside the catalog.
  """
  @spec deliver(String.t(), Swoosh.Email.Recipient.t(), map()) ::
          {:ok, Swoosh.Email.t()} | {:error, term()}
  def deliver(key, recipient, variables) do
    email = recipient |> email(render(key, variables))

    with {:ok, _metadata} <- Mailer.deliver(email), do: {:ok, email}
  end

  @doc """
  An email to `recipient` with rendered `parts`, from the configured sender.
  """
  @spec email(Swoosh.Email.Recipient.t(), parts()) :: Swoosh.Email.t()
  def email(recipient, parts) do
    new()
    |> to(recipient)
    |> Swoosh.Email.from(Mailer.default_from())
    |> subject(parts.subject)
    |> text_body(parts.text_body)
    |> then(&if(parts.html_body, do: html_body(&1, parts.html_body), else: &1))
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
  Renders template `key` with `variables`, using the override's parts where
  they render and the defaults elsewhere. For callers that add to the parts
  or the email before sending, such as a footer or headers.
  """
  @spec render(String.t(), map()) :: parts()
  def render(key, variables) when is_map(variables) do
    template = Catalog.fetch!(key)
    override = fetch_override(key)

    {parts, fallbacks} = compose(template, override, variables)
    record_fallbacks(override, fallbacks)
    wrap_and_record(parts)
  end

  defp wrap_and_record(%{html_body: nil} = parts), do: parts

  defp wrap_and_record(parts) do
    layout = fetch_override(Layout.key())
    {parts, layout_fallbacks} = wrap(parts, layout)
    record_fallbacks(layout, layout_fallbacks)
    parts
  end

  # Wraps the HTML body in the layout override, or the default layout when
  # there is none or it fails to render.
  defp wrap(%{html_body: nil} = parts, _layout), do: {parts, []}

  defp wrap(parts, layout) do
    source = layout && layout.html_body

    case source && Layout.render(source, parts.html_body, parts.subject) do
      {:ok, html} ->
        {%{parts | html_body: html}, []}

      failed ->
        {:ok, html} = Layout.render(Layout.default(), parts.html_body, parts.subject)
        fallbacks = if failed, do: [{:html_body, elem(failed, 1)}], else: []
        {%{parts | html_body: html}, fallbacks}
    end
  end

  defp compose(template, override, variables) do
    Enum.reduce(Template.parts(), {%{}, []}, fn part, {parts, fallbacks} ->
      case compose_part(template, override && Map.get(override, part), part, variables) do
        {:ok, output} -> {Map.put(parts, part, output), fallbacks}
        {:fallback, output, code} -> {Map.put(parts, part, output), fallbacks ++ [{part, code}]}
      end
    end)
  end

  defp compose_part(template, nil, part, variables),
    do: {:ok, default(template, part, variables)}

  defp compose_part(template, source, part, variables) do
    case render_part(part, source, variables) do
      {:ok, output} -> {:ok, output}
      {:error, code, _message} -> {:fallback, default(template, part, variables), code}
    end
  end

  defp default(template, part, variables) do
    with source when is_binary(source) <- Map.get(template.defaults, part),
         {:error, code, _message} <- render_part(part, source, variables) do
      raise "the default #{part} of email template #{template.key} failed (#{code})"
    else
      nil -> nil
      {:ok, output} -> output
    end
  end

  defp render_part(part, source, variables, opts \\ []) do
    opts = Keyword.put(opts, :html, part == :html_body)

    with {:ok, output} <- Liquid.render(source, variables, opts) do
      if part == :subject, do: subject_line(output), else: {:ok, output}
    end
  end

  # A subject is one line. One that renders blank cannot be sent.
  defp subject_line(output) do
    case output |> String.replace(~r/\s+/u, " ") |> String.trim() do
      "" -> {:error, :blank, "renders blank"}
      subject -> {:ok, subject}
    end
  end

  defp record_fallbacks(_override, []), do: :ok

  defp record_fallbacks(%Override{} = override, fallbacks) do
    for {part, code} <- fallbacks do
      :telemetry.execute(@fallback_event, %{count: 1}, %{
        key: override.key,
        part: part,
        code: code
      })
    end

    {part, code} = List.last(fallbacks)

    Repo.update_all(from(o in Override, where: o.id == ^override.id),
      set: [
        last_fallback_at: DateTime.utc_now(:second),
        last_fallback_part: to_string(part),
        last_fallback_code: to_string(code)
      ]
    )

    :ok
  end

  ## Admin

  @doc """
  Every template with its override (or `nil`), in catalog order, as
  `%{template: template, source: name, override: override}`, followed by the
  overrides whose key left the catalog, with `template: nil`.
  """
  @spec list() :: [
          %{template: Template.t() | nil, source: String.t() | nil, override: Override.t() | nil}
        ]
  def list do
    overrides = Repo.all(from o in Override, order_by: o.key) |> Map.new(&{&1.key, &1})

    listed =
      for {source, templates} <- Catalog.grouped(), template <- templates do
        %{template: template, source: source.name(), override: overrides[template.key]}
      end

    known = MapSet.new(listed, & &1.template.key)

    orphans =
      for {key, override} <- overrides,
          key != Layout.key() and not MapSet.member?(known, key) do
        %{template: nil, source: nil, override: override}
      end

    listed ++ Enum.sort_by(orphans, & &1.override.key)
  end

  @doc "The template with `key` and its override, or `{:error, :not_found}`."
  @spec get(term()) :: {:ok, Template.t(), Override.t() | nil} | {:error, :not_found}
  def get(key) do
    case Catalog.fetch(key) do
      {:ok, template} -> {:ok, template, Repo.get_by(Override, key: template.key)}
      :error -> {:error, :not_found}
    end
  end

  @doc """
  The source an editor starts from for each part: the override's where it
  has one, else the default (`\"\"` for an HTML body with no default).
  """
  @spec sources(Template.t(), Override.t() | nil) :: %{Template.part() => String.t()}
  def sources(%Template{} = template, override) do
    Map.new(Template.parts(), fn part ->
      {part, (override && Map.get(override, part)) || template.defaults[part] || ""}
    end)
  end

  @doc """
  A changeset of `template`'s override with `attrs`. A part left blank or
  equal to its default (ignoring line ends and surrounding whitespace) becomes `nil`, so it follows the default. Every other
  part must parse and render against the template's sample in strict mode;
  the errors name the line, and the variable or filter that is unknown.
  """
  @spec change(Template.t(), Override.t() | nil, map()) :: Ecto.Changeset.t()
  def change(%Template{} = template, override, attrs \\ %{}) do
    changeset = Override.changeset(override || %Override{key: template.key}, attrs)

    Enum.reduce(Template.parts(), changeset, &check_part(&2, template, &1))
  end

  defp check_part(changeset, template, part) do
    source = Ecto.Changeset.get_field(changeset, part)

    cond do
      is_nil(source) ->
        changeset

      same_source?(source, template.defaults[part] || "") ->
        Ecto.Changeset.force_change(changeset, part, nil)

      true ->
        case render_part(part, source, template.sample, strict: true) do
          {:ok, _output} -> changeset
          {:error, _code, message} -> Ecto.Changeset.add_error(changeset, part, message)
        end
    end
  end

  # Forms change line ends to CRLF and drop a textarea's first newline and an
  # input's last one, so those differences leave a part equal to its default.
  defp same_source?(a, b), do: normalize(a) == normalize(b)
  defp normalize(text), do: text |> String.replace("\r\n", "\n") |> String.trim()

  @doc """
  Saves the override of the template with `key` from `attrs`, as `user`.
  An override left with no part is deleted, and the result is `{:ok, nil}`.
  """
  @spec save(String.t(), map(), User.t()) ::
          {:ok, Override.t() | nil} | {:error, Ecto.Changeset.t()} | {:error, :not_found}
  def save(key, attrs, %User{} = user) do
    with {:ok, template, override} <- get(key) do
      changeset = change(template, override, attrs)
      candidate = Ecto.Changeset.apply_changes(changeset)

      cond do
        not changeset.valid? ->
          {:error, %{changeset | action: :validate}}

        Enum.all?(Template.parts(), &is_nil(Map.get(candidate, &1))) ->
          :ok = reset(key)
          {:ok, nil}

        true ->
          persist(changeset, user)
      end
    end
  end

  defp persist(changeset, user) do
    changeset
    |> Ecto.Changeset.put_change(:updated_by_id, user.id)
    |> Ecto.Changeset.put_change(:last_fallback_at, nil)
    |> Ecto.Changeset.put_change(:last_fallback_part, nil)
    |> Ecto.Changeset.put_change(:last_fallback_code, nil)
    |> Repo.insert_or_update(force: true)
    |> case do
      {:ok, override} ->
        evict(override.key)
        {:ok, override}

      {:error, changeset} ->
        {:error, changeset}
    end
  end

  @doc "Deletes the override with `key`, if any, so the template uses its defaults."
  @spec reset(String.t()) :: :ok
  def reset(key) when is_binary(key) do
    {deleted, _} = Repo.delete_all(from o in Override, where: o.key == ^key)
    if deleted > 0, do: evict(key)
    :ok
  end

  @doc """
  Renders `template` with its sample, using the parts of `changeset` (from
  `change/3`) that are valid and the defaults for the rest, in the saved
  layout.
  """
  @spec preview(Template.t(), Ecto.Changeset.t()) :: parts()
  def preview(%Template{} = template, %Ecto.Changeset{} = changeset) do
    {parts, _fallbacks} = compose(template, valid_candidate(changeset), template.sample)
    {parts, _fallbacks} = wrap(parts, get_layout())
    parts
  end

  defp valid_candidate(changeset) do
    invalid = Keyword.keys(changeset.errors)
    Enum.reduce(invalid, Ecto.Changeset.apply_changes(changeset), &Map.put(&2, &1, nil))
  end

  @doc "Sends the preview of `changeset` to `user`, with \"[Test]\" before the subject."
  @spec send_test(Template.t(), Ecto.Changeset.t(), User.t()) ::
          {:ok, Swoosh.Email.t()} | {:error, term()}
  def send_test(%Template{} = template, changeset, %User{} = user),
    do: template |> preview(changeset) |> send_parts(user)

  defp send_parts(parts, user) do
    email = email(user.email, %{parts | subject: "[Test] " <> parts.subject})

    with {:ok, _metadata} <- Mailer.deliver(email), do: {:ok, email}
  end

  ## Layout

  # The email a layout is previewed and test-sent with.
  @layout_preview_key "accounts:login_link"

  @doc "The layout override, or `nil` when every HTML email uses the default layout."
  @spec get_layout() :: Override.t() | nil
  def get_layout, do: Repo.get_by(Override, key: Layout.key())

  @doc "The layout source an editor starts from: the override's, else the default."
  @spec layout_source(Override.t() | nil) :: String.t()
  def layout_source(override), do: (override && override.html_body) || Layout.default()

  @doc """
  A changeset of the layout override with `attrs` (only `"html_body"` is
  read). A source left blank or equal to the default becomes `nil`. Any
  other must render in strict mode and output `{{ content }}`.
  """
  @spec change_layout(Override.t() | nil, map()) :: Ecto.Changeset.t()
  def change_layout(override, attrs \\ %{}) do
    changeset =
      Override.changeset(override || %Override{key: Layout.key()}, Map.take(attrs, ["html_body"]))

    source = Ecto.Changeset.get_field(changeset, :html_body)

    cond do
      is_nil(source) ->
        changeset

      same_source?(source, Layout.default()) ->
        Ecto.Changeset.force_change(changeset, :html_body, nil)

      message = Layout.error(source) ->
        Ecto.Changeset.add_error(changeset, :html_body, message)

      true ->
        changeset
    end
  end

  @doc """
  Saves the layout from `attrs`, as `user`. A layout equal to the default
  deletes the override, and the result is `{:ok, nil}`.
  """
  @spec save_layout(map(), User.t()) ::
          {:ok, Override.t() | nil} | {:error, Ecto.Changeset.t()}
  def save_layout(attrs, %User{} = user) do
    changeset = change_layout(get_layout(), attrs)

    cond do
      not changeset.valid? ->
        {:error, %{changeset | action: :validate}}

      is_nil(Ecto.Changeset.get_field(changeset, :html_body)) ->
        :ok = reset(Layout.key())
        {:ok, nil}

      true ->
        persist(changeset, user)
    end
  end

  @doc """
  Renders the log-in link email with its sample in the layout of
  `changeset` (from `change_layout/2`), or the default layout while it has
  errors.
  """
  @spec preview_layout(Ecto.Changeset.t()) :: parts()
  def preview_layout(%Ecto.Changeset{} = changeset) do
    template = Catalog.fetch!(@layout_preview_key)
    {parts, _fallbacks} = compose(template, nil, template.sample)
    {parts, _fallbacks} = wrap(parts, valid_candidate(changeset))
    parts
  end

  @doc "Sends the layout preview of `changeset` to `user`, with \"[Test]\" before the subject."
  @spec send_layout_test(Ecto.Changeset.t(), User.t()) ::
          {:ok, Swoosh.Email.t()} | {:error, term()}
  def send_layout_test(changeset, %User{} = user),
    do: changeset |> preview_layout() |> send_parts(user)

  defp fetch_override(key) do
    case Settings.get("cache:email_templates_ttl_seconds") do
      seconds when seconds > 0 ->
        Cache.read_through(cache_key(key), fn -> Repo.get_by(Override, key: key) end,
          ttl: :timer.seconds(seconds)
        )

      _zero ->
        Repo.get_by(Override, key: key)
    end
  end

  defp evict(key), do: Cache.delete!(cache_key(key))

  defp cache_key(key), do: {:email_template_override, key}
end
