defmodule VoelgoedAi.Release do
  @moduledoc "Apply forward migrations from a release before starting the service."

  if Application.compile_env(:voelgoed_ai, :f07_operator) do
    @doc "Withdraw the pinned F07 grant from the private release console without starting workers."
    def revoke_f07! do
      {:ok, _} = Application.ensure_all_started(:ash_postgres)

      {:ok, {:ok, :disabled}, _} =
        Ecto.Migrator.with_repo(VoelgoedAi.Repo, fn _ ->
          VoelgoedAi.Accounts.StaffLifecycle.revoke_f07()
        end)

      :ok
    end
  end

  @doc "Apply all pending migrations in version order using the configured repositories."
  @spec migrate() :: :ok
  def migrate do
    {:ok, _} = Application.ensure_all_started(:ssl)
    :ok = Application.ensure_loaded(:voelgoed_ai)

    for repo <- Application.fetch_env!(:voelgoed_ai, :ecto_repos) do
      {:ok, _, _} =
        Ecto.Migrator.with_repo(
          repo,
          &Ecto.Migrator.run(&1, :up, all: true, strict_version_order: true)
        )
    end

    :ok
  end
end
