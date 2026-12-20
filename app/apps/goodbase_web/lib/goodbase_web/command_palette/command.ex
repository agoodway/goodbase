defmodule GoodBaseWeb.CommandPalette.Command do
  @moduledoc """
  One entry shown in the command palette: a link, an action, or a search result.

  Every command requires `:id` (unique within its provider) and `:title`, plus
  **exactly one** target:

    * `navigate: "/path"` — navigates to an internal page (live navigation when
      a main LiveView is active, full redirect on controller-rendered pages).
    * `href: "/path"` with optional `method: :get | :post | :put | :patch | :delete`
      — performs a full HTTP request. Sign out uses `method: :delete`.
    * `js_event: "app:copy"` — pushes the optional `js_detail` map to the browser.
    * `run: fn context -> ... end` — executes an action in an unlinked
      supervised task and returns `:ok`, `{:ok, message}`, `{:navigate, path}`,
      or `{:error, message}`.
  """

  alias GoodBaseWeb.CommandPalette.Context

  @allowed_methods [:get, :post, :put, :patch, :delete]

  @enforce_keys [:id, :title]
  defstruct [
    :id,
    :title,
    :subtitle,
    :icon,
    :navigate,
    :href,
    :method,
    :run,
    :js_event,
    js_detail: %{},
    group: "Commands",
    keywords: []
  ]

  @type method :: :get | :post | :put | :patch | :delete

  @type action_result ::
          :ok
          | {:ok, String.t()}
          | {:navigate, String.t()}
          | {:error, String.t()}

  @type run_fun :: (Context.t() -> action_result())

  @type t :: %__MODULE__{
          id: String.t(),
          title: String.t(),
          subtitle: String.t() | nil,
          group: String.t(),
          icon: String.t() | nil,
          keywords: [String.t()],
          navigate: String.t() | nil,
          href: String.t() | nil,
          method: method() | nil,
          js_event: String.t() | nil,
          js_detail: map(),
          run: run_fun() | nil
        }

  @doc """
  Returns `true` when `command` is a well-formed `%Command{}` struct.
  """
  @spec valid?(term()) :: boolean()
  def valid?(command), do: match?({:ok, _}, validate(command))

  @doc """
  Validates a command returned by a provider.

  Checks required fields, optional metadata types, that exactly one target is
  set, and that any path is an internal relative path starting with `"/"` (and
  not `"//"`).
  """
  @spec validate(term()) :: {:ok, t()} | {:error, atom()}
  def validate(%__MODULE__{} = cmd) do
    with :ok <- validate_non_blank(cmd.id, :invalid_id),
         :ok <- validate_non_blank(cmd.title, :invalid_title),
         :ok <- validate_non_blank(cmd.group, :invalid_group),
         :ok <- validate_subtitle(cmd.subtitle),
         :ok <- validate_icon(cmd.icon),
         :ok <- validate_keywords(cmd.keywords),
         :ok <- validate_target(cmd) do
      {:ok, cmd}
    end
  end

  def validate(_other), do: {:error, :not_a_command}

  @doc """
  Returns `true` when `path` is a safe internal relative path (starts with
  `"/"`, does not start with `"//"` or `"/\\"`).
  """
  @spec internal_path?(term()) :: boolean()
  def internal_path?("//" <> _), do: false
  def internal_path?("/\\" <> _), do: false
  def internal_path?("/" <> _), do: true
  def internal_path?(_other), do: false

  defp validate_non_blank(value, error) when is_binary(value) do
    if String.trim(value) != "", do: :ok, else: {:error, error}
  end

  defp validate_non_blank(_value, error), do: {:error, error}

  defp validate_subtitle(nil), do: :ok
  defp validate_subtitle(value) when is_binary(value), do: :ok
  defp validate_subtitle(_other), do: {:error, :invalid_subtitle}

  defp validate_icon(nil), do: :ok
  defp validate_icon("hero-" <> rest) when byte_size(rest) > 0, do: :ok
  defp validate_icon(_other), do: {:error, :invalid_icon}

  defp validate_keywords(keywords) when is_list(keywords) do
    if Enum.all?(keywords, &is_binary/1), do: :ok, else: {:error, :invalid_keywords}
  end

  defp validate_keywords(_other), do: {:error, :invalid_keywords}

  defp validate_target(%__MODULE__{
         js_event: event,
         js_detail: detail,
         navigate: nil,
         href: nil,
         method: nil,
         run: nil
       })
       when is_binary(event) and is_map(detail) do
    with :ok <- validate_non_blank(event, :invalid_event) do
      if match?({:ok, _}, Jason.encode(detail)), do: :ok, else: {:error, :invalid_detail}
    end
  end

  defp validate_target(%__MODULE__{js_event: event}) when not is_nil(event),
    do: {:error, :invalid_target}

  defp validate_target(%__MODULE__{navigate: nav, href: nil, method: nil, run: nil})
       when not is_nil(nav) do
    if internal_path?(nav), do: :ok, else: {:error, :invalid_navigate}
  end

  defp validate_target(%__MODULE__{navigate: nav, href: nil, run: nil}) when not is_nil(nav) do
    {:error, :invalid_method}
  end

  defp validate_target(%__MODULE__{navigate: nil, href: href, method: method, run: nil})
       when not is_nil(href) do
    validate_href(href, method)
  end

  defp validate_target(%__MODULE__{navigate: nil, href: nil, method: nil, run: run})
       when not is_nil(run) do
    if is_function(run, 1), do: :ok, else: {:error, :invalid_run}
  end

  defp validate_target(%__MODULE__{navigate: nil, href: nil, run: run}) when not is_nil(run) do
    {:error, :invalid_method}
  end

  defp validate_target(_other), do: {:error, :invalid_target}

  defp validate_href(href, method) do
    if internal_path?(href), do: validate_method(method), else: {:error, :invalid_href}
  end

  defp validate_method(nil), do: :ok
  defp validate_method(method) when method in @allowed_methods, do: :ok
  defp validate_method(_other), do: {:error, :invalid_method}
end
