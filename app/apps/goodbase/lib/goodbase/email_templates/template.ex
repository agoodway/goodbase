defmodule GoodBase.EmailTemplates.Template do
  @moduledoc """
  One email in the template catalog (`GoodBase.EmailTemplates.Catalog`).

  `key` is `"<source key>:<name>"`. `defaults` holds the built-in Liquid of
  each part: `subject` and `text_body` are required, `html_body` may be `nil`
  for a text-only email. `sample` is a string-keyed map with every variable
  the email gets, filled with made-up values: the admin editor shows it,
  previews render with it, and saving an override renders against it in
  strict mode, so it must hold every key a sender passes, `nil` ones too.
  """

  @enforce_keys [:key, :label, :description, :defaults, :sample]
  defstruct [:key, :label, :description, :defaults, :sample]

  @type part :: :subject | :text_body | :html_body

  @type t :: %__MODULE__{
          key: String.t(),
          label: String.t(),
          description: String.t(),
          defaults: %{subject: String.t(), text_body: String.t(), html_body: String.t() | nil},
          sample: map()
        }

  @parts [:subject, :text_body, :html_body]

  @doc "The parts of an email, in editing order."
  @spec parts() :: [part()]
  def parts, do: @parts

  @doc """
  Reads the default parts of `name` from `dir`: `<name>.subject.liquid`,
  `<name>.text.liquid` and, when it exists, `<name>.html.liquid`.

  Call it in a module attribute so the files are read at compile time, and
  mark them `@external_resource`:

      @dir Path.expand("../../priv/email_templates", __DIR__)
      @external_resource Path.join(@dir, "invoice.subject.liquid")
      @invoice GoodBase.EmailTemplates.Template.read_defaults(@dir, "invoice")
  """
  @spec read_defaults(Path.t(), String.t()) :: map()
  def read_defaults(dir, name) do
    html = Path.join(dir, "#{name}.html.liquid")

    %{
      subject: File.read!(Path.join(dir, "#{name}.subject.liquid")),
      text_body: File.read!(Path.join(dir, "#{name}.text.liquid")),
      html_body: if(File.exists?(html), do: File.read!(html))
    }
  end
end
