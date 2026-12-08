defmodule VoelgoedAi.Intelligence.GenerationTransportFinchTest do
  use ExUnit.Case, async: false

  alias VoelgoedAi.Intelligence.GenerationTransport
  alias VoelgoedAi.Support.ShadowSmokeTransport

  @timeout 1_000

  test "governed generation options reach a loopback HTTP/1 Finch server once" do
    owner = self()
    ref = make_ref()
    now = DateTime.utc_now()

    attempt = %{
      id: Ash.UUIDv7.generate(),
      dispatch_fence: Ash.UUIDv7.generate(),
      deadline_at: DateTime.add(now, 5, :second)
    }

    options =
      GenerationTransport.options(
        attempt,
        {owner, ref},
        fn request -> {request, Req.Response.new(status: 200, body: "unused")} end,
        %{},
        @timeout,
        fn -> {:ok, DateTime.add(now, 5, :second)} end
      )

    assert Keyword.get(options, :redirect) == false
    assert Keyword.get(options, :retry) == false
    assert Keyword.get(options, :max_retries) == 0

    {endpoint, listener, server} = start_loopback("{}", owner)

    request_options =
      [url: "https://api.openai.com/v1/responses", method: :post, body: "synthetic loopback"] ++
        Keyword.take(options, [
          :redirect,
          :retry,
          :max_retries,
          :receive_timeout,
          :finch,
          :connect_options
        ])

    request = Req.new(request_options)

    try do
      result =
        try do
          {:ok,
           ShadowSmokeTransport.run(
             request,
             "synthetic-loopback-key",
             endpoint,
             owner,
             ref
           )}
        rescue
          exception ->
            {:adapter_exception, exception.__struct__}
        end

      assert_receive {^ref, {:finch_options, safe_options}}, 1_000
      assert_receive {^ref, transport_result}, 1_000
      assert {:http_response, 200} = transport_result
      assert {:ok, {_request, %Req.Response{status: 200}}} = result

      assert_receive {:loopback_request, "POST /v1/responses HTTP/1.1"}, 1_000
      assert_receive {:loopback_complete, 1}, 1_000
      refute_received {:loopback_request, _}

      assert safe_options == %{
               receive_timeout: @timeout,
               pool_timeout: @timeout,
               protocols: [:http1],
               connect_timeout: @timeout,
               has_connect_options: false,
               redirect: false,
               retry: false,
               max_retries: 0
             }
    after
      :gen_tcp.close(listener)
      Task.shutdown(server, 1_000)
    end
  end

  defp start_loopback(body, owner) do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, :inet, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, {_address, port}} = :inet.sockname(listener)
    server = Task.async(fn -> accept_loopback(listener, body, owner, 0) end)
    {"http://127.0.0.1:#{port}/v1/responses", listener, server}
  end

  defp accept_loopback(listener, body, owner, count) do
    timeout = if count == 0, do: 2_000, else: 200

    case :gen_tcp.accept(listener, timeout) do
      {:ok, socket} ->
        with {:ok, request} <- read_request(socket) do
          request_line = request |> String.split("\r\n", parts: 2) |> hd()
          send(owner, {:loopback_request, request_line})

          response =
            [
              "HTTP/1.1 200 OK\r\n",
              "content-type: application/json\r\n",
              "content-length: #{byte_size(body)}\r\n",
              "connection: close\r\n\r\n",
              body
            ]

          :ok = :gen_tcp.send(socket, response)
          :gen_tcp.close(socket)
          accept_loopback(listener, body, owner, count + 1)
        else
          _ ->
            :gen_tcp.close(socket)
            send(owner, {:loopback_error, :invalid_request})
        end

      {:error, :timeout} ->
        send(owner, {:loopback_complete, count})

      {:error, _} ->
        send(owner, {:loopback_error, :listener_failure})
    end
  end

  defp read_request(socket, data \\ <<>>) do
    case :binary.match(data, "\r\n\r\n") do
      {header_end, 4} ->
        header = binary_part(data, 0, header_end)
        body_start = header_end + 4
        body_length = content_length(header)

        if byte_size(data) - body_start >= body_length do
          {:ok, data}
        else
          read_more(socket, data)
        end

      :nomatch ->
        read_more(socket, data)
    end
  end

  defp read_more(socket, data) do
    case :gen_tcp.recv(socket, 0, 1_000) do
      {:ok, chunk} -> read_request(socket, data <> chunk)
      error -> error
    end
  end

  defp content_length(header) do
    case Regex.run(~r/(?:\A|\r\n)content-length:\s*(\d+)/i, header) do
      [_, value] -> String.to_integer(value)
      nil -> 0
    end
  end
end
