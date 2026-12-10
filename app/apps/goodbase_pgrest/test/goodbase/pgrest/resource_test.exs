defmodule GoodBase.PgRest.ResourceTest do
  use ExUnit.Case, async: true

  alias GoodBase.PgRest.{Resource, TestProject, TestPublicItem, TestTask}

  describe "GoodBase.PgRest.Resource metadata and PgRest integration" do
    test "account-scoped resource marks custom_scope?, custom_changeset?, and removes account_id from writable" do
      config = TestProject.__pgrest_config__()

      assert config.custom_scope? == true
      assert config.custom_changeset? == true
      assert config.restricted_columns? == true
      assert MapSet.member?(config.readable, "account_id")
      refute MapSet.member?(config.writable, "account_id")
      assert MapSet.member?(config.writable, "name")
      assert config.allow == [:read, :create, :update, :delete]
    end

    test "account-scoped resource preserves redact: true hiding alongside removing account_id" do
      config = TestTask.__pgrest_config__()

      assert config.custom_scope? == true
      assert config.custom_changeset? == true
      refute MapSet.member?(config.readable, "secret_note")
      refute MapSet.member?(config.writable, "secret_note")
      refute MapSet.member?(config.writable, "account_id")
      assert MapSet.member?(config.writable, "title")
    end

    test "account_scoped: false derives allow from permissions and leaves custom_scope? false" do
      config = TestPublicItem.__pgrest_config__()

      assert config.custom_scope? == false
      assert config.custom_changeset? == false
      assert config.allow == [:read]

      assert TestPublicItem.__goodbase_pgrest__() == %{
               permissions: %{read: nil},
               account_scoped?: false,
               account_field: :account_id
             }
    end
  end

  describe "fail-closed helpers" do
    test "apply_account_scope returns 403 42501 when account is absent" do
      assert {:error, %PgRest.Error{status: 403, code: "42501"}} =
               Resource.apply_account_scope(TestProject, :account_id, %{})
    end

    test "apply_account_changeset adds error and strips field when account is absent" do
      cs =
        %TestProject{}
        |> Ecto.Changeset.change(%{name: "Demo", account_id: Ecto.UUID.generate()})
        |> Resource.apply_account_changeset(:account_id, %{operation: :create})

      refute cs.valid?
      refute Map.has_key?(cs.changes, :account_id)
      assert Keyword.has_key?(cs.errors, :account_id)
    end

    test "apply_account_changeset uses force_change on create/upsert and delete_change on update" do
      account_id = Ecto.UUID.generate()
      other_id = Ecto.UUID.generate()

      create_cs =
        %TestProject{account_id: account_id}
        |> Ecto.Changeset.change(%{name: "A"})
        |> Resource.apply_account_changeset(:account_id, %{
          operation: :create,
          account: %{id: account_id}
        })

      assert create_cs.changes[:account_id] == account_id

      update_cs =
        %TestProject{}
        |> Ecto.Changeset.change(%{name: "B", account_id: other_id})
        |> Resource.apply_account_changeset(:account_id, %{
          operation: :update,
          account: %{id: account_id}
        })

      refute Map.has_key?(update_cs.changes, :account_id)
      assert update_cs.changes[:name] == "B"
    end
  end

  describe "compile-time validation" do
    test "raises when :permissions is missing" do
      assert_raise ArgumentError, ~r/requires :permissions/, fn ->
        Code.compile_quoted(
          quote do
            defmodule GoodBase.PgRest.MissingPermissionsResource do
              use Ecto.Schema
              use GoodBase.PgRest.Resource

              schema "gb_rest_test_projects" do
                field :name, :string
                field :account_id, :binary_id
              end
            end
          end
        )
      end
    end

    test "raises when :allow and :permissions disagree" do
      assert_raise ArgumentError, ~r/missing entries for allowed operations/, fn ->
        Code.compile_quoted(
          quote do
            defmodule GoodBase.PgRest.MismatchedAllowResource do
              use Ecto.Schema

              use GoodBase.PgRest.Resource,
                allow: [:read, :delete],
                permissions: [read: "pgrest_test:view"]

              schema "gb_rest_test_projects" do
                field :name, :string
                field :account_id, :binary_id
              end
            end
          end
        )
      end
    end

    test "raises when account_field is listed in :writable on account_scoped resource" do
      assert_raise ArgumentError, ~r/cannot list :account_id in :writable/, fn ->
        Code.compile_quoted(
          quote do
            defmodule GoodBase.PgRest.WritableAccountResource do
              use Ecto.Schema

              use GoodBase.PgRest.Resource,
                writable: [:name, :account_id],
                permissions: [read: "pgrest_test:view", create: "pgrest_test:create"]

              schema "gb_rest_test_projects" do
                field :name, :string
                field :account_id, :binary_id
              end
            end
          end
        )
      end
    end

    test "raises at after_compile when account_field is missing from schema" do
      assert_raise ArgumentError, ~r/account_field: :org_id/, fn ->
        Code.compile_quoted(
          quote do
            defmodule GoodBase.PgRest.MissingAccountFieldResource do
              use Ecto.Schema

              use GoodBase.PgRest.Resource,
                account_field: :org_id,
                permissions: [read: "pgrest_test:view"]

              schema "gb_rest_test_projects" do
                field :name, :string
              end
            end
          end
        )
      end
    end
  end
end
