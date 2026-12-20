defmodule GoodBase.Templates.Kinds.SMS do
  @moduledoc """
  Built-in `"sms"` template kind: a single plain-text message body with
  non-blank validation, GSM-7/UCS-2 segment analysis in the admin preview,
  and an optional test-sender callback configured by the user app:

      config :goodbase, GoodBase.Templates.Kinds.SMS,
        test_sender: {MyApp.SMS, :send_template_test}

  The configured function receives `(template, rendered_parts, user)` and must
  return `{:ok, message}` or `{:error, message}`.
  """
  use GoodBase.Templates.Kind

  alias GoodBase.Templates.Part

  @impl true
  def key, do: "sms"

  @impl true
  def label, do: "SMS"

  @impl true
  def plural_label, do: "SMS"

  @impl true
  def description, do: "Plain-text SMS messages with GSM-7/UCS-2 segment tracking."

  @impl true
  def icon, do: "hero-chat-bubble-left"

  @impl true
  def parts(_template) do
    [
      %Part{
        name: :body,
        label: "Message",
        input: :textarea,
        rows: 6,
        required: true,
        max_length: 1_600,
        escape: :none,
        help: "Plain text. Keep under 160 GSM-7 characters (or 70 UCS-2) for a single segment.",
        validate: &__MODULE__.validate_body/1
      }
    ]
  end

  @impl true
  def preview_component, do: {GoodBaseWeb.Admin.TemplatesLive.Previews, :sms_preview}

  @impl true
  def test_action do
    case configured_test_sender() do
      {mod, fun} when is_atom(mod) and is_atom(fun) ->
        %{
          label: "Send test SMS",
          run: fn template, rendered, user ->
            apply(mod, fun, [template, rendered, user])
          end
        }

      _ ->
        nil
    end
  end

  @doc "Trims surrounding whitespace and rejects blank SMS messages."
  @spec validate_body(String.t()) :: {:ok, String.t()} | {:error, :blank, String.t()}
  def validate_body(output) when is_binary(output) do
    case String.trim(output) do
      "" -> {:error, :blank, "renders blank"}
      body -> {:ok, body}
    end
  end

  defp configured_test_sender do
    :goodbase
    |> Application.get_env(__MODULE__, [])
    |> Keyword.get(:test_sender)
  end
end
