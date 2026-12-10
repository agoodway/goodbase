defmodule GoodBase.Settings.Setting do
  @moduledoc """
  One setting a `GoodBase.Settings.Source` declares.

    * `:key` - `"<source key>:<name>"`, never renamed: overrides name it
    * `:label`, `:description` - shown on `/admin/settings`
    * `:group` - optional sub-section heading inside a large source on `/admin/settings`
    * `:type` - `:boolean`, `:integer` or `:string`
    * `:default` - the value when neither config nor an override sets one
    * `:config` - where config may set it, as `[app, key | path]`, such as
      `[:goodbase_web, :brand, :name]` for `config :goodbase_web, :brand, name: ...`
    * `:env` - an environment variable that, when set, locks the setting to
      its configured value, which `runtime.exs` reads from that variable
    * `:on_change` - a zero-arity function called on every node when the
      setting's value changes there
    * `:min`, `:max` - bounds for an integer
    * `:max_length` - the longest a string may be
  """

  @enforce_keys [:key, :label, :type, :default]
  defstruct [
    :key,
    :label,
    :group,
    :type,
    :default,
    :config,
    :env,
    :on_change,
    :min,
    :max,
    :max_length,
    description: ""
  ]

  @type type :: :boolean | :integer | :string
  @type t :: %__MODULE__{
          key: String.t(),
          label: String.t(),
          group: String.t() | nil,
          description: String.t(),
          type: type(),
          default: boolean() | integer() | String.t(),
          config: [atom()] | nil,
          env: String.t() | nil,
          on_change: (-> term()) | nil,
          min: integer() | nil,
          max: integer() | nil,
          max_length: pos_integer() | nil
        }

  @doc """
  Turns `raw`, a value or the string a form submits, into a value of the
  setting's type. Returns `{:error, message}` when it is not one.
  """
  @spec cast(t(), term()) :: {:ok, boolean() | integer() | String.t()} | {:error, String.t()}
  def cast(%__MODULE__{type: :boolean}, value) when value in [true, "true"], do: {:ok, true}
  def cast(%__MODULE__{type: :boolean}, value) when value in [false, "false"], do: {:ok, false}
  def cast(%__MODULE__{type: :boolean}, _value), do: {:error, "must be on or off"}

  def cast(%__MODULE__{type: :integer} = setting, value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {integer, ""} -> cast(setting, integer)
      _other -> {:error, "must be a whole number"}
    end
  end

  def cast(%__MODULE__{type: :integer, min: min, max: max}, value) when is_integer(value) do
    cond do
      min && value < min -> {:error, "must be at least #{min}"}
      max && value > max -> {:error, "must be at most #{max}"}
      true -> {:ok, value}
    end
  end

  def cast(%__MODULE__{type: :integer}, _value), do: {:error, "must be a whole number"}

  def cast(%__MODULE__{type: :string, max_length: max_length}, value) when is_binary(value) do
    value = String.trim(value)

    cond do
      value == "" ->
        {:error, "can't be blank"}

      max_length && String.length(value) > max_length ->
        {:error, "must be at most #{max_length} characters"}

      true ->
        {:ok, value}
    end
  end

  def cast(%__MODULE__{type: :string}, _value), do: {:error, "must be text"}
end
