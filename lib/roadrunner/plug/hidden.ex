defmodule Roadrunner.Plug.Hidden do
  @moduledoc false
  # Options on their way to a supervisor, which prints a child's start
  # arguments in its reports: a fun prints as a fun, not as the password or
  # key in it.
  #
  # The fun has a module of its own because a supervisor keeps it. A fun can no
  # longer be called once its module has been loaded anew and the old version
  # purged, and the next restart of the listener would fail. Nothing here needs
  # to change, so an upgrade of this package does not load it anew.

  @spec hide(value) :: (-> value) when value: term()
  def hide(value), do: fn -> value end
end
