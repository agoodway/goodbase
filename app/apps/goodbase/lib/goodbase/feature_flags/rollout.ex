defmodule GoodBase.FeatureFlags.Rollout do
  @moduledoc """
  Deterministic sticky percentage rollout scoring and percentage parsing.

  Rollouts are stored as integer basis points in `1..9_999` (`0.01%` to
  `99.99%`). For `:accounts` and `:users`, `score/3` hashes
  `"\#{flag_name}:\#{entity_type}:\#{entity_id}"` with SHA-256 and maps the
  first 16 bits uniformly into `0..9999`, ensuring rollouts are sticky,
  monotonic as percentages increase, and uncorrelated across flags.
  """

  alias GoodBase.Accounts.{Account, Scope, User}

  @type rollout_type :: :none | :accounts | :users | :time
  @type entity_type :: :account | :user
  @type basis_points :: 1..9999
  @type score :: 0..9999

  @type rollout_reason ::
          {:rollout, :accounts | :users, basis_points(), score: score()}
          | {:rollout_excluded, :accounts | :users, basis_points(), score: score()}
          | {:rollout, :time, basis_points()}
          | {:rollout_excluded, :time, basis_points()}

  @doc """
  Computes a deterministic score in `0..9999` for `entity_id` on `flag_name`.
  """
  @spec score(String.t(), entity_type(), Ecto.UUID.t()) :: score()
  def score(flag_name, entity_type, entity_id)
      when is_binary(flag_name) and entity_type in [:account, :user] and is_binary(entity_id) do
    <<bucket::unsigned-16, _rest::binary>> =
      :crypto.hash(:sha256, "#{flag_name}:#{entity_type}:#{entity_id}")

    div(bucket * 10_000, 65_536)
  end

  @doc """
  Evaluates a flag's percentage rollout against `scope`.

  Returns `:none` when `rollout_type == :none`, when `basis_points` is invalid,
  or when the rollout targets an entity (`:accounts` or `:users`) absent from
  `scope`.
  """
  @spec evaluate(String.t(), rollout_type(), integer() | nil, Scope.t() | nil) ::
          {:ok, boolean(), rollout_reason()} | :none
  def evaluate(_flag_name, :none, _basis_points, _scope), do: :none

  def evaluate(flag_name, :accounts, bp, %Scope{account: %Account{id: id}})
      when is_integer(bp) and bp in 1..9_999 do
    s = score(flag_name, :account, id)

    if s < bp do
      {:ok, true, {:rollout, :accounts, bp, score: s}}
    else
      {:ok, false, {:rollout_excluded, :accounts, bp, score: s}}
    end
  end

  def evaluate(_flag_name, :accounts, _bp, _scope), do: :none

  def evaluate(flag_name, :users, bp, %Scope{user: %User{id: id}})
      when is_integer(bp) and bp in 1..9_999 do
    s = score(flag_name, :user, id)

    if s < bp do
      {:ok, true, {:rollout, :users, bp, score: s}}
    else
      {:ok, false, {:rollout_excluded, :users, bp, score: s}}
    end
  end

  def evaluate(_flag_name, :users, _bp, _scope), do: :none

  def evaluate(_flag_name, :time, bp, _scope) when is_integer(bp) and bp in 1..9_999 do
    if :rand.uniform(10_000) <= bp do
      {:ok, true, {:rollout, :time, bp}}
    else
      {:ok, false, {:rollout_excluded, :time, bp}}
    end
  end

  def evaluate(_flag_name, _type, _bp, _scope), do: :none

  @doc """
  Parses a percentage (`0.01` to `99.99`, as a string or number) into integer
  basis points (`1..9999`).
  """
  @spec parse_percentage(String.t() | number()) :: {:ok, basis_points()} | {:error, String.t()}
  def parse_percentage(value) when is_integer(value) do
    parse_percentage(value * 1.0)
  end

  def parse_percentage(value) when is_float(value) do
    validate_percentage_float(value)
  end

  def parse_percentage(value) when is_binary(value) do
    trimmed = value |> String.trim() |> String.trim_trailing("%") |> String.trim()

    case Float.parse(trimmed) do
      {num, ""} -> validate_percentage_float(num)
      _other -> {:error, "must be a number between 0.01 and 99.99"}
    end
  end

  def parse_percentage(_other), do: {:error, "must be a number between 0.01 and 99.99"}

  defp validate_percentage_float(num) do
    if num >= 0.01 and num <= 99.99 do
      bp = round(num * 100)

      if bp >= 1 and bp <= 9_999 do
        {:ok, bp}
      else
        {:error, "must be between 0.01 and 99.99"}
      end
    else
      {:error, "must be between 0.01 and 99.99"}
    end
  end

  @doc """
  Formats integer basis points (`1..9999`) into a concise percentage string
  such as `"25%"`, `"0.5%"`, or `"1.25%"`.
  """
  @spec format_percentage(basis_points()) :: String.t()
  def format_percentage(bp) when is_integer(bp) and bp in 1..9_999 do
    whole = div(bp, 100)
    frac = rem(bp, 100)

    cond do
      frac == 0 ->
        "#{whole}%"

      rem(frac, 10) == 0 ->
        "#{whole}.#{div(frac, 10)}%"

      true ->
        "#{whole}.#{String.pad_leading(Integer.to_string(frac), 2, "0")}%"
    end
  end

  @doc """
  Formats a score (`0..9999`) into a two-decimal percentage string such as
  `"14.23%"`.
  """
  @spec format_score(score()) :: String.t()
  def format_score(s) when is_integer(s) and s in 0..9_999 do
    whole = div(s, 100)
    frac = rem(s, 100)
    "#{whole}.#{String.pad_leading(Integer.to_string(frac), 2, "0")}%"
  end
end
