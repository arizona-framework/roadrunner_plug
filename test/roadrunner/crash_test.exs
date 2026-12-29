defmodule Roadrunner.Plug.CrashTest do
  use ExUnit.Case, async: true

  alias Roadrunner.Plug.Crash

  @conn %Plug.Conn{secret_key_base: "secret"}

  test "a stacktrace loses the first frame's arguments and the value that did not fit" do
    rest = [{M, :g, 1, [line: 2]}]
    location = [file: ~c"m.ex", line: 1]
    info = {:error_info, %{cause: {1, :binary, :type, "secret"}, module: :erl_erts_errors}}

    assert Crash.stacktrace([{M, :f, ["secret", 2], location} | rest]) ==
             [{M, :f, 2, location} | rest]

    assert Crash.stacktrace([{M, :f, 2, [info | location]} | rest]) ==
             [{M, :f, 2, location} | rest]

    assert Crash.stacktrace([]) == []
  end

  test "a reason keeps its values but no conn" do
    for reason <- [
          :badarg,
          {:badmatch, {:error, "why", [1 | 2]}},
          %ArgumentError{message: "why"},
          {:error, :why, ["a", 1]},
          # Has the form of a stacktrace's frame.
          {:badmatch, {:error, :db, [~c"08006"], []}},
          {:error, [{:error, :db, [~c"08006"], [code: 1]}]}
        ] do
      assert Crash.reason(reason) == reason
    end

    assert Crash.reason({:badmatch, [%{conn: @conn}]}) == {:badmatch, [%{conn: %Plug.Conn{}}]}
    assert Crash.reason(%BadMapError{term: @conn}) == %BadMapError{term: %Plug.Conn{}}
    assert Crash.reason({:badkey, :id, @conn}) == {:badkey, :id, %Plug.Conn{}}

    # As in the socket of a LiveView.
    assert Crash.reason({:badmatch, %URI{userinfo: %{conn: @conn}}}) ==
             {:badmatch, %URI{userinfo: %{conn: %Plug.Conn{}}}}
  end

  test "a key that is missing is named, with the form of what it was looked for in" do
    user = %URI{host: "secret"}
    cookies = %{"session" => "secret"}

    for {texts, fun} <- [
          {["key :naem not found", ":name", "Did you mean"],
           fn -> Function.identity(%{name: "secret"}).naem end},
          {["key :session not found", "%{redacted: :redacted}"],
           fn -> Function.identity(cookies).session end},
          {["key :nohost not found", "URI", "host"], fn -> Function.identity(user).nohost end},
          {["key :b not found", "a:"], fn -> Keyword.fetch!([a: "secret"], :b) end},
          {["key :id not found"], fn -> %{Function.identity(cookies) | id: 1} end},
          {["expected a map"], fn -> Map.put(Function.identity(["secret"]), :a, 1) end},
          {["expected a boolean"], fn -> Function.identity("secret") and true end},
          {["String.Chars not implemented"], fn -> "a #{Function.identity(cookies)}" end},
          {["Enumerable not implemented"],
           fn -> Enum.map(Function.identity({:a, "secret"}), & &1) end},
          {["bad argument in arithmetic"], fn -> Function.identity(cookies) + 1 end},
          {["encoding starting"], fn -> String.to_charlist("ok " <> <<255>> <> "secret") end},
          {["out of bounds error"], fn -> Enum.fetch!(Function.identity(cookies), 1) end},
          {["with arity 1 called with"], fn -> Function.identity(fn _ -> 1 end).("secret", 2) end}
        ] do
      {kind, reason, stack} = crash(fun)

      # As it is raised on, and as a tracker that has blamed it passes it on.
      {blamed, _} = Exception.blame(kind, reason, stack)

      for reason <- [Crash.reason(reason), Crash.reason(blamed)] do
        {shown, _} = Exception.blame(kind, reason, Crash.stacktrace(stack))
        text = Exception.format_banner(kind, shown, []) <> inspect(reason) <> inspect(shown)
        refute text =~ "secret"
        for part <- texts, part != "Did you mean" or is_struct(shown), do: assert(text =~ part)
      end
    end
  end

  # An app that rescues, counts or reports and raises again has turned
  # Erlang's reason into an exception.
  test "an exception that was rescued and raised again" do
    value = %{"session" => "secret"}

    rescued = fn fun ->
      try do
        fun.()
      rescue
        error -> error
      end
    end

    for fun <- [
          fn -> :ok = Function.identity({:error, :declined}) end,
          fn -> case Function.identity({:error, :declined}), do: (:ok -> 1) end,
          fn -> with :ok <- Function.identity({:error, :declined}), do: 1, else: (:no -> 2) end
        ] do
      error = rescued.(fun)
      assert Crash.reason(error) == error
      assert Exception.message(error) =~ "declined"
    end

    assert Crash.reason(%MatchError{term: {:ok, @conn}}) == %MatchError{term: {:ok, %Plug.Conn{}}}

    for {text, fun} <- [
          {"construction of binary failed: segment 2 of type 'binary'",
           fn -> "x" <> Function.identity(value) end},
          {"a function named :session on a value", fn -> Function.identity(value).session() end},
          {"a function on a value", fn -> Function.identity(value).session(1) end},
          {"a function on a value",
           fn -> apply(Function.identity("secret on a\nsecret"), :f, [1]) end}
        ] do
      error = rescued.(fun)
      assert Exception.message(error) =~ "secret"
      message = Exception.message(Crash.reason(error))
      assert message =~ text
      refute message =~ "secret"
      refute Crash.format(:error, error, []) =~ "secret"
    end

    # These have no value in them.
    for message <- [
          "mine",
          Exception.message(rescued.(fn -> Function.identity(%{f: 1}).f(1) end))
        ] do
      assert Crash.reason(%ArgumentError{message: message}).message == message
    end
  end

  # A client chooses the form and size of a body.
  test "of a large value only the kind of error stays" do
    deep = Enum.reduce(1..1_000_000, [], fn _, acc -> [acc] end)
    wide = Map.new(1..1_000_000, &{"key #{&1}", &1})
    long = Enum.to_list(1..1_000_000)
    stack = [{M, :f, ["secret"], [line: 1]}]

    for large <- [deep, wide, long] do
      assert Crash.reason({:badmatch, large}) == {:badmatch, :redacted}

      assert Crash.reason({:badkey, :id, large}) in [
               {:badkey, :id, [:redacted]},
               {:badkey, :id, %{redacted: :redacted}}
             ]

      assert Crash.reason(%KeyError{key: :id, term: large}).key == :id
      assert Crash.reason(%KeyError{key: large, term: nil}).key == :redacted
      assert Crash.reason({:badkey, large, %{}}) == {:badkey, :redacted, %{}}
      assert Crash.reason(%MatchError{term: large}) == {MatchError, :redacted}
      assert Crash.reason(%ArgumentError{message: large}) == {ArgumentError, :redacted}

      assert Crash.reason({{:badmatch, large}, stack}) ==
               {{:badmatch, :redacted}, [{M, :f, 1, [line: 1]}]}

      call = {:timeout, {GenServer, :call, [:server, large, 5000]}}
      assert Crash.reason(call) == {:timeout, {GenServer, :call, [:server, :redacted, :redacted]}}

      # Nested so deep that to count each level would take seconds.
      nested = Enum.reduce(1..20_000, {:why, large}, &{&2, {M, :f, [&1]}})
      assert {time, {{_, _}, {M, :f, [:redacted]}}} = :timer.tc(fn -> Crash.reason(nested) end)
      assert time < 2_000_000

      small = {{:badmatch, {:error, :declined}}, {M, :f, [large]}}
      assert Crash.reason(small) == {{:badmatch, {:error, :declined}}, {M, :f, [:redacted]}}

      assert Crash.format(:error, {:badmatch, large}, stack) =~
               "no match of right hand side value"
    end
  end

  test "a call that failed names the server, not the message" do
    for server <- [:no_such_server, spawn(fn -> :ok end), {:no_such_server, node()}] do
      {:exit, reason, _stack} = crash(fn -> GenServer.call(server, {:login, "secret"}) end)

      assert {_why, {GenServer, :call, [^server, :redacted, :redacted]}} = Crash.reason(reason)
      refute Exception.format(:exit, Crash.reason(reason), []) =~ "secret"
    end

    room = {:via, Registry, {CrashTest.Rooms, "secret"}}
    start_supervised!({Registry, keys: :unique, name: CrashTest.Rooms})
    {:exit, reason, _stack} = crash(fn -> GenServer.call(room, :hello) end)

    assert {:noproc,
            {GenServer, :call, [{:via, Registry, {CrashTest.Rooms, :redacted}}, :hello, _]}} =
             Crash.reason(reason)

    task = Task.async(fn -> Process.sleep(:infinity) end)
    {:exit, reason, _stack} = crash(fn -> Task.await(task, 0) end)
    assert Crash.reason(reason) == {:timeout, {Task, :await, [:redacted, :redacted]}}
    Task.shutdown(task, :brutal_kill)
  end

  test "an exit that has a crash with its stacktrace loses the arguments there" do
    assert Crash.reason({:function_clause, [{M, :f, ["secret"], [line: 1]}]}) ==
             {:function_clause, [{M, :f, 1, [line: 1]}]}

    assert Crash.reason({:badarg, [{M, :f, 2, [error_info: %{cause: "secret"}]}]}) ==
             {:badarg, [{M, :f, 2, []}]}

    # No frame, though it looks like one.
    assert Crash.reason({:a, :b, [1 | 2], []}) == {:a, :b, [1 | 2], []}
  end

  test "a wrong argument of Erlang's own functions is explained without its value" do
    for {text, fun} <- [
          {"1st argument: not a textual representation of an integer",
           fn -> String.to_integer(Function.identity("secret")) end},
          {"1st argument: the table identifier does not refer to an existing ETS table",
           fn -> :ets.lookup(:no_such_table, "secret") end},
          {"argument error", fn -> "x" <> Function.identity(%{key: "secret"}) end},
          # No module.
          {"argument error", fn -> Function.identity("secret").trim() end},
          {"argument error", fn -> Function.identity("secret").trim(1) end},
          {"Error", fn -> Function.identity(%{key: "secret"}).missing() end}
        ] do
      {kind, reason, stack} = crash(fun)
      message = Crash.format(kind, reason, stack)
      assert message =~ text
      refute message =~ "secret"
    end
  end

  defmodule OptionError do
    defexception [:message, :key, :value]
  end

  test "of the reason of a plug's init/1 only what cannot be its options stays" do
    opts = [key: "secret"]

    for {kept, init} <- [
          {"key :id not found", fn -> Keyword.fetch!(opts, :id) end},
          {"KeyError", fn -> Map.new(opts).id end},
          {":id", fn -> Map.fetch!(Map.new(opts), :id) end},
          {"badmatch", fn -> :ok = Function.identity(opts) end},
          {"ArgumentError", fn -> Keyword.validate!(opts, [:id]) end},
          {"Protocol.UndefinedError", fn -> Enum.map({:opts, opts}, & &1) end},
          {"", fn -> Function.identity("secret") and true end},
          {":no_such_key", fn -> Application.fetch_env!(:roadrunner_plug, :no_such_key) end},
          {":enoent", fn -> File.read!("/secret") end},
          {"NO_SUCH_VARIABLE", fn -> System.fetch_env!("NO_SUCH_VARIABLE") end},
          # A library's message.
          {"ArgumentError", fn -> Plug.SSL.init(exclude: "secret") end},
          {":no_such_server", fn -> GenServer.call(:no_such_server, opts) end},
          # The form of NimbleOptions.
          {":port", fn -> raise OptionError, message: "secret", key: :port, value: "secret" end},
          {"the key is too short", fn -> raise ArgumentError, "the key is too short" end},
          {"", fn -> throw(opts) end}
        ] do
      {kind, reason, stack} = crash(init)
      reason = Crash.init_reason(reason, stack, __MODULE__)
      text = inspect(reason) <> Exception.format_banner(kind, reason, [])
      assert text =~ kept
      refute text =~ "secret"
    end
  end

  defp crash(fun) do
    fun.()
  catch
    kind, reason -> {kind, reason, __STACKTRACE__}
  end
end
