defmodule GoodBaseWeb.PluginForm do
  @moduledoc "Closed set of browser controls for S-projected scalar schemas."
  use GoodBaseWeb, :html

  @doc "Checks for unique field keys and scalar types supported by the browser controls."
  def supported?(fields),
    do: Enum.all?(fields, &supported_field?/1) and Enum.uniq_by(fields, & &1.key) == fields

  @doc "Creates a form with a fresh submission token or returns nil for an unsupported schema."
  def new(fields) do
    if supported?(fields) do
      values = Map.new(fields, &{&1.key, Map.get(&1, :value, &1[:default])})

      %{
        fields: fields,
        form: to_form(values, as: :input),
        errors: %{},
        token: :crypto.strong_rand_bytes(16) |> Base.url_encode64(padding: false)
      }
    end
  end

  defp supported_field?(%{key: key, type: type, label: label}) do
    type in [:string, :integer, :boolean] and is_binary(label) and
      is_binary(key) and Regex.match?(~r/\A[a-zA-Z][a-zA-Z0-9_-]{0,127}\z/, key)
  end

  defp supported_field?(_), do: false

  @doc "Checks the form token and submitted keys before parsing values into typed inputs."
  def validate(%{token: token} = state, %{"token" => token} = params) do
    raw = Map.get(params, "input", %{})
    keys = Enum.map(state.fields, & &1.key)

    if valid_params?(raw, keys, params) do
      parsed = for field <- state.fields, do: {field.key, parse(field, raw[field.key])}

      errors =
        for {key, :invalid} <- parsed,
            into: %{},
            do: {{"settings", key}, ["Enter a valid value within the allowed range."]}

      values = for {key, {:ok, value}} <- parsed, into: %{}, do: {key, value}
      {%{state | errors: errors, form: to_form(raw, as: :input)}, if(errors == %{}, do: values)}
    else
      :invalid
    end
  end

  def validate(_, _), do: :invalid

  defp valid_params?(raw, keys, params) do
    Map.keys(params) -- ~w(token input secret_refs _target) == [] and is_map(raw) and
      Map.keys(raw) -- keys == [] and Enum.all?(Map.values(raw), &is_binary/1)
  end

  defp parse(field, value) when value in ["", nil],
    do: if(field[:optional], do: :omit, else: :invalid)

  defp parse(%{type: :boolean}, value) when value in ["true", "false"], do: {:ok, value == "true"}

  defp parse(%{type: :integer} = field, value) when byte_size(value) <= 20 do
    case Integer.parse(value) do
      {number, ""} -> bounded(field, number, number)
      _ -> :invalid
    end
  end

  defp parse(%{type: :string} = field, value), do: bounded(field, String.length(value), value)
  defp parse(_, _), do: :invalid

  defp bounded(field, n, value) do
    if (field[:min] && n < field.min) || (field[:max] && n > field.max),
      do: :invalid,
      else: {:ok, value}
  end

  attr :state, :map, required: true
  attr :id, :string, required: true
  attr :label, :string, required: true
  slot :inner_block

  def editor(assigns) do
    ~H"""
    <.form
      for={@state.form}
      id={@id}
      phx-no-unused-field
      phx-auto-recover="ignore"
      phx-change="validate"
      phx-submit="save"
      class="space-y-4"
    >
      <.input type="hidden" name="token" value={@state.token} />
      <.input
        :for={field <- @state.fields}
        id={"#{@id}-#{field.key}"}
        name={"input[#{field.key}]"}
        label={field.label}
        value={@state.form.params[field.key]}
        errors={Map.get(@state.errors, {"settings", field.key}, [])}
        type={control(field.type)}
        min={field.type == :integer && field[:min]}
        max={field.type == :integer && field[:max]}
        minlength={field.type == :string && field[:min]}
        maxlength={field.type == :string && field[:max]}
        required={field.type != :boolean and !field[:optional]}
      />
      {render_slot(@inner_block)}
      <.button type="submit" variant="primary" phx-disable-with="Saving…">{@label}</.button>
    </.form>
    """
  end

  defp control(:integer), do: "number"
  defp control(:boolean), do: "checkbox"
  defp control(:string), do: "text"
end
