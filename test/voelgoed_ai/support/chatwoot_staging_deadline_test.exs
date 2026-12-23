defmodule VoelgoedAi.Support.ChatwootStagingDeadlineTest do
  # Keep the real transport budgets independent of concurrent suite work.
  use ExUnit.Case, async: false

  alias VoelgoedAi.Support.ChatwootAdapter.Destination
  alias VoelgoedAi.Support.ChatwootStaging
  alias VoelgoedAi.Support.ChatwootStaging.Config

  @budget 200
  @destination %Destination{installation: "synthetic", account: 2, inbox: 2, conversation: 3}

  test "a split response cannot extend the read past its total budget" do
    owner = self()
    {listener, config} = loopback()

    server =
      start_peer(listener, config, fn socket ->
        {:ok, "GET " <> _} = :gen_tcp.recv(socket, 0, 1_000)
        :ok = :gen_tcp.send(socket, "HTTP/1.1 200 OK\r\nContent-Length: 8\r\n\r\n{")
        Process.sleep(150)
        :ok = :gen_tcp.send(socket, " ")
        # Each read has a 200 ms timeout in Finch. A second read would
        # otherwise extend the total beyond the caller's budget.
        send(owner, {:peer_after_split, :gen_tcp.recv(socket, 0, 125)})
        Process.sleep(100)
        :gen_tcp.close(socket)
      end)

    assert ChatwootStaging.conversation(config, @destination, @budget) == {:error, :deadline}
    assert_receive {:peer_after_split, {:error, :closed}}, 1_000
    Task.await(server)
  end

  test "TLS establishment uses the same budget before any HTTP bytes are sent" do
    warm_tls_client()
    {listener, config} = loopback()
    config = %{config | base_url: String.replace_prefix(config.base_url, "http:", "https:")}

    server =
      start_peer(listener, config, fn socket ->
        assert_client_hello(socket)

        # OTP may send a TLS cancellation alert before closing the socket.
        assert_tls_closed(socket)
        :gen_tcp.close(socket)
      end)

    assert ChatwootStaging.conversation(config, @destination, @budget) == {:error, :deadline}
    Task.await(server)
  end

  test "a stalled peer after POST leaves an uncertain write and closes the only connection" do
    {listener, config} = loopback()

    server =
      start_peer(listener, config, fn socket ->
        assert {:ok, "POST " <> request} = :gen_tcp.recv(socket, 0, 1_000)
        assert request =~ "/api/v1/accounts/2/conversations/3/messages"
        assert {:error, :closed} = :gen_tcp.recv(socket, 0, 1_000)
        :gen_tcp.close(socket)
        assert {:error, :timeout} = :gen_tcp.accept(listener, 250)
      end)

    assert ChatwootStaging.reply(config, @destination, config.fixed_reply, "operation", @budget) ==
             {:error, :uncertain}

    Task.await(server)
  end

  test "a POST that expires in the pool is never dispatched when the pool resumes" do
    {listener, config} = loopback()

    budget = 227
    pid = start_pool(config, budget)
    :ok = :sys.suspend(pid)

    try do
      assert ChatwootStaging.reply(config, @destination, config.fixed_reply, "operation", budget) ==
               {:error, :uncertain}
    after
      :ok = :sys.resume(pid)
    end

    assert {:error, :timeout} = :gen_tcp.accept(listener, 250)
  end

  defp start_peer(listener, config, serve) do
    start_pool(config, @budget)
    owner = self()

    peer =
      Task.async(fn ->
        send(owner, {:ready, self()})
        {:ok, socket} = :gen_tcp.accept(listener, 1_000)
        serve.(socket)
      end)

    pid = peer.pid
    assert_receive {:ready, ^pid}, 1_000
    peer
  end

  defp start_pool(config, budget) do
    # Use the registry Req 0.7.5 derives from the HTTP/1 connection options.
    pool_options = [protocols: [:http1], conn_opts: [transport_opts: [timeout: budget]]]
    finch = Req.Finch.pool_name(pool_options)
    start_supervised!({Finch, name: finch, pools: %{default: pool_options}})
    {pid, Finch.HTTP1.Pool} = Finch.Pool.Manager.get_pool(finch, Finch.Pool.new(config.base_url))
    pid
  end

  defp warm_tls_client do
    # Initialize Mint's trust store and OTP's TLS client before measuring the
    # deadline. TCP accept alone does not prove the ClientHello was sent.
    {listener, _config} = loopback()
    {:ok, {{127, 0, 0, 1}, port}} = :inet.sockname(listener)

    peer =
      Task.async(fn ->
        {:ok, socket} = :gen_tcp.accept(listener, 2_000)
        assert_client_hello(socket)
        :gen_tcp.close(socket)
      end)

    assert {:error, %Mint.TransportError{reason: :closed}} =
             Mint.HTTP.connect(:https, "127.0.0.1", port,
               protocols: [:http1],
               transport_opts: [timeout: 2_000]
             )

    Task.await(peer)
  end

  defp assert_client_hello(socket) do
    assert {:ok, <<22, 3, _minor, length::16>>} = :gen_tcp.recv(socket, 5, 2_000)
    assert {:ok, <<1, _::binary>>} = :gen_tcp.recv(socket, length, 2_000)
  end

  defp assert_tls_closed(socket) do
    case :gen_tcp.recv(socket, 5, 1_000) do
      {:ok, <<21, 3, _minor, length::16>>} ->
        assert {:ok, _} = :gen_tcp.recv(socket, length, 1_000)
        assert_tls_closed(socket)

      result ->
        assert result == {:error, :closed}
    end
  end

  defp loopback do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}, reuseaddr: true])

    on_exit(fn -> :gen_tcp.close(listener) end)
    {:ok, {{127, 0, 0, 1}, port}} = :inet.sockname(listener)

    config = %Config{
      base_url: "http://127.0.0.1:#{port}",
      installation_ref: "synthetic",
      account_id: 2,
      inbox_id: 2,
      bot_id: 2,
      credential_ref: "synthetic",
      handoff_team_id: 1,
      batch_size: 5,
      inbox_message_limit: 10,
      global_message_limit: 10,
      bot_token: "synthetic-bot",
      history_token: "synthetic-history",
      signing_secret: "synthetic-only-ignored-signing-key",
      fixed_reply: "Synthetic staging reply",
      template_version: "test"
    }

    {listener, config}
  end
end
