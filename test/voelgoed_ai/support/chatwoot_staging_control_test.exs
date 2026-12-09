defmodule VoelgoedAi.Support.ChatwootStagingControlTest do
  use ExUnit.Case, async: false

  alias Ecto.Adapters.SQL
  alias VoelgoedAi.{Repo, Support, SupportDBCase, SupportFixtures}
  alias VoelgoedAi.Governance.AutomationControl
  alias VoelgoedAi.Support.{ChatwootAdapter, ChatwootStaging, Configuration, RunProcessing}

  test "the existing control enables only its selected binding and staging handoff stays local" do
    ctx = SupportDBCase.setup(enable: false)

    assert %{rows: [["disabled", "disabled"]]} =
             SQL.query!(Repo, "SELECT status, mode FROM automation_controls WHERE singleton")

    config = configure_staging(ctx.event)

    Application.put_env(
      :voelgoed_ai,
      :chatwoot_adapter,
      {:staging, %{config | inbox_id: 99}}
    )

    assert {:error, _} =
             SupportFixtures.invoke(
               AutomationControl,
               :enable_automation,
               %{binding_id: ctx.binding_id},
               ctx.admin
             )

    assert %{rows: [["disabled", "disabled"]]} =
             SQL.query!(Repo, "SELECT status, mode FROM automation_controls WHERE singleton")

    Application.put_env(:voelgoed_ai, :chatwoot_adapter, {:staging, config})

    assert {:ok, %{status: :enabled, mode: :staging}} =
             SupportFixtures.invoke(
               AutomationControl,
               :enable_automation,
               %{binding_id: ctx.binding_id},
               ctx.admin
             )

    assert ChatwootAdapter.staging?()

    assert {:ok, _} =
             Repo.transact(fn ->
               with {:ok, config} <-
                      Configuration.lock_inbox(
                        Map.take(ctx.event, [
                          :installation_ref,
                          :external_account_id,
                          :external_inbox_id
                        ])
                      ) do
                 Configuration.current_revision(config.assistant)
               end
             end)

    owner = self()

    Req.Test.stub(__MODULE__, fn conn ->
      send(owner, {:staging_request, conn.method, conn.request_path})

      case {conn.method, conn.request_path} do
        {"GET", path} ->
          response =
            if String.ends_with?(path, "/messages"),
              do: %{
                "meta" => %{"contact" => %{"id" => 5}},
                "payload" => [history_contact(ctx.event)]
              },
              else: conversation(ctx.event)

          Req.Test.json(conn, response)

        _ ->
          Req.Test.json(conn, %{})
      end
    end)

    assert SupportDBCase.signed_request(ctx, & &1).status == 204

    assert %{rows: [[event_id]]} =
             SQL.query!(Repo, "SELECT id::text FROM inbound_events WHERE message_id = $1", [
               ctx.event.message_id
             ])

    assert :ok = RunProcessing.process_event(event_id)
    assert_received {:staging_request, "GET", _}
    assert_received {:staging_request, "GET", _}

    session_id = SupportDBCase.session_id(ctx)

    assert %{rows: [[run_id]]} =
             SQL.query!(Repo, "SELECT id::text FROM support_runs WHERE session_id = $1", [
               Ecto.UUID.dump!(session_id)
             ])

    SupportDBCase.advance_clock(ctx, 2)
    assert :ok = RunProcessing.process_run(run_id)
    assert_received {:staging_request, "GET", _}
    assert_received {:staging_request, "GET", _}

    assert %{rows: [["public_reply", "pending", 0]]} =
             SQL.query!(
               Repo,
               "SELECT purpose, state, attempt_count FROM outbound_deliveries WHERE session_id = $1",
               [Ecto.UUID.dump!(session_id)]
             )

    assert {:ok, %{state: :handoff_pending}} =
             Support.request_handoff(ctx.operator, session_id)

    assert %{rows: [["handoff_pending", true]]} =
             SQL.query!(
               Repo,
               "SELECT state, human_inhibit FROM support_sessions WHERE id = $1",
               [Ecto.UUID.dump!(session_id)]
             )

    assert %{rows: [["handoff_status", "cancelled", 0], ["public_reply", "cancelled", 0]]} =
             SQL.query!(
               Repo,
               "SELECT purpose, state, attempt_count FROM outbound_deliveries WHERE session_id = $1 ORDER BY purpose",
               [Ecto.UUID.dump!(session_id)]
             )

    refute_received {:staging_request, "POST", _}
  end

  defp configure_staging(event) do
    previous = Application.fetch_env(:voelgoed_ai, :chatwoot_adapter)

    environment = %{
      "VGAS_CHATWOOT_STAGING_ENABLED" => "true",
      "VGAS_CHATWOOT_BASE_URL" => "https://chatwoot.example.test",
      "VGAS_CHATWOOT_INSTALLATION_REF" => event.installation_ref,
      "VGAS_CHATWOOT_ACCOUNT_ID" => Integer.to_string(event.external_account_id),
      "VGAS_CHATWOOT_INBOX_ID" => Integer.to_string(event.external_inbox_id),
      "VGAS_CHATWOOT_BOT_ID" => "1",
      "VGAS_CHATWOOT_CREDENTIAL_REF" => "synthetic",
      "VGAS_CHATWOOT_HANDOFF_TEAM_ID" => "1",
      "VGAS_CHATWOOT_STAGING_BATCH_SIZE" => "5",
      "VGAS_CHATWOOT_STAGING_INBOX_MESSAGES_PER_MINUTE" => "100",
      "VGAS_CHATWOOT_STAGING_GLOBAL_MESSAGES_PER_MINUTE" => "100",
      "VGAS_CHATWOOT_BOT_TOKEN" => "synthetic-agent-bot-token",
      "VGAS_CHATWOOT_HISTORY_TOKEN" => "synthetic-history-token",
      "VGAS_CHATWOOT_SIGNING_SECRET" => "synthetic-chatwoot-signing-key-32",
      "VGAS_CHATWOOT_FIXED_REPLY" => "Synthetic fixture",
      "VGAS_CHATWOOT_TEMPLATE_VERSION" => "test-v1"
    }

    assert {:ok, config} = ChatwootStaging.load(environment)
    on_exit(fn -> restore_adapter(previous) end)
    %{config | request_options: [plug: {Req.Test, __MODULE__}]}
  end

  defp conversation(event) do
    %{
      "id" => event.conversation_id,
      "account_id" => event.external_account_id,
      "inbox_id" => event.external_inbox_id,
      "status" => "pending",
      "can_reply" => true,
      "meta" => %{
        "sender" => %{"id" => event.contact_id},
        "assignee" => %{"id" => 1},
        "assignee_type" => "AgentBot",
        "team" => %{"id" => 1}
      }
    }
  end

  defp history_contact(event) do
    %{
      "id" => event.message_id,
      "inbox_id" => event.external_inbox_id,
      "conversation_id" => event.conversation_id,
      "message_type" => 0,
      "private" => false,
      "source_id" => nil,
      "created_at" => 1_800_000_000,
      "content" => "Synthetic input",
      "attachments" => [],
      "sender" => %{"id" => event.contact_id, "type" => "contact"}
    }
  end

  defp restore_adapter({:ok, config}),
    do: Application.put_env(:voelgoed_ai, :chatwoot_adapter, config)

  defp restore_adapter(:error),
    do: Application.delete_env(:voelgoed_ai, :chatwoot_adapter)
end
