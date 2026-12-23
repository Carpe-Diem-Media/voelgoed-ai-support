import Config

config :voelgoed_ai,
  ecto_repos: [VoelgoedAi.Repo],
  ash_domains: [
    VoelgoedAi.Accounts,
    VoelgoedAi.Governance,
    VoelgoedAi.Intelligence,
    VoelgoedAi.Knowledge,
    VoelgoedAi.Support
  ]

config :voelgoed_ai, VoelgoedAi.Repo, log: false, types: VoelgoedAi.PostgresTypes

# Job storage is available. Execution requires a separate activation decision.
config :voelgoed_ai, Oban,
  repo: VoelgoedAi.Repo,
  queues: false,
  plugins: false,
  peer: false,
  stager: false

config :voelgoed_ai, :chatwoot_adapter, :disabled

config :voelgoed_ai,
       :f07_operator,
       config_env() == :test or
         (config_env() == :prod and System.get_env("VGAS_BUILD_F07") == "true")

config :voelgoed_ai, VoelgoedAiWeb.Endpoint,
  adapter: Bandit.PhoenixAdapter,
  pubsub_server: VoelgoedAi.PubSub,
  live_view: [signing_salt: "vgas-staff-live-v1"],
  render_errors: [formats: [json: VoelgoedAiWeb.ErrorJSON], layout: false]

config :phoenix, :json_library, Jason
config :phoenix, :filter_parameters, ["password", "secret", "token", "code", "state", "assertion"]

config :req_llm, load_dotenv: false
config :ash, default_string_length_count: :codepoints

if config_env() == :dev do
  # The release ships Phoenix's locked browser bundles and the checked-in staff assets.
  config :esbuild, version: "0.25.0"
  config :tailwind, version: "4.3.0"
end

if config_env() == :test do
  # Oban manual mode suppresses automatic Cron insertion. Tests perform the
  # same bounded sweep worker explicitly.
  config :voelgoed_ai, Oban,
    testing: :manual,
    cron: [
      crontab: [
        {"* * * * *", VoelgoedAi.Support.Workers.Sweep},
        {"* * * * *", VoelgoedAi.Knowledge.Workers.RecoverIndexing}
      ]
    ]

  config :voelgoed_ai, :embedding_fixture, %{mode: :fixture}

  config :voelgoed_ai, :entra_fixture_transport, {Req.Test, VoelgoedAi.StaffEntraFixture}

  config :ash_authentication,
         :http_adapter,
         {VoelgoedAi.Feasibility.EntraDiscoveryAdapter,
          [plug: {Req.Test, VoelgoedAi.Feasibility.EntraProvider}, retry: false, redirect: false]}
end
