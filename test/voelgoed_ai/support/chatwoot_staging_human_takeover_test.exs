defmodule VoelgoedAi.Support.ChatwootStagingHumanTakeoverTest do
  # Exercises the staging human takeover through the real staging transport.
  # Unlike the TEST fixture takeover test, no `takeover_on_human` fixture flag
  # is set: the staging configuration alone arms the takeover.
  use ExUnit.Case, async: false

  alias Ecto.Adapters.SQL
  alias VoelgoedAi.{Repo, SupportDBCase, SupportFixtures}
  alias VoelgoedAi.Governance.AutomationControl
  alias VoelgoedAi.Support.{ChatwootAdapter, ChatwootStaging, RunProcessing}

  test "a public operator message in staging hands the session to the operator before any fixed reply" do
    ctx = SupportDBCase.setup(enable: false)
    config = configure_staging(ctx.event)
    owner = self()

    Application.put_env(:voelgoed_ai, :chatwoot_adapter, {:staging, config})

    assert {:ok, %{status: :enabled, mode: :staging}} =
             SupportFixtures.invoke(
               AutomationControl,
               :enable_automation,
               %{binding_id: ctx.binding_id},
               ctx.admin
             )

    assert ChatwootAdapter.takeover_on_human_message?()

    Req.Test.stub(__MODULE__, fn conn ->
      case {conn.method, conn.request_path} do
        {"GET", path} ->
          response =
            if String.ends_with?(path, "/messages"),
              do: %{
                "meta" => %{"contact" => %{"id" => 5}},
                "payload" => [history_contact(ctx.event), operator_message(ctx.event)]
              },
              else: conversation(ctx.event)

          Req.Test.json(conn, response)

        {"POST", _} ->
          send(owner, :unexpected_staging_post)
          Req.Test.json(conn, %{})
      end
    end)

    assert SupportDBCase.signed_request(ctx, & &1).status == 204

    assert %{rows: [[event_id]]} =
             SQL.query!(Repo, "SELECT id::text FROM inbound_events WHERE message_id = $1", [
               ctx.event.message_id
             ])

    assert :ok = RunProcessing.process_event(event_id)

    session_id = SupportDBCase.session_id(ctx)

    assert %{rows: [["human_active", true]]} =
             SQL.query!(
               Repo,
               "SELECT state::text, human_inhibit FROM support_sessions WHERE id = $1",
               [Ecto.UUID.dump!(session_id)]
             )

    # Takeover is decided before a run is created, so no fixed reply is staged
    # and nothing is written to Chatwoot.
    assert %{rows: []} = SupportDBCase.delivery_rows(ctx, "id")
    refute_received :unexpected_staging_post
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

  # An outgoing message from a `user` sender is a public human operator reply.
  defp operator_message(event) do
    %{
      "id" => event.message_id + 1,
      "inbox_id" => event.external_inbox_id,
      "conversation_id" => event.conversation_id,
      "message_type" => 1,
      "private" => false,
      "source_id" => nil,
      "created_at" => 1_800_000_010,
      "content" => "Synthetic operator reply",
      "attachments" => [],
      "sender" => %{"id" => 1, "type" => "user"}
    }
  end

  defp restore_adapter({:ok, config}),
    do: Application.put_env(:voelgoed_ai, :chatwoot_adapter, config)

  defp restore_adapter(:error),
    do: Application.delete_env(:voelgoed_ai, :chatwoot_adapter)
end
