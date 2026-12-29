defmodule Roadrunner.Plug.Adapter do
  @moduledoc false
  # The `Plug.Conn.Adapter` over a roadrunner request. The plug runs inside
  # a `{send, ...}` response's fun (`Roadrunner.Plug.Handler`), so each
  # callback sends with `:roadrunner_send` as the plug calls it. The payload
  # carries the latest request (a body read moves it on), whether responses
  # are compressed (the `:compress` option), once a chunked response starts
  # its `Send` fun (`:no_body` when the response may carry none) and the
  # zlib stream compressing its chunks, and a WebSocket upgrade the plug
  # asked for, which `Roadrunner.Plug.Handler` performs once the plug
  # returns.

  @behaviour Plug.Conn.Adapter

  @already_sent {:plug_conn, :sent}

  @typedoc "The adapter's settings from the listener's options (`Roadrunner.Plug`)."
  @type settings :: %{compress: boolean()}

  @doc "The `%Plug.Conn{}` for a roadrunner request, with the adapter's `settings`."
  @spec conn(:roadrunner_req.request(), settings()) :: Plug.Conn.t()
  def conn(req, %{compress: compress}) do
    scheme = :roadrunner_req.scheme(req)
    # Header names come lowercased, so the lookup skips `header/2`'s
    # lowercasing of the name.
    headers = :roadrunner_req.headers(req)
    {host, port} = host_port(List.keyfind(headers, "host", 0), scheme)
    # As sent, which Plug and its routers expect: they decode the segments.
    path = :roadrunner_req.raw_path(req)

    %Plug.Conn{
      adapter:
        {__MODULE__, %{req: req, compress: compress, send: nil, deflate: nil, upgrade: nil}},
      host: host,
      method: :roadrunner_req.method(req),
      owner: self(),
      path_info: String.split(path, "/", trim: true),
      port: port,
      query_string: :roadrunner_req.qs(req),
      remote_ip: remote_ip(req),
      req_headers: headers,
      request_path: path,
      scheme: scheme
    }
  end

  @doc "The request the plug left, for the send fun to return."
  @spec request(Plug.Conn.t()) :: :roadrunner_req.request()
  def request(%Plug.Conn{adapter: {__MODULE__, %{req: req}}}), do: req

  @doc """
  End a compressed chunked response: the zlib stream's last bytes go out
  with the final chunk. Without compression roadrunner ends the response
  itself when the plug returns.
  """
  @spec finish_chunked(Plug.Conn.t()) :: :ok
  def finish_chunked(%Plug.Conn{adapter: {__MODULE__, %{send: send, deflate: z}}})
      when is_function(send, 2) and z != nil do
    try do
      _ = send.(:zlib.deflate(z, [], :finish), :fin)
      :ok
    after
      :zlib.close(z)
    end
  end

  def finish_chunked(%Plug.Conn{}), do: :ok

  @doc "Drop the `{:plug_conn, :sent}` Plug sends the owner per response."
  @spec flush_sent() :: :ok
  def flush_sent do
    receive do
      @already_sent -> flush_sent()
    after
      0 -> :ok
    end
  end

  # A plain `name` or `name:port` splits here; anything else (an IPv6
  # literal, userinfo, an empty name or port) goes through `URI.parse/1`,
  # whose regexes are compiled on every call on OTP 28. A port above 65535
  # is no port, so the scheme's default applies, as `URI.parse/1` does
  # from Elixir 1.18.6.
  defp host_port(nil, scheme), do: {"", default_port(scheme)}
  defp host_port({_name, host}, scheme), do: host_port(host, 0, host, scheme)

  defp host_port(<<?:, port::binary>>, len, host, scheme) when len > 0 do
    case digits?(port) do
      true -> {binary_part(host, 0, len), port_or_default(String.to_integer(port), scheme)}
      false -> uri_host_port(host, scheme)
    end
  end

  defp host_port(<<c, _::binary>>, _len, host, scheme) when c in ~c":@/?#[]",
    do: uri_host_port(host, scheme)

  defp host_port(<<_, rest::binary>>, len, host, scheme),
    do: host_port(rest, len + 1, host, scheme)

  defp host_port(<<>>, len, host, scheme) when len > 0, do: {host, default_port(scheme)}
  defp host_port(<<>>, _len, host, scheme), do: uri_host_port(host, scheme)

  defp digits?(<<c, rest::binary>>) when c in ?0..?9, do: rest == "" or digits?(rest)
  defp digits?(_port), do: false

  defp uri_host_port(host, scheme) do
    case URI.parse("//" <> host) do
      %URI{host: h, port: nil} when is_binary(h) -> {ip_literal(h), default_port(scheme)}
      %URI{host: h, port: p} when is_binary(h) -> {ip_literal(h), port_or_default(p, scheme)}
      _ -> {host, default_port(scheme)}
    end
  end

  # An IPv6 literal keeps its brackets, so `Plug.Conn.request_url/1` builds
  # a valid URL from `host` and `port`.
  defp ip_literal(host) do
    if String.contains?(host, ":"), do: "[" <> host <> "]", else: host
  end

  defp port_or_default(port, _scheme) when port <= 65535, do: port
  defp port_or_default(_port, scheme), do: default_port(scheme)

  defp default_port(:http), do: 80
  defp default_port(:https), do: 443

  @impl true
  def send_resp(%{req: req, compress: compress} = payload, status, headers, body) do
    {headers, body} = maybe_compress(compress, req, headers, body)
    _ = :roadrunner_send.reply(status, wire_headers(headers, req), body, req)
    {:ok, nil, payload}
  end

  defp maybe_compress(true, req, headers, body),
    do: :roadrunner_compress.buffered(req, headers, body)

  defp maybe_compress(false, _req, headers, body), do: {headers, body}

  @impl true
  def send_file(%{req: req} = payload, status, headers, path, offset, length) do
    size = File.stat!(path).size

    length =
      case length do
        :all -> size - offset
        n when is_integer(n) -> n
      end

    # Checked before any header goes out: a range past the end would send a
    # `content-length` the file can't fill.
    if offset + length > size do
      raise ArgumentError,
            "cannot send #{length} bytes from offset #{offset}: #{path} has #{size}"
    end

    headers = headers |> with_content_length(length) |> wire_headers(req)
    _ = :roadrunner_send.file(status, headers, {path, offset, length}, req)
    {:ok, nil, payload}
  end

  # HTTP/2 and HTTP/3 need lowercase field names (RFC 9113 §8.2.1, RFC 9114
  # §4.2), which Plug only enforces in tests; HTTP/1.1 sends them as given.
  # `ascii_lowercase/1` returns a lowercase name as is.
  defp wire_headers(headers, req) do
    case :roadrunner_req.version(req) do
      {1, _minor} ->
        headers

      _http2_or_http3 ->
        for {name, value} <- headers, do: {:roadrunner_bin.ascii_lowercase(name), value}
    end
  end

  defp with_content_length(headers, length) do
    case List.keymember?(headers, "content-length", 0) do
      true -> headers
      false -> [{"content-length", Integer.to_string(length)} | headers]
    end
  end

  @impl true
  def send_chunked(%{req: req, compress: compress} = payload, status, headers) do
    # The body is chunked, so a `content-length` the plug set would contradict
    # the framing (RFC 9112 §6.1).
    headers = headers |> List.keydelete("content-length", 0) |> wire_headers(req)

    if body_allowed?(:roadrunner_req.method(req), status) do
      {headers, encoding} = stream_encoding(compress, req, headers)

      case :roadrunner_send.stream(status, headers, req) do
        {:ok, send} -> {:ok, nil, %{payload | send: send, deflate: deflate_stream(encoding)}}
        {:error, _reason} -> {:ok, nil, payload}
      end
    else
      # HEAD, 204 and 304 carry no body: the head only, and `chunk/2` sends
      # nothing.
      _ = :roadrunner_send.reply(status, chunked_head(headers, req), "", req)
      {:ok, nil, %{payload | send: :no_body}}
    end
  end

  defp stream_encoding(true, req, headers), do: :roadrunner_compress.stream_headers(req, headers)
  defp stream_encoding(false, _req, headers), do: {headers, :none}

  defp deflate_stream(:none), do: nil
  defp deflate_stream(encoding), do: :roadrunner_compress.stream_deflate(encoding)

  defp body_allowed?("HEAD", _status), do: false
  defp body_allowed?(_method, status), do: status != 204 and status != 304

  # A HEAD answer says how the GET would be framed: chunked, on HTTP/1.1.
  defp chunked_head(headers, req) do
    case :roadrunner_req.version(req) do
      {1, 1} -> [{"transfer-encoding", "chunked"} | headers]
      _other -> headers
    end
  end

  @impl true
  def chunk(%{send: nil}, _body), do: {:error, :closed}
  def chunk(%{send: :no_body}, _body), do: :ok
  def chunk(%{send: send, deflate: nil}, body), do: send.(body, :nofin)
  # A sync flush sends what the chunk compressed to now, so the client gets
  # each chunk as it is sent (server-sent events, progress), not when the
  # stream's buffer fills.
  def chunk(%{send: send, deflate: z}, body), do: send.(:zlib.deflate(z, body, :sync), :nofin)

  @impl true
  def read_req_body(%{req: req} = payload, opts) do
    length = Keyword.get(opts, :length, 8_000_000)

    case :roadrunner_req.read_body(req, %{length: length}) do
      {:ok, data, req} -> {:ok, IO.iodata_to_binary(data), %{payload | req: req}}
      {:more, data, req} -> {:more, IO.iodata_to_binary(data), %{payload | req: req}}
      # Over the listener's `max_content_length`: Plug's own "too large".
      {:error, :content_length_too_large} -> raise Plug.Parsers.RequestTooLargeError
      # A body too slow to arrive: the `:timeout` Plug.Parsers answers 408.
      {:error, reason} when reason in [:request_timeout, :slow_client] -> {:error, :timeout}
      {:error, _reason} = error -> error
    end
  end

  @impl true
  # 100 belongs to roadrunner's `Expect: 100-continue` handling and 101 to
  # an upgrade: neither is an interim response a plug sends.
  def inform(_payload, status, _headers) when status < 102, do: {:error, :not_supported}

  def inform(%{req: req}, status, headers) do
    headers = for {name, value} <- headers, do: {to_string(name), to_string(value)}

    case :roadrunner_send.inform(status, headers, req) do
      :ok -> :ok
      {:error, _reason} -> {:error, :not_supported}
    end
  end

  @impl true
  def upgrade(%{req: req} = payload, :websocket, {_websock, _state, _opts} = args) do
    # Performed once the plug returns (`upgrade/1`), so the 101 carries the
    # response headers the plug set by then, as Plug's other servers do.
    case :roadrunner_req.version(req) do
      {1, _minor} -> {:ok, %{payload | upgrade: args}}
      _http2_or_http3 -> {:error, :not_supported}
    end
  end

  def upgrade(_payload, _protocol, _args), do: {:error, :not_supported}

  @doc "Run the WebSocket upgrade an upgraded conn asked for."
  @spec upgrade(Plug.Conn.t()) :: :ok
  def upgrade(%Plug.Conn{resp_headers: headers, adapter: {__MODULE__, payload}}) do
    %{req: req, upgrade: {websock, state, opts}} = payload
    opts = opts |> Roadrunner.Plug.WebSock.upgrade_opts() |> Map.put(:headers, headers)
    # A handshake roadrunner refuses is answered (400/426) already.
    _ = :roadrunner_send.websocket(Roadrunner.Plug.WebSock, {websock, state}, opts, req)
    :ok
  end

  @impl true
  def push(_payload, _path, _headers), do: {:error, :not_supported}

  @impl true
  def get_peer_data(%{req: req}) do
    {address, port} = peer(req)

    ssl_cert =
      case :roadrunner_req.peercert(req) do
        {:ok, der} -> der
        {:error, _reason} -> nil
      end

    %{address: address, port: port, ssl_cert: ssl_cert}
  end

  @impl true
  def get_sock_data(%{req: req}) do
    case :roadrunner_req.sockname(req) do
      {:ok, sockname} ->
        {address, port} = address(sockname)
        %{address: address, port: port}

      {:error, _reason} ->
        %{address: {0, 0, 0, 0}, port: 0}
    end
  end

  # A Unix socket's address is its path, as Bandit has it: `{:local, path}`
  # with port 0.
  defp address({:local, _path} = address), do: {address, 0}
  defp address({_ip, _port} = address), do: address

  # Roadrunner reports no address for a Unix socket's client, not even a path
  # it bound: the server's own address, while the socket is open, tells it
  # apart from a client whose address could not be read.
  defp peer(req) do
    with :undefined <- :roadrunner_req.peer(req) do
      case :roadrunner_req.sockname(req) do
        {:ok, {:local, _path}} -> {{:local, ""}, 0}
        _tcp_or_closed -> {{0, 0, 0, 0}, 0}
      end
    end
  end

  # The client's IP, which a proxy may have told, or its Unix socket.
  defp remote_ip(req) do
    case :roadrunner_req.client_ip(req) do
      ip when tuple_size(ip) in [4, 8] -> ip
      _none -> req |> peer() |> elem(0)
    end
  end

  @impl true
  def get_ssl_data(%{req: req}) do
    case :roadrunner_req.tls_info(req) do
      {:ok, info} -> info
      {:error, _reason} -> nil
    end
  end

  @impl true
  def get_http_protocol(%{req: req}) do
    case :roadrunner_req.version(req) do
      {1, 1} -> :"HTTP/1.1"
      {1, 0} -> :"HTTP/1"
      {2, 0} -> :"HTTP/2"
      {3, 0} -> :"HTTP/3"
    end
  end
end
