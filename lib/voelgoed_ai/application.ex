defmodule VoelgoedAi.Application do
  @moduledoc false
  use Application

  alias VoelgoedAiWeb.KnowledgeLive.CrashLog

  @impl true
  def start(_type, _args) do
    development_ai = Application.get_env(:voelgoed_ai, :development_ai, [])

    if development_ai[:live_calls_enabled] do
      with {:ok, key, :system} <- ReqLLM.Keys.get(:openai),
           true <- String.trim(key) != "" do
        :ok
      else
        _ -> raise "Export OPENAI_API_KEY to enable live OpenAI inference"
      end
    end

    children = [
      VoelgoedAi.Repo,
      VoelgoedAi.Governance.EmergencyOverride,
      {Oban, Application.fetch_env!(:voelgoed_ai, Oban)},
      VoelgoedAi.Accounts.EntraPendingStates,
      {Phoenix.PubSub, name: VoelgoedAi.PubSub},
      VoelgoedAiWeb.Endpoint
    ]

    children = children ++ operator_children()
    :ok = CrashLog.install()

    case Supervisor.start_link(children, strategy: :one_for_one, name: VoelgoedAi.Supervisor) do
      {:ok, _pid} = started ->
        started

      error ->
        CrashLog.uninstall()
        error
    end
  end

  if Application.compile_env(:voelgoed_ai, :f07_operator) do
    defp operator_children do
      if System.get_env("VGAS_F07_OPERATOR") == "true",
        do: [VoelgoedAi.Support.F07Operator],
        else: []
    end
  else
    defp operator_children, do: []
  end

  @impl true
  def stop(_state) do
    CrashLog.uninstall()
    :ok
  end
end
