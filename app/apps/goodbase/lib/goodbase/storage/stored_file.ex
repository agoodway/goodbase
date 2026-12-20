defmodule GoodBase.Storage.StoredFile do
  @moduledoc """
  Managed metadata row for a file stored through `GoodBase.Storage`.

  Each row records the provider (`storage_provider`), optional `bucket`, and
  immutable `storage_key` at upload time so changing providers in App Settings
  never breaks reads for existing files.
  """

  use Ecto.Schema
  import Ecto.Changeset

  alias GoodBase.Accounts.{Account, ServiceAccount, User}

  @statuses ~w(pending ready deleted)
  @visibilities ~w(private public)

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "stored_files" do
    belongs_to :account, Account
    belongs_to :uploaded_by, User
    belongs_to :uploaded_by_service_account, ServiceAccount

    field :uploader, :string
    field :status, :string, default: "pending"
    field :storage_provider, :string
    field :bucket, :string
    field :storage_key, :string
    field :filename, :string
    field :content_type, :string
    field :byte_size, :integer, default: 0
    field :etag, :string
    field :checksum_sha256, :string
    field :visibility, :string, default: "private"
    field :variants, :map, default: %{}
    field :metadata, :map, default: %{}
    field :confirmed_at, :utc_datetime
    field :deleted_at, :utc_datetime

    timestamps(type: :utc_datetime)
  end

  @type t :: %__MODULE__{
          id: Ecto.UUID.t() | nil,
          account_id: Ecto.UUID.t() | nil,
          uploaded_by_id: Ecto.UUID.t() | nil,
          uploaded_by_service_account_id: Ecto.UUID.t() | nil,
          uploader: String.t() | nil,
          status: String.t(),
          storage_provider: String.t() | nil,
          bucket: String.t() | nil,
          storage_key: String.t() | nil,
          filename: String.t() | nil,
          content_type: String.t() | nil,
          byte_size: non_neg_integer(),
          etag: String.t() | nil,
          checksum_sha256: String.t() | nil,
          visibility: String.t(),
          variants: map(),
          metadata: map(),
          confirmed_at: DateTime.t() | nil,
          deleted_at: DateTime.t() | nil,
          inserted_at: DateTime.t() | nil,
          updated_at: DateTime.t() | nil
        }

  @doc "Valid lifecycle statuses."
  @spec statuses() :: [String.t()]
  def statuses, do: @statuses

  @doc "Valid visibility values."
  @spec visibilities() :: [String.t()]
  def visibilities, do: @visibilities

  @doc "Changeset for creating a new stored file row (either `pending` or `ready`)."
  @spec create_changeset(t(), map()) :: Ecto.Changeset.t()
  def create_changeset(%__MODULE__{} = file, attrs) do
    file
    |> cast(attrs, [
      :id,
      :uploader,
      :status,
      :storage_provider,
      :bucket,
      :storage_key,
      :filename,
      :content_type,
      :byte_size,
      :etag,
      :checksum_sha256,
      :visibility,
      :variants,
      :metadata,
      :confirmed_at
    ])
    |> validate_required([
      :uploader,
      :status,
      :storage_provider,
      :storage_key,
      :filename,
      :content_type,
      :byte_size,
      :visibility
    ])
    |> validate_inclusion(:status, @statuses)
    |> validate_inclusion(:visibility, @visibilities)
    |> validate_number(:byte_size, greater_than_or_equal_to: 0)
    |> validate_length(:filename, min: 1, max: 240)
    |> unique_constraint(:storage_key, name: :stored_files_provider_bucket_key_index)
    |> foreign_key_constraint(:uploaded_by_service_account_id)
    |> check_constraint(:uploaded_by_service_account_id, name: :stored_files_single_uploader)
  end

  @doc "Changeset for confirming a `pending` direct upload into `ready`."
  @spec confirm_changeset(t(), map()) :: Ecto.Changeset.t()
  def confirm_changeset(%__MODULE__{} = file, attrs) do
    file
    |> cast(attrs, [:byte_size, :content_type, :etag, :checksum_sha256, :metadata, :confirmed_at])
    |> put_change(:status, "ready")
    |> validate_number(:byte_size, greater_than_or_equal_to: 0)
    |> validate_required([:confirmed_at])
  end

  @doc "Changeset for soft-deleting a file."
  @spec delete_changeset(t(), DateTime.t()) :: Ecto.Changeset.t()
  def delete_changeset(%__MODULE__{} = file, %DateTime{} = deleted_at) do
    change(file, status: "deleted", deleted_at: DateTime.truncate(deleted_at, :second))
  end

  @doc "Returns `true` when the file is confirmed and available."
  @spec ready?(t()) :: boolean()
  def ready?(%__MODULE__{status: "ready"}), do: true
  def ready?(_file), do: false

  @doc "Returns `true` when the file is publicly readable."
  @spec public?(t()) :: boolean()
  def public?(%__MODULE__{visibility: "public"}), do: true
  def public?(_file), do: false

  @doc "Returns every object key owned by `file` (the primary key plus any variant keys)."
  @spec all_keys(t()) :: [String.t()]
  def all_keys(%__MODULE__{storage_key: key, variants: variants}) when is_map(variants) do
    variant_keys =
      variants
      |> Map.values()
      |> Enum.flat_map(fn
        %{"key" => variant_key} when is_binary(variant_key) and variant_key != "" -> [variant_key]
        _other -> []
      end)

    Enum.uniq([key | variant_keys])
  end

  def all_keys(%__MODULE__{storage_key: key}), do: [key]
end
