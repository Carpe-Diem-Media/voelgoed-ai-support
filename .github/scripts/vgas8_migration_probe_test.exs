defmodule VoelgoedAi.Support.ChatwootStagingMigrationProbe do
  # Rehearsal for 20261209095515 (VGAS-8 staging mode) against populated durable
  # records. Run only against the disposable TEST database; the gates below
  # refuse any other target.
  use ExUnit.Case, async: false
  alias Ecto.Adapters.SQL
  alias VoelgoedAi.{Repo, SupportDBCase, SupportFixtures}
  alias VoelgoedAi.Governance.AutomationControl
  alias VoelgoedAi.Support.{ChatwootStaging, Delivery}

  @version 20_261_209_095_515

  test "populated records survive the staging constraint round trip and an enabled staging row blocks downgrade" do
    assert System.get_env("VGAS_VGAS8_REHEARSE") == "1"
    assert System.get_env("VGAS_VERIFY_PGVECTOR") == "true"
    assert Repo.config()[:hostname] == "127.0.0.1"
    assert Repo.config()[:database] == "vgas_test"

    Code.require_file("priv/repo/migrations/20261209095515_vgas_8_chatwoot_staging.exs")
    migration = Module.concat(VoelgoedAi.Repo.Migrations, Vgas8ChatwootStaging)

    ctx = SupportDBCase.setup()
    id = SupportDBCase.prepare_reply(ctx)
    # An uncertain write leaves an UNKNOWN delivery and its audit row, so the
    # populated snapshot covers every durable family.
    SupportDBCase.write_mode(ctx, :timeout)
    assert :ok = Delivery.deliver(id)
    assert %{rows: [["unknown"]]} = SupportDBCase.delivery_rows(ctx, "state")
    previous = facts(ctx)
    # Every durable record family the migration can touch must be populated.
    families = ~w(controls sessions runs deliveries events audits)a
    assert [row] = previous
    assert [] = for({family, value} <- Enum.zip(families, row), is_nil(value), do: family)
    assert [["enabled", "fake"]] = automation_control()

    # The downgrade reaches the predecessor constraint, which accepts the
    # populated fake-mode control. Records must be unchanged after the round trip.
    assert :ok = Ecto.Migrator.down(Repo, @version, migration, log: false)
    assert facts(ctx) == previous
    assert :ok = Ecto.Migrator.up(Repo, @version, migration, log: false)
    assert facts(ctx) == previous
    assert [["enabled", "fake"]] = automation_control()

    # With staging armed, the predecessor constraint must refuse the downgrade
    # and leave both the migration and the enabled staging row in place.
    config = configure_staging(ctx.event)
    Application.put_env(:voelgoed_ai, :chatwoot_adapter, {:staging, config})
    SupportDBCase.disable_automation(ctx)

    assert {:ok, %{status: :enabled, mode: :staging}} =
             SupportFixtures.invoke(
               AutomationControl,
               :enable_automation,
               %{binding_id: ctx.binding_id},
               ctx.admin
             )

    assert [["enabled", "staging"]] = automation_control()

    assert_raise Postgrex.Error, ~r/automation_controls_status/, fn ->
      Ecto.Migrator.down(Repo, @version, migration, log: false)
    end

    assert @version in Ecto.Migrator.migrated_versions(Repo)
    assert [["enabled", "staging"]] = automation_control()
  end

  defp automation_control do
    SQL.query!(Repo, "SELECT status::text, mode::text FROM automation_controls WHERE singleton").rows
  end

  defp facts(ctx) do
    session = Ecto.UUID.dump!(SupportDBCase.session_id(ctx))

    SQL.query!(
      Repo,
      """
      SELECT
        (SELECT jsonb_agg(to_jsonb(c)) FROM automation_controls c),
        (SELECT jsonb_agg(to_jsonb(s)) FROM support_sessions s WHERE s.id = $1),
        (SELECT jsonb_agg(to_jsonb(r) ORDER BY r.id) FROM support_runs r WHERE r.session_id = $1),
        (SELECT jsonb_agg(to_jsonb(d) ORDER BY d.id) FROM outbound_deliveries d WHERE d.session_id = $1),
        (SELECT jsonb_agg(to_jsonb(e) ORDER BY e.id) FROM inbound_events e WHERE e.external_inbox_id = $2),
        (SELECT jsonb_agg(to_jsonb(a) ORDER BY a.id) FROM audit_events a
           WHERE a.session_target_id = $1
              OR a.run_target_id IN (SELECT id FROM support_runs WHERE session_id = $1)
              OR a.delivery_target_id IN (SELECT id FROM outbound_deliveries WHERE session_id = $1))
      """,
      [session, ctx.event.external_inbox_id]
    ).rows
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

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:voelgoed_ai, :chatwoot_adapter, value)
        :error -> Application.delete_env(:voelgoed_ai, :chatwoot_adapter)
      end
    end)

    %{config | request_options: [plug: {Req.Test, __MODULE__}]}
  end
end
