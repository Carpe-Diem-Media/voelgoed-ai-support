defmodule VoelgoedAi.Support.ChatwootStagingControlTest do
  use ExUnit.Case, async: false

  alias Ecto.Adapters.SQL
  alias VoelgoedAi.{Repo, Support, SupportDBCase, SupportFixtures}
  alias VoelgoedAi.Governance.AutomationControl

  alias VoelgoedAi.Support.{
    ChatwootAdapter,
    ChatwootStaging,
    Configuration,
    Recovery,
    RunProcessing,
    SystemAudit
  }

  alias VoelgoedAi.Support.ChatwootAdapter.Destination
  alias VoelgoedAi.Support.Workers.{Deliver, ProcessEvent, ProcessRun, Reconcile}

  defmodule Loopback do
    import Plug.Conn

    def init(options), do: options

    def call(conn, %{owner: owner, respond: respond}) do
      {:ok, body, conn} = read_body(conn)

      send(
        owner,
        {:wire, conn.method, conn.request_path, get_req_header(conn, "api_access_token"), body}
      )

      {status, payload} = respond.(conn, body)

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(status, Jason.encode!(payload))
    end
  end

  for {scenario, expected} <- [accepted: "sent", ambiguous: "unknown"] do
    test "signed staging worker chain settles #{scenario} after exactly one Finch POST" do
      ctx = SupportDBCase.setup(enable: false)
      scenario = unquote(scenario)
      config = start_loopback(ctx, scenario)
      enable_staging(ctx, config)
      run_id = start_run(ctx)

      SupportDBCase.advance_clock(ctx, 2)
      assert :ok = perform_job(ProcessRun, "run_id", run_id)

      assert %{rows: [[delivery_id]]} = SupportDBCase.delivery_rows(ctx, "id::text")
      assert :ok = perform_job(Deliver, "delivery_id", delivery_id)
      assert :ok = perform_job(Deliver, "delivery_id", delivery_id)

      assert %{rows: [[unquote(expected), 1, operation, message_id, uncertainty]]} =
               SupportDBCase.delivery_rows(
                 ctx,
                 "state::text, attempt_count, operation_ref::text, external_message_id, uncertainty_reason::text"
               )

      assert_settlement(scenario, ctx.event, delivery_id, message_id, uncertainty)

      messages_path =
        "/api/v1/accounts/#{ctx.event.external_account_id}/conversations/#{ctx.event.conversation_id}/messages"

      assert_received {:wire, "GET", ^messages_path, ["synthetic-history-token"], ""}
      assert_received {:wire, "POST", ^messages_path, ["synthetic-agent-bot-token"], body}

      assert %{"content" => "Synthetic fixture", "private" => false, "source_id" => ^operation} =
               Jason.decode!(body)

      refute_received {:wire, "POST", _, _, _}
    end
  end

  test "an orphaned staged receipt reaches durable triage under inhibition by its original ID" do
    ctx = SupportDBCase.setup(enable: false)
    enable_staging(ctx, start_loopback(ctx, :accepted))
    event_id = accept_receipt(ctx)
    inhibit_staging(ctx)
    SupportDBCase.advance_clock(ctx, 46)

    assert :ok = RunProcessing.process_event(event_id)
    assert :ok = RunProcessing.process_event(event_id)

    assert %{rows: [[^event_id, "triage", "deadline"]]} =
             SQL.query!(
               Repo,
               "SELECT id::text, disposition::text, reason_code::text FROM inbound_events WHERE message_id = $1",
               [ctx.event.message_id]
             )

    assert %{rows: []} = SupportDBCase.delivery_rows(ctx, "id")
    refute_received {:wire, _, _, _, _}
  end

  test "per-ID staging recovery fails the overdue queued run without dispatch" do
    ctx = SupportDBCase.setup(enable: false)
    enable_staging(ctx, start_loopback(ctx, :accepted))
    run_id = start_run(ctx)
    inhibit_staging(ctx)
    SupportDBCase.advance_clock(ctx, 46)

    assert :ok = Recovery.run_deadline(run_id)
    assert :ok = Recovery.run_deadline(run_id)

    assert %{rows: [["failed", "deadline"]]} =
             SQL.query!(
               Repo,
               "SELECT state::text, reason_code::text FROM support_runs WHERE id = $1",
               [
                 Ecto.UUID.dump!(run_id)
               ]
             )

    assert %{rows: []} = SupportDBCase.delivery_rows(ctx, "id")
    refute_received {:wire, "POST", _, _, _}
  end

  test "a staged reply with an expired dispatch claim is recovered without replay and closed by current staff" do
    ctx = SupportDBCase.setup(enable: false)
    enable_staging(ctx, start_loopback(ctx, :ambiguous))
    run_id = start_run(ctx)
    SupportDBCase.advance_clock(ctx, 2)
    assert :ok = perform_job(ProcessRun, "run_id", run_id)

    assert %{rows: [[delivery_id]]} = SupportDBCase.delivery_rows(ctx, "id::text")
    Process.put({SystemAudit, :reject_audit}, :delivery_unknown)
    assert {:error, :storage_failure} = perform_job(Deliver, "delivery_id", delivery_id)
    Process.delete({SystemAudit, :reject_audit})
    assert_received {:wire, "POST", _, _, _}

    assert %{rows: [[^delivery_id, "sending", 1, true]]} =
             SupportDBCase.delivery_rows(
               ctx,
               "id::text, state::text, attempt_count, dispatch_authorized_at IS NOT NULL"
             )

    inhibit_staging(ctx)
    SupportDBCase.advance_clock(ctx, 46)
    assert :ok = Recovery.delivery_deadline(delivery_id)

    assert %{rows: [[^delivery_id, "unknown", 1, "ambiguous_write"]]} =
             SupportDBCase.delivery_rows(
               ctx,
               "id::text, state::text, attempt_count, uncertainty_reason::text"
             )

    assert {:error, _} = Support.abandon_delivery(nil, delivery_id, :acknowledge_uncertainty)

    assert {:ok, %{state: :abandoned}} =
             Support.abandon_delivery(ctx.operator, delivery_id, :acknowledge_uncertainty)

    assert :ok = Recovery.delivery_deadline(delivery_id)
    assert :ok = perform_job(Deliver, "delivery_id", delivery_id)

    assert %{rows: [[^delivery_id, "abandoned", 1, "ambiguous_write"]]} =
             SupportDBCase.delivery_rows(
               ctx,
               "id::text, state::text, attempt_count, uncertainty_reason::text"
             )

    assert [
             ["support_worker", "outbound_delivery", "delivery_unknown", "ambiguous_write"],
             ["staff", "outbound_delivery", "abandon_delivery", "local_operator"]
           ] = SupportDBCase.audit_rows(:delivery_target_id, delivery_id)

    refute_received {:wire, "POST", _, _, _}
  end

  defp inhibit_staging(ctx) do
    assert {:ok, %{status: :disabled}} =
             SupportFixtures.invoke(AutomationControl, :disable_automation, %{}, ctx.admin)
  end

  defp assert_settlement(:accepted, event, _delivery_id, message_id, uncertainty) do
    assert message_id == event.message_id + 2
    assert uncertainty == nil
  end

  defp assert_settlement(:ambiguous, _event, delivery_id, message_id, uncertainty) do
    assert message_id == nil
    assert uncertainty == "ambiguous_write"
    assert get_job(Reconcile, "delivery_id", delivery_id)
  end

  test "staging human history inhibits an active run and subsequent worker execution" do
    ctx = SupportDBCase.setup(enable: false)
    takeover = start_supervised!({Agent, fn -> false end})
    config = start_loopback(ctx, :accepted, takeover)
    enable_staging(ctx, config)
    run_id = start_run(ctx)

    assert %{rows: [["queued"]]} =
             SQL.query!(Repo, "SELECT state::text FROM support_runs WHERE id = $1", [
               Ecto.UUID.dump!(run_id)
             ])

    Agent.update(takeover, fn _ -> true end)
    SupportDBCase.advance_clock(ctx, 2)
    assert :ok = perform_job(ProcessRun, "run_id", run_id)
    assert :ok = perform_job(ProcessRun, "run_id", run_id)

    assert %{rows: [[true, "human_active", "cancelled"]]} =
             SQL.query!(
               Repo,
               """
               SELECT s.human_inhibit, s.state::text, r.state::text
               FROM support_sessions s JOIN support_runs r ON r.session_id = s.id
               WHERE r.id = $1
               """,
               [Ecto.UUID.dump!(run_id)]
             )

    assert %{rows: []} = SupportDBCase.delivery_rows(ctx, "id")
    refute_received {:wire, "POST", _, _, _}
  end

  test "Finch times out a staging read whose peer stalls after receiving the request" do
    ctx = SupportDBCase.setup(enable: false)
    config = start_loopback(ctx, :stall)

    destination = %Destination{
      installation: ctx.event.installation_ref,
      account: ctx.event.external_account_id,
      inbox: ctx.event.external_inbox_id,
      conversation: ctx.event.conversation_id
    }

    started = System.monotonic_time(:millisecond)
    assert ChatwootStaging.conversation(config, destination, 100) == {:error, :deadline}
    assert System.monotonic_time(:millisecond) - started < 1_000
    assert_received {:wire, "GET", _, ["synthetic-history-token"], ""}
    refute_received {:wire, _, _, _, _}
  end

  defp start_loopback(ctx, scenario, takeover \\ nil) do
    event = ctx.event

    respond = fn
      %{method: "GET", path_info: ["api", "v1", "accounts", _, "conversations", _, "messages"]},
      _ ->
        history = [history_contact(event)]

        history =
          if takeover && Agent.get(takeover, & &1) do
            history ++
              [
                %{
                  history_contact(event)
                  | "id" => event.message_id + 1,
                    "message_type" => 1,
                    "created_at" => 1_800_000_001,
                    "sender" => %{"id" => 1, "type" => "user"}
                }
              ]
          else
            history
          end

        {200, %{"meta" => %{"contact" => %{"id" => 5}}, "payload" => history}}

      %{method: "GET"}, _ ->
        if scenario == :stall, do: Process.sleep(2_000)
        {200, conversation(event)}

      %{method: "POST"}, body ->
        request = Jason.decode!(body)
        sender_id = if scenario == :accepted, do: 1, else: 99

        {200,
         %{
           "id" => event.message_id + 2,
           "inbox_id" => event.external_inbox_id,
           "conversation_id" => event.conversation_id,
           "message_type" => 1,
           "private" => false,
           "source_id" => request["source_id"],
           "sender" => %{"id" => sender_id, "type" => "agent_bot"}
         }}
    end

    server =
      start_supervised!(
        {Bandit,
         ip: {127, 0, 0, 1},
         port: 0,
         startup_log: false,
         plug: {Loopback, %{owner: self(), respond: respond}}}
      )

    assert {:ok, {{127, 0, 0, 1}, port}} = ThousandIsland.listener_info(server)

    # Only the test struct uses HTTP. The runtime loader still requires HTTPS.
    %{configure_staging(event) | base_url: "http://127.0.0.1:#{port}", request_options: []}
  end

  defp enable_staging(ctx, config) do
    Application.put_env(:voelgoed_ai, :chatwoot_adapter, {:staging, config})

    assert {:ok, %{status: :enabled, mode: :staging}} =
             SupportFixtures.invoke(
               AutomationControl,
               :enable_automation,
               %{binding_id: ctx.binding_id},
               ctx.admin
             )

    assert ChatwootAdapter.fixture() == nil
  end

  defp accept_receipt(ctx) do
    assert SupportDBCase.signed_request(ctx, & &1).status == 204

    assert %{rows: [[event_id]]} =
             SQL.query!(Repo, "SELECT id::text FROM inbound_events WHERE message_id = $1", [
               ctx.event.message_id
             ])

    event_id
  end

  defp start_run(ctx) do
    assert :ok = perform_job(ProcessEvent, "event_id", accept_receipt(ctx))

    assert %{rows: [[run_id]]} =
             SQL.query!(Repo, "SELECT id::text FROM support_runs WHERE session_id = $1", [
               Ecto.UUID.dump!(SupportDBCase.session_id(ctx))
             ])

    run_id
  end

  defp perform_job(worker, key, id), do: worker.perform(get_job(worker, key, id))

  defp get_job(worker, key, id) do
    import Ecto.Query

    Repo.one!(
      from(j in Oban.Job,
        where:
          j.worker == ^Oban.Worker.to_string(worker) and
            fragment("?->>? = ?", j.args, ^key, ^id)
      )
    )
  end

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
