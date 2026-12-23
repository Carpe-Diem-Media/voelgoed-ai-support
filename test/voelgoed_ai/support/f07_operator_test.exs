defmodule VoelgoedAi.Support.F07OperatorTest do
  use ExUnit.Case, async: false

  alias VoelgoedAi.{Repo, SupportFixtures}
  alias VoelgoedAi.Governance.AutomationControl
  alias VoelgoedAi.Support.{ChatwootStaging, F07Operator}
  alias Ecto.Adapters.SQL

  setup do
    for {key, value} <- [
          entra: [enabled: false],
          emergency_override: false,
          chatwoot_adapter: {:staging, config()}
        ] do
      previous = Application.fetch_env!(:voelgoed_ai, key)
      Application.put_env(:voelgoed_ai, key, value)
      on_exit(fn -> Application.put_env(:voelgoed_ai, key, previous) end)
    end

    :ok
  end

  defp config do
    %ChatwootStaging.Config{
      base_url: "https://chat.voelgoed.co.za",
      installation_ref: "vgas-f07",
      account_id: 2,
      inbox_id: 2,
      bot_id: 2,
      handoff_team_id: 1,
      credential_ref: "vgas-f07",
      batch_size: 1,
      inbox_message_limit: 1,
      global_message_limit: 1,
      bot_token: "fixture",
      history_token: "test",
      signing_secret: String.duplicate("s", 32),
      fixed_reply: "VGAS staging test received. No action is required.",
      template_version: "vgas-f07-v1"
    }
  end

  test "only fresh verified commands can prepare and arm the isolated binding" do
    assert {:error, _} =
             SupportFixtures.invoke(AutomationControl, :disable_automation, %{}, %{operator: 1})

    assert :denied = F07Operator.test_command("prepare", :invalid)
    assert :denied = F07Operator.test_command("prepare", :expired)
    assert :denied = F07Operator.test_command("enable")
    assert [[0]] = rows("SELECT count(*) FROM staff_users")

    isolated(fn ->
      assert :prepared = F07Operator.test_command("prepare")
      assert :disabled = F07Operator.test_command("disable")
      assert :enabled = F07Operator.test_command("enable")
      assert :enabled = F07Operator.test_command("status")
      assert :disabled = F07Operator.test_command("disable")

      assert [[1]] =
               rows(
                 "SELECT count(*) FROM audit_events WHERE event='enable_automation' AND actor_staff_id IS NOT NULL"
               )
    end)
  end

  test "local revocation and the emergency override independently deny enable" do
    for reason <- [:disabled, :emergency] do
      isolated(fn ->
        assert :prepared = F07Operator.test_command("prepare")
        assert :disabled = F07Operator.test_command("disable")

        case reason do
          :disabled ->
            assert :ok = VoelgoedAi.Release.revoke_f07!()
            assert :ok = VoelgoedAi.Release.revoke_f07!()

            assert [["disabled", 1, "bootstrap", "staff-bootstrap"]] =
                     rows("""
                     SELECT s.status, s.session_generation, a.actor_kind, a.operator_ref
                     FROM staff_users s JOIN audit_events a ON a.target_id = s.id
                     WHERE s.identity_subject='1' AND a.event='disabled'
                     """)

          :emergency ->
            Application.put_env(:voelgoed_ai, :emergency_override, true)
        end

        assert :denied = F07Operator.test_command("enable")
      end)
    end
  end

  test "the infrastructure command cannot withdraw the only stop control while armed" do
    isolated(fn ->
      assert :prepared = F07Operator.test_command("prepare")
      assert :disabled = F07Operator.test_command("disable")
      assert :enabled = F07Operator.test_command("enable")
      assert {:error, :denied} = VoelgoedAi.Accounts.StaffLifecycle.revoke_f07()
    end)
  end

  test "the infrastructure command cannot revoke a different identity" do
    isolated(fn ->
      assert :prepared = F07Operator.test_command("prepare")

      SQL.query!(
        Repo,
        "UPDATE staff_users SET identity_subject='another' WHERE identity_subject='1'"
      )

      assert {:error, :denied} = VoelgoedAi.Accounts.StaffLifecycle.revoke_f07()
    end)
  end

  test "a real private socket binds the proof to one command and challenge" do
    dir = Path.join(System.tmp_dir!(), "vgas-" <> Ash.UUIDv7.generate())
    File.mkdir!(dir)
    File.chmod!(dir, 0o700)
    on_exit(fn -> File.rm_rf!(dir) end)
    key = :crypto.strong_rand_bytes(32)
    file = Path.join(dir, "key")
    path = Path.join(dir, "operator.sock")
    File.write!(file, key)
    start_supervised!({Task, fn -> F07Operator.test_server(path, file) end})

    assert Enum.any?(1..100, fn _ ->
             Process.sleep(5)
             File.exists?(path)
           end)

    # An authenticated status command before setup reaches the local grant
    # check. A replay must be rejected before touching PostgreSQL.
    {client, nonce} = connect(path)

    proof =
      :crypto.mac(:hmac, :sha256, key, "vgas-f07:2:2:1:" <> nonce <> ":status")
      |> Base.encode16(case: :lower)

    assert :ok = :gen_tcp.send(client, "status " <> proof <> "\n")
    assert {:ok, "denied\n"} = :gen_tcp.recv(client, 0, 3000)
    assert {:error, :closed} = :gen_tcp.recv(client, 0, 3000)
    {other, challenge} = connect(path)
    refute nonce == challenge
    assert :ok = :gen_tcp.send(other, "status " <> proof <> "\n")
    assert {:ok, "denied\n"} = :gen_tcp.recv(other, 0, 3000)
    :gen_tcp.close(other)
  end

  defp connect(path) do
    {:ok, socket} =
      :gen_tcp.connect({:local, path}, 0, [:binary, active: false, packet: :line], 2000)

    {:ok, <<challenge::binary-size(64), "\n">>} = :gen_tcp.recv(socket, 0, 2000)
    {socket, challenge}
  end

  test "unverified scope, wrong actor and failed audit cannot create an operator" do
    assert {:error, _} =
             SupportFixtures.invoke(
               AutomationControl,
               :disable_automation,
               %{},
               {:f07, make_ref()}
             )

    Application.put_env(:voelgoed_ai, :chatwoot_adapter, {:staging, %{config() | inbox_id: 3}})
    assert :denied = F07Operator.test_command("prepare")
    Application.put_env(:voelgoed_ai, :chatwoot_adapter, {:staging, config()})
    Process.put({VoelgoedAi.Support.Configuration, :reject_audit}, :publish)
    assert :denied = F07Operator.test_command("prepare")
    assert [[0]] = rows("SELECT count(*) FROM staff_users")
    assert [[0]] = rows("SELECT count(*) FROM assistants WHERE slug = 'vgas-f07'")
  end

  defp isolated(fun) do
    assert {:error, :rollback} =
             Repo.transaction(fn ->
               fun.()
               Repo.rollback(:rollback)
             end)
  end

  defp rows(query), do: SQL.query!(Repo, query).rows
end
