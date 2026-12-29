defmodule Roadrunner.Plug.Handler do
  @moduledoc false
  # The roadrunner handler that runs a plug. It answers every request with
  # a `{send, [], Fun}` response, and the fun runs the plug: the adapter
  # sends as the plug calls `send_resp/3`, `send_chunked/2` and the rest.

  @behaviour :roadrunner_handler

  alias Roadrunner.Plug.{Adapter, Crash, Dictionary, Hidden}

  @impl true
  def init_route({plug, opts, settings}) do
    # Hidden, as the listener keeps the route in its state, and a request too.
    {plug, Hidden.hide(plug.init(opts)), settings}
  catch
    kind, reason ->
      stack = __STACKTRACE__
      # With the plug, as a call at the end of its `init/1` leaves it out of the
      # stacktrace.
      reason = {plug, Crash.init_reason(reason, stack, plug)}
      :erlang.raise(kind, reason, Crash.stacktrace(stack))
  end

  @impl true
  def handle(req), do: {{:send, [], &__MODULE__.run/1}, req}

  @doc false
  @spec run(:roadrunner_req.request()) :: :roadrunner_req.request()
  def run(req) do
    {plug, opts, settings} = :roadrunner_req.state(req)
    before = dictionary(:roadrunner_req.version(req))

    try do
      req |> Adapter.conn(settings) |> plug.call(opts.()) |> maybe_send()
    catch
      kind, reason ->
        # As Plug's other servers: answer with the exception's status
        # (`Plug.Exception`, e.g. 413 or 400) when nothing went out yet. A
        # 5xx raises on, so roadrunner logs it; a 4xx is the client's, so
        # the request stops quietly (`{:shutdown, _}`). Either way the
        # connection closes, as the body's state is unknown.
        case send_error(kind, reason, req) do
          status when status >= 500 -> raise_on(kind, reason, __STACKTRACE__)
          status -> exit({:shutdown, {:plug_status, status}})
        end
    else
      conn -> finish(conn, before)
    end
  end

  defp finish(conn, before) do
    :ok = maybe_upgrade(conn)
    :ok = Adapter.finish_chunked(conn)
    :ok = Adapter.flush_sent()
    :ok = restore(before, conn)
    Adapter.request(conn)
  catch
    kind, reason -> raise_on(kind, reason, __STACKTRACE__)
  end

  # Only HTTP/1.1 serves another request in this process, and not after an
  # upgrade, whose session goes on with what the plug left, or a crash, which
  # closes the connection.
  defp dictionary({1, _minor}), do: Dictionary.snapshot()
  defp dictionary(_version), do: nil

  defp restore(nil, _conn), do: :ok
  defp restore(_before, %Plug.Conn{state: :upgraded}), do: :ok
  defp restore(before, _conn), do: Dictionary.restore(before)

  # `Plug.Router` wraps an exception with the whole conn and the stacktrace it
  # had, which roadrunner would log as they are.
  defp raise_on(:error, %Plug.Conn.WrapperError{} = wrapper, _stack) do
    raise_on(wrapper.kind, wrapper.reason, wrapper.stack)
  end

  defp raise_on(kind, reason, stack),
    do: :erlang.raise(kind, Crash.reason(reason), Crash.stacktrace(stack))

  # The exception's Plug status, sent unless the plug already answered.
  defp send_error(kind, reason, req) do
    case Exception.normalize(kind, reason) do
      %Plug.Conn.WrapperError{conn: %Plug.Conn{state: state}, reason: inner}
      when state not in [:unset, :set] ->
        Plug.Exception.status(inner)

      %Plug.Conn.WrapperError{reason: inner} ->
        reply_status(Plug.Exception.status(inner), req)

      exception ->
        reply_status(Plug.Exception.status(exception), req)
    end
  end

  # Nothing to send if the plug already did (a raise after a response).
  defp reply_status(status, req) do
    _ = :roadrunner_send.reply(status, [{"content-length", "0"}], "", req)
    status
  catch
    :error, :already_sent -> status
  end

  defp maybe_upgrade(%Plug.Conn{state: :upgraded} = conn), do: Adapter.upgrade(conn)
  defp maybe_upgrade(%Plug.Conn{}), do: :ok

  # As Plug's other servers: a conn the plug set but did not send goes out
  # now, one with nothing set is a bug.
  defp maybe_send(%Plug.Conn{state: :unset}), do: raise(Plug.Conn.NotSentError)
  defp maybe_send(%Plug.Conn{state: :set} = conn), do: Plug.Conn.send_resp(conn)
  defp maybe_send(%Plug.Conn{} = conn), do: conn
end
