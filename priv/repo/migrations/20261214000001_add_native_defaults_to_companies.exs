defmodule Cympho.Repo.Migrations.AddNativeDefaultsToCompanies do
  use Ecto.Migration

  def change do
    alter table(:companies) do
      add :native_defaults, :map, null: false, default: %{}
    end
  end
end
