defmodule VoelgoedAi.Support.DecisionEvidenceTest do
  use ExUnit.Case, async: false

  import VoelgoedAi.KnowledgeFixtures
  import VoelgoedAi.SupportFixtures, only: [draft: 2, invoke: 4]

  alias Ecto.Adapters.SQL
  alias VoelgoedAi.{Knowledge, Repo, SupportDBCase}
  alias VoelgoedAi.Intelligence.{AssistantRevision, Embedding, EmbeddingTransport}
  alias VoelgoedAi.Knowledge.{ArticleRevision, KnowledgeCollection, Retrieval}
  alias VoelgoedAi.Knowledge.Workers.FinalizePublication
  alias VoelgoedAi.Support.{Delivery, EvidenceReply, RunProcessing, SupportDecision, SupportRun}
  alias VoelgoedAi.Support.{BindingCircuit, ChatwootAdapter, Ingress}
  alias VoelgoedAi.Support.SystemAudit
  alias VoelgoedAi.Support.Workers.{Deliver, ProcessEvent}

  for phase <- [:after_rank, :after_commit, :before_dispatch],
      change <- [:revocation, :expiry, :grant, :index_epoch, :human_takeover, :profile] do
    @phase phase
    @change change

    test "#{phase}: #{change} denies the stale decision or send despite an eligible decoy" do
      exercise(@phase, @change, true)
    end

    test "#{phase}: a current #{change} control sends exactly the selected bytes" do
      exercise(@phase, @change, false)
    end
  end

  test "shadow completion stores qualified references without a public intent" do
    ctx = prepare(:revocation, shadow: :en)

    with_ranked(ctx, fn target ->
      assert {:ok, %SupportRun{decision: :no_send, shadow_disposition: :no_send} = completed} =
               complete(ctx, target)

      assert [%{revision_id: id}] = completed.evidence_refs
      assert id == ctx.target.id
      assert %{rows: []} = SupportDBCase.delivery_rows(ctx.support, "id")
      assert SupportDBCase.writes(ctx.support) == []
    end)
  end

  test "grounded dispatch binds the validated reply text" do
    ctx = prepare(:grounded)

    with_ranked(ctx, fn target ->
      reply = "Die kaartjies kos R25."
      decision = proposal(target, "answer_grounded", reply)

      assert {:ok, delivery} =
               RunProcessing.complete_evidence_fixture(ctx.claim, decision, [target.citation_id])

      assert :ok = Deliver.perform(job(delivery.id))
      assert [{:reply, _, ^reply, _}] = SupportDBCase.writes(ctx.support)
    end)
  end

  for {disposition, write_mode, retained_state} <- [
        {:sent, :accepted, :purged},
        {:unknown, :timeout, :present}
      ] do
    test "retention keeps the #{disposition} delivery identity and writes nothing on replay" do
      ctx = prepare(:grounded)

      with_ranked(ctx, fn target ->
        decision = proposal(target, "answer_grounded", "Die kaartjies kos R25.")

        assert {:ok, delivery} =
                 RunProcessing.complete_evidence_fixture(ctx.claim, decision, [target.citation_id])

        SupportDBCase.write_mode(ctx.support, unquote(write_mode))
        assert :ok = Deliver.perform(job(delivery.id))
        assert [_] = writes = SupportDBCase.writes(ctx.support)

        # A signed human response fences local ownership. Cleanup and replay
        # must preserve the resulting ownership epoch and inhibit.
        assert {:ok, _} =
                 VoelgoedAi.Support.Ingress.accept(%{
                   ctx.support.event
                   | kind: :human_outbound,
                     message_id: ctx.support.event.message_id + 1
                 })

        before = run(ctx)
        newer = reopen_with_older_unknown(ctx, before, unquote(disposition))
        accounts = accounting(ctx)

        snapshots = fn ->
          SQL.query!(
            Repo,
            """
            SELECT to_jsonb(session), (SELECT jsonb_agg(to_jsonb(delivery) ORDER BY delivery.id)
              FROM outbound_deliveries delivery WHERE delivery.session_id = session.id)
            FROM support_sessions session
            WHERE binding_id = $1 AND conversation_id = $2 ORDER BY generation
            """,
            [uuid(ctx.support.binding_id), ctx.support.event.conversation_id]
          ).rows
        end

        sessions_and_intents = snapshots.()
        grant = Ash.UUIDv7.generate()

        inbox =
          Map.take(ctx.support.event, [
            :installation_ref,
            :external_account_id,
            :external_inbox_id
          ])

        Application.put_env(:voelgoed_ai, :retention_fixture, %{
          inbox: inbox,
          capability: grant,
          batch_size: 25
        })

        on_exit(fn -> Application.delete_env(:voelgoed_ai, :retention_fixture) end)
        Agent.update(ctx.support.fake, &%{&1 | now: DateTime.add(before.finished_at, 7 * 86_400)})

        assert :ok =
                 VoelgoedAi.Support.Workers.Retention.perform(%Oban.Job{
                   args: %{"capability" => grant}
                 })

        assert run(ctx).retention_state == unquote(retained_state)

        assert_newer_retained(newer)
        assert :ok = Deliver.perform(job(delivery.id))
        assert :ok = RunProcessing.process_run(ctx.id)

        assert accounting(ctx) == accounts

        assert snapshots.() == sessions_and_intents
        assert SupportDBCase.writes(ctx.support) == writes
      end)
    end
  end

  for {label, reply} <- [
        {"room number and zoned clock", "Kamer 731 09:00 (UTC)."},
        {"clock with fractional seconds", "Die sein begin om 09:00:00,123."}
      ] do
    @reply reply

    test "grounded dispatch preserves a cited #{label} on replay" do
      ctx = prepare(:grounded)

      with_ranked(ctx, fn target ->
        reply = @reply

        assert {:ok, delivery} =
                 RunProcessing.complete_evidence_fixture(
                   ctx.claim,
                   proposal(target, "answer_grounded", reply),
                   [target.citation_id]
                 )

        assert :ok = Deliver.perform(job(delivery.id))
        assert :ok = Deliver.perform(job(delivery.id))
        assert [{:reply, _, ^reply, _}] = SupportDBCase.writes(ctx.support)
      end)
    end
  end

  for {label, text} <- [
        {"amount", "Die kaartjies kos R250."},
        {"Afrikaans amount multiplier", "Die kaartjies kos R25 miljoen."},
        {"English amount multiplier", "Die kaartjies kos R25 million."},
        {"abbreviated amount multiplier", "Die kaartjies kos R25m."},
        {"multiplier separated by extra whitespace", "Die kaartjies kos R25  miljoen."},
        {"currency", "Die kaartjies kos USD 25."},
        {"bare link", "Besoek example.test."},
        {"date", "Die datum is 25/04/2029."},
        {"email", "Skryf aan agent@example.test."},
        {"link", "Besoek https://example.test."},
        {"secret", "Die password is geheim."}
      ] do
    @text text
    test "grounded completion rejects an unapproved #{label}" do
      ctx = prepare(:grounded)

      with_ranked(ctx, fn target ->
        decision = proposal(target, "answer_grounded", @text)

        assert {:ok, %{state: :failed}} =
                 RunProcessing.complete_evidence_fixture(ctx.claim, decision, [target.citation_id])

        assert %{rows: []} = SupportDBCase.delivery_rows(ctx.support, "id")
        assert SupportDBCase.writes(ctx.support) == []
      end)
    end
  end

  for {locale, opts, price_prefix} <- [
        {"af-ZA", [], "Kaartjies kos"},
        {"en-ZA", [shadow: :en], "Tickets cost"}
      ],
      {label, amount} <- [
        {"abbreviated scale", "R25 mln"},
        {"currency suffix", "25 rand"},
        {"spaced minus sign", "− 40 rand"},
        {"cents suffix", "25c"},
        {"written percentage unit",
         %{"af-ZA" => "Die afslag is 25 persent.", "en-ZA" => "The discount is 25 percent."}},
        {"written price",
         %{"af-ZA" => "Kaartjies kos vyftig rand.", "en-ZA" => "Tickets cost fifty rand."}},
        {"written compound price",
         %{
           "af-ZA" => "Kaartjies kos vyf-en-twintig rand.",
           "en-ZA" => "Tickets cost twenty-five rand."
         }},
        {"written percentage",
         %{
           "af-ZA" => "Die afslag is vyftig persent.",
           "en-ZA" => "The discount is fifty per cent."
         }},
        {"hyphenated percentage",
         %{"af-ZA" => "Kry 25-persent afslag.", "en-ZA" => "Get a 25-percent discount."}},
        {"day-first month-name date",
         %{"af-ZA" => "Besprekings sluit 25 Desember.", "en-ZA" => "Bookings close 25 December."}},
        {"month-first date",
         %{
           "af-ZA" => "Die sluitingsdatum is Desember 25.",
           "en-ZA" => "The deadline is December 25."
         }},
        {"fractional percentage",
         %{
           "af-ZA" => "Die afslag is ’n halwe persent.",
           "en-ZA" => "The discount is half a percent."
         }},
        {"substituted weekday",
         %{
           "af-ZA" => "Besprekings sluit Dinsdag, 30 November 2026.",
           "en-ZA" => "Bookings close Tuesday, 30 November 2026."
         }},
        {"dashed percentage range",
         %{"af-ZA" => "Die afslag is 25–30%.", "en-ZA" => "The discount is 25–30%."}},
        {"written percentage range",
         %{"af-ZA" => "Die afslag is 25 tot 30%.", "en-ZA" => "The discount is 25 to 30%."}},
        {"denominator and percentage unit",
         %{
           "af-ZA" => "Die afslag is een derde van ’n persent.",
           "en-ZA" => "The discount is one third of a percent."
         }},
        {"between range",
         %{
           "af-ZA" => "Die afslag is tussen 25 en 30%.",
           "en-ZA" => "The discount is between 25 and 30%."
         }},
        {"mixed fraction",
         %{
           "af-ZA" => "Die afslag is 1 en ’n kwart persent.",
           "en-ZA" => "The discount is 1 and a half percent."
         }},
        {"parenthesized weekday and date",
         %{
           "af-ZA" => "Besprekings sluit Dinsdag (30 November 2026).",
           "en-ZA" => "Bookings close Tuesday (30 November 2026)."
         }},
        {"weekday interval",
         %{
           "af-ZA" => "Die kantoor is oop van Maandag tot Woensdag.",
           "en-ZA" => "The office is open Monday to Wednesday."
         }},
        {"email overlapping a cited date",
         %{
           "af-ZA" => "Kontak ons op Nov 25@example.test.",
           "en-ZA" => "Contact us at Nov 25@example.test."
         }},
        {"range with a hyphen attached to the second endpoint",
         %{"af-ZA" => "Die afslag is 25 -30%.", "en-ZA" => "The discount is 25 -30%."}},
        {"range of mixed date formats",
         %{
           "af-ZA" => "Die uitstalling duur 30 November 2026 tot 2026-12-05.",
           "en-ZA" => "The exhibition runs 30 November 2026 to 2026-12-05."
         }},
        {"range prefix before joined number words",
         %{
           "af-ZA" => "Die afslag is tussen vyf en tien persent.",
           "en-ZA" => "The discount is between five and ten percent."
         }},
        {"URL path suffix",
         %{
           "af-ZA" => "Sien https://faq.example.test/synthetic(terms)",
           "en-ZA" => "See https://faq.example.test/synthetic(terms)"
         }},
        {"compact time qualifier",
         %{"af-ZA" => "Die kantoor open om 9nm.", "en-ZA" => "The office opens at 9pm."}},
        {"compact time range",
         %{
           "af-ZA" => "Die kantoor is oop van 9am tot 5pm.",
           "en-ZA" => "The office is open from 9am to 5pm."
         }},
        {"signed time qualifier",
         %{"af-ZA" => "Die aangepaste tyd is −9nm.", "en-ZA" => "The adjusted time is −9pm."}},
        {"parenthesized zone",
         %{
           "af-ZA" => "Die sessie begin 09:00 (SAST).",
           "en-ZA" => "The session starts 09:00 (SAST)."
         }},
        {"zone after a room number",
         %{"af-ZA" => "Kamer 731 09:00 (SAST).", "en-ZA" => "Room 731 09:00 (SAST)."}},
        {"room number before a zoned clock",
         %{"af-ZA" => "Kamer 991 09:00 (UTC).", "en-ZA" => "Room 991 09:00 (UTC)."}},
        {"clock with fractional seconds borrowed from a reference number",
         %{
           "af-ZA" => "Die sein begin om 09:00:00,456.",
           "en-ZA" => "The signal starts at 09:00:00.456."
         }},
        {"zone with an attached offset",
         %{
           "af-ZA" => "Die sessie begin 09:00 UTC+02:00.",
           "en-ZA" => "The session starts 09:00 UTC+02:00."
         }},
        {"additional timezone qualifier",
         %{
           "af-ZA" => "Die sessie begin 09:00 UTC (SAST).",
           "en-ZA" => "The session starts 09:00 UTC (SAST)."
         }},
        {"ISO date and clock zone",
         %{
           "af-ZA" => "Die afspraak is 2026-12-15T09:00SAST.",
           "en-ZA" => "The appointment is 2026-12-15T09:00SAST."
         }}
      ] do
    @opts opts
    @reply if is_map(amount), do: Map.fetch!(amount, locale), else: "#{price_prefix} #{amount}."

    test "grounded #{locale} completion rejects an unsupported #{label}" do
      ctx = prepare(:grounded, @opts)

      with_ranked(ctx, fn target ->
        decision = proposal(target, "answer_grounded", @reply)

        assert {:ok, _} =
                 RunProcessing.complete_evidence_fixture(ctx.claim, decision, [target.citation_id])

        assert %{state: :failed, typed_decision: nil} = run(ctx)

        if @opts[:shadow] do
          assert %{rows: [[id, "handoff_status"]]} =
                   SupportDBCase.delivery_rows(ctx.support, "id::text, purpose")

          assert :ok = Deliver.perform(job(id))
        else
          assert %{rows: []} = SupportDBCase.delivery_rows(ctx.support, "id")
        end

        assert SupportDBCase.writes(ctx.support) == []
      end)
    end
  end

  for {label, reply} <- [
        {"currency suffix", "Late bookings cost 40 rand."},
        {"spaced minus sign", "The adjustment is − 55 rand."},
        {"cents suffix", "The processing fee is 75c."},
        {"written percentage unit", "The early booking discount is 15 percent."},
        {"written price", "The printed programme costs sixty rand."},
        {"hyphenated percentage", "Late bookings have a 5-percent fee."},
        {"month-name date", "The meeting is 15 December 2026."},
        {"fractional percentage", "The later discount is one quarter of a percent."},
        {"weekday and date", "Bookings close Monday, 30 November 2026."},
        {"percentage range", "Group discounts range from 10–20%."},
        {"written denominator", "The adjustment is two thirds of a percent."},
        {"between range", "The group discount is between 5 and 10%."},
        {"mixed fraction", "The handling fee is 2 and a half percent."},
        {"parenthesized weekday and date", "The meeting is Thursday (3 December 2026)."},
        {"weekday interval", "The exhibition runs Friday to Sunday."},
        {"range with an attached hyphen", "Group discounts vary from 10 -20%."},
        {"range of mixed date formats", "The sale runs 15 December 2026 to 2026-12-20."},
        {"range with written endpoints", "The saving is between six and seven percent."},
        {"approved URL", "See https://faq.example.test/synthetic"},
        {"compact time", "The office opens at 9am."},
        {"compact time range", "The reception is open from 7am to 4pm."},
        {"parenthesized URL", "See (https://faq.example.test/synthetic)."},
        {"signed clock", "The adjusted time is −9am."},
        {"parenthesized zone", "The session starts 09:00 (UTC)."},
        {"enclosed zone after a room number", "Room 731 09:00 (UTC)."},
        {"clock with fractional seconds", "The signal starts at 09:00:00.123."},
        {"zone and its offset", "The broadcast starts 07:00 GMT+01:00."},
        {"ISO date and clock", "The appointment is 2026-12-15T09:00Z."}
      ] do
    @reply reply

    test "grounded English shadow completion accepts a cited #{label} verbatim" do
      ctx = prepare(:grounded, shadow: :en)

      with_ranked(ctx, fn target ->
        assert {:ok, %SupportRun{decision: :no_send} = completed} =
                 RunProcessing.complete_evidence_fixture(
                   ctx.claim,
                   proposal(target, "answer_grounded", @reply),
                   [target.citation_id]
                 )

        assert completed.typed_decision.reply_text == @reply
        assert %{rows: []} = SupportDBCase.delivery_rows(ctx.support, "id")
        assert SupportDBCase.writes(ctx.support) == []
      end)
    end
  end

  test "renderer checks a number outside a cited address separately" do
    approved = "The reference is 731 2026@example.test."

    decision = %SupportDecision{
      schema_version: 1,
      decision: "answer_grounded",
      locale: "en-ZA",
      reason_code: "supported",
      evidence_revision_ids: ["synthetic"],
      reply_text: approved
    }

    evidence = [
      %{
        revision_id: "synthetic",
        locale: "en-ZA",
        mode: :grounded,
        title: "Reference",
        answer: approved,
        steps: [],
        links: []
      }
    ]

    assert {:ok, ^approved} = EvidenceReply.render(decision, evidence)

    for reply <- ["The reference is 991 2026@example.test.", "The reference is 2026."] do
      assert {:error, :stale_evidence} =
               EvidenceReply.render(%{decision | reply_text: reply}, evidence)
    end
  end

  test "a selected revision cannot be replaced by a decoy or an invented citation" do
    ctx = prepare(:revocation)

    with_ranked(ctx, fn target ->
      assert {:ok, %{state: :failed}} =
               RunProcessing.complete_evidence_fixture(ctx.claim, proposal(target), [
                 Ash.UUIDv7.generate()
               ])

      assert %{rows: []} = SupportDBCase.delivery_rows(ctx.support, "id")
      assert SupportDBCase.writes(ctx.support) == []
    end)
  end

  test "a stale completion claim cannot persist an evidence decision" do
    ctx = prepare(:revocation)

    with_ranked(ctx, fn target ->
      {claimed, session, receipts, context} = ctx.claim

      stale =
        {%{claimed | claim_generation: claimed.claim_generation + 1}, session, receipts, context}

      assert {:ok, :stale_claim} =
               RunProcessing.complete_evidence_fixture(stale, proposal(target), [
                 target.citation_id
               ])

      assert %{state: :running, typed_decision: nil} = run(ctx)
      assert %{rows: []} = SupportDBCase.delivery_rows(ctx.support, "id")
    end)
  end

  test "edits after the dispatch marker deny the captured reply" do
    ctx = prepare(:revocation)

    with_ranked(ctx, fn target ->
      assert {:ok, delivery} = complete(ctx, target)

      assert :ok =
               dispatch_at(ctx, :before_dispatch, delivery.id, fn ->
                 id = ctx.support.event.message_id

                 Agent.update(
                   ctx.support.fake,
                   &Map.put(&1, :decision_messages, %{id => %{text: "Changed"}})
                 )
               end)

      assert %{rows: [["cancelled", "dispatch_denied"]]} =
               SupportDBCase.delivery_rows(ctx.support, "state, reason_code")

      assert SupportDBCase.writes(ctx.support) == []
    end)
  end

  test "a human assignment observed after the dispatch marker denies the reply" do
    ctx = prepare(:revocation)

    with_ranked(ctx, fn target ->
      assert {:ok, delivery} = complete(ctx, target)

      assert :ok =
               dispatch_at(ctx, :before_dispatch, delivery.id, fn ->
                 Agent.update(ctx.support.fake, fn state ->
                   %{state | observation: %{state.observation | assignee: :human}}
                 end)
               end)

      assert %{rows: [["cancelled", "dispatch_denied"]]} =
               SupportDBCase.delivery_rows(ctx.support, "state, reason_code")

      assert SupportDBCase.writes(ctx.support) == []
    end)
  end

  test "a newer signed customer receipt after the dispatch marker denies the reply" do
    ctx = prepare(:revocation)

    with_ranked(ctx, fn target ->
      assert {:ok, delivery} = complete(ctx, target)

      assert :ok =
               dispatch_at(ctx, :before_dispatch, delivery.id, fn ->
                 assert SupportDBCase.signed_request(ctx.support, fn payload ->
                          Map.put(payload, "id", ctx.support.event.message_id + 1)
                        end).status == 204
               end)

      assert %{rows: [["cancelled", "dispatch_denied"]]} =
               SupportDBCase.delivery_rows(ctx.support, "state, reason_code")

      assert SupportDBCase.writes(ctx.support) == []
    end)
  end

  for change <- [:revocation, :collection_disable, :index_epoch] do
    @wire_change change

    @tag :final_wire
    test "#{change} committed at before_wire suppresses the evidenced reply and replay" do
      ctx = prepare(:revocation)

      with_ranked(ctx, fn target ->
        assert {:ok, delivery} = complete(ctx, target)

        assert :ok =
                 dispatch_at(ctx, :before_wire, delivery.id, fn ->
                   invalidate(ctx, @wire_change)
                 end)

        assert_wire_denied(ctx, delivery)
      end)
    end
  end

  @tag :final_wire
  test "a newer signed receipt at before_wire suppresses stale text and stays pending" do
    ctx = prepare(:revocation)

    with_ranked(ctx, fn target ->
      assert {:ok, delivery} = complete(ctx, target)
      support = ctx.support
      message = support.event.message_id + 1

      assert :ok =
               dispatch_at(ctx, :before_wire, delivery.id, fn ->
                 SupportDBCase.append_public_input(support, message)

                 assert {:ok, _} =
                          SupportDBCase.signed_receipt(%{
                            support
                            | event: %{support.event | message_id: message}
                          })
               end)

      assert_wire_denied(ctx, delivery)

      assert %{rows: [["dispatched", "pending", true]]} =
               SQL.query!(
                 Repo,
                 """
                 SELECT e.state, e.disposition, EXISTS (
                   SELECT 1 FROM oban_jobs j
                   WHERE j.worker = 'VoelgoedAi.Support.Workers.ProcessEvent'
                     AND j.args->>'event_id' = e.id::text
                 )
                 FROM inbound_events e WHERE e.message_id = $1
                 """,
                 [message]
               )
    end)
  end

  @tag :final_wire
  @tag :processed_input_wire
  test "a signed receipt processed into triage at before_wire fences the authorized reply" do
    ctx = prepare(:revocation)

    with_ranked(ctx, fn target ->
      assert {:ok, delivery} = complete(ctx, target)
      support = ctx.support
      message = support.event.message_id + 1
      session_id = SupportDBCase.session_id(support)

      assert :ok =
               dispatch_at(ctx, :before_wire, delivery.id, fn ->
                 SupportDBCase.append_public_input(support, message)

                 assert {:ok, %{id: id}} =
                          SupportDBCase.signed_receipt(%{
                            support
                            | event: %{support.event | message_id: message}
                          })

                 receipt_job = %Oban.Job{args: %{"event_id" => id}}
                 assert :ok = ProcessEvent.perform(receipt_job)

                 assert %{rows: [[^session_id, "dispatched", "triage", "awaiting_operator"]]} =
                          SQL.query!(
                            Repo,
                            """
                            SELECT session_id::text, state, disposition, reason_code
                            FROM inbound_events WHERE id = $1
                            """,
                            [uuid(id)]
                          )

                 assert :ok = ProcessEvent.perform(receipt_job)
               end)

      assert [] = SupportDBCase.writes(support)
      assert :ok = Deliver.perform(job(delivery.id))
      assert [] = SupportDBCase.writes(support)

      assert %{rows: [["unknown", "late_input", true, 1]]} =
               SupportDBCase.delivery_rows(
                 support,
                 "state, uncertainty_reason, recovery_deadline_at IS NOT NULL, attempt_count"
               )

      assert [["support_worker", "outbound_delivery", "delivery_unknown", "late_input"]] =
               SupportDBCase.audit_rows(:delivery_target_id, delivery.id)

      assert %{rows: [[1]]} =
               SQL.query!(
                 Repo,
                 """
                 SELECT count(*) FROM oban_jobs
                 WHERE worker = 'VoelgoedAi.Support.Workers.Reconcile'
                   AND args->>'delivery_id' = $1
                 """,
                 [delivery.id]
               )
    end)
  end

  @tag :final_wire
  test "unrelated conversation input and a decoy collection disable leave one valid write" do
    ctx = prepare(:revocation)

    with_ranked(ctx, fn target ->
      assert {:ok, delivery} = complete(ctx, target)

      assert :ok =
               dispatch_at(ctx, :before_wire, delivery.id, fn ->
                 disable_collection(ctx, ctx.other)
                 other = SupportDBCase.add_remote_conversation(ctx.support, 3)
                 assert {:ok, %{id: id}} = SupportDBCase.signed_receipt(other)
                 assert :ok = ProcessEvent.perform(%Oban.Job{args: %{"event_id" => id}})
               end)

      assert :ok = Deliver.perform(job(delivery.id))

      assert %{rows: [["sent", 1]]} =
               SupportDBCase.delivery_rows(ctx.support, "state, attempt_count")

      assert [{:reply, _, text, _}] = SupportDBCase.writes(ctx.support)
      assert text == target.answer
    end)
  end

  for read <- [:conversation_result, :history_result],
      phase <- [:pending, :after_claim, :before_wire, :unknown] do
    expected_state =
      case phase do
        :unknown -> ["unknown", nil, "ambiguous_write"]
        :before_wire -> ["unknown", nil, "late_input"]
        _ -> ["cancelled", "late_input", nil]
      end

    expected_jobs = if phase in [:before_wire, :unknown], do: 1, else: 0

    @tag :inbound_read_failure
    test "#{read} failure fences a public reply at #{phase} when the newer input is triaged" do
      ctx = prepare(:revocation)

      with_ranked(ctx, fn target ->
        assert {:ok, delivery} = complete(ctx, target)
        phase = unquote(phase)
        support = ctx.support

        prepare_read_failure_phase(support, phase, delivery.id)
        prior_writes = SupportDBCase.writes(support)

        assert :ok =
                 dispatch_at(ctx, phase, delivery.id, fn ->
                   receipt = newer_receipt_job(support)

                   assert :ok =
                            with_inbound_read_failure(support, unquote(read), fn ->
                              ProcessEvent.perform(receipt)
                            end)

                   assert receipt_disposition(receipt) == [["triage", "unavailable"]]
                   assert :ok = ProcessEvent.perform(receipt)
                   :ok
                 end)

        assert SupportDBCase.writes(support) == prior_writes
        assert :ok = Deliver.perform(job(delivery.id))
        assert SupportDBCase.writes(support) == prior_writes

        assert %{rows: [state]} =
                 SupportDBCase.delivery_rows(support, "state, reason_code, uncertainty_reason")

        assert state == unquote(expected_state)
        assert reconciliation_jobs(delivery.id) == unquote(expected_jobs)
      end)
    end
  end

  @tag :inbound_read_failure
  test "failed fencing rolls back the read-failure triage and allows one safe retry" do
    ctx = prepare(:revocation)

    with_ranked(ctx, fn target ->
      assert {:ok, delivery} = complete(ctx, target)
      support = ctx.support

      assert :ok =
               dispatch_at(ctx, :before_wire, delivery.id, fn ->
                 receipt = newer_receipt_job(support)

                 with_inbound_read_failure(support, :history_result, fn ->
                   Process.put({SystemAudit, :reject_audit}, :delivery_unknown)

                   try do
                     assert {:error, _} = ProcessEvent.perform(receipt)
                   after
                     Process.delete({SystemAudit, :reject_audit})
                   end

                   assert [["pending", nil]] = receipt_disposition(receipt)
                   assert %{rows: [["sending"]]} = SupportDBCase.delivery_rows(support, "state")
                   assert reconciliation_jobs(delivery.id) == 0
                   assert [] = SupportDBCase.audit_rows(:delivery_target_id, delivery.id)

                   assert :ok = ProcessEvent.perform(receipt)
                   assert [["triage", "unavailable"]] = receipt_disposition(receipt)
                   assert :ok = ProcessEvent.perform(receipt)
                 end)
               end)

      assert %{rows: [["unknown"]]} = SupportDBCase.delivery_rows(support, "state")
      assert reconciliation_jobs(delivery.id) == 1

      assert [["support_worker", "outbound_delivery", "delivery_unknown", "late_input"]] =
               SupportDBCase.audit_rows(:delivery_target_id, delivery.id)

      assert [] = SupportDBCase.writes(support)
    end)
  end

  @tag :inbound_read_failure
  test "read-failure triage in an unrelated conversation preserves a valid reply" do
    ctx = prepare(:revocation)

    with_ranked(ctx, fn target ->
      assert {:ok, delivery} = complete(ctx, target)

      assert :ok =
               dispatch_at(ctx, :before_wire, delivery.id, fn ->
                 other = SupportDBCase.add_remote_conversation(ctx.support, 3)
                 assert {:ok, %{id: id}} = SupportDBCase.signed_receipt(other)
                 receipt = %Oban.Job{args: %{"event_id" => id}}

                 assert :ok =
                          with_inbound_read_failure(other, :conversation_result, fn ->
                            ProcessEvent.perform(receipt)
                          end)

                 assert [["triage", "unavailable"]] = receipt_disposition(receipt)
               end)

      assert :ok = Deliver.perform(job(delivery.id))
      assert [{:reply, _, text, _}] = SupportDBCase.writes(ctx.support)
      assert text == target.answer
    end)
  end

  defp prepare_read_failure_phase(support, :unknown, id) do
    SupportDBCase.write_mode(support, :timeout)
    assert :ok = Deliver.perform(job(id))
  end

  defp prepare_read_failure_phase(_, _, _), do: :ok

  for {phase, expected_state, jobs} <- [
        {:pending, ["cancelled", "late_input", nil], 0},
        {:after_claim, ["cancelled", "late_input", nil], 0},
        {:before_wire, ["unknown", nil, "late_input"], 1}
      ] do
    @tag :input_disposition_fence
    test "missing history fences the prior reply at #{phase}" do
      ctx = prepare(:revocation)

      with_ranked(ctx, fn target ->
        assert {:ok, delivery} = complete(ctx, target)
        support = ctx.support

        assert :ok =
                 dispatch_at(ctx, unquote(phase), delivery.id, fn ->
                   receipt = newer_receipt_job(support, :missing)
                   assert :ok = ProcessEvent.perform(receipt)
                   assert [["triage", "history_changed"]] = receipt_disposition(receipt)
                   assert :ok = ProcessEvent.perform(receipt)
                 end)

        assert [] = SupportDBCase.writes(support)

        assert [unquote(expected_state)] ==
                 SupportDBCase.delivery_rows(support, "state, reason_code, uncertainty_reason").rows

        assert :ok = Deliver.perform(job(delivery.id))
        assert [] = SupportDBCase.writes(support)
        assert reconciliation_jobs(delivery.id) == unquote(jobs)
      end)
    end
  end

  for reason <- [:history_changed, :unavailable, :admission_limited, :disabled] do
    @tag :input_disposition_fence
    test "#{reason} triage fences an already claimed run before it can prepare a reply" do
      ctx = prepare(:revocation)

      with_ranked(ctx, fn target ->
        assert %{state: :running} = run(ctx)
        receipt = triage_claimed_input(ctx.support, unquote(reason))
        assert [["triage", unquote(Atom.to_string(reason))]] = receipt_disposition(receipt)

        assert {:ok, _} = complete(ctx, target)
        assert %{state: :cancelled, reason_code: :late_input, typed_decision: nil} = run(ctx)
        assert %{rows: []} = SupportDBCase.delivery_rows(ctx.support, "id")
        assert :ok = ProcessEvent.perform(receipt)
        assert [] = SupportDBCase.writes(ctx.support)
      end)
    end
  end

  @tag :input_disposition_fence
  test "oversize input quarantined at ingress still fences an authorized reply" do
    ctx = prepare(:revocation)

    with_ranked(ctx, fn target ->
      assert {:ok, delivery} = complete(ctx, target)
      support = ctx.support

      assert :ok =
               dispatch_at(ctx, :before_wire, delivery.id, fn ->
                 event = %{support.event | message_id: support.event.message_id + 1}
                 incoming = %{support | event: event}
                 oversize = &Map.put(&1, "content", String.duplicate("a", 3_001))

                 assert SupportDBCase.signed_request(incoming, oversize).status == 204
                 assert SupportDBCase.signed_request(incoming, oversize).status == 204

                 assert %{rows: [["quarantined", "triage", "oversize"]]} =
                          SQL.query!(
                            Repo,
                            "SELECT state, disposition, reason_code FROM inbound_events WHERE message_id = $1",
                            [event.message_id]
                          )

                 :ok
               end)

      assert [] = SupportDBCase.writes(support)

      assert %{rows: [["unknown", "late_input"]]} =
               SupportDBCase.delivery_rows(support, "state, uncertainty_reason")

      assert reconciliation_jobs(delivery.id) == 1
    end)
  end

  @tag :input_disposition_fence
  test "backlog quarantine rolls back on fence failure and retries without enqueuing the receipt" do
    ctx = prepare(:revocation)

    with_ranked(ctx, fn target ->
      assert {:ok, delivery} = complete(ctx, target)
      support = ctx.support

      for offset <- 10..109 do
        assert {:ok, _} =
                 Ingress.accept(%{
                   support.event
                   | conversation_id: support.event.conversation_id + offset,
                     message_id: support.event.message_id + offset
                 })
      end

      assert :ok =
               dispatch_at(ctx, :before_wire, delivery.id, fn ->
                 message_id = support.event.message_id + 1
                 incoming = %{support | event: %{support.event | message_id: message_id}}
                 Process.put({SystemAudit, :reject_audit}, :delivery_unknown)

                 try do
                   assert SupportDBCase.signed_request(incoming, & &1).status == 500
                 after
                   Process.delete({SystemAudit, :reject_audit})
                 end

                 assert %{rows: [[0]]} =
                          SQL.query!(
                            Repo,
                            "SELECT count(*) FROM inbound_events WHERE message_id = $1",
                            [message_id]
                          )

                 assert %{rows: [["sending"]]} = SupportDBCase.delivery_rows(support, "state")
                 assert reconciliation_jobs(delivery.id) == 0
                 receipt = newer_receipt_job(support, :missing)
                 assert [["triage", "admission_limited"]] = receipt_disposition(receipt)

                 assert %{rows: [[0]]} =
                          SQL.query!(
                            Repo,
                            "SELECT count(*) FROM oban_jobs WHERE args->>'event_id' = $1",
                            [receipt.args["event_id"]]
                          )

                 :ok
               end)

      assert [] = SupportDBCase.writes(support)

      assert %{rows: [["unknown", "late_input"]]} =
               SupportDBCase.delivery_rows(support, "state, uncertainty_reason")

      assert reconciliation_jobs(delivery.id) == 1
    end)
  end

  @tag :input_disposition_fence
  test "another contact and ignored non-input do not suppress a qualified reply" do
    ctx = prepare(:revocation)

    with_ranked(ctx, fn target ->
      assert {:ok, delivery} = complete(ctx, target)
      support = ctx.support
      event = support.event

      assert :ok =
               dispatch_at(ctx, :before_wire, delivery.id, fn ->
                 other = %{support | event: %{event | contact_id: event.contact_id + 1}}
                 denied = newer_receipt_job(other, :missing)
                 assert :ok = ProcessEvent.perform(denied)
                 assert [["triage", "scope_denied"]] = receipt_disposition(denied)

                 pending_other = %{
                   other
                   | event: %{other.event | message_id: event.message_id + 1}
                 }

                 pending = newer_receipt_job(pending_other, :missing)
                 assert [["pending", nil]] = receipt_disposition(pending)

                 private = %{support | event: %{event | message_id: event.message_id + 3}}

                 assert SupportDBCase.signed_request(private, &Map.put(&1, "private", true)).status ==
                          204

                 :ok
               end)

      assert :ok = Deliver.perform(job(delivery.id))
      assert [{:reply, _, text, _}] = SupportDBCase.writes(support)
      assert text == target.answer
    end)
  end

  defp triage_claimed_input(support, :history_changed) do
    receipt = newer_receipt_job(support, :missing)
    assert :ok = ProcessEvent.perform(receipt)
    receipt
  end

  defp triage_claimed_input(support, :unavailable) do
    receipt = newer_receipt_job(support, :missing)

    assert :ok =
             with_inbound_read_failure(support, :history_result, fn ->
               ProcessEvent.perform(receipt)
             end)

    receipt
  end

  defp triage_claimed_input(support, :admission_limited) do
    fixture = ChatwootAdapter.fixture()
    history = Agent.get(support.fake, & &1.history)
    Application.put_env(:voelgoed_ai, :support_fixture, %{fixture | inbox_limit: 1})

    try do
      receipt = newer_receipt_job(support)
      assert :ok = ProcessEvent.perform(receipt)
      receipt
    after
      Application.put_env(:voelgoed_ai, :support_fixture, fixture)
      Agent.update(support.fake, &%{&1 | history: history})
    end
  end

  defp triage_claimed_input(support, :disabled) do
    original = Application.get_env(:voelgoed_ai, :emergency_override, false)
    history = Agent.get(support.fake, & &1.history)
    Application.put_env(:voelgoed_ai, :emergency_override, true)

    try do
      receipt = newer_receipt_job(support)
      assert :ok = ProcessEvent.perform(receipt)
      receipt
    after
      Application.put_env(:voelgoed_ai, :emergency_override, original)
      Agent.update(support.fake, &%{&1 | history: history})
    end
  end

  defp newer_receipt_job(support, history \\ :present) do
    message_id = support.event.message_id + 1

    if history == :present, do: SupportDBCase.append_public_input(support, message_id)

    assert {:ok, %{id: id}} =
             SupportDBCase.signed_receipt(%{
               support
               | event: %{support.event | message_id: message_id}
             })

    %Oban.Job{args: %{"event_id" => id}}
  end

  defp receipt_disposition(%Oban.Job{args: %{"event_id" => id}}) do
    SQL.query!(Repo, "SELECT disposition, reason_code FROM inbound_events WHERE id = $1", [
      uuid(id)
    ]).rows
  end

  defp reconciliation_jobs(id) do
    assert %{rows: [[count]]} =
             SQL.query!(
               Repo,
               """
               SELECT count(*) FROM oban_jobs
               WHERE worker = 'VoelgoedAi.Support.Workers.Reconcile' AND args->>'delivery_id' = $1
               """,
               [id]
             )

    count
  end

  defp with_inbound_read_failure(support, read, operation) do
    Agent.update(support.fake, &Map.put(&1, read, {:error, :unavailable}))

    try do
      operation.()
    after
      Agent.update(support.fake, &Map.delete(&1, read))
    end
  end

  @tag :final_wire
  test "a circuit opening at before_wire denies the authorized reply" do
    ctx = prepare(:revocation)

    with_ranked(ctx, fn target ->
      assert {:ok, delivery} = complete(ctx, target)

      assert :ok =
               dispatch_at(ctx, :before_wire, delivery.id, fn ->
                 assert {:ok, :opened} =
                          Delivery.with_delivery(delivery.id, fn config, _, _, now ->
                            :ok =
                              BindingCircuit.record(config.binding, 0, now, {:error, :forbidden})

                            {:ok, :opened}
                          end)
               end)

      assert_wire_denied(ctx, delivery)
    end)
  end

  @tag :final_wire
  test "evidence storage unavailable at before_wire denies before adapter entry" do
    ctx = prepare(:revocation)

    with_ranked(ctx, fn target ->
      assert {:ok, delivery} = complete(ctx, target)

      try do
        assert :ok =
                 dispatch_at(ctx, :before_wire, delivery.id, fn ->
                   SQL.query!(
                     Repo,
                     "ALTER TABLE article_embeddings RENAME TO parked_article_embeddings"
                   )
                 end)

        assert_wire_denied(ctx, delivery)
      after
        SQL.query!(
          Repo,
          "ALTER TABLE IF EXISTS parked_article_embeddings RENAME TO article_embeddings"
        )
      end
    end)
  end

  defp assert_wire_denied(ctx, delivery) do
    assert [] = SupportDBCase.writes(ctx.support)

    assert %{rows: [["cancelled", "dispatch_denied", 1]]} =
             SupportDBCase.delivery_rows(ctx.support, "state, reason_code, attempt_count")

    assert :ok = Deliver.perform(job(delivery.id))
    assert [] = SupportDBCase.writes(ctx.support)
  end

  test "a replaced delivery claim cannot dispatch or cancel the current worker" do
    ctx = prepare(:revocation)

    with_ranked(ctx, fn target ->
      assert {:ok, delivery} = complete(ctx, target)

      assert :ok =
               dispatch_at(ctx, :before_dispatch, delivery.id, fn ->
                 # Simulate a changed fence without also making the state terminal.
                 SQL.query!(
                   Repo,
                   """
                   UPDATE outbound_deliveries SET claim_generation = claim_generation + 1 WHERE id = $1
                   """,
                   [uuid(delivery.id)]
                 )
               end)

      assert %{rows: [["sending", 2]]} =
               SupportDBCase.delivery_rows(ctx.support, "state, claim_generation")

      assert SupportDBCase.writes(ctx.support) == []
    end)
  end

  test "a control stop after the marker is checked again before the post" do
    ctx = prepare(:revocation)

    with_ranked(ctx, fn target ->
      assert {:ok, delivery} = complete(ctx, target)

      assert :ok =
               dispatch_at(ctx, :before_dispatch, delivery.id, fn ->
                 SupportDBCase.disable_automation(ctx.support)
               end)

      assert %{rows: [["cancelled", "dispatch_denied"]]} =
               SupportDBCase.delivery_rows(ctx.support, "state, reason_code")

      assert SupportDBCase.writes(ctx.support) == []
    end)
  end

  test "a storage failure after the dispatch marker preserves the claim without POST" do
    ctx = prepare(:revocation)

    with_ranked(ctx, fn target ->
      assert {:ok, delivery} = complete(ctx, target)

      try do
        assert {:error, :storage_failure} =
                 dispatch_at(ctx, :before_dispatch, delivery.id, fn ->
                   SQL.query!(
                     Repo,
                     "ALTER TABLE article_embeddings RENAME TO parked_article_embeddings"
                   )
                 end)

        assert %{rows: [["sending", true, 1]]} =
                 SupportDBCase.delivery_rows(
                   ctx.support,
                   "state, dispatch_authorized_at IS NOT NULL, claim_generation"
                 )

        assert :ok = Delivery.deliver(delivery.id)
        assert SupportDBCase.writes(ctx.support) == []
      after
        SQL.query!(
          Repo,
          "ALTER TABLE IF EXISTS parked_article_embeddings RENAME TO article_embeddings"
        )
      end
    end)
  end

  test "T04 rolls back both the decision and intent when delivery enqueue fails" do
    ctx = prepare(:revocation)

    with_ranked(ctx, fn target ->
      SQL.query!(Repo, """
      ALTER TABLE oban_jobs ADD CONSTRAINT reject_typed_reply_job
        CHECK (worker <> 'VoelgoedAi.Support.Workers.Deliver') NOT VALID
      """)

      try do
        result =
          try do
            complete(ctx, target)
          rescue
            Ecto.ConstraintError -> {:error, :constraint}
            Postgrex.Error -> {:error, :constraint}
          end

        assert {:error, _} = result

        assert %{state: :running, typed_decision: nil, evidence_refs: nil} = run(ctx)
        assert %{rows: []} = SupportDBCase.delivery_rows(ctx.support, "id")
        assert SupportDBCase.writes(ctx.support) == []
      after
        SQL.query!(Repo, "ALTER TABLE oban_jobs DROP CONSTRAINT reject_typed_reply_job")
      end

      assert {:ok, _} = complete(ctx, target)
    end)
  end

  test "completed evidence, fence and reply commitment are immutable and replay sends once" do
    ctx = prepare(:revocation)

    with_ranked(ctx, fn target ->
      assert {:ok, delivery} = complete(ctx, target)
      completed = run(ctx)

      for expression <- [
            "typed_decision = NULL",
            "evidence_refs = NULL",
            "context_digest = repeat('1', 64)",
            "claim_generation = claim_generation + 1",
            "watermark = watermark + 1"
          ] do
        assert {:error, %Postgrex.Error{postgres: %{code: :check_violation}}} =
                 SQL.query(Repo, "UPDATE support_runs SET #{expression} WHERE id = $1", [
                   uuid(completed.id)
                 ])
      end

      assert {:error, %Postgrex.Error{postgres: %{code: :check_violation}}} =
               SQL.query(
                 Repo,
                 "UPDATE outbound_deliveries SET payload_digest = repeat('1', 64) WHERE id = $1",
                 [uuid(delivery.id)]
               )

      assert {:ok, :stale_claim} = complete(ctx, target)
      assert :ok = Deliver.perform(job(delivery.id))
      assert :ok = Deliver.perform(job(delivery.id))
      assert [%{revision_id: id}] = run(ctx).evidence_refs
      assert id == ctx.target.id
      assert run(ctx) == completed
      assert [{:reply, _, text, _}] = SupportDBCase.writes(ctx.support)
      assert text == target.answer

      assert %{rows: [["sent", 1, 1]]} =
               SupportDBCase.delivery_rows(ctx.support, "state, claim_generation, attempt_count")
    end)
  end

  test "the version-one reply commitment binds exact UTF-8 bytes and deterministic term encoding" do
    revision = "00000000-0000-7000-8000-000000000002"

    assert {:ok, decision} =
             SupportDecision.cast(%{
               "schema_version" => 1,
               "decision" => "answer_exact",
               "locale" => "af-ZA",
               "reason_code" => "supported",
               "evidence_revision_ids" => [revision],
               "reply_text" => nil
             })

    refs = [%{revision_id: revision}]

    source = %{
      id: "00000000-0000-7000-8000-000000000001",
      claim_generation: 4,
      typed_decision: decision,
      evidence_refs: refs,
      context_digest: String.duplicate("b", 64)
    }

    text = "Goeiemôre!\n"
    digest = EvidenceReply.digest(source, text)
    assert digest == "564e614c3438ed0b5c27683667088f8b775308b9f1e029aec636a280eb72402b"
    refute EvidenceReply.digest(source, String.normalize(text, :nfd)) == digest
    refute EvidenceReply.digest(source, String.trim_trailing(text)) == digest
    refute EvidenceReply.digest(%{source | claim_generation: 5}, text) == digest
    refute EvidenceReply.digest(%{source | evidence_refs: []}, text) == digest

    refute EvidenceReply.digest(%{source | context_digest: String.duplicate("c", 64)}, text) ==
             digest
  end

  for {phase, reason, attempts} <- [
        {:after_commit, "stale_policy", 0},
        {:before_dispatch, "dispatch_denied", 1}
      ] do
    test "a version-one payload mismatch at #{phase} suppresses the fake T06 write" do
      ctx = prepare(:revocation)

      with_ranked(ctx, fn target ->
        assert {:ok, delivery} = complete(ctx, target)

        mutate_digest = fn ->
          # Simulate existing damaged data while keeping the trigger present
          # and validating normal writes before and after the corruption.
          assert {:ok, _} =
                   Repo.transact(fn ->
                     SQL.query!(Repo, """
                     ALTER TABLE outbound_deliveries
                     DISABLE TRIGGER outbound_deliveries_immutable_typed_intent
                     """)

                     SQL.query!(
                       Repo,
                       "UPDATE outbound_deliveries SET payload_digest = repeat('1', 64) WHERE id = $1",
                       [
                         uuid(delivery.id)
                       ]
                     )

                     SQL.query!(Repo, """
                     ALTER TABLE outbound_deliveries
                     ENABLE TRIGGER outbound_deliveries_immutable_typed_intent
                     """)

                     {:ok, :corrupted}
                   end)
        end

        assert :ok = dispatch_at(ctx, unquote(phase), delivery.id, mutate_digest)
        assert :ok = Deliver.perform(job(delivery.id))

        assert %{rows: [["cancelled", unquote(reason), unquote(attempts)]]} =
                 SupportDBCase.delivery_rows(ctx.support, "state, reason_code, attempt_count")

        assert [] = SupportDBCase.writes(ctx.support)
      end)
    end
  end

  defp exercise(phase, change, stale?) do
    ctx = prepare(change)

    with_ranked(ctx, fn target ->
      accounting = accounting(ctx)
      assert accounting == [[1, 1]]
      loss = fn -> if stale?, do: invalidate(ctx, change) end

      if phase == :after_rank, do: loss.()
      result = complete(ctx, target)

      case {phase, stale?} do
        {:after_rank, true} ->
          assert {:ok, _} = result
          assert %{typed_decision: nil, evidence_refs: nil} = run(ctx)
          assert %{rows: []} = SupportDBCase.delivery_rows(ctx.support, "id")

        _ ->
          assert {:ok, delivery} = result
          completed = run(ctx)
          assert %{state: :completed, lease_expires_at: nil, claim_generation: 1} = completed
          assert [%{revision_id: revision}] = completed.evidence_refs
          assert revision == ctx.target.id
          assert :ok = dispatch_at(ctx, phase, delivery.id, loss)
          assert run(ctx) == completed

          if stale? do
            assert %{rows: [[state, reason, attempts]]} =
                     SupportDBCase.delivery_rows(ctx.support, "state, reason_code, attempt_count")

            case {phase, change} do
              {:after_commit, _} ->
                assert {state, attempts} == {"cancelled", 0}

              {:before_dispatch, :human_takeover} ->
                assert {state, attempts} == {"unknown", 1}

              {:before_dispatch, _} ->
                assert {state, reason, attempts} == {"cancelled", "dispatch_denied", 1}
            end
          end

          assert :ok = Deliver.perform(job(delivery.id))
      end

      assert accounting(ctx) == accounting

      if stale? do
        assert SupportDBCase.writes(ctx.support) == []
      else
        assert [{:reply, _, reply, _}] = SupportDBCase.writes(ctx.support)
        assert reply == target.answer
      end
    end)
  end

  defp dispatch_at(ctx, :after_commit, id, change) do
    SupportDBCase.block_next_conversation(ctx.support, self())
    task = Task.async(fn -> Deliver.perform(job(id)) end)
    assert_receive {:chatwoot_read, worker}, 2_000
    change.()
    send(worker, :resume_chatwoot_read)
    Task.await(task)
  end

  defp dispatch_at(ctx, :before_dispatch, id, change) do
    parent = self()
    Agent.update(ctx.support.fake, &Map.put(&1, :authorization_barrier, parent))
    task = Task.async(fn -> Deliver.perform(job(id)) end)
    assert_receive {:delivery_authorized, worker}, 2_000
    change.()
    send(worker, :resume_delivery_authorization)
    Task.await(task)
  end

  defp dispatch_at(ctx, :after_claim, id, change) do
    SupportDBCase.block_after_claim(ctx.support, self())
    task = Task.async(fn -> Deliver.perform(job(id)) end)

    try do
      assert_receive {:delivery_claimed, worker}, 2_000

      assert %{rows: [["sending", nil]]} =
               SupportDBCase.delivery_rows(ctx.support, "state, dispatch_authorized_at")

      change.()
      send(worker, :resume_delivery_claim)
      Task.await(task)
    after
      Task.shutdown(task, :brutal_kill)
    end
  end

  defp dispatch_at(ctx, :before_wire, id, change) do
    parent = self()
    original = ChatwootAdapter.fixture()

    fixture =
      Map.put(original, :before_wire, fn ->
        send(parent, {:before_wire, self()})

        receive do
          :resume_before_wire -> :ok
        after
          4_000 -> :timeout
        end
      end)

    Application.put_env(:voelgoed_ai, :support_fixture, fixture)
    task = Task.async(fn -> Deliver.perform(job(id)) end)

    try do
      assert_receive {:before_wire, worker}, 2_000

      assert %{rows: [["sending", true, 1]]} =
               SupportDBCase.delivery_rows(
                 ctx.support,
                 "state, dispatch_authorized_at IS NOT NULL, attempt_count"
               )

      change.()
      send(worker, :resume_before_wire)
      Task.await(task)
    after
      Task.shutdown(task, :brutal_kill)
      Application.put_env(:voelgoed_ai, :support_fixture, original)
    end
  end

  defp dispatch_at(_, :after_rank, id, _), do: Delivery.deliver(id)
  defp dispatch_at(_, phase, _, change) when phase in [:pending, :unknown], do: change.()

  defp assert_newer_retained(nil), do: :ok

  defp assert_newer_retained(id) do
    assert {:ok, :present} =
             RunProcessing.with_run(id, fn _, session, row, _ ->
               assert session.generation == 2 and session.human_inhibit
               {:ok, row.retention_state}
             end)
  end

  defp reopen_with_older_unknown(_ctx, _run, :sent), do: nil

  defp reopen_with_older_unknown(%{support: support}, run, :unknown) do
    Agent.update(support.fake, &put_in(&1.observation.status, :resolved))

    assert SupportDBCase.signed_request(
             support,
             &Map.put(&1, "event", "conversation_status_changed")
           ).status == 204

    assert %{rows: [[observation]]} =
             SQL.query!(
               Repo,
               """
               SELECT id::text FROM inbound_events
               WHERE conversation_id = $1 AND message_id IS NULL AND disposition = 'pending'
               """,
               [support.event.conversation_id]
             )

    assert :ok = RunProcessing.process_event(observation)

    Agent.update(support.fake, &put_in(&1.observation.status, :pending))
    message = support.event.message_id + 2
    SupportDBCase.append_public_input(support, message)

    assert {:ok, receipt} =
             SupportDBCase.signed_receipt(%{
               support
               | event: %{support.event | message_id: message}
             })

    assert :ok = RunProcessing.process_event(receipt.id)

    # Current admission blocks new work, so seed a completed result from the
    # earlier schema to make the older-generation dependency observable.
    newer = Ash.UUIDv7.generate()

    assert %{num_rows: 1} =
             SQL.query!(
               Repo,
               """
               INSERT INTO support_runs
               SELECT (jsonb_populate_record(NULL::support_runs, to_jsonb(run) ||
                 jsonb_build_object('id', $2::uuid, 'turn_ref', $2::uuid, 'session_id', session.id,
                   'ownership_epoch', session.ownership_epoch))).*
               FROM support_runs run JOIN support_sessions session ON session.conversation_id = $3
               WHERE run.id = $1 AND session.generation = 2 AND session.human_inhibit
               """,
               [uuid(run.id), uuid(newer), support.event.conversation_id]
             )

    newer
  end

  defp prepare(change, opts \\ []) do
    knowledge = setup_knowledge(%{embedding_index: true})
    fixture(%{})
    collection = collection(knowledge)
    other = collection(knowledge, "-other")

    Application.put_env(:voelgoed_ai, :knowledge_fixture_scope, %{
      collection.id => %{editors: [knowledge.editor.id], reviewers: [knowledge.reviewer.id]},
      other.id => %{editors: [knowledge.editor.id], reviewers: [knowledge.reviewer.id]}
    })

    expires = DateTime.add(DateTime.utc_now(), 120)
    target = publish(knowledge, collection, change, expires)
    decoy = publish(knowledge, other, :decoy, expires)

    support =
      SupportDBCase.setup(
        staff: {knowledge, knowledge.admin, nil},
        shadow: opts[:shadow],
        evidence_fixture: true,
        before_publish: fn admin, revision ->
          for col <- [collection, other] do
            grant(admin, revision, col)
          end
        end
      )

    if change == :expiry do
      Agent.update(support.fake, &%{&1 | now: DateTime.add(expires, -4)})
    end

    {:ok, receipt} = SupportDBCase.signed_receipt(support)
    assert :ok = RunProcessing.process_event(receipt.id)
    session = SupportDBCase.session_id(support)

    assert [[id]] =
             SQL.query!(Repo, "SELECT id::text FROM support_runs WHERE session_id = $1", [
               uuid(session)
             ]).rows

    on_exit(fn -> cleanup_query_attempts(id) end)
    SupportDBCase.advance_clock(support, 2)
    assert {:ok, claim} = RunProcessing.claim_evidence_fixture(id)

    %{
      knowledge: knowledge,
      support: support,
      claim: claim,
      id: id,
      expires: expires,
      target: target,
      decoy: decoy,
      other: other,
      collection: collection,
      locale: if(opts[:shadow], do: "en-ZA", else: "af-ZA")
    }
  end

  defp grant(admin, revision, collection) do
    assert {:ok, _} =
             invoke(
               AssistantRevision,
               :grant_collection,
               %{id: revision.id, collection_id: collection.id},
               admin
             )
  end

  defp publish(knowledge, collection, kind, expires) do
    args = draft_args(knowledge, collection)
    args = if kind == :decoy, do: %{args | article_ref: args.article_ref <> "-DECOY"}, else: args

    assert {:ok, %{revision: revision}} =
             invoke(VoelgoedAi.Knowledge.Article, :create_draft, args, knowledge.editor)

    raw =
      case kind do
        :expiry ->
          Map.put(payload(), "expires_at", DateTime.to_iso8601(expires))

        :decoy ->
          Map.update!(payload(), "localized_content", fn locales ->
            Enum.map(locales, &Map.put(&1, "approved_answer", "Eligible decoy."))
          end)

        :grounded ->
          payload()
          |> Map.put("response_mode", "grounded")
          |> Map.update!("source_references", fn [ref] ->
            [Map.put(ref, "public_link", "https://faq.example.test/synthetic")]
          end)
          |> Map.update!("localized_content", fn locales ->
            Enum.map(locales, fn variant ->
              answer =
                case variant["locale"] do
                  "af-ZA" ->
                    "Kaartjieprys R25 per persoon. Daar is 25 plekke. Laat besprekings kos 40 rand. " <>
                      "Die aanpassing is − 55 rand. Die verwerkingsfooi is 75c. " <>
                      "Daar is een plek op die balkon. Die studentekorting is 30%. " <>
                      "Besprekings sluit Maandag, 30 November 2026. Die saal sluit 30 November 2026. " <>
                      "Die kantoor open Maandag. Die winkel open Dinsdag. Die toonbank sluit Woensdag. " <>
                      "Daar is 1 sitplek by die deur. Laat veranderinge kos ’n kwart persent. " <>
                      "Die voorbeeld sê Nov 25. Die ou aanpassing was -30%. " <>
                      "Die hersieningsdatum is 2026-12-05. Die toetswaardes is vyf en tien persent. " <>
                      "Die kantoor open om 9vm, oftewel 9am. Die toonbank sluit om 5pm. " <>
                      "Die aangepaste tyd is −9vm. Die sessie begin 09:00 (UTC). " <>
                      "Die regstreekse uitsending begin 09:00 UTC. Die tydsverskil is +02:00. " <>
                      "Die afspraak is 2026-12-15T09:00Z. Kamer 731 09:00 (UTC). " <>
                      "Die sein begin om 09:00:00,123. Die verwysing is 456."

                  "en-ZA" ->
                    "Tickets cost R25 per person. There are 25 places. Late bookings cost 40 rand. " <>
                      "The adjustment is − 55 rand. The processing fee is 75c. " <>
                      "The early booking discount is 15 percent. The printed programme costs sixty rand. " <>
                      "The hall is half full. Late bookings have a 5-percent fee. " <>
                      "Bookings close Monday, 30 November 2026. The meeting is 15 December 2026. " <>
                      "The later discount is one quarter of a percent. There is one place on the balcony. " <>
                      "The student discount is 30%. Group discounts range from 10–20%. " <>
                      "The adjustment is two thirds of a percent. Doors close 30 November 2026. " <>
                      "The office opens Monday. The shop opens Tuesday. The desk closes Wednesday. " <>
                      "There is 1 seat by the door. Late changes cost a half percent. " <>
                      "The group discount is between 5 and 10%. The handling fee is 2 and a half percent. " <>
                      "The meeting is Thursday (3 December 2026). The exhibition runs Friday to Sunday. " <>
                      "The example says Nov 25. The old adjustment was -30%. " <>
                      "The review date is 2026-12-05. The test values are five and ten percent. " <>
                      "Group discounts vary from 10 -20%. The sale runs 15 December 2026 to 2026-12-20. " <>
                      "The saving is between six and seven percent. The office opens at 9am. " <>
                      "The desk closes at 5pm. The reception is open from 7am to 4pm. " <>
                      "The adjusted time is −9am. The session starts 09:00 (UTC). " <>
                      "The livestream starts 09:00 UTC. The time offset is +02:00. " <>
                      "The broadcast starts 07:00 GMT+01:00. The appointment is 2026-12-15T09:00Z. " <>
                      "Room 731 09:00 (UTC). The signal starts at 09:00:00.123. The reference is 456."
                end

              Map.put(variant, "approved_answer", answer)
            end)
          end)

        _ ->
          payload()
      end

    assert {:ok, revision} =
             invoke(
               ArticleRevision,
               :edit_draft,
               Map.put(snapshot(revision), :content, raw),
               knowledge.editor
             )

    reviewed = review(knowledge, revision)

    assert {:ok, approved} =
             invoke(ArticleRevision, :approve, attest(snapshot(reviewed)), knowledge.reviewer)

    for id <- request_index(knowledge, approved), do: assert(:ok = Embedding.index(id))

    assert :ok =
             FinalizePublication.perform(%Oban.Job{
               args: %{"revision_id" => approved.id, "generation" => 1}
             })

    approved
  end

  defp with_ranked(ctx, callback) do
    parent = self()

    fixture(%{
      clock: fn -> Agent.get(ctx.support.fake, & &1.now) end,
      wire: fn request ->
        send(parent, :query_wire)
        EmbeddingTransport.fixture_wire(request)
      end
    })

    claim = %{
      run_id: ctx.id,
      claim_generation: 1,
      locale: ctx.locale,
      scope: %{},
      inbox:
        Map.take(ctx.support.event, [:installation_ref, :external_account_id, :external_inbox_id])
    }

    Retrieval.with_fixture(claim, fn search, _ ->
      assert {:ok, %{status: :evidence, evidence: items}} =
               Knowledge.search_published("FAQ", actor: search)

      assert_receive :query_wire
      assert MapSet.new(items, & &1.revision_id) == MapSet.new([ctx.target.id, ctx.decoy.id])
      callback.(Enum.find(items, &(&1.revision_id == ctx.target.id)))
      refute_received :query_wire
    end)
  end

  defp invalidate(ctx, :revocation) do
    assert {:ok, %{status: :revoked}} =
             invoke(
               ArticleRevision,
               :revoke,
               Map.put(snapshot(ctx.target), :reason, :obsolete),
               ctx.knowledge.reviewer
             )
  end

  defp invalidate(ctx, :collection_disable), do: disable_collection(ctx, ctx.collection)

  defp invalidate(ctx, :expiry),
    do: Agent.update(ctx.support.fake, &%{&1 | now: ctx.expires})

  defp invalidate(ctx, :grant) do
    admin = ctx.knowledge.admin
    revision = draft(admin, ctx.support.assistant)
    grant(admin, revision, ctx.other)
    grant(admin, revision, ctx.collection)

    assert {:ok, _} =
             invoke(
               AssistantRevision,
               :remove_collection,
               %{id: revision.id, collection_id: ctx.collection.id},
               admin
             )

    assert {:ok, _} =
             invoke(
               AssistantRevision,
               :publish,
               %{id: revision.id, expected_active_revision_id: ctx.support.revision.id},
               admin
             )
  end

  defp invalidate(ctx, :human_takeover) do
    assert SupportDBCase.signed_request(ctx.support, fn payload ->
             Map.merge(payload, %{
               "id" => ctx.support.event.message_id + 1,
               "message_type" => "outgoing",
               "sender" => %{"type" => "user", "id" => 82}
             })
           end).status == 204
  end

  defp invalidate(ctx, :index_epoch), do: change_index(ctx, "index_epoch = index_epoch + 1")

  defp invalidate(ctx, :profile),
    do: change_index(ctx, "active_index_profile_id = 'stale-profile'")

  defp disable_collection(ctx, collection) do
    assert {:ok, %{status: :disabled}} =
             invoke(KnowledgeCollection, :disable, %{id: collection.id}, ctx.knowledge.admin)
  end

  defp change_index(ctx, assignment) do
    # Reproduce the locked publication change without a second embedding call.
    assert {:ok, :changed} =
             Repo.transact(fn ->
               SQL.query!(Repo, "SELECT id FROM automation_controls FOR UPDATE")

               assert %{num_rows: 1} =
                        SQL.query!(
                          Repo,
                          "UPDATE article_revisions SET #{assignment} WHERE id = $1",
                          [uuid(ctx.target.id)]
                        )

               {:ok, :changed}
             end)
  end

  defp complete(ctx, target),
    do: RunProcessing.complete_evidence_fixture(ctx.claim, proposal(target), [target.citation_id])

  defp proposal(target, decision \\ "answer_exact", reply \\ nil) do
    %{
      "schema_version" => 1,
      "decision" => decision,
      "locale" => target.locale,
      "reason_code" => "supported",
      "evidence_revision_ids" => [target.revision_id],
      "reply_text" => reply
    }
  end

  defp run(ctx) do
    assert {:ok, row} = RunProcessing.with_run(ctx.id, fn _, _, row, _ -> {:ok, row} end)
    row
  end

  defp accounting(ctx) do
    SQL.query!(
      Repo,
      """
      SELECT count(DISTINCT i.id), count(l.id)
      FROM inference_runs i LEFT JOIN usage_ledger_entries l ON l.inference_run_id = i.id
      WHERE i.support_run_id = $1
      """,
      [uuid(ctx.id)]
    ).rows
  end

  defp job(id), do: %Oban.Job{args: %{"delivery_id" => id}}
  defp uuid(id), do: Ecto.UUID.dump!(id)
end
