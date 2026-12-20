defmodule GoodBase.Notifications.Catalog do
  @moduledoc """
  The notification kind catalog: the upstream sources, any optional-app sources
  listed in `config :goodbase, :extra_notification_sources` (keyword map, so
  optional apps and user config merge without clobbering each other), followed
  by any user-app source modules listed in
  `config :goodbase, GoodBase.Notifications, sources: [...]`.

  Config is read on every call so the catalog works where no user app is
  started (migrations, release tasks, seeds).

  Kinds are additive: stored notifications and preferences name them, so a
  kind is never renamed. Rows of a kind that left the catalog are ignored
  and deleted by retention.
  """

  alias GoodBase.Authorization.Catalog, as: PermissionCatalog
  alias GoodBase.CatalogContributions
  alias GoodBase.Notifications.APNs
  alias GoodBase.Notifications.Channels.{Email, InApp, Push, SMS}
  alias GoodBase.Notifications.Kind

  @upstream_sources [GoodBase.Notifications.Sources.Members]
  @channels [:in_app, :email]
  @name_format ~r/\A[a-z][a-z0-9_]{0,62}:[a-z][a-z0-9_]{0,62}\z/

  @doc "The upstream, optional-app, and configured sources, in display order."
  @spec sources() :: [module()]
  def sources,
    do:
      @upstream_sources ++
        legacy_sources() ++ CatalogContributions.entries("notifications.sources")

  defp legacy_sources, do: extra_sources() ++ configured_sources()

  defp extra_sources do
    :goodbase
    |> Application.get_env(:extra_notification_sources, [])
    |> Keyword.values()
    |> Enum.reject(&(&1 in [nil, false]))
  end

  defp configured_sources do
    :goodbase
    |> Application.get_env(GoodBase.Notifications, [])
    |> Keyword.get(:sources, [])
  end

  @doc "Kinds grouped by source, in display order."
  @spec grouped() :: [{module(), [Kind.t()]}]
  def grouped do
    push = adapter(:push)
    for source <- sources(), do: {source, Enum.map(source.kinds(), &with_push(&1, push))}
  end

  defp with_push(kind, nil), do: %{kind | defaults: Map.delete(kind.defaults, :push)}

  defp with_push(%Kind{scope: :account} = kind, Push),
    do: %{kind | defaults: Map.put_new(kind.defaults, :push, :off)}

  defp with_push(kind, _adapter), do: kind

  @doc "Every kind, in display order."
  @spec all() :: [Kind.t()]
  def all, do: Enum.flat_map(grouped(), &elem(&1, 1))

  @doc "Every kind name."
  @spec names() :: MapSet.t(String.t())
  def names, do: MapSet.new(all(), & &1.name)

  @doc "True for the name of a kind in the catalog."
  @spec kind?(term()) :: boolean()
  def kind?(name), do: is_binary(name) and MapSet.member?(names(), name)

  @doc "The kind named `name`, or `:error`."
  @spec fetch(term()) :: {:ok, Kind.t()} | :error
  def fetch(name) do
    case Enum.find(all(), &(&1.name == name)) do
      nil -> :error
      kind -> {:ok, kind}
    end
  end

  @doc "The kind named `name`. Raises `ArgumentError` for a name outside the catalog."
  @spec fetch!(String.t()) :: Kind.t()
  def fetch!(name) do
    case fetch(name) do
      {:ok, kind} -> kind
      :error -> raise ArgumentError, "unknown notification kind #{inspect(name)}"
    end
  end

  @doc "The source that declares the kind named `name`, or `nil`."
  @spec source_for(String.t()) :: module() | nil
  def source_for(name) do
    Enum.find_value(grouped(), fn {source, kinds} ->
      if Enum.any?(kinds, &(&1.name == name)), do: source
    end)
  end

  @doc "The channels, in order."
  @spec channels() :: [Kind.channel()]
  def channels, do: Enum.map(adapters(), & &1.key())

  @doc "Returns delivery modules in registration order."
  @spec adapters() :: [module()]
  def adapters, do: legacy_adapters() ++ CatalogContributions.entries("notifications.channels")

  defp legacy_adapters,
    do:
      [InApp, Email] ++
        push_adapters() ++
        GoodBase.Extensions.entries(:extra_notification_channels) ++
        GoodBase.Notifications.config(:channels, [])

  defp push_adapters, do: if(match?({:ok, _}, APNs.config()), do: [Push], else: [])

  @doc "Finds the configured delivery module for a channel."
  @spec adapter(atom()) :: module() | nil
  def adapter(key), do: Enum.find(adapters(), &(&1.key() == key))

  @doc "The deliveries `channel` allows."
  @spec deliveries(Kind.channel()) :: [Kind.delivery()]
  def deliveries(channel), do: adapter(channel).allowed_deliveries()

  @doc """
  Checks the catalog. Raises `ArgumentError` on a configured upstream source,
  a module that is not a source, a duplicate name, a malformed name or one
  without its source's prefix, a permission outside the permission catalog,
  or a default the channel does not allow.
  """
  @spec validate!() :: :ok
  def validate! do
    CatalogContributions.validate!("notifications.channels", legacy_adapters())
    Enum.each(adapters(), &validate_adapter!/1)
    if SMS in adapters(), do: SMS.validate!()
    if Push in adapters(), do: APNs.validate!()
    GoodBase.Extensions.unique!(channels(), :notification_channel)

    case Enum.filter(
           legacy_sources() ++ CatalogContributions.entries("notifications.sources"),
           &(&1 in @upstream_sources)
         ) do
      [] ->
        :ok

      dups ->
        raise ArgumentError,
              "upstream notification sources are always present, remove #{inspect(dups)} " <>
                "from the configured sources"
    end

    CatalogContributions.validate!("notifications.sources", @upstream_sources ++ legacy_sources())

    permissions = PermissionCatalog.names()

    Enum.each(sources(), &validate_source!/1)

    kinds =
      for source <- sources(), kind <- source.kinds() do
        validate_kind!(source, source.key(), kind, permissions)
        kind.name
      end

    case kinds -- Enum.uniq(kinds) do
      [] -> :ok
      [dup | _] -> raise ArgumentError, "duplicate notification kind #{inspect(dup)}"
    end
  end

  defp validate_adapter!(mod) do
    callbacks = [key: 0, label: 0, allowed_deliveries: 0, deliver: 4]

    unless is_atom(mod) and Code.ensure_loaded?(mod) and
             Enum.all?(callbacks, fn {fun, n} -> function_exported?(mod, fun, n) end) and
             valid_adapter?(mod) do
      raise ArgumentError, "invalid notification channel #{inspect(mod)}"
    end
  end

  defp valid_adapter?(mod) do
    is_atom(mod.key()) and mod.key() not in [:custom, :kind, :allowed, nil, true, false] and
      is_binary(mod.label()) and :off in mod.allowed_deliveries() and
      (mod == Email or mod.allowed_deliveries() -- [:immediate, :off] == [])
  end

  defp valid_defaults?(kind) do
    is_map(kind.defaults) and @channels -- Map.keys(kind.defaults) == [] and
      valid_scope?(kind) and
      Enum.all?(kind.defaults, fn
        {:push, value} -> value in (adapter(:push) || Push).allowed_deliveries()
        {key, value} -> key in channels() and value in deliveries(key)
      end)
  end

  defp valid_scope?(%Kind{scope: :account}), do: true

  defp valid_scope?(%Kind{scope: :system, permission: nil, defaults: %{email: email}}),
    do: email != :digest

  defp valid_scope?(_), do: false

  defp validate_source!(source) do
    with true <- is_atom(source),
         {:module, _} <- Code.ensure_loaded(source),
         true <- function_exported?(source, :key, 0),
         true <- function_exported?(source, :name, 0),
         true <- function_exported?(source, :kinds, 0),
         true <- function_exported?(source, :render, 2) do
      :ok
    else
      _ -> raise ArgumentError, "#{inspect(source)} is not a GoodBase.Notifications.Source"
    end
  end

  defp validate_kind!(source, key, %Kind{name: name} = kind, permissions) do
    unless is_binary(name) and String.starts_with?(name, key <> ":") and
             Regex.match?(@name_format, name) do
      raise ArgumentError,
            "notification kind #{inspect(name)} must be \"#{key}:<name>\" in lowercase " <>
              "letters, digits and _ (#{inspect(source)})"
    end

    validate_permission!(kind, permissions)

    if kind.email_template &&
         not match?(
           {:ok, %{kind: "email"}},
           GoodBase.Templates.Catalog.fetch(kind.email_template)
         ) do
      raise ArgumentError, "invalid email template for #{name}"
    end

    unless valid_defaults?(kind) do
      raise ArgumentError,
            "notification kind #{inspect(name)} has invalid defaults #{inspect(kind.defaults)}"
    end

    :ok
  end

  defp validate_kind!(source, _key, other, _permissions) do
    raise ArgumentError,
          "#{inspect(source)} returned #{inspect(other)}, not a GoodBase.Notifications.Kind"
  end

  defp validate_permission!(%Kind{name: name} = kind, permissions) do
    if kind.recheck_inbox? and (kind.scope != :account or is_nil(kind.permission)) do
      raise ArgumentError, "inbox rechecks require an account permission for #{name}"
    end

    if kind.permission && not MapSet.member?(permissions, kind.permission) do
      raise ArgumentError,
            "notification kind #{inspect(name)} names unknown permission #{inspect(kind.permission)}"
    end
  end
end
