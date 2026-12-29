defmodule Roadrunner.Plug do
  @moduledoc """
  Run a Plug on [Roadrunner](https://hexdocs.pm/roadrunner).

  Add it to a supervision tree with the plug to serve:

      children = [
        {Roadrunner.Plug, plug: MyApp.Router, port: 4000}
      ]

  Options:

    * `:plug` - the plug to run, as `Module` or `{Module, opts}`. Its
      `init/1` runs once, when the listener starts.
    * `:port` - the TCP port to listen on (default `4000` for `:http` and
      `4040` for `:https`, as Phoenix's other adapters; `0` lets the system
      pick one, see `port/1`). A string such as `"4000"` is accepted.
    * `:ip` - the local address to bind (default: all interfaces).
    * `:scheme` - `:http` (default) or `:https`.
    * `:name` - the listener's registered name (default derived from the
      plug module).
    * `:compress` - compress responses with `gzip` or `deflate` when the
      request's `Accept-Encoding` allows it (default `true`): bodies sent with
      `send_resp/3` of at least 860 bytes, and every chunked response, with
      the rules of `:roadrunner_compress`. A response that already has a
      `content-encoding` is sent as it is, and files sent with `send_file/3`
      are not compressed.
    * `:roadrunner` - any other `:roadrunner_listener` option, as a map
      (`protocols`, `ws`, `max_clients`, ...). Request bodies are read on
      demand (`body_buffering: :manual`) with no listener-wide size cap, so
      `Plug.Parsers` (or the plug reading the body) sets their limits; set
      `max_content_length` here to cap every request anyway.

  With `scheme: :https`, the TLS options are either `:tls` (`:ssl` server
  options as given) or Plug's (`:keyfile`, `:certfile`, `:key`, `:cert`,
  `:cacertfile`, `:password`, `:cipher_suite`, `:otp_app`, ...), resolved by
  `Plug.SSL.configure/1` the way Phoenix's `:https` endpoint config expects.

  ## Crashes in the log

  A crash of the plug or of a WebSocket callback is logged with its exception
  and stack trace, without the conn, the message or the arguments of the
  functions. Values in an exception that your code or a library raises can stay,
  so put no secrets there.
  A process that your code starts, such as a `Task`, logs its own crash, with
  what it was given: hand it only what it needs, not the whole conn.

  Roadrunner's `log` option sets more, such as the size of a crash's entry:
  `roadrunner: %{log: %{max_crash_size: 10_000}}`. Its `redact: false`, meant
  for development, adds texts and numbers that did not match, but not what is
  left out as said above. A crash in a WebSocket callback is logged by this
  package, without that option.
  """

  alias Roadrunner.Plug.Hidden

  @doc "A child spec that starts the listener under a supervisor."
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    %{
      id: {__MODULE__, name(opts)},
      start: {__MODULE__, :start_link, [Hidden.hide(opts)]},
      type: :worker
    }
  end

  @doc """
  Start the listener, linked to the caller.

  Takes the options, or a function that returns them. `child_spec/1` passes a
  function, as a supervisor prints the arguments of its children and these can
  hold a `:password` or a `:key`. Do the same in a child spec of your own.
  """
  @spec start_link(keyword() | (-> keyword())) :: {:ok, pid()} | {:error, term()}
  def start_link(opts) when is_function(opts, 0), do: start_link(opts.())

  def start_link(opts) do
    :roadrunner_listener.start_link(name(opts), listener_opts(opts))
  end

  @doc "The port the listener named `name` bound."
  @spec port(atom()) :: :inet.port_number()
  def port(name), do: :roadrunner_listener.port(name)

  @doc false
  @spec name(keyword()) :: atom()
  def name(opts) do
    :ok = check_opts(opts)
    Keyword.get_lazy(opts, :name, fn -> Module.concat(__MODULE__, plug_module(opts)) end)
  end

  # Plug leaves body limits to `Plug.Parsers` and `read_body/2`.
  @no_body_cap 0x7FFFFFFFFFFFFFFF

  @own_keys [:plug, :port, :ip, :scheme, :tls, :name, :roadrunner, :display_plug, :compress]

  @doc false
  @spec listener_opts(keyword()) :: map()
  def listener_opts(opts) do
    :ok = check_opts(opts)
    scheme = Keyword.get(opts, :scheme, :http)
    :ok = check_keys(scheme, opts)

    %{
      port: port_opt(Keyword.get(opts, :port, default_port(scheme))),
      routes: {Roadrunner.Plug.Handler, route_state(opts)},
      body_buffering: :manual,
      max_content_length: @no_body_cap
    }
    |> put_opt(opts, :ip)
    |> put_tls(scheme, opts)
    |> Map.merge(Keyword.get(opts, :roadrunner, %{}))
  end

  # The options can hold a password or a key, and a failed start is logged. So
  # what would fail later, in a function or with an exception that has all the
  # options, fails here, and no message has a value that may be secret.
  @doc false
  @spec check_opts(term()) :: :ok
  def check_opts(opts) do
    cond do
      not Keyword.keyword?(opts) ->
        raise ArgumentError, "Roadrunner.Plug options must be a keyword list"

      Keyword.get(opts, :scheme, :http) not in [:http, :https] ->
        raise ArgumentError, "the :scheme option must be :http or :https"

      not is_atom(Keyword.get(opts, :name)) ->
        raise ArgumentError, "the :name option must be an atom"

      not is_map(Keyword.get(opts, :roadrunner, %{})) ->
        raise ArgumentError, "the :roadrunner option must be a map"

      true ->
        :ok = check_tls(opts)
        :ok = check_tls(opts[:tls] || [])
        :ok = check_tls(Map.get(opts[:roadrunner] || %{}, :tls, []))
    end
  end

  # `:ssl` names a wrong value in its error, so a key passed as it is in its
  # file, an easy mistake, would be logged.
  defp check_tls(tls) when length(tls) >= 0 do
    if Enum.all?(tls, &key?/1),
      do: :ok,
      else: raise(ArgumentError, "the :key option must be {type, der}; use :keyfile for a file")
  end

  defp check_tls(_other), do: raise(ArgumentError, "the :tls option must be a list")

  # `:ssl` takes a map for a key in an engine, and none for one that is not set.
  defp key?({:key, {type, der}}), do: is_atom(type) and is_binary(der)
  defp key?({:key, value}), do: is_map(value) or value in [nil, :undefined]
  defp key?(_option), do: true

  defp default_port(:http), do: 4000
  defp default_port(:https), do: 4040

  defp port_opt(port) when is_integer(port), do: port
  defp port_opt(port) when is_binary(port), do: String.to_integer(port)

  # Under `:https` any other key is a TLS option, which `:ssl` validates;
  # under `:http` it is a typo or another server's option.
  defp check_keys(:https, _opts), do: :ok

  defp check_keys(:http, opts) do
    case Keyword.keys(opts) -- @own_keys do
      [] -> :ok
      unknown -> raise ArgumentError, "unknown Roadrunner.Plug options: #{inspect(unknown)}"
    end
  end

  # The plug and its options, and the adapter's own settings as a map, so a
  # new setting is a new key rather than another argument.
  defp route_state(opts) do
    {module, plug_opts} = plug(opts)
    {module, plug_opts, %{compress: compress(opts)}}
  end

  defp compress(opts) do
    case Keyword.get(opts, :compress, true) do
      compress when is_boolean(compress) ->
        compress

      other ->
        raise ArgumentError, "the :compress option must be a boolean, got: #{inspect(other)}"
    end
  end

  defp plug(opts) do
    case Keyword.fetch(opts, :plug) do
      {:ok, {module, plug_opts}} when is_atom(module) -> {module, plug_opts}
      {:ok, module} when is_atom(module) -> {module, []}
      {:ok, _other} -> raise ArgumentError, "the :plug option must be Module or {Module, opts}"
      :error -> raise ArgumentError, "the :plug option is required"
    end
  end

  defp plug_module(opts), do: opts |> plug() |> elem(0)

  defp put_opt(map, opts, key) do
    case Keyword.fetch(opts, key) do
      {:ok, value} -> Map.put(map, key, value)
      :error -> map
    end
  end

  defp put_tls(map, :http, _opts), do: map

  defp put_tls(map, :https, opts) do
    case Keyword.fetch(opts, :tls) do
      {:ok, tls} -> Map.put(map, :tls, tls)
      :error -> Map.put(map, :tls, plug_ssl(Keyword.drop(opts, @own_keys)))
    end
  end

  defp plug_ssl(ssl_opts) do
    case configure_ssl(ssl_opts) do
      # `:otp_app` only located the files; `:ssl` refuses unknown options.
      {:ok, tls} -> Keyword.delete(tls, :otp_app)
      {:error, message} -> raise ArgumentError, "could not configure TLS: " <> message
    end
  end

  # Plug's message names a missing file by the value given for it, and an
  # exception the value it could not read. Someone who passes the key itself
  # as `:keyfile` would find it in the log, so only messages known to be free
  # of such values go through.
  defp configure_ssl(ssl_opts) do
    with {:error, message} <- Plug.SSL.configure(ssl_opts) do
      {:error, ssl_message(message, ssl_opts)}
    end
  rescue
    error ->
      {:error,
       "a TLS option or :otp_app has a value that can't be used (#{inspect(error.__struct__)})"}
  end

  defp ssl_message("missing option " <> _ = message, _opts), do: message
  defp ssl_message("the :otp_app option " <> _ = message, _opts), do: message
  defp ssl_message("unknown :cipher_suite " <> _ = message, _opts), do: message
  defp ssl_message("invalid cipher " <> _ = message, _opts), do: message

  defp ssl_message(message, opts) do
    case Regex.run(~r/required by SSL's :(\w+) either/, message) do
      [_, option] ->
        "the file given as :#{option}#{paths(option, opts)} does not exist, or the application " <>
          "has no permission to read it. The option takes a path, not the contents" <>
          relative(opts[:otp_app])

      nil ->
        "Plug.SSL refused the options"
    end
  end

  # The paths that are not there, as they were given: one of the option, or of
  # some entries of `:certs_keys`.
  defp paths(option, opts) do
    base = if opts[:otp_app], do: Application.app_dir(opts[:otp_app]), else: "/"

    values =
      for entry <- [opts | opts[:certs_keys] || []],
          {key, value} <- entry,
          Atom.to_string(key) == option,
          path?(value),
          not File.exists?(Path.expand(value, base)),
          do: inspect(to_string(value))

    if values == [], do: "", else: " (#{Enum.join(values, ", ")})"
  end

  # What looks like a path to a key or certificate, and not like a password or
  # a key: plain characters, and an ending of such a file or a folder in front.
  defp path?(value) do
    text = to_string(value)

    text =~ ~r{\A[\w./ ~+-]+\z}u and not String.contains?(text, "-----") and
      (Path.extname(text) in ~w(.pem .key .crt .cer .der) or text =~ ~r{\A/[^/]+/})
  rescue
    _error -> false
  end

  defp relative(nil), do: ""
  defp relative(otp_app), do: "; a relative one starts at #{Application.app_dir(otp_app)}"
end
