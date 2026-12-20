defmodule GoodBase.Repo.Migrations.AddSpendingControlWindows do
  use Ecto.Migration

  def change do
    alter table(:spending_controls) do
      add :limit_window, :text, null: false, default: "daily"
    end

    create constraint(:spending_controls, :spending_control_window,
             check: "limit_window IN ('daily','weekly','monthly')"
           )
  end
end
