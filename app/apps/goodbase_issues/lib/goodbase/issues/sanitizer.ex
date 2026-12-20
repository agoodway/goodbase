defmodule GoodBase.Issues.Sanitizer do
  @moduledoc """
  Scrubs secrets and bounds sizes on error messages, context maps, breadcrumbs,
  URLs, and stacktraces before local persistence or cloud forwarding.
  """

  alias GoodBase.Issues.Config

  @redacted "[FILTERED]"
  @truncated "[TRUNCATED]"
  @max_message_chars 1_024
  @max_url_chars 2_048
  @max_context_keys 50
  @max_context_list_items 50
  @max_context_depth 4
  @max_context_string_chars 1_024
  @max_breadcrumbs 100
  @max_breadcrumb_chars 512
  @max_stacktrace_lines 100
  @max_field_chars 255

  @builtin_sensitive_keys ~w(
    authorization
    cookie
    password
    passwd
    secret
    token
    api_key
    api-key
    access_token
    refresh_token
    code
  )

  @doc "Sanitizes and caps an error message string."
  @spec sanitize_message(term()) :: String.t()
  def sanitize_message(value) when is_binary(value) do
    value
    |> String.trim()
    |> redact_text()
    |> cap(@max_message_chars)
  end

  def sanitize_message(value) do
    value
    |> inspect(limit: 20, printable_limit: 512)
    |> sanitize_message()
  end

  @doc "Caps a short metadata field such as kind, source_line or source_function."
  @spec cap_field(term(), String.t()) :: String.t()
  def cap_field(value, default \\ "-")

  def cap_field(value, default) when is_binary(value) do
    case String.trim(value) do
      "" -> default
      trimmed -> cap(trimmed, @max_field_chars)
    end
  end

  def cap_field(_, default), do: default

  @doc "Sanitizes a context map recursively, redacting sensitive keys and capping size."
  @spec sanitize_context(term()) :: map()
  def sanitize_context(context) when is_map(context) do
    sensitive = sensitive_keys()
    sanitize_map(context, sensitive, 0)
  end

  def sanitize_context(_other), do: %{}

  @doc "Sanitizes and bounds a list of breadcrumb strings."
  @spec sanitize_breadcrumbs(term()) :: [String.t()]
  def sanitize_breadcrumbs(breadcrumbs) when is_list(breadcrumbs) do
    breadcrumbs
    |> Enum.take(@max_breadcrumbs)
    |> Enum.flat_map(fn
      item when is_binary(item) -> [item |> redact_text() |> cap(@max_breadcrumb_chars)]
      _other -> []
    end)
  end

  def sanitize_breadcrumbs(_other), do: []

  @doc "Normalizes an Erlang/Elixir stacktrace into GoodIssues line maps with arguments stripped."
  @spec format_stacktrace(term()) :: [map()]
  def format_stacktrace(frames) when is_list(frames) do
    frames
    |> Enum.take(@max_stacktrace_lines)
    |> Enum.map(&format_frame/1)
  end

  def format_stacktrace(_other), do: []

  @doc "Strips credentials, query strings, and fragments from a URL string."
  @spec sanitize_url(term()) :: String.t() | nil
  def sanitize_url(url) when is_binary(url) do
    trimmed = String.trim(url)

    if trimmed == "" do
      nil
    else
      trimmed
      |> strip_url_parts()
      |> cap(@max_url_chars)
    end
  end

  def sanitize_url(_other), do: nil

  @doc """
  Redacts sensitive query parameters using case-insensitive substring matching
  against built-in and configured filter keys (`:phoenix, :filter_parameters`
  and `:goodbase_issues, :filter_parameters`).
  """
  @spec sanitize_query_string(term()) :: String.t() | nil
  def sanitize_query_string(qs) when is_binary(qs) do
    trimmed = String.trim_leading(qs, "?")

    if trimmed == "" do
      nil
    else
      sensitive = sensitive_keys()

      trimmed
      |> String.split("&")
      |> Enum.map_join("&", &sanitize_query_pair(&1, sensitive))
      |> cap(@max_url_chars)
    end
  end

  def sanitize_query_string(_other), do: nil

  @doc "Redacts inline bearer tokens, basic auth credentials, and sensitive query parameters in text."
  @spec redact_text(String.t()) :: String.t()
  def redact_text(text) when is_binary(text) do
    text
    |> String.replace(~r/(?i)\b(bearer|basic)\s+[A-Za-z0-9\-._~+\/]+=*/, "\\1 #{@redacted}")
    |> String.replace(
      ~r/(?i)([?&](?:token|access_token|refresh_token|api_key|apikey|password|passwd|secret|code)=)[^&#\s]+/,
      "\\1#{@redacted}"
    )
    |> String.replace(~r/(https?:\/\/)[^@\s\/]+@/, "\\1#{@redacted}@")
  end

  @doc "Caps a string to `max` graphemes, appending `\"[TRUNCATED]\"` when shortened."
  @spec cap(String.t(), pos_integer()) :: String.t()
  def cap(str, max) when is_binary(str) and is_integer(max) and max > 0 do
    if String.length(str) <= max do
      str
    else
      keep = max(max - String.length(@truncated), 0)
      String.slice(str, 0, keep) <> @truncated
    end
  end

  defp strip_url_parts(url) do
    case URI.parse(url) do
      %URI{scheme: scheme, host: host} = uri when is_binary(scheme) and is_binary(host) ->
        URI.to_string(%{uri | userinfo: nil, query: nil, fragment: nil})

      _relative ->
        url
        |> String.split(~r/[?#]/, parts: 2)
        |> List.first()
        |> redact_text()
    end
  end

  defp sanitize_query_pair(pair, sensitive) do
    case String.split(pair, "=", parts: 2) do
      [raw_key, raw_value] ->
        if sensitive_key?(safe_uri_decode(raw_key), sensitive) do
          "#{raw_key}=#{@redacted}"
        else
          "#{raw_key}=#{redact_text(raw_value)}"
        end

      [raw_key] ->
        raw_key
    end
  end

  defp safe_uri_decode(value) do
    URI.decode_www_form(value)
  rescue
    ArgumentError -> value
  end

  defp sanitize_map(_map, _sensitive, depth) when depth >= @max_context_depth, do: @truncated

  defp sanitize_map(map, sensitive, depth) do
    map
    |> Enum.sort_by(fn {key, _val} -> key_to_string(key) end)
    |> Enum.take(@max_context_keys)
    |> Map.new(fn {key, value} ->
      key_str = key_to_string(key)
      {key_str, sanitize_entry(key_str, value, sensitive, depth + 1)}
    end)
  end

  defp sanitize_entry(key_str, value, sensitive, depth) do
    if sensitive_key?(key_str, sensitive) do
      @redacted
    else
      sanitize_value(value, sensitive, depth)
    end
  end

  defp sanitize_value(value, _sensitive, _depth) when is_boolean(value) or is_nil(value),
    do: value

  defp sanitize_value(value, _sensitive, _depth) when is_number(value), do: value

  defp sanitize_value(value, _sensitive, _depth) when is_atom(value),
    do: Atom.to_string(value)

  defp sanitize_value(value, _sensitive, _depth) when is_binary(value) do
    value |> redact_text() |> cap(@max_context_string_chars)
  end

  defp sanitize_value(%DateTime{} = value, _sensitive, _depth), do: DateTime.to_iso8601(value)

  defp sanitize_value(%NaiveDateTime{} = value, _sensitive, _depth),
    do: NaiveDateTime.to_iso8601(value)

  defp sanitize_value(%Date{} = value, _sensitive, _depth), do: Date.to_iso8601(value)

  defp sanitize_value(%_{} = struct, _sensitive, _depth) do
    struct |> inspect(limit: 10, printable_limit: 256) |> redact_text() |> cap(256)
  end

  defp sanitize_value(map, sensitive, depth) when is_map(map) do
    sanitize_map(map, sensitive, depth)
  end

  defp sanitize_value(_list, _sensitive, depth) when depth >= @max_context_depth, do: @truncated

  defp sanitize_value(list, sensitive, depth) when is_list(list) do
    list
    |> Enum.take(@max_context_list_items)
    |> Enum.map(&sanitize_value(&1, sensitive, depth + 1))
  end

  defp sanitize_value(other, _sensitive, _depth) do
    other |> inspect(limit: 10, printable_limit: 256) |> redact_text() |> cap(256)
  end

  defp format_frame({module, function, arity_or_args, location}) do
    arity = if is_list(arity_or_args), do: length(arity_or_args), else: arity_or_args

    %{
      application: frame_application(module),
      module: inspect(module),
      function: to_string(function),
      arity: arity,
      file: frame_file(location),
      line: Keyword.get(location, :line)
    }
  end

  defp format_frame(other) do
    %{
      application: nil,
      module: nil,
      function: inspect(other),
      arity: nil,
      file: nil,
      line: nil
    }
  end

  defp frame_application(module) when is_atom(module) do
    case :application.get_application(module) do
      {:ok, app} -> Atom.to_string(app)
      :undefined -> nil
    end
  end

  defp frame_application(_other), do: nil

  defp frame_file(location) when is_list(location) do
    case Keyword.get(location, :file) do
      file when is_list(file) -> List.to_string(file)
      file when is_binary(file) -> file
      _other -> nil
    end
  end

  defp frame_file(_other), do: nil

  defp sensitive_keys do
    configured = Config.filter_parameters()

    (@builtin_sensitive_keys ++ configured)
    |> Enum.map(&(&1 |> to_string() |> String.downcase()))
    |> Enum.uniq()
  end

  defp sensitive_key?(key_str, sensitive) do
    down = String.downcase(key_str)
    Enum.any?(sensitive, &String.contains?(down, &1))
  end

  defp key_to_string(key) when is_binary(key), do: key
  defp key_to_string(key) when is_atom(key), do: Atom.to_string(key)
  defp key_to_string(key), do: inspect(key)
end
