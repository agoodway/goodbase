defmodule GoodBase.AccountProfiles.Config do
  @moduledoc """
  The active installation snapshot. File edits have no effect until reconciliation.
  Configure :profiles as a list of maps with key, label, ownership and values.
  """
  use Ecto.Schema
  alias GoodBase.AccountProfiles.Catalog
  alias GoodBase.Repo

  schema "account_profile_config" do
    field :generation, :integer
    field :snapshot, :map
  end

  @doc "Return the last activated generation and configuration."
  def current, do: Repo.get!(__MODULE__, 1)

  @doc "Read the release configuration without activating it."
  def configured, do: Application.get_env(:goodbase, GoodBase.AccountProfiles, [])

  @doc "Validate and normalize the complete release snapshot."
  def parse(opts) do
    with {:ok, checked} <-
           Keyword.validate(opts, [:profiles, :default, :values, :locks, :sources, :reviewed]) do
      snapshot(checked)
    else
      {:error, keys} -> {:error, {:unknown_options, keys}}
    end
  end

  defp snapshot(opts) do
    profiles = Keyword.get(opts, :profiles, [])
    default = Keyword.get(opts, :default)
    values = Keyword.get(opts, :values, %{})
    locks = Keyword.get(opts, :locks, %{})

    with :ok <- validate(values),
         :ok <- validate(locks),
         {:ok, entries} <- profiles(profiles),
         true <- is_nil(default) or Map.has_key?(entries, default) do
      {:ok, %{"default" => default, "values" => values, "locks" => locks, "profiles" => entries}}
    else
      false -> {:error, :invalid_default}
      error -> error
    end
  end

  @doc "Validate each value against the installed definition catalog."
  def validate(values) when is_map(values) do
    Enum.reduce_while(values, :ok, fn {key, value}, :ok ->
      case is_binary(key) && Catalog.validate(key, value) do
        :ok -> {:cont, :ok}
        error -> {:halt, {:error, {:invalid_value, key, error}}}
      end
    end)
  end

  def validate(_), do: {:error, :invalid_values}

  @doc "Check for a nonblank string."
  def valid_name?(name), do: is_binary(name) and String.trim(name) != ""

  defp profiles(profiles) when is_list(profiles) do
    Enum.reduce_while(profiles, {:ok, %{}}, fn entry, {:ok, acc} ->
      with %{key: key, label: label, ownership: mode} <- entry,
           [] <- Map.keys(entry) -- [:key, :label, :ownership, :values],
           true <- valid_name?(key) and valid_name?(label) and not Map.has_key?(acc, key),
           true <- mode in [:managed, :customizable, "managed", "customizable"],
           values = Map.get(entry, :values, %{}),
           :ok <- validate(values) do
        profile = %{"label" => label, "ownership" => to_string(mode), "values" => values}
        {:cont, {:ok, Map.put(acc, key, profile)}}
      else
        {:error, _} = e -> {:halt, e}
        _ -> {:halt, {:error, :invalid_profile}}
      end
    end)
  end

  defp profiles(_), do: {:error, :invalid_profiles}
end
