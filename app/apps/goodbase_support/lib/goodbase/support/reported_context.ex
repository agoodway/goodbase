defmodule GoodBase.Support.ReportedContext do
  @moduledoc """
  Captures, sanitizes, and formats triage context for support chats and tickets:
  page labels and sanitized routes, requester account roles at submission time,
  browser and OS family parsed from User-Agent, copyable diagnostic IDs, and
  explicitly attached screenshots.

  Sensitive values are excluded by default: query strings and fragments are
  dropped unless explicitly allowlisted via `config :goodbase_support, :safe_query_params`,
  account slugs and ID/token path segments are normalized, raw User-Agent strings
  are reduced to browser/OS families, and raw IP addresses or cookies are never stored.
  """

  import Ecto.Query

  alias GoodBase.Accounts.{Account, AccountUser, Scope, User}
  alias GoodBase.Authorization.{AccountUserRole, Role}
  alias GoodBase.Repo
  alias GoodBase.Storage
  alias GoodBase.Storage.StoredFile
  alias GoodBase.Support.{Message, TicketEntry}

  @max_path_len 240
  @max_label_len 120
  @max_location_len 200
  @max_diagnostic_id_len 128
  @max_attachments 20
  @support_uploaders ["support_attachments", "support_screenshots"]

  @uuid_regex ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/i
  @digits_regex ~r/\A\d+\z/
  @token_prefix_regex ~r/\A(?:sk|pk|whin|whsec|gb)_/i
  @sensitive_single_prefixes MapSet.new(~w(confirm-email log-in reset-password unsubscribe))
  @sensitive_pair_prefixes MapSet.new([{"storage", "files"}, {"webhooks", "in"}])

  @known_labels %{
    "/" => "Home",
    "/dashboard" => "Dashboard",
    "/dashboard/accounts/:account_slug" => "Dashboard",
    "/dashboard/accounts/:account_slug/support" => "Support",
    "/dashboard/accounts/:account_slug/support/tickets/new" => "New support ticket",
    "/dashboard/accounts/:account_slug/support/tickets/:id" => "Support ticket",
    "/dashboard/accounts/:account_slug/users" => "Users",
    "/dashboard/accounts/:account_slug/roles" => "Roles",
    "/dashboard/accounts/:account_slug/service-accounts" => "Service accounts",
    "/dashboard/accounts/:account_slug/notifications" => "Notifications",
    "/dashboard/accounts/:account_slug/settings" => "Account settings",
    "/dashboard/accounts/:account_slug/settings/notifications" => "Notification settings",
    "/users/settings" => "User settings",
    "/users/log-in" => "Log in",
    "/users/register" => "Register"
  }

  @structured_keys [
    "submission_source",
    "page_path",
    "page_label",
    "reported_location",
    "latest_path",
    "latest_page_label",
    "start_path",
    "start_page_label",
    "chat_start_path",
    "chat_start_page_label",
    "account_roles",
    "browser",
    "os",
    "diagnostic_id",
    "attachments"
  ]

  @doc "Returns the set of structured keys rendered by the Reported context panel."
  @spec structured_keys() :: MapSet.t(String.t())
  def structured_keys, do: Enum.into(@structured_keys, MapSet.new())

  @doc """
  Builds a sanitized `%{path: String.t() | nil, label: String.t() | nil}` snapshot
  from raw browser/request values, invoking `:page_context_formatter` if configured.
  """
  @spec build_page_snapshot(map() | keyword()) :: %{
          path: String.t() | nil,
          label: String.t() | nil
        }
  def build_page_snapshot(input) when is_list(input),
    do: input |> Map.new() |> build_page_snapshot()

  def build_page_snapshot(input) when is_map(input) do
    raw_path = fetch_string(input, [:path, "path", :start_path, "start_path"])
    raw_query = fetch_string(input, [:query, "query", :search, "search"])
    raw_title = fetch_string(input, [:title, "title", :page_title, "page_title"])

    sanitized_path = sanitize_path(raw_path, query: raw_query)
    label = normalize_page_label(raw_title, sanitized_path)

    apply_formatter(%{
      raw_path: raw_path,
      raw_query: raw_query,
      raw_title: raw_title,
      path: sanitized_path,
      label: label
    })
  end

  @doc """
  Sanitizes a path or URL: removes scheme/host and fragments, drops query params
  unless listed in `config :goodbase_support, :safe_query_params`, and replaces
  account slugs (unless `:account_slug` is in `:safe_route_params`), UUIDs,
  numeric IDs, and token segments with placeholders.
  """
  @spec sanitize_path(String.t() | nil, keyword()) :: String.t() | nil
  def sanitize_path(path, opts \\ [])

  def sanitize_path(nil, _opts), do: nil

  def sanitize_path(path, opts) when is_binary(path) do
    trimmed = String.trim(path)

    if trimmed == "" do
      nil
    else
      uri = parse_path_uri(trimmed)
      raw_path = uri.path || "/"
      raw_query = uri.query || normalize_query_string(Keyword.get(opts, :query))

      sanitized =
        raw_path
        |> String.split("/", trim: true)
        |> sanitize_segments(safe_route_params())
        |> format_segments()

      sanitized
      |> maybe_append_safe_query(raw_query)
      |> truncate(@max_path_len)
    end
  end

  def sanitize_path(_other, _opts), do: nil

  @doc """
  Normalizes a browser page title into a concise label, stripping the product
  brand suffix and falling back to a readable label derived from `sanitized_path`.
  """
  @spec normalize_page_label(String.t() | nil, String.t() | nil) :: String.t() | nil
  def normalize_page_label(raw_title, sanitized_path \\ nil) do
    cleaned =
      case raw_title do
        title when is_binary(title) ->
          title
          |> String.trim()
          |> strip_brand_suffix()
          |> String.trim()
          |> blank_to_nil()
          |> truncate(@max_label_len)

        _ ->
          nil
      end

    cleaned || fallback_label_from_path(sanitized_path)
  end

  @doc """
  Sanitizes the optional "Where did this happen?" location entered on the
  dashboard Support ticket form. If the user pasted a URL or route path, runs
  `sanitize_path/1` so sensitive query strings or tokens are stripped.
  """
  @spec sanitize_location(String.t() | nil) :: String.t() | nil
  def sanitize_location(nil), do: nil

  def sanitize_location(value) when is_binary(value) do
    trimmed = String.trim(value)

    cond do
      trimmed == "" ->
        nil

      String.starts_with?(trimmed, ["http://", "https://", "/"]) ->
        sanitize_path(trimmed)

      true ->
        truncate(trimmed, @max_location_len)
    end
  end

  def sanitize_location(_other), do: nil

  @doc """
  Extracts an account slug from a `/dashboard/accounts/:account_slug/...` path
  when present and valid.
  """
  @spec extract_account_slug(String.t() | nil) :: String.t() | nil
  def extract_account_slug(path) when is_binary(path) do
    uri = parse_path_uri(String.trim(path))

    case String.split(uri.path || "", "/", trim: true) do
      ["dashboard", "accounts", slug | _rest] ->
        if Account.valid_slug?(slug), do: slug, else: nil

      _ ->
        nil
    end
  end

  def extract_account_slug(_other), do: nil

  @doc """
  Parses a User-Agent header into compact `%{"browser" => ..., "os" => ...}` family
  labels, omitting unknown values and never keeping the raw User-Agent string.
  """
  @spec parse_user_agent(String.t() | nil) :: map()
  def parse_user_agent(ua) when is_binary(ua) and ua != "" do
    %{}
    |> maybe_put("browser", detect_browser(ua))
    |> maybe_put("os", detect_os(ua))
  end

  def parse_user_agent(_other), do: %{}

  @doc """
  Resolves the user's current role names for `account` directly from the database
  (Owner first, then alphabetical). Returns `[]` when either is missing or the
  user is not a member of that account.
  """
  @spec resolve_account_roles(User.t() | Ecto.UUID.t() | nil, Account.t() | Ecto.UUID.t() | nil) ::
          [String.t()]
  def resolve_account_roles(nil, _account), do: []
  def resolve_account_roles(_user, nil), do: []

  def resolve_account_roles(user_or_id, account_or_id) do
    user_id = extract_id(user_or_id)
    account_id = extract_id(account_or_id)

    if is_binary(user_id) and is_binary(account_id) do
      from(au in AccountUser,
        join: aur in AccountUserRole,
        on: aur.account_user_id == au.id,
        join: r in Role,
        on: r.id == aur.role_id,
        where: au.user_id == ^user_id and au.account_id == ^account_id,
        order_by: [desc: fragment("? = 'owner'", r.template_key), asc: r.name],
        select: r.name
      )
      |> Repo.all()
      |> Enum.uniq()
    else
      []
    end
  end

  @doc """
  Builds the initial `visitor_context` map for a newly created chat session.
  """
  @spec build_session_context(User.t() | nil, Account.t() | nil, keyword()) :: map()
  def build_session_context(user, account, opts \\ []) do
    page =
      build_page_snapshot(%{
        path: Keyword.get(opts, :start_path),
        query: Keyword.get(opts, :start_query),
        title: Keyword.get(opts, :start_page_title)
      })

    ua_info = parse_user_agent(Keyword.get(opts, :user_agent))
    roles = resolve_account_roles(user, account)
    diagnostic_id = sanitize_diagnostic_id(Keyword.get(opts, :diagnostic_id))

    %{}
    |> maybe_put("start_path", page.path)
    |> maybe_put("start_page_label", page.label)
    |> maybe_put_list("account_roles", roles)
    |> Map.merge(ua_info)
    |> maybe_put("diagnostic_id", diagnostic_id)
  end

  @doc """
  Merges send-time page context, diagnostics, and screenshot attachments into an
  existing session's `visitor_context` without overwriting `start_path`, and
  returns `{updated_session_context, message_metadata}`.
  """
  @spec merge_message_context(map() | nil, map(), User.t() | nil, Account.t() | nil) ::
          {map(), map()}
  def merge_message_context(existing_context, attrs, user, account) do
    existing = if is_map(existing_context), do: existing_context, else: %{}
    page = extract_page_snapshot(attrs)
    ua_info = parse_user_agent(fetch_string(attrs, [:user_agent, "user_agent"]))
    diagnostic_id = sanitize_diagnostic_id(fetch_string(attrs, [:diagnostic_id, "diagnostic_id"]))
    attachments = normalize_attachments(attrs[:attachments] || attrs["attachments"])
    roles = resolve_existing_or_fresh_roles(existing, user, account)

    updated_session_ctx =
      existing
      |> maybe_put("latest_path", page.path)
      |> maybe_put("latest_page_label", page.label)
      |> maybe_put_list("account_roles", roles)
      |> merge_missing_diagnostics(ua_info)
      |> maybe_put("diagnostic_id", diagnostic_id)
      |> merge_attachments(attachments)

    msg_meta =
      attrs
      |> extract_base_metadata()
      |> maybe_put("page_path", page.path)
      |> maybe_put("page_label", page.label)
      |> maybe_put("diagnostic_id", diagnostic_id)
      |> maybe_put_list("attachments", attachments)

    {updated_session_ctx, msg_meta}
  end

  @doc """
  Builds an immutable `reported_context` snapshot for a ticket created from a
  live chat session (widget, admin, or bot).
  """
  @spec build_chat_ticket_context(map(), map(), atom()) :: map()
  def build_chat_ticket_context(session, attrs, source) do
    session_ctx = session.visitor_context || %{}
    {page_path, page_label} = resolve_chat_ticket_page(attrs, session_ctx)
    ua_info = parse_user_agent(fetch_string(attrs, [:user_agent, "user_agent"]))
    roles = resolve_account_roles(session.user_id, session.account_id)
    attachments = normalize_attachments(attrs[:attachments] || attrs["attachments"])

    diagnostic_id =
      sanitize_diagnostic_id(fetch_string(attrs, [:diagnostic_id, "diagnostic_id"])) ||
        session_ctx["diagnostic_id"]

    %{"submission_source" => chat_submission_source(source)}
    |> maybe_put("page_path", page_path)
    |> maybe_put("page_label", page_label)
    |> maybe_put_list("account_roles", roles)
    |> maybe_put("browser", ua_info["browser"] || session_ctx["browser"])
    |> maybe_put("os", ua_info["os"] || session_ctx["os"])
    |> maybe_put("diagnostic_id", diagnostic_id)
    |> maybe_put_list("attachments", attachments)
    |> maybe_put_chat_start(session_ctx, page_path)
  end

  @doc """
  Builds an immutable `reported_context` snapshot for a ticket filed from the
  account dashboard Support page.
  """
  @spec build_dashboard_ticket_context(Scope.t(), map()) :: map()
  def build_dashboard_ticket_context(%Scope{user: user, account: account}, attrs) do
    ua_info = parse_user_agent(fetch_string(attrs, [:user_agent, "user_agent"]))
    diagnostic_id = sanitize_diagnostic_id(fetch_string(attrs, [:diagnostic_id, "diagnostic_id"]))
    location = sanitize_location(fetch_string(attrs, [:reported_location, "reported_location"]))
    roles = resolve_account_roles(user, account)
    attachments = normalize_attachments(attrs[:attachments] || attrs["attachments"])

    %{
      "submission_source" => "dashboard_support",
      "page_path" => "/dashboard/accounts/:account_slug/support",
      "page_label" => "Support"
    }
    |> maybe_put("reported_location", location)
    |> maybe_put_list("account_roles", roles)
    |> Map.merge(ua_info)
    |> maybe_put("diagnostic_id", diagnostic_id)
    |> maybe_put_list("attachments", attachments)
  end

  @doc "Converts a `GoodBase.Storage.StoredFile` into a compact storable attachment map."
  @spec format_attachment(StoredFile.t()) :: map()
  def format_attachment(%StoredFile{} = file) do
    %{
      "file_id" => file.id,
      "filename" => file.filename,
      "content_type" => file.content_type,
      "byte_size" => file.byte_size
    }
  end

  @doc """
  Loads ready `StoredFile` rows for `attachments` and builds fresh signed URLs
  authorized for `scope` (never persisting signed URLs in the database).
  """
  @spec present_attachments(Scope.t() | nil, [map()] | nil) :: [map()]
  def present_attachments(_scope, nil), do: []
  def present_attachments(_scope, []), do: []

  def present_attachments(scope, attachments) when is_list(attachments) do
    files_by_id = load_ready_files(attachments)
    Enum.flat_map(attachments, &present_attachment_item(scope, files_by_id, &1))
  end

  @doc """
  Loads ready support `StoredFile` rows for a list of attachment maps and signs
  short-lived URLs via `GoodBase.Storage.signed_url/1`.

  Only call after the owning session or ticket has already been authorized for
  the viewer. Restricts lookups to files stored by support uploaders.
  """
  @spec present_public_attachments([map()] | nil) :: [map()]
  def present_public_attachments(list) when is_list(list) and list != [] do
    files_by_id = load_ready_files(list, only_support_uploaders: true)

    Enum.flat_map(list, fn item ->
      case Map.get(files_by_id, item["file_id"] || item[:file_id]) do
        %StoredFile{} = file -> [build_signed_presented_attachment(file)]
        nil -> []
      end
    end)
  end

  def present_public_attachments(_other), do: []

  @doc """
  Loads ready support `StoredFile` rows for a `:public` chat `message` and signs
  short-lived URLs via `GoodBase.Storage.signed_url/1`.

  Always returns `[]` for `:internal` messages so internal-note files can never
  be surfaced on customer views. Only loads files stored by support uploaders.
  """
  @spec present_public_message_attachments(Message.t() | nil) :: [map()]
  def present_public_message_attachments(%Message{
        visibility: :public,
        metadata: %{"attachments" => list}
      })
      when is_list(list) and list != [] do
    present_public_attachments(list)
  end

  def present_public_message_attachments(_other), do: []

  @doc """
  Loads ready support `StoredFile` rows for a `:public` `TicketEntry` and signs
  short-lived URLs via `GoodBase.Storage.signed_url/1`.

  Always returns `[]` for `:internal` entries so internal-note files can never
  be surfaced on customer views. Only loads files stored by support uploaders.
  """
  @spec present_public_ticket_entry_attachments(TicketEntry.t() | nil) :: [map()]
  def present_public_ticket_entry_attachments(%TicketEntry{
        visibility: :public,
        metadata: %{"attachments" => list}
      })
      when is_list(list) and list != [] do
    present_public_attachments(list)
  end

  def present_public_ticket_entry_attachments(_other), do: []

  @doc """
  Returns a fallback message body when attachments are sent without typed text.
  """
  @spec attachment_fallback_body([map()]) :: String.t()
  def attachment_fallback_body(attachments) when is_list(attachments) and attachments != [] do
    all_images? = Enum.all?(attachments, &image_attachment?/1)
    count = length(attachments)

    cond do
      all_images? and count == 1 -> "Attached a screenshot."
      all_images? -> "Attached #{count} screenshots."
      count == 1 -> "Attached a file."
      true -> "Attached #{count} files."
    end
  end

  def attachment_fallback_body(_other), do: "Attached a file."

  @doc """
  Normalizes a list of `StoredFile` structs or attachment maps into compact
  storable string-keyed maps, deduplicated by `file_id` and capped at 20 items.
  """
  @spec normalize_attachments(term()) :: [map()]
  def normalize_attachments(list) when is_list(list) do
    list
    |> Enum.flat_map(fn
      %StoredFile{} = file ->
        [format_attachment(file)]

      %{"file_id" => id} = map when is_binary(id) ->
        if valid_uuid?(id) do
          [
            %{
              "file_id" => id,
              "filename" => to_string(map["filename"] || "attachment"),
              "content_type" => to_string(map["content_type"] || "application/octet-stream"),
              "byte_size" => map["byte_size"] || 0
            }
          ]
        else
          []
        end

      %{file_id: id} = map when is_binary(id) ->
        if valid_uuid?(id) do
          [
            %{
              "file_id" => id,
              "filename" => to_string(map[:filename] || "attachment"),
              "content_type" => to_string(map[:content_type] || "application/octet-stream"),
              "byte_size" => map[:byte_size] || 0
            }
          ]
        else
          []
        end

      _ ->
        []
    end)
    |> Enum.uniq_by(& &1["file_id"])
    |> Enum.take(@max_attachments)
  end

  def normalize_attachments(_other), do: []

  defp load_ready_files(attachments, opts \\ []) do
    ids =
      attachments
      |> Enum.map(&(&1["file_id"] || &1[:file_id]))
      |> Enum.filter(&valid_uuid?/1)
      |> Enum.uniq()

    if ids == [] do
      %{}
    else
      query = from(f in StoredFile, where: f.id in ^ids and f.status == "ready")

      query =
        if Keyword.get(opts, :only_support_uploaders, false) do
          where(query, [f], f.uploader in ^@support_uploaders)
        else
          query
        end

      query
      |> Repo.all()
      |> Map.new(&{&1.id, &1})
    end
  end

  defp present_attachment_item(scope, files_by_id, item) do
    case Map.get(files_by_id, item["file_id"] || item[:file_id]) do
      %StoredFile{} = file ->
        [build_presented_attachment(scope, file)]

      nil ->
        []
    end
  end

  defp build_presented_attachment(scope, %StoredFile{} = file) do
    url =
      case Storage.url(scope, file) do
        {:ok, signed_url} -> signed_url
        {:error, _reason} -> nil
      end

    present_file_map(file, url)
  end

  defp build_signed_presented_attachment(%StoredFile{} = file) do
    url =
      case Storage.signed_url(file) do
        {:ok, signed_url} -> signed_url
        {:error, _reason} -> nil
      end

    present_file_map(file, url)
  end

  defp present_file_map(%StoredFile{} = file, url) do
    %{
      id: file.id,
      filename: file.filename,
      content_type: file.content_type,
      byte_size: file.byte_size,
      url: url,
      image?: safe_raster_image?(file.content_type)
    }
  end

  defp safe_raster_image?(ct) when is_binary(ct) do
    down = String.downcase(ct)
    String.starts_with?(down, "image/") and not String.contains?(down, "svg")
  end

  defp safe_raster_image?(_other), do: false

  defp image_attachment?(%{"content_type" => ct}), do: safe_raster_image?(ct)
  defp image_attachment?(%{content_type: ct}), do: safe_raster_image?(ct)
  defp image_attachment?(_other), do: false

  @doc "Formats a browser/OS summary such as `\"Chrome on macOS\"`, or `nil` if neither is known."
  @spec format_client(map() | nil) :: String.t() | nil
  def format_client(%{"browser" => browser, "os" => os})
      when is_binary(browser) and browser != "" and is_binary(os) and os != "",
      do: "#{browser} on #{os}"

  def format_client(%{"browser" => browser}) when is_binary(browser) and browser != "",
    do: browser

  def format_client(%{"os" => os}) when is_binary(os) and os != "", do: os
  def format_client(_other), do: nil

  ## Private helpers

  defp parse_path_uri(str) do
    if String.starts_with?(str, ["http://", "https://"]) do
      URI.parse(str)
    else
      URI.parse("https://placeholder.local/" <> String.trim_leading(str, "/"))
    end
  end

  defp normalize_query_string(nil), do: nil
  defp normalize_query_string(""), do: nil
  defp normalize_query_string("?" <> rest), do: blank_to_nil(rest)
  defp normalize_query_string(query) when is_binary(query), do: blank_to_nil(query)
  defp normalize_query_string(_), do: nil

  defp sanitize_segments(segments, safe_params) do
    segments
    |> Enum.with_index()
    |> Enum.map(fn {seg, idx} ->
      prev = if idx > 0, do: Enum.at(segments, idx - 1), else: nil
      prev2 = if idx > 1, do: Enum.at(segments, idx - 2), else: nil
      sanitize_segment(seg, prev, prev2, safe_params)
    end)
  end

  defp sanitize_segment(seg, "accounts", prev2, safe_params)
       when prev2 in [nil, "dashboard"] do
    if :account_slug in safe_params or "account_slug" in safe_params do
      seg
    else
      ":account_slug"
    end
  end

  defp sanitize_segment(seg, prev, prev2, _safe_params) do
    cond do
      MapSet.member?(@sensitive_pair_prefixes, {prev2, prev}) -> ":token"
      MapSet.member?(@sensitive_single_prefixes, prev) -> ":token"
      Regex.match?(@uuid_regex, seg) -> ":id"
      Regex.match?(@digits_regex, seg) -> ":id"
      token_like?(seg) -> ":token"
      true -> seg
    end
  end

  defp token_like?(seg) do
    Regex.match?(@token_prefix_regex, seg) or
      (byte_size(seg) >= 24 and not String.contains?(seg, " ") and
         String.match?(seg, ~r/\A[A-Za-z0-9._~-]+\z/) and
         (String.match?(seg, ~r/\d/) or byte_size(seg) >= 32) and
         not normal_slug?(seg))
  end

  defp normal_slug?(seg) do
    byte_size(seg) < 32 and String.match?(seg, ~r/\A[a-z]+(?:-[a-z]+)+\z/)
  end

  defp format_segments([]), do: "/"
  defp format_segments(segments), do: "/" <> Enum.join(segments, "/")

  defp maybe_append_safe_query(path, nil), do: path
  defp maybe_append_safe_query(path, ""), do: path

  defp maybe_append_safe_query(path, raw_query) do
    case safe_query_params() do
      [] ->
        path

      allowed ->
        allowed_set = MapSet.new(allowed, &to_string/1)

        kept =
          raw_query
          |> URI.decode_query()
          |> Enum.filter(fn {k, v} ->
            MapSet.member?(allowed_set, k) and is_binary(v) and v != "" and byte_size(v) <= 64
          end)
          |> Enum.sort_by(&elem(&1, 0))

        if kept == [], do: path, else: path <> "?" <> URI.encode_query(kept)
    end
  end

  defp safe_query_params do
    Application.get_env(:goodbase_support, :safe_query_params, [])
  end

  defp safe_route_params do
    Application.get_env(:goodbase_support, :safe_route_params, [])
  end

  defp apply_formatter(data) do
    case Application.get_env(:goodbase_support, :page_context_formatter) do
      {mod, fun} when is_atom(mod) and is_atom(fun) ->
        run_formatter(fn -> apply(mod, fun, [data]) end, data)

      mod when is_atom(mod) and not is_nil(mod) ->
        apply_module_formatter(mod, data)

      _ ->
        %{path: data.path, label: data.label}
    end
  end

  defp apply_module_formatter(mod, data) do
    if Code.ensure_loaded?(mod) and function_exported?(mod, :format, 1) do
      run_formatter(fn -> mod.format(data) end, data)
    else
      %{path: data.path, label: data.label}
    end
  end

  defp run_formatter(fun, fallback) do
    case fun.() do
      %{} = result ->
        path =
          case Map.get(result, :path, Map.get(result, "path", fallback.path)) do
            p when is_binary(p) -> p |> String.trim() |> blank_to_nil() |> truncate(@max_path_len)
            _ -> fallback.path
          end

        label =
          case Map.get(result, :label, Map.get(result, "label", fallback.label)) do
            l when is_binary(l) ->
              l |> String.trim() |> blank_to_nil() |> truncate(@max_label_len)

            _ ->
              fallback.label
          end

        %{path: path, label: label}

      _ ->
        %{path: fallback.path, label: fallback.label}
    end
  rescue
    _ -> %{path: fallback.path, label: fallback.label}
  end

  defp strip_brand_suffix(title) do
    brand = brand_name()

    if is_binary(brand) and brand != "" do
      escaped = Regex.escape(brand)
      Regex.replace(~r/\s*(?:·|—|-|\|)\s*#{escaped}\z/, title, "")
    else
      title
    end
  end

  defp brand_name do
    brand_mod = Module.concat([GoodBaseWeb, Brand])

    if Code.ensure_loaded?(brand_mod) and function_exported?(brand_mod, :name, 0) do
      brand_mod.name()
    else
      nil
    end
  rescue
    _ -> nil
  end

  defp fallback_label_from_path(nil), do: nil

  defp fallback_label_from_path(path) do
    base = path |> String.split("?", parts: 2) |> hd()

    case Map.get(@known_labels, base) do
      nil ->
        base
        |> String.split("/", trim: true)
        |> Enum.reject(&String.starts_with?(&1, ":"))
        |> List.last()
        |> case do
          nil -> nil
          seg -> seg |> String.replace(["-", "_"], " ") |> String.capitalize()
        end

      label ->
        label
    end
  end

  @browser_rules [
    {["Edg/", "Edge/", "EdgiOS/"], "Edge"},
    {["OPR/", "Opera"], "Opera"},
    {["Vivaldi/"], "Vivaldi"},
    {["SamsungBrowser/"], "Samsung Internet"},
    {["Brave"], "Brave"},
    {["Arc/"], "Arc"},
    {["Firefox/", "FxiOS/"], "Firefox"},
    {["Chrome/", "CriOS/"], "Chrome"},
    {["Safari/"], "Safari"}
  ]

  @os_rules [
    {["iPhone", "iPad", "iPod"], "iOS"},
    {["Android"], "Android"},
    {["CrOS"], "ChromeOS"},
    {["Windows"], "Windows"},
    {["Macintosh", "Mac OS X"], "macOS"},
    {["Linux"], "Linux"}
  ]

  defp detect_browser(ua), do: match_ua_rules(ua, @browser_rules)
  defp detect_os(ua), do: match_ua_rules(ua, @os_rules)

  defp match_ua_rules(ua, rules) do
    Enum.find_value(rules, fn {needles, label} ->
      if Enum.any?(needles, &String.contains?(ua, &1)), do: label
    end)
  end

  defp extract_page_snapshot(attrs) do
    raw_path = fetch_string(attrs, [:page_path, "page_path"])
    raw_query = fetch_string(attrs, [:page_query, "page_query"])
    raw_title = fetch_string(attrs, [:page_title, "page_title"])

    if raw_path || raw_title do
      build_page_snapshot(%{path: raw_path, query: raw_query, title: raw_title})
    else
      %{path: nil, label: nil}
    end
  end

  defp resolve_existing_or_fresh_roles(%{"account_roles" => [_ | _] = list}, _user, _account),
    do: list

  defp resolve_existing_or_fresh_roles(_existing, user, account),
    do: resolve_account_roles(user, account)

  defp extract_base_metadata(attrs) do
    case attrs[:metadata] || attrs["metadata"] do
      m when is_map(m) -> m
      _ -> %{}
    end
  end

  defp resolve_chat_ticket_page(attrs, session_ctx) do
    case extract_page_snapshot(attrs) do
      %{path: nil, label: nil} ->
        {
          session_ctx["latest_path"] || session_ctx["start_path"],
          session_ctx["latest_page_label"] || session_ctx["start_page_label"]
        }

      snap ->
        {snap.path, snap.label}
    end
  end

  defp maybe_put_chat_start(ctx, session_ctx, page_path) do
    start_path = session_ctx["start_path"]

    if is_binary(start_path) and start_path != page_path do
      ctx
      |> maybe_put("chat_start_path", start_path)
      |> maybe_put("chat_start_page_label", session_ctx["start_page_label"])
    else
      ctx
    end
  end

  defp chat_submission_source(:chat_customer), do: "widget"
  defp chat_submission_source(:chat_admin), do: "admin_chat"
  defp chat_submission_source(:chat_bot), do: "bot"
  defp chat_submission_source(other), do: Atom.to_string(other)

  defp merge_missing_diagnostics(ctx, ua_info) do
    Enum.reduce(ua_info, ctx, fn {k, v}, acc ->
      if Map.get(acc, k) in [nil, ""], do: Map.put(acc, k, v), else: acc
    end)
  end

  defp merge_attachments(ctx, []), do: ctx

  defp merge_attachments(ctx, new_items) do
    existing = normalize_attachments(Map.get(ctx, "attachments"))

    merged =
      (existing ++ new_items) |> Enum.uniq_by(& &1["file_id"]) |> Enum.take(@max_attachments)

    Map.put(ctx, "attachments", merged)
  end

  defp sanitize_diagnostic_id(nil), do: nil

  defp sanitize_diagnostic_id(value) when is_binary(value) do
    value
    |> String.trim()
    |> blank_to_nil()
    |> truncate(@max_diagnostic_id_len)
  end

  defp sanitize_diagnostic_id(_other), do: nil

  defp extract_id(%{id: id}) when is_binary(id), do: id
  defp extract_id(id) when is_binary(id), do: id
  defp extract_id(_other), do: nil

  defp fetch_string(map, keys) do
    Enum.find_value(keys, fn key -> map |> Map.get(key) |> trimmed_string() end)
  end

  defp trimmed_string(v) when is_binary(v) do
    case String.trim(v) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp trimmed_string(_other), do: nil

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, _key, ""), do: map
  defp maybe_put(map, key, val), do: Map.put(map, key, val)

  defp maybe_put_list(map, _key, []), do: map
  defp maybe_put_list(map, key, list) when is_list(list), do: Map.put(map, key, list)

  defp blank_to_nil(""), do: nil
  defp blank_to_nil(val), do: val

  defp truncate(nil, _max), do: nil
  defp truncate(str, max) when byte_size(str) <= max, do: str
  defp truncate(str, max), do: String.slice(str, 0, max)

  defp valid_uuid?(id) when is_binary(id), do: match?({:ok, _}, Ecto.UUID.cast(id))
  defp valid_uuid?(_), do: false
end
