defmodule GoodBase.Views.SavedView do
  @moduledoc """
  A saved view of a list page (`GoodBase.Views`): a name, the page's
  filters (its URL's filter parameters), its ordered columns and its sort.

  `page` names the page type (`GoodBase.Views.Page`). A personal view has a
  `user_id` (its owner in the account); an account view has none. Page,
  account, owner and position are set by `GoodBase.Views`, never cast, and
  page and owner never change after creation.

  `name` is stored trimmed and must then be 1 to 80 characters, with no
  control or invisible formatting characters (such as zero-width and
  bidirectional marks), and unique ignoring case among the account views
  of a page, and among one user's personal views of a page.

  The database checks `position` (0 or more), `filters` (a JSON object),
  `columns` (1 to 20) and `sort` (nonblank) as well; `GoodBase.Views`
  validates them first.
  """
  use Ecto.Schema
  import Ecto.Changeset

  alias GoodBase.Accounts.{Account, User}

  @type t :: %__MODULE__{}

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  @timestamps_opts [type: :utc_datetime_usec]

  @name_max 80

  schema "saved_views" do
    field :page, :string
    field :name, :string
    field :position, :integer
    field :filters, :map, default: %{}
    field :columns, {:array, :string}
    field :sort, :string

    belongs_to :account, Account
    belongs_to :user, User
    belongs_to :created_by, User
    belongs_to :updated_by, User

    timestamps()
  end

  @doc "The longest `name`, in characters."
  @spec name_max() :: pos_integer()
  def name_max, do: @name_max

  @doc """
  Casts `name`. The definition (`filters`, `columns`, `sort`) is put by
  `GoodBase.Views` after `GoodBase.Views.Definition` validated it.
  """
  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(%__MODULE__{} = view, attrs) do
    view
    |> cast(attrs, [:name])
    |> validate_name()
  end

  @doc "Validates `name`, as `changeset/2` does, on any changeset of a view."
  @spec validate_name(Ecto.Changeset.t()) :: Ecto.Changeset.t()
  def validate_name(changeset) do
    changeset
    |> update_change(:name, &String.trim/1)
    |> validate_required([:name])
    |> validate_length(:name, min: 1, max: @name_max, count: :codepoints)
    |> validate_change(:name, fn :name, name ->
      if Regex.match?(~r/[\p{Cc}\p{Cf}]/u, name),
        do: [name: "can't contain control or invisible formatting characters"],
        else: []
    end)
    |> check_constraint(:name, name: :saved_views_name_check, message: "is invalid")
    |> check_constraint(:page, name: :saved_views_page_check, message: "is invalid")
    |> check_constraint(:position, name: :saved_views_position_check, message: "is invalid")
    |> check_constraint(:filters, name: :saved_views_filters_check, message: "is invalid")
    |> check_constraint(:columns, name: :saved_views_columns_check, message: "is invalid")
    |> check_constraint(:sort, name: :saved_views_sort_check, message: "is invalid")
    |> unique_constraint(:name,
      name: :saved_views_account_name_index,
      message: "is already used by another view"
    )
    |> unique_constraint(:name,
      name: :saved_views_personal_name_index,
      message: "is already used by another view"
    )
  end
end
