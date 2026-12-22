defmodule VoelgoedAi.Support.ChatwootStagingTest do
  # The adapter applies its wall-clock deadline even to Req.Test callbacks.
  use ExUnit.Case, async: false

  alias VoelgoedAi.Support.ChatwootAdapter.{Destination, History, Message, Observation}
  alias VoelgoedAi.Support.ChatwootStaging

  @environment %{
    "VGAS_CHATWOOT_STAGING_ENABLED" => "true",
    "VGAS_CHATWOOT_BASE_URL" => "https://chatwoot.example.test",
    "VGAS_CHATWOOT_INSTALLATION_REF" => "staging",
    "VGAS_CHATWOOT_ACCOUNT_ID" => "11",
    "VGAS_CHATWOOT_INBOX_ID" => "20",
    "VGAS_CHATWOOT_BOT_ID" => "7",
    "VGAS_CHATWOOT_CREDENTIAL_REF" => "staging-agent-bot",
    "VGAS_CHATWOOT_HANDOFF_TEAM_ID" => "12",
    "VGAS_CHATWOOT_STAGING_BATCH_SIZE" => "5",
    "VGAS_CHATWOOT_STAGING_INBOX_MESSAGES_PER_MINUTE" => "100",
    "VGAS_CHATWOOT_STAGING_GLOBAL_MESSAGES_PER_MINUTE" => "100",
    "VGAS_CHATWOOT_BOT_TOKEN" => "bot-token-secret",
    "VGAS_CHATWOOT_HISTORY_TOKEN" => "history-token-secret",
    "VGAS_CHATWOOT_SIGNING_SECRET" => "staging-webhook-signing-secret-32-bytes",
    "VGAS_CHATWOOT_FIXED_REPLY" => "Synthetic staging reply",
    "VGAS_CHATWOOT_TEMPLATE_VERSION" => "staging-fixed-v1"
  }

  @destination %Destination{
    installation: "staging",
    account: 11,
    inbox: 20,
    conversation: 30
  }

  test "the release configuration is disabled unless staging is explicitly selected" do
    assert :disabled = ChatwootStaging.load(%{})
    assert :disabled = ChatwootStaging.load(%{"VGAS_CHATWOOT_STAGING_ENABLED" => "false"})

    assert {:error, :invalid_configuration} =
             ChatwootStaging.load(Map.put(@environment, "VGAS_CHATWOOT_STAGING_ENABLED", "yes"))

    assert {:error, :invalid_configuration} =
             ChatwootStaging.load(Map.delete(@environment, "VGAS_CHATWOOT_HISTORY_TOKEN"))

    assert {:error, :invalid_configuration} =
             ChatwootStaging.load(
               Map.delete(@environment, "VGAS_CHATWOOT_STAGING_GLOBAL_MESSAGES_PER_MINUTE")
             )

    assert {:error, :invalid_configuration} =
             ChatwootStaging.load(Map.put(@environment, "VGAS_CHATWOOT_STAGING_BATCH_SIZE", "0"))

    assert {:error, :invalid_configuration} =
             ChatwootStaging.load(
               Map.put(@environment, "VGAS_CHATWOOT_BASE_URL", "http://chatwoot")
             )

    assert {:ok, config} = ChatwootStaging.load(@environment)
    refute inspect(config) =~ "bot-token-secret"
    refute inspect(config) =~ "history-token-secret"
    refute inspect(config) =~ "staging-webhook-signing-secret"
  end

  test "conversation reads use only the configured account and history token" do
    Req.Test.expect(__MODULE__, fn conn ->
      assert conn.method == "GET"
      assert conn.request_path == "/api/v1/accounts/11/conversations/30"
      assert Plug.Conn.get_req_header(conn, "api_access_token") == ["history-token-secret"]

      Req.Test.json(conn, conversation_payload())
    end)

    assert {:ok,
            %Observation{
              destination: @destination,
              status: :pending,
              assignee: :bot,
              contact: 55,
              can_reply: true,
              team: 12
            }} =
             ChatwootStaging.conversation(config(), @destination, 500)
  end

  test "history returns a scoped metadata projection without message text" do
    Req.Test.expect(__MODULE__, fn conn ->
      assert conn.method == "GET"
      assert conn.request_path == "/api/v1/accounts/11/conversations/30/messages"
      assert URI.decode_query(conn.query_string) == %{"filter_internal_messages" => "true"}
      assert Plug.Conn.get_req_header(conn, "api_access_token") == ["history-token-secret"]

      Req.Test.json(conn, %{
        "meta" => %{"contact" => %{"id" => 55}},
        "payload" => [contact_message(), bot_message()]
      })
    end)

    assert {:ok, %History{destination: @destination, contact: 55, messages: [contact, bot]}} =
             ChatwootStaging.history(config(), @destination, 20, 500)

    assert contact == %Message{
             id: 301,
             sender: :contact,
             visibility: :public,
             operation: nil,
             created_at: 1_800_000_000,
             attachments?: false,
             edited?: false
           }

    assert bot.sender == :bot
    assert bot.operation == "delivery-operation-1"
    refute Map.has_key?(contact, :content)
  end

  test "history fails closed for incomplete pages, ties, private messages, and identity drift" do
    cases = [
      List.duplicate(contact_message(), 20),
      [contact_message(), Map.put(bot_message(), "created_at", 1_800_000_000)],
      [Map.put(contact_message(), "private", true)],
      [Map.put(contact_message(), "inbox_id", 99)],
      [Map.put(contact_message(), "conversation_id", 99)],
      [put_in(contact_message(), ["sender", "id"], 99)]
    ]

    for payload <- cases do
      Req.Test.expect(__MODULE__, fn conn ->
        Req.Test.json(conn, %{
          "meta" => %{"contact" => %{"id" => 55}},
          "payload" => payload
        })
      end)

      assert {:error, :scope_denied} = ChatwootStaging.history(config(), @destination, 20, 500)
    end

    Req.Test.expect(__MODULE__, fn conn ->
      Req.Test.json(conn, %{
        "meta" => %{"contact" => %{"id" => 56}},
        "payload" => [contact_message()]
      })
    end)

    assert {:error, :scope_denied} = ChatwootStaging.history(config(), @destination, 20, 500)
  end

  test "a reply is one public POST with a durable operation source id and bot-qualified response" do
    operation = "delivery-operation-1"

    Req.Test.expect(__MODULE__, fn conn ->
      assert conn.method == "POST"
      assert conn.request_path == "/api/v1/accounts/11/conversations/30/messages"
      assert Plug.Conn.get_req_header(conn, "api_access_token") == ["bot-token-secret"]
      assert {:ok, body, _conn} = Plug.Conn.read_body(conn)

      assert Jason.decode!(body) == %{
               "content" => "Synthetic staging reply",
               "message_type" => "outgoing",
               "private" => false,
               "content_type" => "text",
               "source_id" => operation
             }

      Req.Test.json(conn, reply_payload(operation))
    end)

    assert {:ok, @destination, 901} =
             ChatwootStaging.reply(
               config(),
               @destination,
               "Synthetic staging reply",
               operation,
               500
             )
  end

  test "runtime scope is one installation, account, inbox, credential reference, and team" do
    staging = config()

    binding = %{
      installation_ref: "staging",
      external_account_id: 11,
      external_inbox_id: 20,
      credential_ref: "staging-agent-bot",
      handoff_team_id: 12
    }

    assert ChatwootStaging.in_scope?(staging, binding)
    refute ChatwootStaging.in_scope?(staging, %{binding | external_account_id: 99})
    refute ChatwootStaging.in_scope?(staging, %{binding | external_inbox_id: 99})
    refute ChatwootStaging.in_scope?(staging, %{binding | credential_ref: "other"})
    refute ChatwootStaging.in_scope?(staging, %{binding | handoff_team_id: 99})
  end

  test "scope denial and handoff status never issue a write" do
    mismatched = %{@destination | inbox: 99}

    assert {:error, {:not_issued, :scope_denied}} =
             ChatwootStaging.reply(config(), mismatched, "reply", "operation", 500)

    assert {:error, {:not_issued, :disabled}} =
             ChatwootStaging.open_for_handoff(config(), @destination, "operation", 500)
  end

  test "an ambiguous reply response is uncertain and is not retried" do
    Req.Test.expect(__MODULE__, fn conn ->
      Req.Test.transport_error(conn, :timeout)
    end)

    assert {:error, :uncertain} =
             ChatwootStaging.reply(
               config(),
               @destination,
               "Synthetic staging reply",
               "operation",
               500
             )
  end

  test "a successful HTTP response with mismatched sender or source remains uncertain" do
    for altered <- [
          put_in(reply_payload("operation")["sender"]["id"], 8),
          Map.put(reply_payload("operation"), "source_id", "other-operation"),
          Map.put(reply_payload("operation"), "private", true)
        ] do
      Req.Test.expect(__MODULE__, fn conn -> Req.Test.json(conn, altered) end)

      assert {:error, :uncertain} =
               ChatwootStaging.reply(
                 config(),
                 @destination,
                 "Synthetic staging reply",
                 "operation",
                 500
               )
    end
  end

  defp config do
    assert {:ok, config} = ChatwootStaging.load(@environment)
    %{config | request_options: [plug: {Req.Test, __MODULE__}]}
  end

  defp conversation_payload do
    %{
      "id" => 30,
      "account_id" => 11,
      "inbox_id" => 20,
      "status" => "pending",
      "can_reply" => true,
      "meta" => %{
        "sender" => %{"id" => 55},
        "assignee" => %{"id" => 7, "type" => "agent_bot"},
        "assignee_type" => "AgentBot",
        "team" => %{"id" => 12}
      }
    }
  end

  defp contact_message do
    %{
      "id" => 301,
      "inbox_id" => 20,
      "conversation_id" => 30,
      "message_type" => 0,
      "private" => false,
      "source_id" => nil,
      "created_at" => 1_800_000_000,
      "content" => "Synthetic customer text",
      "attachments" => [],
      "sender" => %{"id" => 55, "type" => "contact"}
    }
  end

  defp bot_message do
    %{
      "id" => 302,
      "inbox_id" => 20,
      "conversation_id" => 30,
      "message_type" => 1,
      "private" => false,
      "source_id" => "delivery-operation-1",
      "created_at" => 1_800_000_001,
      "content" => "Synthetic reply",
      "attachments" => [],
      "sender" => %{"id" => 7, "type" => "agent_bot"}
    }
  end

  defp reply_payload(operation) do
    %{
      "id" => 901,
      "inbox_id" => 20,
      "conversation_id" => 30,
      "message_type" => 1,
      "private" => false,
      "source_id" => operation,
      "sender" => %{"id" => 7, "type" => "agent_bot"}
    }
  end
end
