defmodule Roadrunner.Plug.Dictionary do
  @moduledoc false
  # Over HTTP/1.1 a connection's requests run in one process, one after the
  # other. Each starts with a clean process dictionary, as if it had a process
  # of its own. Messages, timers and links are not cleared.

  # Roadrunner sets it anew for each request.
  @kept [:"$logger_metadata$"]

  @type snapshot :: [{term(), term()}]

  @spec snapshot() :: snapshot()
  def snapshot, do: Process.get()

  # Takes the dictionary back to `before`: what is new goes, what was changed
  # gets its value again. The random seed always goes, as the plug may have set
  # it, and one taken back would give the same numbers again.
  @spec restore(snapshot()) :: :ok
  def restore(before) do
    Process.delete(:rand_seed)

    for {key, value} <- Process.get(), not kept?(key) do
      case List.keyfind(before, key, 0) do
        nil -> Process.delete(key)
        {_key, ^value} -> value
        {_key, old} -> Process.put(key, old)
      end
    end

    :ok
  end

  # Roadrunner's own entries, one of them on a body that is not read to its
  # end, which it needs after the plug: `:"$roadrunner_..."`, `:roadrunner_...`
  # and `{:roadrunner_..., _}`.
  defp kept?(key) when key in @kept, do: true
  defp kept?(key) when is_atom(key), do: roadrunner?(key)

  defp kept?(key) when is_tuple(key) and tuple_size(key) > 0,
    do: is_atom(elem(key, 0)) and roadrunner?(elem(key, 0))

  defp kept?(_key), do: false

  defp roadrunner?(atom) do
    case Atom.to_string(atom) do
      "roadrunner" <> _ -> true
      "$roadrunner" <> _ -> true
      _other -> false
    end
  end
end
