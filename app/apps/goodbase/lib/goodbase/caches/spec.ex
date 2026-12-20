defmodule GoodBase.Caches.Spec do
  @moduledoc """
  Describes a cache shown in `/admin/caches` (`GoodBase.Caches.Catalog`).

  Built-in kinds:

    * `:nebulex` — a `Nebulex.Cache` module (such as `GoodBase.Cache`,
      `Boruta.Cache`, or a user app's own Nebulex cache)
    * `:settings` — `GoodBase.Settings.Cache` (ETS-backed runtime settings
      overrides that reload from PostgreSQL)

  Set `inspectable?: false` on caches whose keys or values carry secrets or
  credentials (such as OAuth tokens): the admin UI then shows stats and group
  counts and allows clearing, without ever returning raw keys or values.
  """

  alias GoodBase.Caches.Namespace

  @enforce_keys [:id, :name, :kind, :module]
  defstruct [
    :id,
    :name,
    :description,
    :kind,
    :module,
    :dynamic_name,
    :enabled_fn,
    :settings_path,
    inspectable?: true,
    clearable?: true,
    reloadable?: false,
    namespaces: [],
    redact_keys: []
  ]

  @type kind :: :nebulex | :settings | :custom

  @type enabled_fn :: (-> boolean()) | {module(), atom()}

  @type t :: %__MODULE__{
          id: String.t(),
          name: String.t(),
          description: String.t() | nil,
          kind: kind(),
          module: module(),
          dynamic_name: atom() | pid() | nil,
          enabled_fn: enabled_fn() | nil,
          settings_path: String.t() | nil,
          inspectable?: boolean(),
          clearable?: boolean(),
          reloadable?: boolean(),
          namespaces: [Namespace.t()],
          redact_keys: [String.t()]
        }
end
