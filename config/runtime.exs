import Config

# Unset preserves the persistent control. An invalid explicit value inhibits.
config :voelgoed_ai,
       :emergency_override,
       System.get_env("VGAS_EMERGENCY_DISABLE", "false") != "false"

local_database_prefix =
  case config_env() do
    :dev -> "DEV"
    :test -> "TEST"
    :prod -> nil
  end

if local_database_prefix do
  config :voelgoed_ai, VoelgoedAi.Repo,
    hostname: System.fetch_env!("#{local_database_prefix}_DATABASE_HOST"),
    port: String.to_integer(System.fetch_env!("#{local_database_prefix}_DATABASE_PORT")),
    database: System.fetch_env!("#{local_database_prefix}_DATABASE_NAME"),
    username: System.fetch_env!("#{local_database_prefix}_DATABASE_USERNAME"),
    password: System.fetch_env!("#{local_database_prefix}_DATABASE_PASSWORD")

  config :voelgoed_ai, VoelgoedAiWeb.Endpoint,
    http: [ip: {127, 0, 0, 1}, port: String.to_integer(System.get_env("PORT", "4000"))]
else
  config :voelgoed_ai, VoelgoedAi.Repo, url: System.fetch_env!("DATABASE_URL")

  http_port = String.to_integer(System.get_env("PORT", "4000"))

  https =
    case {System.get_env("VGAS_HTTPS_PORT"), System.get_env("VGAS_HTTPS_CERTFILE"),
          System.get_env("VGAS_HTTPS_KEYFILE")} do
      {nil, nil, nil} ->
        false

      {port, cert, key} ->
        with {port, ""} when port in 1..65_535 and port != http_port <- Integer.parse(port || ""),
             true <- Path.type(cert || "") == :absolute and File.regular?(cert),
             true <- Path.type(key || "") == :absolute and File.regular?(key) do
          [ip: {0, 0, 0, 0}, port: port, certfile: cert, keyfile: key]
        else
          _ -> raise "invalid VGAS HTTPS listener configuration"
        end
    end

  config :voelgoed_ai, VoelgoedAiWeb.Endpoint,
    url: [host: System.fetch_env!("PHX_HOST"), scheme: "https", port: 443],
    http: [ip: {0, 0, 0, 0}, port: http_port],
    https: https,
    secret_key_base: System.fetch_env!("SECRET_KEY_BASE"),
    server: System.get_env("PHX_SERVER") == "true"
end

if config_env() == :dev do
  config :voelgoed_ai, :development_ai, VoelgoedAi.DevelopmentAiConfig.load(System.get_env())
end

config :voelgoed_ai, :entra,
  enabled: System.get_env("VGAS_STAFF_AUTH_ENABLED") == "true",
  tenant_id: System.get_env("VGAS_ENTRA_TENANT_ID"),
  client_id: System.get_env("VGAS_ENTRA_CLIENT_ID"),
  client_secret: System.get_env("VGAS_ENTRA_CLIENT_SECRET"),
  redirect_uri: System.get_env("VGAS_ENTRA_REDIRECT_URI")

if config_env() != :prod do
  config :voelgoed_ai, VoelgoedAiWeb.Endpoint, secret_key_base: System.get_env("SECRET_KEY_BASE")
end

chatwoot_adapter =
  case config_env() do
    :test ->
      :fixture

    :prod ->
      case VoelgoedAi.Support.ChatwootStaging.load(System.get_env()) do
        :disabled -> :disabled
        {:ok, config} -> {:staging, config}
        {:error, _} -> raise "invalid Chatwoot staging configuration"
      end

    :dev ->
      :disabled
  end

config :voelgoed_ai, :chatwoot_adapter, chatwoot_adapter

if match?({:staging, %VoelgoedAi.Support.ChatwootStaging.Config{}}, chatwoot_adapter) do
  # Staging enables only the existing durable support queue. Scheduled jobs
  # (run deadlines, delivery sweeps, reconciliation) are promoted to available
  # only by the stager, which runs on the peer leader. Oban isolates the peer
  # (never leader) when plugins are false, which the base config sets, so the
  # plugin list is emptied rather than left false. The persisted
  # AutomationControl remains disabled until an authorized operator enables it.
  config :voelgoed_ai, Oban,
    queues: [support: 2],
    plugins: [],
    stager: {Oban.Stager, []},
    peer: {Oban.Peers.Database, []}
end
