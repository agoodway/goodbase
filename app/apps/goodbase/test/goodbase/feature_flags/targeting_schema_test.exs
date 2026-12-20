defmodule GoodBase.FeatureFlags.TargetingSchemaTest do
  use GoodBase.DataCase, async: true

  import Ecto.Query
  import GoodBase.AccountsFixtures

  alias GoodBase.FeatureFlags
  alias GoodBase.FeatureFlags.{Flag, FlagGroup, FlagUser}
  alias GoodBase.Repo

  describe "Flag.rollout_changeset/2" do
    test "accepts :none (clearing basis points) and valid rollouts in 1..9999" do
      {:ok, flag} = FeatureFlags.create_flag(%{name: "rollout_schema_flag"})

      for type <- [:accounts, :users, :time], bp <- [1, 2_500, 9_999] do
        cs = Flag.rollout_changeset(flag, %{rollout_type: type, rollout_basis_points: bp})
        assert cs.valid?, "expected #{inspect(type)} / #{bp} to be valid"
      end

      {:ok, active} =
        flag
        |> Flag.rollout_changeset(%{rollout_type: :accounts, rollout_basis_points: 2_500})
        |> Repo.update()

      none_cs = Flag.rollout_changeset(active, %{rollout_type: :none, rollout_basis_points: 500})
      assert none_cs.valid?
      assert Ecto.Changeset.get_field(none_cs, :rollout_basis_points) == nil
    end

    test "rejects out-of-range basis points, nil basis points when active, and unknown rollout_type" do
      {:ok, flag} = FeatureFlags.create_flag(%{name: "rollout_invalid_flag"})

      for bp <- [0, -5, 10_000, nil] do
        cs = Flag.rollout_changeset(flag, %{rollout_type: :accounts, rollout_basis_points: bp})
        refute cs.valid?, "expected basis_points=#{inspect(bp)} to fail"
        assert errors_on(cs)[:rollout_basis_points]
      end

      bad_type = Flag.rollout_changeset(flag, %{rollout_type: :bogus, rollout_basis_points: 500})
      refute bad_type.valid?
      assert errors_on(bad_type)[:rollout_type]
    end
  end

  describe "database check constraints and cascade deletes" do
    test "DB check constraints reject invalid rollout_type and inconsistent pairs" do
      {:ok, flag} = FeatureFlags.create_flag(%{name: "db_constraint_flag"})

      assert_raise Postgrex.Error, fn ->
        Repo.query!(
          "UPDATE feature_flags SET rollout_type = 'invalid' WHERE id = $1",
          [Ecto.UUID.dump!(flag.id)]
        )
      end

      assert_raise Postgrex.Error, fn ->
        Repo.query!(
          "UPDATE feature_flags SET rollout_type = 'none', rollout_basis_points = 500 WHERE id = $1",
          [Ecto.UUID.dump!(flag.id)]
        )
      end

      assert_raise Postgrex.Error, fn ->
        Repo.query!(
          "UPDATE feature_flags SET rollout_type = 'accounts', rollout_basis_points = 10000 WHERE id = $1",
          [Ecto.UUID.dump!(flag.id)]
        )
      end

      assert_raise Postgrex.Error, fn ->
        Repo.query!(
          "UPDATE feature_flags SET rollout_type = 'users', rollout_basis_points = 0 WHERE id = $1",
          [Ecto.UUID.dump!(flag.id)]
        )
      end

      assert_raise Postgrex.Error, fn ->
        now = DateTime.utc_now(:second)

        Repo.insert_all("feature_flags", [
          %{
            id: Ecto.UUID.bingenerate(),
            name: "db_null_bp_flag",
            enabled: false,
            rollout_type: "accounts",
            rollout_basis_points: nil,
            inserted_at: now,
            updated_at: now
          }
        ])
      end
    end

    test "deleting a flag cascades to feature_flag_users and feature_flag_groups" do
      {:ok, flag} = FeatureFlags.create_flag(%{name: "cascade_flag"})
      user = user_fixture()

      {:ok, _} = flag |> FlagUser.changeset(user, true) |> Repo.insert()
      {:ok, _} = flag |> FlagGroup.changeset("superadmins", true) |> Repo.insert()

      {:ok, _} = FeatureFlags.delete_flag(flag)

      refute Repo.exists?(from fu in FlagUser, where: fu.feature_flag_id == ^flag.id)
      refute Repo.exists?(from fg in FlagGroup, where: fg.feature_flag_id == ^flag.id)
    end

    test "deleting a user cascades to feature_flag_users" do
      {:ok, flag} = FeatureFlags.create_flag(%{name: "cascade_user_flag"})
      user = user_fixture()

      {:ok, _} = flag |> FlagUser.changeset(user, false) |> Repo.insert()
      Repo.delete!(user)

      refute Repo.exists?(from fu in FlagUser, where: fu.user_id == ^user.id)
    end
  end
end
