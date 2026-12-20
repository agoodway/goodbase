defmodule GoodBase.Templates.Template do
  @moduledoc """
  One template entry in the template catalog (`GoodBase.Templates.Catalog`).

  `key` is `"<source key>:<name>"`. `kind` names a registered
  `GoodBase.Templates.Kind` (such as `"email"`, `"sms"`, `"component"`, or a
  user-registered kind). `defaults` holds the built-in Liquid source for each
  part declared by the kind. `sample` is a string-keyed map with every variable
  the template accepts (defaulting to `%{}` for static templates): the admin
  editor displays it, previews render with it, and saving an override renders
  against it in strict mode. `meta` holds optional kind-specific options (such
  as `%{format: :markdown}` for `"component"` templates).
  """

  @enforce_keys [:key, :kind, :label, :description, :defaults]
  defstruct [
    :key,
    :kind,
    :label,
    :description,
    :defaults,
    account_scoped: false,
    sample: %{},
    meta: %{}
  ]

  @type t :: %__MODULE__{
          key: String.t(),
          kind: String.t(),
          label: String.t(),
          description: String.t(),
          defaults: %{optional(atom()) => String.t() | nil},
          account_scoped: boolean(),
          sample: map(),
          meta: map()
        }

  @doc """
  Reads default part files of `name` from `dir` according to `extensions`, a
  keyword list or map of `part => ext` (or `part => {ext, :optional}`).

  Call it in a module attribute so the files are read at compile time, and mark
  each file `@external_resource`:

      @dir Path.expand("../../priv/templates", __DIR__)
      @external_resource Path.join(@dir, "shipped.sms.liquid")
      @shipped GoodBase.Templates.Template.read_defaults(@dir, "shipped", body: "sms")
  """
  @spec read_defaults(Path.t(), String.t(), keyword() | map()) :: %{atom() => String.t() | nil}
  def read_defaults(dir, name, extensions) when is_binary(dir) and is_binary(name) do
    Map.new(extensions, fn
      {part, {ext, :optional}} ->
        path = Path.join(dir, "#{name}.#{ext}.liquid")
        {part, if(File.exists?(path), do: File.read!(path))}

      {part, ext} when is_binary(ext) ->
        {part, File.read!(Path.join(dir, "#{name}.#{ext}.liquid"))}
    end)
  end

  @doc """
  Reads a single default template file from `path`. Useful for single-part
  kinds such as `"sms"` or `"component"`.
  """
  @spec read_file(Path.t()) :: String.t()
  def read_file(path) when is_binary(path), do: File.read!(path)
end
