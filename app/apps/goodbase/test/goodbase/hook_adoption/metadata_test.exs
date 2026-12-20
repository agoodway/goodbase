defmodule GoodBase.HookAdoption.MetadataTest do
  use GoodBase.DataCase, async: false
  import GoodBase.AuthorizationFixtures
  alias GoodBase.{Accounts, TestEnv}
  alias GoodBase.Accounts.Metadata

  def enabled?, do: true
  def mode, do: :sync

  def deliver(entry) do
    send(self(), {:audit, entry})
    :ok
  end

  def account(%{data: %Accounts.Account{}} = changeset), do: validate(changeset)
  def user(%{data: %Accounts.User{}} = changeset), do: validate(changeset)

  defp validate(changeset) do
    send(self(), {:validated, changeset.data.__struct__, changeset.errors})

    if Ecto.Changeset.get_change(changeset, :metadata) == %{"reject" => true} do
      Ecto.Changeset.add_error(changeset, :metadata, "private constraint", code: :product)
    else
      changeset
    end
  end

  test "both metadata MFAs retain cast errors and original product errors without auditing values" do
    %{user: user, account: account} = member_with_template_role("owner")
    scope = account_scope_fixture(user, account)
    TestEnv.put_env_on_exit(:goodbase, :extra_audit_sinks, capture: __MODULE__)
    TestEnv.put_env_on_exit(:goodbase, Accounts, Application.get_env(:goodbase, Accounts, []))

    TestEnv.merge_keyword_env(:goodbase, Accounts,
      account_metadata_validator: {__MODULE__, :account},
      user_metadata_validator: {__MODULE__, :user}
    )

    Metadata.validate!()

    for {record, action, update} <- [
          {user, "user.metadata_updated", &Accounts.update_user_metadata(scope, &1)},
          {account, "account.metadata_updated",
           &Accounts.update_account_metadata(scope, account, &1)}
        ] do
      schema = record.__struct__

      assert {:error, %{errors: [metadata: {"private constraint", [code: :product]}]}} =
               update.(%{"reject" => true})

      assert_received {:validated, ^schema, []}
      assert {:error, %{errors: [_ | _] = errors}} = update.("invalid")
      assert_received {:validated, ^schema, ^errors}
      refute_received {:audit, _}
      assert Repo.reload!(record).metadata == record.metadata

      assert {:ok, _} = update.(%{"secret" => "private-value"})
      assert_received {:validated, ^schema, []}
      assert_received {:audit, %{"action" => ^action} = entry}
      refute inspect(entry) =~ "private-value"
      refute_received {:validated, _, _}
    end
  end
end
