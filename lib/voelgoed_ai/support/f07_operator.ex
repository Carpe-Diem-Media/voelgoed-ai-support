if Application.compile_env(:voelgoed_ai, :f07_operator) do
  defmodule VoelgoedAi.Support.F07Operator do
    @moduledoc """
    One private command per connection. The VM verifier proves a current
    Chatwoot grant for this challenge, never forwarding the personal token.
    """
    use Task, restart: :permanent
    alias VoelgoedAi.Accounts.StaffLifecycle
    alias VoelgoedAi.Governance.AutomationControl
    alias VoelgoedAi.Intelligence.{Assistant, AssistantRevision}
    alias VoelgoedAi.Repo
    alias VoelgoedAi.Support.{ChatwootAdapter, Configuration, InboxBinding}

    @socket "/run/vgas-f07/operator.sock"
    @key "/run/secrets/f07-operator"
    @inbox %{installation_ref: "vgas-f07", external_account_id: 2, external_inbox_id: 2}
    @version "vgas-f07-v1"
    @commands ~w(prepare status enable disable)

    def start_link(_) do
      Task.start_link(fn -> serve(@socket, @key) end)
    end

    defp serve(path, key_file) do
      true = scoped?()
      true = match?({:ok, <<_::256>>}, File.read(key_file))
      File.rm(path)

      {:ok, server} =
        :gen_tcp.listen(0, [
          :binary,
          ifaddr: {:local, path},
          active: false,
          packet: :line,
          packet_size: 128,
          backlog: 1
        ])

      :ok = File.chmod(path, 0o600)
      accept(server, key_file)
    end

    defp accept(server, key_file) do
      {:ok, socket} = :gen_tcp.accept(server)

      try do
        nonce = Base.encode16(:crypto.strong_rand_bytes(32), case: :lower)
        deadline = now() + 10_000

        with :ok <- :gen_tcp.send(socket, nonce <> "\n"),
             {:ok, line} <- :gen_tcp.recv(socket, 0, 8_000),
             {:ok, <<_::256>> = key} <- File.read(key_file) do
          result = authorize(key, nonce, line, deadline)
          :gen_tcp.send(socket, Atom.to_string(result) <> "\n")
        end
      after
        :gen_tcp.close(socket)
      end

      accept(server, key_file)
    end

    defp scoped? do
      match?(
        %{
          base_url: "https://chat.voelgoed.co.za",
          installation_ref: "vgas-f07",
          account_id: 2,
          inbox_id: 2,
          bot_id: 2,
          handoff_team_id: 1,
          credential_ref: "vgas-f07",
          template_version: @version,
          fixed_reply: "VGAS staging test received. No action is required.",
          batch_size: 1,
          inbox_message_limit: 1,
          global_message_limit: 1
        },
        ChatwootAdapter.staging_config()
      ) and
        Application.fetch_env!(:voelgoed_ai, :entra)[:enabled] == false
    end

    defp mac(key, nonce, command) do
      :crypto.mac(:hmac, :sha256, key, "vgas-f07:2:2:1:" <> nonce <> ":" <> command)
      |> Base.encode16(case: :lower)
    end

    defp now, do: System.monotonic_time(:millisecond)

    defp authorize(key, nonce, line, deadline) do
      with [command, <<digest::binary-size(64), "\n">>] when command in @commands <-
             :binary.split(line, " "),
           true <- Plug.Crypto.secure_compare(digest, mac(key, nonce, command)),
           true <- scoped?() and now() < deadline do
        proof = make_ref()
        Process.put(__MODULE__, {command, proof, deadline})

        try do
          case Repo.transact(fn -> execute(command, proof) end, timeout: 5_000) do
            {:ok, value} -> value
            _ -> :denied
          end
        after
          Process.delete(__MODULE__)
        end
      else
        _ -> :denied
      end
    end

    defp execute(command, proof) do
      with {:ok, staff} <- StaffLifecycle.f07_operator(command, proof),
           {:ok, control} <- Configuration.lock_control(),
           true <- verified?(command, proof),
           {:ok, result} <- dispatch(command, staff.id, control),
           true <- verified?(command, proof) do
        {:ok, result}
      else
        _ -> {:error, :denied}
      end
    end

    @doc false
    def verified?(command, proof) when is_reference(proof) do
      case Process.get(__MODULE__) do
        {^command, ^proof, deadline} -> now() < deadline
        _ -> false
      end
    end

    def verified?(_, _), do: false

    defp dispatch("status", _, control), do: {:ok, control.status}

    defp dispatch("disable", id, _) do
      with {:ok, %{status: :disabled}} <- invoke(id, AutomationControl, :disable_automation, %{}),
           do: {:ok, :disabled}
    end

    defp dispatch("enable", id, %{status: :disabled}) do
      with {:ok, %{binding: binding, assistant: %{slug: "vgas-f07"}}} <-
             Configuration.lock_inbox(@inbox),
           {:ok, %{mode: :staging, status: :enabled}} <-
             invoke(id, AutomationControl, :enable_automation, %{binding_id: binding.id}),
           do: {:ok, :enabled}
    end

    defp dispatch("prepare", id, %{status: :disabled}) do
      with {:ok, assistant} <-
             invoke(id, Assistant, :create, %{
               slug: "vgas-f07",
               display_name: "F07 rehearsal",
               audience: :public
             }),
           {:ok, draft} <-
             invoke(id, AssistantRevision, :create_draft, %{
               assistant_id: assistant.id,
               workflow_version: @version,
               template_version: @version,
               locale: :en,
               response_policy: :fixed_reply
             }),
           {:ok, _} <-
             invoke(id, AssistantRevision, :publish, %{
               id: draft.id,
               expected_active_revision_id: nil
             }),
           {:ok, _} <- invoke(id, Assistant, :activate, %{id: assistant.id}),
           {:ok, binding} <-
             invoke(id, InboxBinding, :create_draft, Map.put(@inbox, :assistant_id, assistant.id)),
           {:ok, _} <- invoke(id, InboxBinding, :enable, %{id: binding.id}),
           {:ok, _} <-
             invoke(id, InboxBinding, :change_mode, %{id: binding.id, operating_mode: :automatic}),
           do: {:ok, :prepared}
    end

    defp dispatch(_, _, _), do: {:error, :denied}

    # Authorize only the exact typed action invoked on this process.
    defp invoke(id, resource, action, args) do
      ref = make_ref()
      input = Ash.ActionInput.for_action(resource, action, args, actor: {:f07, ref})
      Process.put({__MODULE__, :action}, {ref, resource, action, input.arguments, id})
      Ash.run_action(input)
    after
      Process.delete({__MODULE__, :action})
    end

    @doc false
    def actor_id(ref, %{resource: resource, action: %{name: action}, arguments: args}) do
      with {^ref, ^resource, ^action, ^args, id} <- Process.get({__MODULE__, :action}),
           {command, proof, _} <- Process.get(__MODULE__),
           true <- verified?(command, proof) and Repo.in_transaction?() do
        id
      else
        _ -> nil
      end
    end

    if Mix.env() == :test do
      def test_server(path, key_file), do: serve(path, key_file)

      def test_command(command, mode \\ :valid) do
        key = :crypto.strong_rand_bytes(32)
        nonce = "challenge"
        signature = mac(key, if(mode == :invalid, do: "previous", else: nonce), command)

        authorize(
          key,
          nonce,
          command <> " " <> signature <> "\n",
          now() + if(mode == :expired, do: -1, else: 10_000)
        )
      end
    end
  end
end
