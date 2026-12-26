defmodule Roadrunner.PlugTest do
  use ExUnit.Case, async: false

  alias Roadrunner.Plug.TestPlug

  @file_body "abcdefgh"

  setup_all do
    {:ok, _} = Application.ensure_all_started(:inets)
    :ok
  end

  setup do
    file =
      Path.join(System.tmp_dir!(), "roadrunner_plug_test_#{System.unique_integer([:positive])}")

    File.write!(file, @file_body)
    on_exit(fn -> File.rm(file) end)

    name = :"roadrunner_plug_test_#{System.unique_integer([:positive])}"

    start_supervised!(
      {Roadrunner.Plug, plug: {TestPlug, report: self(), file: file}, port: 0, name: name}
    )

    {:ok, port: Roadrunner.Plug.port(name)}
  end

  test "sends a response with the plug's headers", %{port: port} do
    {200, headers, "hello"} = get(port, "/hello")
    assert {~c"x-test", ~c"1"} in headers
  end

  test "reads the request body", %{port: port} do
    assert {200, _, "some body"} = post(port, "/echo", "some body")
  end

  test "a body over roadrunner's default 10 MB cap reaches the plug", %{port: port} do
    size = 11 * 1024 * 1024
    assert {200, _, body} = post(port, "/size", :binary.copy("a", size))
    assert body == Integer.to_string(size)
  end

  test "an explicit max_content_length still caps the body, quietly" do
    name = :"roadrunner_plug_capped_#{System.unique_integer([:positive])}"

    start_supervised!(
      {Roadrunner.Plug,
       plug: TestPlug, port: 0, name: name, roadrunner: %{max_content_length: 4}},
      id: :capped
    )

    Roadrunner.Plug.LogForwarder.attach()
    assert {413, _, _} = post(Roadrunner.Plug.port(name), "/size", "too long")
    # A 4xx is the client's: no crash is logged.
    refute_received {:logged, {:report, %{msg: "roadrunner handler crashed"}}}
  end

  test "reads the body in pieces of the asked length", %{port: port} do
    assert {200, _, "3"} = post(port, "/pieces", "0123456789")
  end

  test "streams a chunked response", %{port: port} do
    assert {200, _, "one-two"} = get(port, "/chunked")
  end

  test "sends a file range", %{port: port} do
    assert {200, _, "cdef"} = get(port, "/file")
  end

  test "sends a whole file", %{port: port} do
    assert {200, _, @file_body} = get(port, "/whole-file")
  end

  test "sends a response the plug only set", %{port: port} do
    assert {201, _, "set"} = get(port, "/set-only")
  end

  @tag :capture_log
  test "a plug that sends nothing is a 500, logged", %{port: port} do
    Roadrunner.Plug.LogForwarder.attach()
    assert {500, _, _} = get(port, "/nothing")
    assert_receive {:logged, {:report, %{reason: %Plug.Conn.NotSentError{}}}}, 5000
  end

  @tag :capture_log
  test "a 4xx exception answers its status without logging a crash", %{port: port} do
    Roadrunner.Plug.LogForwarder.attach()
    assert {400, _, _} = get(port, "/bad-request")
    # The connection closed after the request ended: a crash report would
    # have been sent by then.
    refute_received {:logged, {:report, %{msg: "roadrunner handler crashed"}}}
  end

  test "sends 103 Early Hints before the response", %{port: port} do
    response = raw(port, "GET /hints HTTP/1.1\r\nhost: x\r\nconnection: close\r\n\r\n")
    assert response =~ ~r/\AHTTP\/1.1 103 .*\r\nlink: <\/a.css>; rel=preload\r\n/s
    assert response =~ "HTTP/1.1 200 OK"
    assert String.ends_with?(response, "after hints")
  end

  test "builds the conn from the request", %{port: port} do
    {200, _, "ok"} = get(port, "/info?a=1&b=2", [{~c"x-custom", ~c"yes"}])
    assert_receive {:info, info}

    assert %{
             method: "GET",
             host: "127.0.0.1",
             port: ^port,
             scheme: :http,
             path_info: ["info"],
             request_path: "/info",
             query_string: "a=1&b=2",
             remote_ip: {127, 0, 0, 1},
             http_protocol: :"HTTP/1.1",
             ssl_data: nil
           } = info

    assert {"x-custom", "yes"} in info.req_headers
    assert %{address: {127, 0, 0, 1}, ssl_cert: nil} = info.peer_data
    assert info.sock_data == %{address: {127, 0, 0, 1}, port: port}
  end

  test "reports Unix socket addresses as paths" do
    path = Path.join(System.tmp_dir!(), "rr_#{System.unique_integer([:positive])}.sock")
    on_exit(fn -> File.rm(path) end)

    start_supervised!(
      {Roadrunner.Plug,
       plug: {TestPlug, report: self()}, ip: {:local, path}, port: 0, name: :rr_plug_unix},
      id: :unix
    )

    {:ok, sock} = :gen_tcp.connect({:local, path}, 0, [:binary, active: false])
    :ok = :gen_tcp.send(sock, "GET /info HTTP/1.1\r\nhost: x\r\nconnection: close\r\n\r\n")
    assert_receive {:info, info}, 1000
    assert info.sock_data == %{address: {:local, path}, port: 0}
    assert info.peer_data == %{address: {:local, ""}, port: 0, ssl_cert: nil}
    assert info.remote_ip == {:local, ""}
  end

  test "HEAD on a chunked response sends the head only", %{port: port} do
    response = raw(port, "HEAD /chunked HTTP/1.1\r\nhost: x\r\nconnection: close\r\n\r\n")
    assert response =~ "transfer-encoding: chunked"
    assert String.ends_with?(response, "\r\n\r\n")
  end

  test "a chunked response drops a content-length the plug set", %{port: port} do
    # On the wire: `:httpc` decodes chunked bodies and reports a length.
    response = raw(port, "GET /chunked-cl HTTP/1.1\r\nhost: x\r\nconnection: close\r\n\r\n")
    assert response =~ "transfer-encoding: chunked"
    refute response =~ "content-length"
  end

  test "keeps the brackets of an IPv6 host", %{port: port} do
    _ = raw(port, "GET /info HTTP/1.1\r\nhost: [::1]:4000\r\nconnection: close\r\n\r\n")
    assert_receive {:info, %{host: "[::1]", port: 4000}}
  end

  test "inform(100) is ignored, not a crash", %{port: port} do
    assert {200, _, "ok"} = get(port, "/inform-100")
  end

  @tag :capture_log
  test "a file range past the end fails before any header", %{port: port} do
    assert {500, _, _} = get(port, "/file-past-end")
  end

  test "the 101 carries the response headers the plug set", %{port: port} do
    {:ok, sock} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])

    :ok =
      :gen_tcp.send(sock, [
        "GET /ws-proto HTTP/1.1\r\nhost: x\r\nupgrade: websocket\r\nconnection: Upgrade\r\n",
        "sec-websocket-key: dGhlIHNhbXBsZSBub25jZQ==\r\nsec-websocket-version: 13\r\n",
        "sec-websocket-protocol: chat\r\n\r\n"
      ])

    {:ok, "HTTP/1.1 101" <> _ = head} = recv_head(sock, "")
    assert head =~ "sec-websocket-protocol: chat"
  end

  describe "compression" do
    @gzip [{~c"accept-encoding", ~c"gzip"}]

    test "gzips a body sent with send_resp the request accepts it for", %{port: port} do
      {200, headers, body} = get(port, "/big", @gzip)
      assert {~c"content-encoding", ~c"gzip"} in headers
      assert {~c"vary", ~c"Accept-Encoding"} in headers
      assert {~c"content-length", ~c"#{byte_size(body)}"} in headers
      assert :zlib.gunzip(body) == String.duplicate("roadrunner ", 200)
    end

    test "leaves a small body, and one the request does not accept, alone", %{port: port} do
      {200, small_headers, "hello"} = get(port, "/hello", @gzip)
      refute List.keymember?(small_headers, ~c"content-encoding", 0)
      {200, headers, body} = get(port, "/big")
      refute List.keymember?(headers, ~c"content-encoding", 0)
      assert body == String.duplicate("roadrunner ", 200)
    end

    test "sends a body that already has a content-encoding as it is", %{port: port} do
      {200, headers, body} = get(port, "/big-encoded", @gzip)
      assert {~c"content-encoding", ~c"br"} in headers
      assert body == String.duplicate("x", 2000)
    end

    test "gzips a chunked response, chunk by chunk", %{port: port} do
      {200, headers, body} = get(port, "/chunked", @gzip)
      assert {~c"content-encoding", ~c"gzip"} in headers
      assert :zlib.gunzip(body) == "one-two"
    end

    test "compress: false sends every response uncompressed" do
      name = :"roadrunner_plug_uncompressed_#{System.unique_integer([:positive])}"

      start_supervised!(
        {Roadrunner.Plug, plug: TestPlug, port: 0, name: name, compress: false},
        id: :uncompressed
      )

      port = Roadrunner.Plug.port(name)

      for path <- ["/big", "/chunked"] do
        {200, headers, _body} = get(port, path, @gzip)
        refute List.keymember?(headers, ~c"content-encoding", 0)
      end
    end

    test "a :compress that is not a boolean is refused" do
      assert_raise ArgumentError, ~r/:compress/, fn ->
        Roadrunner.Plug.listener_opts(plug: TestPlug, compress: :yes)
      end
    end
  end

  describe "options" do
    test "https defaults to port 4040, http to 4000" do
      assert %{port: 4000} = Roadrunner.Plug.listener_opts(plug: TestPlug)

      assert %{port: 4040} =
               Roadrunner.Plug.listener_opts(plug: TestPlug, scheme: :https, tls: [])
    end

    test "a string port is accepted" do
      assert %{port: 4001} = Roadrunner.Plug.listener_opts(plug: TestPlug, port: "4001")
    end

    test "an unknown http option is refused" do
      assert_raise ArgumentError, ~r/:transport_options/, fn ->
        Roadrunner.Plug.listener_opts(plug: TestPlug, transport_options: [])
      end
    end
  end

  describe "WebSocket" do
    test "echoes through a WebSock handler", %{port: port} do
      sock = ws_connect(port)
      :ok = :gen_tcp.send(sock, masked(0x81, "hi"))
      assert {:text, "hi"} = recv_frame(sock)
    end

    test "pushes several frames and handle_info output", %{port: port} do
      sock = ws_connect(port)
      :ok = :gen_tcp.send(sock, masked(0x81, "push"))
      assert {:text, "a"} = recv_frame(sock)
      assert {:text, "b"} = recv_frame(sock)
    end

    test "stops with frames and a close, reporting terminate", %{port: port} do
      sock = ws_connect(port)
      :ok = :gen_tcp.send(sock, masked(0x81, "stop"))
      assert {:text, "last"} = recv_frame(sock)
      assert {:close, <<1000::16, "bye">>} = recv_frame(sock)
      assert_receive {:terminated, :normal}
    end

    test "an abnormal stop closes 1011 and reports the error", %{port: port} do
      sock = ws_connect(port)
      :ok = :gen_tcp.send(sock, masked(0x81, "crash-stop"))
      assert {:close, <<1011::16>>} = recv_frame(sock)
      assert_receive {:terminated, {:error, :oops}}
    end

    test "a restart stop closes 1012", %{port: port} do
      sock = ws_connect(port)
      :ok = :gen_tcp.send(sock, masked(0x81, "restart"))
      assert {:close, <<1012::16>>} = recv_frame(sock)
      assert_receive {:terminated, :normal}
    end

    test "handle_control sees a ping after the server's pong", %{port: port} do
      sock = ws_connect(port)
      :ok = :gen_tcp.send(sock, masked(0x89, "p"))
      assert {:pong, "p"} = recv_frame(sock)
      assert_receive {:control, :ping, "p"}
    end

    test "an unsendable close code becomes 1000 for a normal stop", %{port: port} do
      sock = ws_connect(port)
      :ok = :gen_tcp.send(sock, masked(0x81, "bad-code"))
      assert {:close, <<1000::16>>} = recv_frame(sock)
      assert_receive {:terminated, :normal}
    end

    test "a long close reason is cut to fit, at a character boundary", %{port: port} do
      sock = ws_connect(port)
      :ok = :gen_tcp.send(sock, masked(0x81, "long-reason"))
      assert {:close, <<1000::16, reason::binary>>} = recv_frame(sock)
      assert byte_size(reason) <= 123
      assert String.valid?(reason)
    end

    @tag :capture_log
    test "a raising handler closes 1011 and gets terminate", %{port: port} do
      sock = ws_connect(port)
      :ok = :gen_tcp.send(sock, masked(0x81, "raise"))
      assert {:close, <<1011::16>>} = recv_frame(sock)
      assert_receive {:terminated, {:error, %RuntimeError{message: "boom"}}}
    end

    test "compression is off unless asked for", %{port: port} do
      {:ok, sock} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])

      :ok =
        :gen_tcp.send(sock, [
          "GET /ws HTTP/1.1\r\nhost: x\r\nupgrade: websocket\r\nconnection: Upgrade\r\n",
          "sec-websocket-key: dGhlIHNhbXBsZSBub25jZQ==\r\nsec-websocket-version: 13\r\n",
          "sec-websocket-extensions: permessage-deflate\r\n\r\n"
        ])

      {:ok, head} = recv_head(sock, "")
      refute head =~ "sec-websocket-extensions"
    end

    test "a client close reports remote", %{port: port} do
      sock = ws_connect(port)
      :ok = :gen_tcp.send(sock, masked(0x88, <<1000::16>>))
      assert {:close, <<1000::16>>} = recv_frame(sock)
      assert_receive {:terminated, :remote}
    end

    test "a client close with a reason, or with no code, reports remote", %{port: port} do
      for payload <- [<<4000::16, "bye">>, ""] do
        sock = ws_connect(port)
        :ok = :gen_tcp.send(sock, masked(0x88, payload))
        assert_receive {:terminated, :remote}, 1000
      end
    end
  end

  # --- helpers ---

  defp get(port, path, headers \\ []) do
    request(:get, {url(port, path), headers})
  end

  defp post(port, path, body) do
    request(:post, {url(port, path), [], ~c"text/plain", body})
  end

  defp request(method, request) do
    {:ok, {{_, status, _}, headers, body}} =
      :httpc.request(method, request, [], body_format: :binary)

    {status, headers, body}
  end

  defp url(port, path), do: ~c"http://127.0.0.1:#{port}#{path}"

  defp raw(port, request) do
    {:ok, sock} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
    :ok = :gen_tcp.send(sock, request)
    recv_all(sock, "")
  end

  defp recv_all(sock, acc) do
    case :gen_tcp.recv(sock, 0, 5000) do
      {:ok, data} -> recv_all(sock, acc <> data)
      {:error, :closed} -> acc
    end
  end

  defp ws_connect(port) do
    {:ok, sock} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])

    :ok =
      :gen_tcp.send(sock, [
        "GET /ws HTTP/1.1\r\nhost: x\r\nupgrade: websocket\r\nconnection: Upgrade\r\n",
        "sec-websocket-key: dGhlIHNhbXBsZSBub25jZQ==\r\nsec-websocket-version: 13\r\n\r\n"
      ])

    {:ok, "HTTP/1.1 101" <> _} = recv_head(sock, "")
    sock
  end

  defp recv_head(sock, acc) do
    case :binary.match(acc, "\r\n\r\n") do
      :nomatch ->
        {:ok, data} = :gen_tcp.recv(sock, 0, 5000)
        recv_head(sock, acc <> data)

      _ ->
        {:ok, acc}
    end
  end

  defp recv_frame(sock) do
    {:ok, <<_fin::1, _rsv::3, opcode::4, 0::1, len::7>>} = :gen_tcp.recv(sock, 2, 5000)
    {:ok, payload} = if len == 0, do: {:ok, ""}, else: :gen_tcp.recv(sock, len, 5000)
    {opcode(opcode), payload}
  end

  defp opcode(0x1), do: :text
  defp opcode(0x8), do: :close
  defp opcode(0xA), do: :pong

  defp masked(op, payload) do
    key = <<1, 2, 3, 4>>
    mask = :binary.copy(key, div(byte_size(payload), 4) + 1) |> binary_part(0, byte_size(payload))
    <<op, 0x80 + byte_size(payload), key::binary, :crypto.exor(payload, mask)::binary>>
  end

  describe "WebSock upgrade options" do
    test "defaults to WebSockAdapter's: no compression, a 60 s idle timeout" do
      assert Roadrunner.Plug.WebSock.upgrade_opts([]) == %{compress: false, idle_timeout: 60_000}
    end

    test "max_frame_size also sets the message cap" do
      assert %{max_frame_size: 100, max_message_size: 100} =
               Roadrunner.Plug.WebSock.upgrade_opts(max_frame_size: 100)
    end

    test "no cap, or one over roadrunner's largest, is that largest" do
      for size <- [0, 0x100000000] do
        assert %{max_frame_size: 0x7FFFFFFF, max_message_size: 0x7FFFFFFF} =
                 Roadrunner.Plug.WebSock.upgrade_opts(max_frame_size: size)
      end
    end
  end
end
