defmodule Roadrunner.Plug.Crash do
  @moduledoc false
  # Crashes as they may be logged: without the values that a stacktrace or an
  # exception takes along, which can be a request, a socket's state or a plug's
  # options.

  @hidden :redacted

  # Of these only the form of the value stays. The value that matched nothing,
  # in a `MatchError` and its like, says why it failed: `{:error, :timeout}`.
  @form_only [KeyError, BadMapError, BadStructError, BadBooleanError, BadFunctionError]

  defguardp is_frame(module, fun, args, location)
            when is_atom(module) and is_atom(fun) and
                   (is_integer(args) or length(args) >= 0) and length(location) >= 0

  # A stacktrace starts with the arguments, not the arity, when no clause of
  # the function matched or it does not exist. Its location has `:error_info`,
  # with the value that did not fit when a binary was built.
  @spec stacktrace(Exception.stacktrace()) :: Exception.stacktrace()
  def stacktrace([{module, fun, args, location} | rest])
      when is_frame(module, fun, args, location),
      do: [frame(module, fun, args, location) | rest]

  def stacktrace(stack), do: stack

  # What a crash is logged as, in words. Erlang explains a wrong argument of its
  # own functions from the arguments, so that comes before they go: "1st
  # argument: not a textual representation of an integer", without its value.
  @spec format(:error | :exit | :throw, term(), Exception.stacktrace()) :: String.t()
  def format(kind, reason, stack) do
    reason =
      if explained?(kind, reason, stack), do: normalize(reason, stack), else: reason(reason)

    Exception.format(kind, reason, stacktrace(stack))
  end

  defp normalize(reason, stack), do: Exception.normalize(:error, reason, stack)

  # Not `data.trim()` on something that is no module, whose text shows it, nor
  # the error of a binary, whose cause is a tuple with the value in it.
  defp explained?(:error, :badarg, [{:erlang, :apply, _args, _location} | _]), do: false

  defp explained?(:error, :badarg, [{module, _fun, args, location} | _]) when is_list(args) do
    case location[:error_info] do
      %{cause: cause} when is_tuple(cause) -> false
      %{module: :erl_erts_errors} -> true
      %{} -> module == :ets
      _other -> false
    end
  end

  defp explained?(_kind, _reason, _stack), do: false

  # The reason a request or a socket crashed with. Its own values stay, as they
  # say what went wrong, but not
  # - a conn in them: Elixir hides the `secret_key_base` in one, Erlang's
  #   formatters print it whole;
  # - the arguments of a call, such as the message of a `GenServer.call/3` that
  #   got no answer. The server stays, if it is a name or a pid;
  # - what a key was looked for in, or what was no map, struct or boolean:
  #   `conn.cookies.session` would show all cookies. Its form stays.
  @spec reason(term()) :: term()
  def reason(reason), do: reason(reason, 5)

  # `levels` is how many causes inside one another are counted anew.
  defp reason(reason, levels) do
    cond do
      not large?(reason) -> clean(reason)
      levels == 0 -> @hidden
      true -> outline(reason, levels - 1)
    end
  end

  # A client can send a body of any form, which stands in a reason such as
  # `{:badmatch, params}`. To go through a large one takes long, and so does
  # logging it.
  @large 50_000

  defp large?(term), do: :erts_debug.flat_size(term) > @large

  # Which error it is, and where it knows the form of its value, that.
  defp outline(%KeyError{key: key} = error, _levels), do: clean(%{error | key: if_small(key)})
  defp outline(%module{} = error, _levels) when module in @form_only, do: clean(error)
  defp outline(%Protocol.UndefinedError{} = error, _levels), do: clean(error)
  defp outline(%Plug.Conn.WrapperError{reason: reason}, levels), do: outline(reason, levels)
  defp outline(%module{}, _levels), do: {module, @hidden}
  defp outline({:badkey, key, term}, _levels), do: clean({:badkey, if_small(key), term})
  defp outline({tag, _term} = reason, _levels) when tag in [:badmap, :badfun], do: clean(reason)

  defp outline({reason, {module, fun, args}}, levels)
       when is_atom(module) and is_atom(fun) and length(args) >= 0,
       do: {reason(reason, levels), {module, fun, Enum.map(args, &argument/1)}}

  defp outline({reason, [{module, fun, args, location} | _] = stack}, levels)
       when is_frame(module, fun, args, location),
       do: {reason(reason, levels), stacktrace(stack)}

  defp outline(tuple, _levels) when is_tuple(tuple) and is_atom(elem(tuple, 0)),
    do: {elem(tuple, 0), @hidden}

  defp outline(reason, _levels) when is_atom(reason), do: reason
  defp outline(_reason, _levels), do: @hidden

  defp if_small(term), do: if(large?(term), do: @hidden, else: term)

  defp clean(%Plug.Conn{}), do: %Plug.Conn{}
  defp clean(%Plug.Conn.WrapperError{reason: reason}), do: clean(reason)

  defp clean(%ArgumentError{message: message} = error) when is_binary(message),
    do: %{error | message: without_value(message)}

  defp clean(%module{term: _} = error) when module in @form_only do
    case error do
      # A message that Elixir made from the term already.
      %KeyError{term: term} when term != nil -> %{error | term: form(term), message: nil}
      %{term: term} -> %{error | term: form(term)}
    end
  end

  # Not as a struct: Elixir 1.18 has no such field in it.
  defp clean(%{__struct__: Enum.OutOfBoundsError, enumerable: enumerable} = error),
    do: %{error | enumerable: form(enumerable)}

  # The message names the bytes from the wrong one on, which is the rest.
  defp clean(%UnicodeConversionError{message: message} = error) when is_binary(message),
    do: %{error | encoded: @hidden, message: message |> String.split(" at ") |> hd()}

  # `Exception.blame/3` puts the operands in it.
  defp clean(%ArithmeticError{} = error),
    do: %{error | message: "bad argument in arithmetic expression"}

  defp clean(%Protocol.UndefinedError{value: value} = error), do: %{error | value: form(value)}

  defp clean(%{__exception__: true, args: [_ | _] = args} = error) when length(args) > 0,
    do: %{error | args: Enum.map(args, fn _arg -> @hidden end)}

  defp clean({:badkey, key, term}), do: {:badkey, key, form(term)}
  defp clean({tag, term}) when tag in [:badmap, :badfun], do: {tag, form(term)}
  defp clean({tag, name, term}) when tag in [:badstruct, :badbool], do: {tag, name, form(term)}

  defp clean({:badarity, {fun, args}}) when is_function(fun) and length(args) >= 0,
    do: {:badarity, {fun, Enum.map(args, fn _arg -> @hidden end)}}

  defp clean(%module{} = struct),
    do: struct |> Map.from_struct() |> clean() |> Map.put(:__struct__, module)

  defp clean(%{} = map), do: Map.new(map, fn {key, value} -> {key, clean(value)} end)

  # With its stacktrace, as an exit has the crash of another process. A frame
  # counts only there: `{:error, :db, [], []}` has the same form.
  defp clean({reason, [{module, fun, args, location} | _] = stack} = tuple)
       when is_frame(module, fun, args, location) do
    if Enum.all?(location, &location?/1),
      do: {clean(reason), stacktrace(stack)},
      else: elements(tuple)
  end

  defp clean({module, fun, args} = tuple)
       when is_atom(module) and is_atom(fun) and length(args) >= 0 do
    # `{:error, :why, []}` has the same form, but is no function.
    if function_exported?(module, fun, length(args)),
      do: {module, fun, Enum.map(args, &argument/1)},
      else: elements(tuple)
  end

  defp clean(tuple) when is_tuple(tuple), do: elements(tuple)
  defp clean([head | tail]), do: [clean(head) | clean(tail)]
  defp clean(term), do: term

  # Two messages that Elixir makes, when an error is rescued, have the value in
  # them. What comes before it stays.
  defp without_value("construction of binary failed" <> _ = message) do
    [start] =
      Regex.run(~r/\Aconstruction of binary failed(: segment \d+ of type '\w+')?/, message,
        capture: :first
      )

    start
  end

  defp without_value("you attempted to apply a function" <> _ = message),
    do:
      Regex.replace(
        ~r{\A(you attempted.*?) on (?!a map/struct\. ).*}s,
        message,
        "\\1 on a value that is no module"
      )

  defp without_value(message), do: message

  # What a value is, without what is in it: the names of a map's keys, a
  # struct's module, a list or tuple as such.
  defp form(%Plug.Conn{}), do: %Plug.Conn{}

  defp form(%module{} = struct),
    do: struct |> Map.from_struct() |> form() |> Map.put(:__struct__, module)

  # Another key than an atom can be a value, such as a user's name.
  defp form(%{} = map),
    do: Map.new(map, fn {key, _value} -> {if(is_atom(key), do: key, else: @hidden), @hidden} end)

  defp form([]), do: []

  defp form(list) when is_list(list),
    do:
      if(Keyword.keyword?(list),
        do: Enum.map(list, fn {key, _} -> {key, @hidden} end),
        else: [@hidden]
      )

  defp form(tuple) when is_tuple(tuple), do: Tuple.duplicate(@hidden, tuple_size(tuple))
  defp form(term) when is_atom(term) or is_pid(term) or is_function(term), do: term
  defp form(_term), do: @hidden

  defp location?({key, _value}), do: key in [:file, :line, :error_info]
  defp location?(_other), do: false

  defp elements(tuple),
    do: tuple |> Tuple.to_list() |> Enum.map(&clean/1) |> List.to_tuple()

  defp argument(arg) when is_atom(arg) or is_pid(arg), do: arg
  defp argument({name, node} = arg) when is_atom(name) and is_atom(node), do: arg

  # The registry of `Registry`, not the key.
  defp argument({:via, module, {registry, _key}}) when is_atom(module) and is_atom(registry),
    do: {:via, module, {registry, @hidden}}

  defp argument(_arg), do: @hidden

  # The reason a plug's `init/1` failed with. What it holds is most often the
  # options, in many forms, so only what cannot be stays: which error it is,
  # the key that was missing, the server that gave no answer, and a message of
  # the plug's own application. One
  # of Elixir or a library, such as `Keyword.validate!/2`, shows the value.
  @spec init_reason(term(), Exception.stacktrace(), module()) :: term()
  def init_reason(%KeyError{key: key}, _stack, _plug), do: %KeyError{key: key, term: @hidden}

  # These name the variable or key that is not set, never a value.
  def init_reason(%System.EnvError{} = error, _stack, _plug), do: error

  def init_reason(%ArgumentError{} = error, [{Application, :fetch_env!, _, _} | _], _plug),
    do: error

  def init_reason(%File.Error{reason: reason}, _stack, _plug), do: {File.Error, reason}

  def init_reason(%module{__exception__: true} = error, stack, plug) do
    case error do
      # The option that a library found wrong, such as NimbleOptions.
      %{key: key} when is_atom(key) and key != nil -> {module, key, @hidden}
      _other -> if message_only?(error) and own?(stack, plug), do: error, else: {module, @hidden}
    end
  end

  def init_reason({:badkey, key, _map}, _stack, _plug), do: {:badkey, key, @hidden}

  # An atom, as another key can be the value of an option.
  def init_reason({:badkey, key}, _stack, _plug) when is_atom(key), do: {:badkey, key}

  # A call that failed, as an exit has it.
  def init_reason({why, {module, fun, args}}, stack, plug)
      when is_atom(module) and is_atom(fun) and length(args) >= 0,
      do: {init_reason(why, stack, plug), {module, fun, Enum.map(args, &argument/1)}}

  def init_reason(reason, _stack, _plug) when is_tuple(reason) and is_atom(elem(reason, 0)),
    do: {elem(reason, 0), @hidden}

  def init_reason(reason, _stack, _plug) when is_atom(reason), do: reason
  def init_reason(_reason, _stack, _plug), do: @hidden

  defp message_only?(%{message: message} = error),
    do: is_binary(message) and map_size(error) == 3

  defp message_only?(_error), do: false

  # Whether the plug raised it, or another module of its application. Without
  # one, as in a script, only the plug.
  defp own?([{module, _fun, _args, _location} | _rest], plug) do
    module == plug or
      match?({{:ok, app}, {:ok, app}}, {application(module), application(plug)})
  end

  defp own?(_stack, _plug), do: false

  defp application(module), do: :application.get_application(module)

  defp frame(module, fun, args, location) when is_list(args),
    do: frame(module, fun, length(args), location)

  defp frame(module, fun, arity, location),
    do: {module, fun, arity, List.keydelete(location, :error_info, 0)}
end
