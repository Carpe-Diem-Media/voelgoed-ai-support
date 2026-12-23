defmodule VoelgoedAiWeb.StaffHttpsTest do
  use ExUnit.Case, async: false

  alias VoelgoedAi.{Accounts, StaffEntraFixture, StaffFixtures, StaffKnowledgeFixture}
  alias VoelgoedAiWeb.Endpoint

  @moduletag :tmp_dir
  @host "staff.example.test"
  @http 4189
  @https 4190

  setup %{tmp_dir: dir} do
    on_exit(fn -> File.rm_rf!(dir) end)

    env = %{
      "DATABASE_URL" => "ecto://localhost/unused",
      "PHX_HOST" => @host,
      "PHX_SERVER" => "true",
      "SECRET_KEY_BASE" => Base.encode64(:crypto.strong_rand_bytes(64)),
      "PORT" => to_string(@http),
      "VGAS_CHATWOOT_STAGING_ENABLED" => nil,
      "VGAS_STAFF_AUTH_ENABLED" => nil,
      "VGAS_HTTPS_PORT" => nil,
      "VGAS_HTTPS_CERTFILE" => nil,
      "VGAS_HTTPS_KEYFILE" => nil
    }

    previous = Map.new(env, fn {key, _} -> {key, System.get_env(key)} end)
    on_exit(fn -> System.put_env(previous) end)
    System.put_env(env)

    %{
      tls: %{
        "VGAS_HTTPS_PORT" => to_string(@https),
        "VGAS_HTTPS_CERTFILE" => Path.join(dir, "cert.pem"),
        "VGAS_HTTPS_KEYFILE" => Path.join(dir, "key.pem")
      }
    }
  end

  defp runtime do
    Config.Reader.read!("config/runtime.exs", env: :prod)[:voelgoed_ai]
  end

  test "release defaults to HTTP and rejects incomplete or invalid TLS settings", %{tls: tls} do
    config = runtime()
    refute config[Endpoint][:https]
    refute config[:entra][:enabled]

    System.put_env(tls)
    assert_raise RuntimeError, "invalid VGAS HTTPS listener configuration", &runtime/0

    File.touch!(tls["VGAS_HTTPS_CERTFILE"])
    File.touch!(tls["VGAS_HTTPS_KEYFILE"])

    for key <- Map.keys(tls) do
      System.put_env(Map.put(tls, key, nil))
      assert_raise RuntimeError, "invalid VGAS HTTPS listener configuration", &runtime/0
    end

    for port <- ["0", "65536", "4190bad", to_string(@http)] do
      System.put_env(Map.put(tls, "VGAS_HTTPS_PORT", port))
      assert_raise RuntimeError, "invalid VGAS HTTPS listener configuration", &runtime/0
    end
  end

  test "release listeners enforce transport, cookie, socket origin and account status", %{
    tls: tls
  } do
    ca_key = X509.PrivateKey.new_ec(:secp256r1)
    ca = X509.Certificate.self_signed(ca_key, "/CN=Fixture CA", template: :root_ca)
    File.write!(tls["VGAS_HTTPS_CERTFILE"] <> ".ca", X509.Certificate.to_pem(ca))
    key = X509.PrivateKey.new_ec(:secp256r1)

    cert =
      X509.Certificate.new(X509.PublicKey.derive(key), "/CN=" <> @host, ca, ca_key,
        extensions: [subject_alt_name: X509.Certificate.Extension.subject_alt_name([@host])]
      )

    File.write!(tls["VGAS_HTTPS_CERTFILE"], X509.Certificate.to_pem(cert))
    File.write!(tls["VGAS_HTTPS_KEYFILE"], X509.PrivateKey.to_pem(key))
    File.chmod!(tls["VGAS_HTTPS_KEYFILE"], 0o600)
    System.put_env(tls)
    config = runtime()
    refute config[:entra][:enabled]
    assert config[Endpoint][:server]

    # Keep both release listeners local while exercising Phoenix's real adapter.
    listeners =
      for scheme <- [:http, :https] do
        {scheme, Keyword.put(config[Endpoint][scheme], :ip, {127, 0, 0, 1})}
      end

    for spec <- Bandit.PhoenixAdapter.child_specs(Endpoint, [otp_app: :voelgoed_ai] ++ listeners) do
      start_supervised!(spec)
    end

    fixture = StaffFixtures.setup()
    admin = StaffFixtures.bootstrap_admin(fixture.admin)
    assert {:ok, staff} = Accounts.provision(admin, fixture.invited, [:knowledge_editor])
    Req.Test.set_req_test_to_shared()
    on_exit(fn -> Req.Test.set_req_test_to_private() end)

    flow =
      StaffEntraFixture.start_sign_in(
        %{key: JOSE.JWK.generate_key({:rsa, 2048})},
        fixture.invited.subject
      )

    callback = "/staff/entra/callback?" <> URI.encode_query(flow.params)
    pending = "_vgas_staff=" <> flow.redirect.resp_cookies["_vgas_staff"].value
    spoofed = [{"x-forwarded-proto", "https"}, {"forwarded", "proto=https"}]

    assert get(:http, "/health").status == 200
    assert get(:http, callback, [{"cookie", pending} | spoofed]).status == 401
    response = get(:https, callback, [{"cookie", pending}])
    assert response.status == 204
    [set_cookie] = Req.Response.get_header(response, "set-cookie")

    [session | attributes] = String.split(set_cookie, "; ")
    flags = Enum.map(attributes, &String.downcase/1)
    for flag <- ["secure", "httponly", "samesite=lax", "path=/staff"], do: assert(flag in flags)

    assert get(:http, "/staff/session", [{"cookie", session} | spoofed]).status == 401
    assert get(:https, "/staff/session", [{"cookie", session}]).status == 200
    page = get(:https, "/staff/knowledge", [{"cookie", session}])
    assert page.status == 200

    [csrf] =
      page.body
      |> LazyHTML.from_document()
      |> LazyHTML.query("meta[name='csrf-token']")
      |> LazyHTML.attribute("content")

    [cookie] = Req.Response.get_header(page, "set-cookie")
    cookie = cookie |> String.split(";") |> hd() |> String.replace_prefix("_vgas_staff=", "")
    origin = StaffKnowledgeFixture.origin()
    assert StaffKnowledgeFixture.upgrade(:https, cookie, csrf, origin, [], @https) == 101

    assert StaffKnowledgeFixture.upgrade(
             :https,
             cookie,
             csrf,
             "https://wrong.example.test",
             [],
             @https
           ) == 403

    assert StaffKnowledgeFixture.upgrade(:http, cookie, csrf, origin, spoofed, @http) == 403

    assert {:ok, _} = Accounts.disable(admin, staff.id)
    assert get(:https, "/staff/session", [{"cookie", session}]).status == 401
    assert StaffKnowledgeFixture.upgrade(:https, cookie, csrf, origin, [], @https) == 403
  end

  defp get(scheme, path, headers \\ []) do
    port = if scheme == :https, do: @https, else: @http

    opts =
      if scheme == :https do
        [
          hostname: @host,
          transport_opts: [cacertfile: System.fetch_env!("VGAS_HTTPS_CERTFILE") <> ".ca"]
        ]
      else
        []
      end

    Req.get!("#{scheme}://127.0.0.1:#{port}#{path}",
      headers: [{"host", @host} | headers],
      connect_options: opts,
      retry: false,
      redirect: false
    )
  end
end
