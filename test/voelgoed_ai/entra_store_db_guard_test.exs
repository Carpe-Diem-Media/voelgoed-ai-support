defmodule VoelgoedAi.EntraStoreDBGuardTest do
  use ExUnit.Case, async: false

  alias VoelgoedAi.Feasibility.EntraStore
  alias VoelgoedAi.Repo

  test "F08 rejects a non-loopback configuration on the DevCore TEST port before querying" do
    previous_config = Application.fetch_env!(:voelgoed_ai, Repo)
    on_exit(fn -> Application.put_env(:voelgoed_ai, Repo, previous_config) end)

    Application.put_env(
      :voelgoed_ai,
      Repo,
      Keyword.merge(previous_config, hostname: "outside-loopback.invalid", port: 55433)
    )

    # The supervised pool retains its local configuration. Use a missing repo
    # for this process so even a regression cannot reach a database.
    previous_repo = Repo.put_dynamic_repo(:vgas_unavailable_repo)

    try do
      assert %MatchError{term: false} = assert_raise(MatchError, &EntraStore.create_schema!/0)
    after
      Repo.put_dynamic_repo(previous_repo)
    end
  end
end
