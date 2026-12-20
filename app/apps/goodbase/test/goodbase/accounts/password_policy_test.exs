defmodule GoodBase.Accounts.PasswordPolicyTest do
  use ExUnit.Case, async: false
  alias GoodBase.Accounts.{PasswordPolicy, User}
  alias GoodBase.TestEnv

  def validate(changeset, _), do: Ecto.Changeset.add_error(changeset, :password, "compromised")

  test "custom validator runs before hashing" do
    TestEnv.put_env_on_exit(:goodbase, PasswordPolicy, module: __MODULE__)
    assert :ok = PasswordPolicy.validate!()
    changeset = User.password_changeset(%User{}, %{password: "valid length password"})
    assert {"compromised", _} = changeset.errors[:password]
    refute Ecto.Changeset.get_change(changeset, :hashed_password)
  end

  test "requires configured classes on registration and changes" do
    TestEnv.put_env_on_exit(:goodbase, PasswordPolicy,
      min_length: 6,
      require_uppercase: true,
      require_digit: true,
      require_symbol: true,
      require_lowercase: true
    )

    refute User.password_changeset(%User{}, %{password: "alllowercase"}, hash_password: false).valid?

    assert User.registration_changeset(%User{}, %{email: "a@b.co", password: "Good1!"},
             hash_password: false,
             validate_unique: false
           ).valid?
  end
end
