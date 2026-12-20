defmodule GoodBase.Storage.Uploader do
  @moduledoc """
  Behaviour and `use` macro for typed file uploaders registered in
  `GoodBase.Storage.Catalog`.

  Wraps `Waffle.Definition` and wires `__storage/0`, `bucket/0`, `asset_host/0`,
  `storage_dir/2`, and default `s3_object_headers/2` to `GoodBase.Storage` so
  user apps declare uploaders cleanly without editing upstream files:

      defmodule MyApp.Storage.Documents do
        use GoodBase.Storage.Uploader

        @impl true
        def key, do: "documents"

        @impl true
        def accept, do: ~w(.pdf .png .jpg .jpeg .webp)

        @impl true
        def max_file_size, do: 10_000_000
      end

  Register user-app uploaders in `config/user_app.exs`:

      config :goodbase, GoodBase.Storage, uploaders: [MyApp.Storage.Documents]
  """

  alias GoodBase.Storage.{Adapter, Config, StoredFile}

  @type visibility :: :private | :public

  @doc "Stable lowercase key stored in `stored_files.uploader` (never renamed)."
  @callback key() :: String.t()

  @doc "Human-readable name shown in admin filters and UI."
  @callback name() :: String.t()

  @doc "Account permission required to upload (or `nil` for any account member, `:superadmin` for operators only)."
  @callback permission() :: String.t() | :superadmin | nil

  @doc "Account permission required to read/download (or `nil` for any member, `:superadmin` for operators only)."
  @callback read_permission() :: String.t() | :superadmin | nil

  @doc "Default visibility: `:private` (signed URLs) or `:public`."
  @callback visibility() :: visibility()

  @doc "Accepted file extensions or MIME types (LiveView `allow_upload` `:accept` format, or `:any`)."
  @callback accept() :: [String.t()] | :any

  @doc "Per-file size cap in bytes, or `nil` to use `storage:max_file_size_mb`."
  @callback max_file_size() :: pos_integer() | nil

  @doc "Default max entries for LiveView uploads."
  @callback max_entries() :: pos_integer()

  @doc "Waffle versions produced for each upload. Defaults to `[:original]`."
  @callback versions() :: [atom()]

  @doc """
  Whether a service account credential may upload when `permission/0` is `nil`.
  Defaults to `false`: without a permission nothing else limits it.
  """
  @callback service_account_upload?() :: boolean()

  @doc "Whether a service account credential may read when `read_permission/0` is `nil`. Defaults to `false`."
  @callback service_account_read?() :: boolean()

  @optional_callbacks service_account_upload?: 0, service_account_read?: 0

  @doc "Wires a module as a `GoodBase.Storage.Uploader` backed by Waffle."
  defmacro __using__(opts \\ []) do
    ecto? = Keyword.get(opts, :ecto, false)

    ecto_ast =
      if ecto? do
        quote do
          use Waffle.Ecto.Definition
        end
      end

    quote do
      use Waffle.Definition
      unquote(ecto_ast)

      @behaviour GoodBase.Storage.Uploader

      @acl :none

      @impl GoodBase.Storage.Uploader
      def name, do: key() |> String.replace(["_", ":"], " ") |> String.capitalize()

      @impl GoodBase.Storage.Uploader
      def permission, do: "files:upload"

      @impl GoodBase.Storage.Uploader
      def read_permission, do: "files:view"

      @impl GoodBase.Storage.Uploader
      def visibility, do: :private

      @impl GoodBase.Storage.Uploader
      def accept, do: :any

      @impl GoodBase.Storage.Uploader
      def max_file_size, do: nil

      @impl GoodBase.Storage.Uploader
      def max_entries, do: 5

      @impl GoodBase.Storage.Uploader
      def versions, do: @versions

      @impl GoodBase.Storage.Uploader
      def service_account_upload?, do: false

      @impl GoodBase.Storage.Uploader
      def service_account_read?, do: false

      @doc "Waffle storage adapter backed by `GoodBase.Storage.Adapter`."
      def __storage, do: Adapter

      @doc "Active bucket resolved from `GoodBase.Storage.Config`."
      def bucket, do: Config.resolve().bucket

      @doc "Bucket for a specific `{file, scope}` pair, preferring the file's recorded bucket."
      def bucket({_file, %StoredFile{bucket: bucket}}) when is_binary(bucket) and bucket != "",
        do: bucket

      def bucket(_file_and_scope), do: bucket()

      @doc "Public asset host resolved from `storage:public_url`, or `nil`."
      def asset_host do
        case Config.resolve().public_url do
          "" -> nil
          url -> url
        end
      end

      @doc "Storage directory derived from the managed `StoredFile`'s key or the uploader key."
      def storage_dir(_version, {_file, %StoredFile{storage_key: key}}) when is_binary(key) do
        case Path.dirname(key) do
          "." -> ""
          dir -> dir
        end
      end

      def storage_dir(_version, _file_and_scope), do: key()

      @doc "Default S3 object headers setting `content_type` from the filename."
      def s3_object_headers(_version, {file, _scope}) do
        [content_type: MIME.from_path(file.file_name || "")]
      end

      defoverridable __storage: 0,
                     bucket: 0,
                     bucket: 1,
                     asset_host: 0,
                     name: 0,
                     permission: 0,
                     read_permission: 0,
                     visibility: 0,
                     accept: 0,
                     max_file_size: 0,
                     max_entries: 0,
                     versions: 0,
                     service_account_upload?: 0,
                     service_account_read?: 0,
                     storage_dir: 2,
                     s3_object_headers: 2
    end
  end
end
