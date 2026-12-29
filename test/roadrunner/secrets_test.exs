defmodule Roadrunner.Plug.SecretsTest do
  # Changes the logger's primary filters and level.
  use ExUnit.Case, async: false

  alias Roadrunner.Plug.TestPlug

  @password "S3cr3tPassw0rd"

  # An option of a plug, which a sub-plug without a matching clause gets too.
  defmodule Picky do
    def init([{:fetch, _} | _] = opts), do: Keyword.fetch!(opts, :missing)
    def init([{:match, _} | _] = opts), do: :ok = Function.identity(opts)
    def init(map: map), do: map.missing
    def init([{:validate, _} | _] = opts), do: Keyword.validate!(opts, [:secret])
    def init(secret: secret), do: secret
    def call(%{method: "NONE"} = conn, _opts), do: conn
  end

  defmodule Router do
    use Plug.Router
    plug(:match)
    plug(:dispatch)
    get("/", do: Picky.call(conn, "S3cr3tPassw0rd"))
    get("/segment", do: send_resp(conn, 200, "x" <> Function.identity(conn)))
    get("/match", do: {:ok, _} = Function.identity({:error, [conn]}))
    get("/call", do: GenServer.call(:no_such_server, {:login, "S3cr3tPassw0rd", conn}))
  end

  defmodule Socket do
    def handle_in({"none", _}, state), do: {:ok, state}
    def handle_info(:segment, state), do: {:push, {:text, "x" <> state}, state}
    def terminate(_reason, state), do: "x" <> state
  end

  # A `:logger` handler of the test's own: `LogForwarder` sends the message
  # alone, and Elixir's primary filter drops a supervisor's reports.
  defmodule Events do
    def log(event, %{config: %{pid: pid}}), do: send(pid, {:event, event})
  end

  setup do
    primary = :logger.get_primary_config()
    :ok = :logger.set_primary_config(%{primary | level: :all, filters: []})
    :ok = :logger.add_handler(__MODULE__, Events, %{config: %{pid: self()}})
    {:ok, default} = :logger.get_handler_config(:default)
    :ok = :logger.remove_handler(:default)

    on_exit(fn ->
      :ok = :logger.remove_handler(__MODULE__)
      :ok = :logger.set_primary_config(primary)
      :ok = :logger.add_handler(:default, default.module, default)
    end)

    Process.flag(:trap_exit, true)
    chain = %{root: [], intermediates: [], peer: []}

    %{server_config: tls} =
      :public_key.pkix_test_data(%{server_chain: chain, client_chain: chain})

    {type, der} = tls[:key]
    pem = :public_key.pem_encode([{type, der, :not_encrypted}])
    {:ok, tls: tls, der: der, pem: pem}
  end

  # What the supervisor reports of a listener that runs, then crashes.
  test "a supervisor's reports", %{tls: tls, der: der} do
    opts = [plug: TestPlug, port: 0, scheme: :https, name: :secrets_ok]
    children = [{Roadrunner.Plug, opts ++ [tls: [password: ~c"#{@password}"] ++ tls]}]
    {:ok, sup} = Supervisor.start_link(children, strategy: :one_for_one)
    [{_id, pid, _type, _modules}] = Supervisor.which_children(sup)
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, _, _, :killed}
    # Answered after the supervisor has reported the exit and restarted.
    _ = Supervisor.which_children(sup)
    :ok = Supervisor.stop(sup)

    events = events()
    labels = for %{msg: {:report, %{label: label}}} <- events, do: label
    assert {:supervisor, :progress} in labels
    assert {:supervisor, :child_terminated} in labels
    refute_secret(events, [@password, der])
  end

  test "a listener that does not start", %{tls: tls, der: der} do
    {:ok, taken} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(taken)
    opts = [plug: TestPlug, ip: {127, 0, 0, 1}, port: port, scheme: :https]

    refused(opts ++ [tls: [password: ~c"#{@password}"] ++ tls], [@password, der])
  end

  test "a wrong name, plug or TLS list", %{tls: tls, der: der, pem: pem} do
    good = [port: 0, scheme: :https, tls: [password: ~c"#{@password}"] ++ tls]
    raw = [plug: TestPlug, port: 0, scheme: :https, cert: tls[:cert]]

    for wrong <- [
          [plug: TestPlug, name: "web"] ++ good,
          [plug: TestPlug, name: {:local, :web}] ++ good,
          [plug: {NoSuchPlug, secret: @password}, port: 0],
          [plug: {Picky, other: @password}, port: 0],
          [plug: {Picky, fetch: @password}, port: 0],
          [plug: {Picky, match: @password}, port: 0],
          [plug: {Picky, map: %{secret: @password}}, port: 0],
          [plug: {Picky, validate: @password}, port: 0],
          [plug: {"TestPlug", secret: @password}, port: 0],
          [plug: {[secret: @password], TestPlug}, port: 0],
          [plug: TestPlug, port: 0, scheme: :https, tls: %{password: @password}],
          [
            plug: TestPlug,
            port: 0,
            scheme: :https,
            tls: [],
            roadrunner: %{tls: %{password: @password}}
          ],
          [key: pem] ++ raw,
          [key: der] ++ raw,
          [plug: TestPlug, port: 0, scheme: :https, tls: [key: der, cert: tls[:cert]]]
        ] do
      refused(wrong, [@password, der | String.split(pem, "\n", trim: true)])
    end
  end

  test "a request that crashes in a router's sub-plug" do
    start_supervised!({Roadrunner.Plug, plug: Router, port: 0, name: :secrets_router})
    port = Roadrunner.Plug.port(:secrets_router)

    for path <- ["/", "/segment", "/match", "/call"] do
      {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
      head = "GET #{path} HTTP/1.1\r\nhost: x\r\ncookie: a=#{@password}\r\n\r\n"
      :ok = :gen_tcp.send(socket, head)
      assert {:ok, "HTTP/1.1 500" <> _} = :gen_tcp.recv(socket, 0, 5000)

      assert_receive {:event, %{msg: {:report, %{msg: ~c"roadrunner handler crashed"}}} = event},
                     5000

      refute_secret([event | events()], [@password])
    end
  end

  # The listener prints its state when it stops abnormally.
  test "a listener's state" do
    name = :secrets_state
    start_supervised!({Roadrunner.Plug, plug: {Picky, secret: @password}, port: 0, name: name})
    refute_secret([:sys.get_status(name)], [@password])

    assert {Picky, opts, _settings} =
             Roadrunner.Plug.Handler.init_route({Picky, [secret: @password], %{}})

    assert opts.() == @password
  end

  test "a WebSock's terminate/2 that crashes" do
    result =
      attempt(fn ->
        Roadrunner.Plug.WebSock.terminate(:normal, {Socket, %{secret: @password}})
      end)

    assert {:raised, _, _, _} = result
    refute_secret([result], [@password])
  end

  test "a WebSock callback that crashes" do
    session = {Socket, %{secret: @password}}
    frame = %{opcode: :text, payload: @password}

    for crash <- [
          fn -> Roadrunner.Plug.WebSock.handle_frame(frame, session) end,
          fn -> Roadrunner.Plug.WebSock.handle_info(:segment, session) end
        ] do
      assert {:close, 1011, "", _} = crash.()
      assert [_ | _] = events = events()
      refute_secret(events, [@password])
    end
  end

  test "an endpoint config without :otp_app" do
    config = [https: [password: @password], secret_key_base: @password]
    result = attempt(fn -> Roadrunner.PhoenixAdapter.child_specs(__MODULE__, config) end)
    assert {:raised, _, %ArgumentError{}, _} = result
    refute_secret([result], [@password])
  end

  test "wrong options" do
    secret = [scheme: :https, password: @password, keyfile: "k", certfile: "c"]

    for wrong <- [
          # No :plug.
          secret,
          [:inet6, plug: TestPlug] ++ secret,
          [{"port", 0}, plug: TestPlug] ++ secret,
          [plug: "TestPlug"] ++ secret,
          [plug: TestPlug, scheme: :ftp] ++ secret,
          [plug: TestPlug, roadrunner: [tls: secret]] ++ secret,
          [plug: TestPlug, port: :none] ++ secret,
          [plug: TestPlug, compress: "yes"] ++ secret,
          [plug: TestPlug] ++ secret
        ] do
      refused(wrong, [@password])
    end
  end

  test "a key given as a file", %{pem: pem, der: der} do
    for {key, forms} <- [{pem, String.split(pem, "\n", trim: true)}, {der, [der]}],
        option <- [:keyfile, :certfile] do
      files = Keyword.put([keyfile: __ENV__.file, certfile: __ENV__.file], option, key)
      refused([plug: TestPlug, scheme: :https, otp_app: :roadrunner_plug] ++ files, forms)
    end
  end

  test "a plug whose init/1 fails is named" do
    child = {Roadrunner.Plug, plug: {Picky, validate: @password}, port: 0}

    result =
      attempt(fn -> Supervisor.start_link([child], strategy: :one_for_one, name: :named) end)

    assert {:returned, {:error, {:shutdown, {:failed_to_start_child, _id, reason}}}} = result
    assert inspect(reason) =~ "{#{inspect(Picky)}, {ArgumentError, :redacted}}"
    refute_secret([result], [@password])
  end

  test "forms of :key that :ssl takes", %{tls: tls} do
    {:key, key} = List.keyfind(tls, :key, 0)
    cert = tls[:cert]

    for good <- [
          [certs_keys: [%{cert: cert, key: key}], key: nil],
          [key: %{algorithm: :ecdsa, sign_fun: fn _, _, _ -> "" end}, cert: cert],
          [key: :undefined, key: key, cert: cert]
        ] do
      assert %{tls: ^good} =
               Roadrunner.Plug.listener_opts(plug: TestPlug, scheme: :https, tls: good)
    end
  end

  # `:ssl` refuses these, and Roadrunner cleans its error.
  test "a key or password that :ssl refuses", %{tls: tls, der: der, pem: pem} do
    cert = Keyword.take(tls, [:cert])
    password = ~c"#{@password}"

    for wrong <- [
          [keyfile: String.to_charlist(pem)] ++ cert,
          [keyfile: der] ++ cert,
          [certfile: pem] ++ Keyword.take(tls, [:key]),
          [certs_keys: [%{cert: tls[:cert], key: der, password: password}]],
          [certs_keys: [%{cert: tls[:cert], keyfile: pem}]],
          [key: {:OneAsymmetricKey, der}] ++ cert,
          [password: {:secret, @password}] ++ tls,
          [sni_hosts: [{:x, [password: password] ++ tls}]] ++ tls
        ] do
      opts = [plug: TestPlug, port: 0, scheme: :https, tls: wrong]
      refused(opts, [@password, der | String.split(pem, "\n", trim: true)])
    end
  end

  test "a secret given as a file" do
    for secret <- [
          "S3cr3t.Pass",
          "/S3cr3tPassw0rd",
          ~s({"kty":"EC","d":"S3cr3tPassw0rd","kid":"2026.01"}),
          "https://user:S3cr3tPassw0rd@host/key.pem"
        ] do
      opts = [plug: TestPlug, scheme: :https, otp_app: :roadrunner_plug, certfile: "c.pem"]
      refused([keyfile: secret] ++ opts, [secret])
    end
  end

  test "of several certificates the missing file is named" do
    there = __ENV__.file
    good = %{certfile: there, keyfile: there}
    opts = [plug: TestPlug, scheme: :https, certs_keys: [good, %{good | keyfile: "/run/tls/no"}]]
    message = ~r{:keyfile \("/run/tls/no"\) does not exist}
    assert_raise ArgumentError, message, fn -> Roadrunner.Plug.listener_opts(opts) end
  end

  test "a password that is no text" do
    opts = [plug: TestPlug, scheme: :https, password: 7_304_918_265]
    refused(opts ++ [keyfile: __ENV__.file, certfile: __ENV__.file], ["7304918265"])
  end

  test "a Phoenix endpoint's options" do
    https = [:inet6, password: @password, keyfile: "k", certfile: "c"]

    result =
      attempt(fn ->
        Roadrunner.PhoenixAdapter.child_specs(__MODULE__, otp_app: :roadrunner_plug, https: https)
      end)

    assert {:raised, _, _, _} = result
    refute_secret([result | events()], [@password])

    [spec] =
      Roadrunner.PhoenixAdapter.child_specs(__MODULE__,
        otp_app: :roadrunner_plug,
        https: tl(https)
      )

    refute_secret([spec], [@password])
  end

  test "a missing file is named by its option" do
    opts = [plug: TestPlug, scheme: :https, otp_app: :roadrunner_plug, keyfile: "nope.pem"]

    message =
      ~r/the file given as :keyfile \("nope.pem"\) does not exist.*relative one starts at .*roadrunner_plug/

    assert_raise ArgumentError, message, fn ->
      Roadrunner.Plug.listener_opts(opts ++ [certfile: "nope.pem"])
    end
  end

  # Starts the listener under a supervisor, which must fail, and searches all
  # that is logged, returned or raised.
  defp refused(opts, secrets) do
    result =
      attempt(fn -> Supervisor.start_link([{Roadrunner.Plug, opts}], strategy: :one_for_one) end)

    # `:ssl` of OTP 27 takes a wrong key, and fails when a client connects.
    late? = System.otp_release() == "27" and opts[:scheme] == :https

    with {:returned, {:ok, pid}} <- result do
      assert late?, "the listener started"
      :ok = Supervisor.stop(pid)
    end

    events = events()

    # The supervisor's report of the failure is among them.
    assert late? or elem(result, 0) == :raised or
             Enum.any?(
               events,
               &match?(%{msg: {:report, %{label: {:supervisor, :start_error}}}}, &1)
             )

    refute_secret([result | events], secrets)
  end

  defp attempt(fun) do
    {:returned, fun.()}
  rescue
    error -> {:raised, Exception.format(:error, error, __STACKTRACE__), error, __STACKTRACE__}
  end

  # A failed start is reported by the processes it runs in before it returns.
  defp events do
    receive do
      {:event, event} -> [event | events()]
    after
      0 -> []
    end
  end

  # As Erlang and as Elixir print the terms, whole, and without what a line
  # break, a quote or an expanded path puts between a secret's characters.
  defp refute_secret(terms, secrets) do
    printed =
      for term <- terms,
          text <- [
            :io_lib.format("~0tp", [term]),
            inspect(term, limit: :infinity, printable_limit: :infinity)
          ],
          do: text |> IO.chardata_to_string() |> squash()

    for secret <- secrets, form <- forms(secret), text <- printed do
      refute String.contains?(text, form), "found #{inspect(form)} in: #{text}"
    end
  end

  # As text, as the numbers of its bytes, and in base64 (whole groups only).
  defp forms(secret) do
    size = div(byte_size(secret), 3) * 3
    bytes = secret |> :binary.bin_to_list() |> Enum.take(12) |> Enum.join(",")
    base64 = Base.encode64(binary_part(secret, 0, size))
    text = if String.printable?(secret), do: [squash(secret)], else: []
    [bytes, squash(base64) | text]
  end

  defp squash(text), do: String.replace(text, ~r/[\s"'\\\/]|\\n/, "")
end
