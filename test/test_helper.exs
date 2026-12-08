# Load the packaged model catalogue before bounded inference tests.
# Lazy first-use initialization can exhaust the transport deadline before dispatch.
{:ok, _snapshot} = LLMDB.load()

# Shared DevCore may lack pgvector. CI requires the vector probe in
# every shard and migration lane. Only the predecessor lane installs upgrade data.
exclude =
  for {env, tag} <- [
        {"VGAS_VERIFY_PGVECTOR", :requires_pgvector},
        {"VGAS_VERIFY_VGAS001_UPGRADE", :requires_vgas001_upgrade}
      ],
      System.get_env(env) != "true",
      do: tag

ExUnit.start(exclude: [:provider_smoke | exclude])
