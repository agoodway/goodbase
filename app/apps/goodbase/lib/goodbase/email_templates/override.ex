defmodule GoodBase.EmailTemplates.Override do
  @moduledoc """
  A superadmin's replacement for some parts of one email template. A `nil`
  part uses the template's default. The `last_fallback_*` fields record the
  last part that failed to render when an email was sent.
  """
  use Ecto.Schema
  import Ecto.Changeset

  alias GoodBase.Accounts.User

  @type t :: %__MODULE__{}

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "email_templates" do
    field :key, :string
    field :subject, :string
    field :text_body, :string
    field :html_body, :string
    belongs_to :updated_by, User
    field :last_fallback_at, :utc_datetime
    field :last_fallback_part, :string
    field :last_fallback_code, :string

    timestamps(type: :utc_datetime)
  end

  @limits %{subject: 1_000, text_body: 100_000, html_body: 100_000}

  @doc "Casts the three parts. A blank part becomes `nil`."
  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(override, attrs) do
    override
    |> cast(attrs, Map.keys(@limits))
    |> then(fn changeset ->
      Enum.reduce(@limits, changeset, fn {field, max}, changeset ->
        validate_length(changeset, field, max: max)
      end)
    end)
    |> unique_constraint(:key)
  end
end
