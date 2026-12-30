defmodule Roadrunner.Plug.DictionaryTest do
  use ExUnit.Case, async: true

  alias Roadrunner.Plug.Dictionary

  defmodule Socket do
    def init(state), do: {:push, {:text, inspect(Process.get(:user))}, state}
    def handle_in(_message, state), do: {:ok, state}
  end

  defmodule Users do
    import Plug.Conn

    def init(opts), do: opts

    def call(%{request_path: "/login"} = conn, _opts) do
      Process.put(:user, "alice")
      Process.put({:tenant, 1}, "alice's")
      send_resp(conn, 200, inspect(self()))
    end

    # Asks for the token after the response, when Plug has cleared the last one
    # already.
    def call(%{request_path: "/late-token"} = conn, _opts) do
      conn = send_resp(conn, 200, "ok")
      _ = Plug.CSRFProtection.get_csrf_token()
      conn
    end

    def call(%{request_path: "/upgrade"} = conn, _opts) do
      Process.put(:user, "alice")
      # As WebSockAdapter does it, with which `phoenix_test` runs a socket.
      upgrade_adapter(conn, :websocket, {Socket, nil, []})
    end

    def call(%{request_path: "/bad"}, _opts) do
      Process.put(:user, "alice")
      raise Plug.BadRequestError
    end

    # Does not read a body, if there is one.
    def call(conn, _opts) do
      left = {
        Process.get(:user),
        Process.get({:tenant, 1}),
        Process.get(:plug_unmasked_csrf_token),
        Process.get(:plug_masked_csrf_token)
      }

      send_resp(conn, 200, inspect(left))
    end
  end

  setup context do
    name = :"dictionary_#{System.unique_integer([:positive])}"
    start_supervised!({Roadrunner.Plug, plug: Users, port: 0, name: name, compress: false})
    port = Roadrunner.Plug.port(name)
    {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
    Map.merge(context, %{socket: socket})
  end

  for first <- ["/login", "/late-token"] do
    test "the next request on the connection has nothing of #{first}", %{socket: socket} do
      assert request(socket, unquote(first)) =~ "200 OK"
      assert request(socket, "/") =~ "{nil, nil, nil, nil}"
    end
  end

  # Otherwise the tests above would show nothing.
  test "requests on a connection run in one process", %{socket: socket} do
    [_, first] = socket |> request("/login") |> String.split("\r\n\r\n")
    [_, second] = socket |> request("/login") |> String.split("\r\n\r\n")
    assert first == second
  end

  test "a body the plug did not read does not disturb the next request", %{socket: socket} do
    assert request(socket, "/login", "content-length: 5\r\n", "hello") =~ "200 OK"
    assert request(socket, "/", "content-length: 5\r\n", "hello") =~ "{nil, nil, nil, nil}"
    assert request(socket, "/") =~ "{nil, nil, nil, nil}"
  end

  test "a crash closes the connection", %{socket: socket} do
    assert request(socket, "/bad") =~ "400 Bad Request"
    assert {:error, :closed} = :gen_tcp.recv(socket, 0, 5000)
  end

  test "a WebSocket has what the plug left at its upgrade", %{socket: socket} do
    headers =
      "connection: upgrade\r\nupgrade: websocket\r\nsec-websocket-version: 13\r\n" <>
        "sec-websocket-key: dGhlIHNhbXBsZSBub25jZQ==\r\n"

    response = request(socket, "/upgrade", headers, "", ~s("alice"))
    assert response =~ "101 Switching Protocols"
  end

  test "restore/1 takes back what a plug changed and leaves what is not its own" do
    Process.put(:mine, 1)
    Process.put(:changed, 1)
    Process.put({:roadrunner_conn, :body_reader}, 1)
    _ = :rand.uniform()
    before = Dictionary.snapshot()

    Process.put(:changed, 2)
    Process.put(:new, 2)
    Process.put({:roadrunner_conn, :body_reader}, 2)
    Process.put(:"$roadrunner_stream_fin", true)
    _ = :rand.uniform()
    assert Dictionary.restore(before) == :ok

    assert {Process.get(:mine), Process.get(:changed), Process.get(:new)} == {1, 1, nil}
    assert Process.get({:roadrunner_conn, :body_reader}) == 2
    assert Process.get(:"$roadrunner_stream_fin")
    assert Process.get(:rand_seed) == nil
  end

  defp request(socket, path, headers \\ "", body \\ "", ending \\ nil) do
    method = if body == "", do: "GET", else: "POST"
    :ok = :gen_tcp.send(socket, "#{method} #{path} HTTP/1.1\r\nhost: x\r\n#{headers}\r\n#{body}")
    receive_response(socket, "", ending)
  end

  # Up to `ending`, or the whole response by its `content-length`.
  defp receive_response(socket, acc, ending) do
    if complete?(acc, ending) do
      acc
    else
      {:ok, data} = :gen_tcp.recv(socket, 0, 5000)
      receive_response(socket, acc <> data, ending)
    end
  end

  defp complete?(acc, nil) do
    with [head, body] <- String.split(acc, "\r\n\r\n", parts: 2),
         [_, length] <- Regex.run(~r/content-length: (\d+)/i, head) do
      byte_size(body) >= String.to_integer(length)
    else
      _incomplete -> false
    end
  end

  defp complete?(acc, ending), do: String.ends_with?(acc, ending)
end
