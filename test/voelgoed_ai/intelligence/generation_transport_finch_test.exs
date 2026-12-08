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

      diagnostics = ShadowSmokeTransport.collect(ref)

      assert diagnostics.transport_result == {:http_response, 200}

      assert diagnostics.finch_options == %{
               receive_timeout: @timeout,
               pool_timeout: @timeout,
               protocols: [:http1],
               connect_timeout: @timeout,
               has_connect_options: false,
               redirect: false,
               retry: false,
               max_retries: 0
             }

      assert {:ok, {_request, %Req.Response{status: 200}}} = result

      assert_receive {:loopback_request, "POST /v1/responses HTTP/1.1"}, 1_000
      assert_receive {:loopback_complete, 1}, 1_000
      refute_received {:loopback_request, _}
    after
      :gen_tcp.close(listener)
      Task.shutdown(server, 1_000)
    end
  end

  test "diagnostic collector preserves a loopback HTTP rejection" do
    owner = self()
    ref = make_ref()
    body = "synthetic rejection body must not be diagnostic evidence"
    {endpoint, listener, server} = start_loopback(body, owner, 429)

    request =
      Req.new(
        url: "https://api.openai.com/v1/responses",
        method: :post,
        body: "synthetic loopback",
        receive_timeout: @timeout,
        redirect: false,
        retry: false,
        max_retries: 0
      )

    try do
      result =
        ShadowSmokeTransport.run(
          request,
          "synthetic-loopback-key",
          endpoint,
          owner,
          ref
        )

      diagnostics = ShadowSmokeTransport.collect(ref)

      assert diagnostics.transport_result == {:http_rejection, 429}
      assert_redacted_options(diagnostics.finch_options, false)
      assert {_request, %Req.Response{status: 429, body: ^body}} = result

      assert_receive {:loopback_request, "POST /v1/responses HTTP/1.1"}, 1_000
      assert_receive {:loopback_complete, 1}, 1_000
      refute_received {:loopback_request, _}
    after
      :gen_tcp.close(listener)
      Task.shutdown(server, 1_000)
    end
  end

  test "diagnostic collector preserves a redacted Req.Finch adapter exception" do
    owner = self()
    ref = make_ref()

    request =
      Req.new(
        url: "http://127.0.0.1:1/v1/responses",
        method: :post,
        body: "synthetic loopback",
        receive_timeout: @timeout,
        redirect: false,
        retry: false,
        max_retries: 0,
        connect_options: []
      )

    assert_raise ArgumentError, "cannot set both :finch and :connect_options", fn ->
      ShadowSmokeTransport.run(request, "synthetic-loopback-key", nil, owner, ref)
    end

    diagnostics = ShadowSmokeTransport.collect(ref)

    assert diagnostics.transport_result ==
             {:adapter_exception, ArgumentError, :incompatible_finch_options}

    assert_redacted_options(diagnostics.finch_options, true)
  end

  test "diagnostic collector marks terminal transport evidence as missing" do
    ref = make_ref()
    safe_options = %{protocols: [:http1], has_connect_options: false}
    send(self(), {ref, :finch_options, safe_options})

    assert ShadowSmokeTransport.collect(ref) == %{
             finch_options: safe_options,
             transport_result: :not_captured
           }
  end

  defp start_loopback(body, owner, status \\ 200) do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, :inet, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, {_address, port}} = :inet.sockname(listener)
    server = Task.async(fn -> accept_loopback(listener, body, owner, status, 0) end)
    {"http://127.0.0.1:#{port}/v1/responses", listener, server}
  end

  defp accept_loopback(listener, body, owner, status, count) do
    timeout = if count == 0, do: 2_000, else: 200

    case :gen_tcp.accept(listener, timeout) do
      {:ok, socket} ->
        with {:ok, request} <- read_request(socket) do
          request_line = request |> String.split("\r\n", parts: 2) |> hd()
          send(owner, {:loopback_request, request_line})

          reason = if status == 200, do: "OK", else: "Too Many Requests"

          response =
            [
              "HTTP/1.1 #{status} #{reason}\r\n",
              "content-type: application/json\r\n",
              "content-length: #{byte_size(body)}\r\n",
              "connection: close\r\n\r\n",
              body
            ]

          :ok = :gen_tcp.send(socket, response)
          :gen_tcp.close(socket)
          accept_loopback(listener, body, owner, status, count + 1)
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

  defp assert_redacted_options(options, has_connect_options?) do
    assert options == %{
             receive_timeout: options.receive_timeout,
             pool_timeout: options.pool_timeout,
             protocols: [:http1],
             connect_timeout: options.connect_timeout,
             has_connect_options: has_connect_options?,
             redirect: options.redirect,
             retry: options.retry,
             max_retries: options.max_retries
           }
  end
end
