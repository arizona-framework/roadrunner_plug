defmodule Roadrunner.PhoenixTest.MixProject do
  use Mix.Project

  # The tests with a real Phoenix, in a project of their own: Phoenix brings
  # websock_adapter, which lists roadrunner_plug as an optional dependency. In
  # roadrunner_plug itself, Mix warns that it has the name of a dependency.
  def project do
    [
      app: :roadrunner_plug_phoenix_test,
      version: "0.0.0",
      elixir: "~> 1.18",
      elixirc_paths: ["test/support"],
      deps: [
        # In place of the one from Hex that websock_adapter names.
        {:roadrunner_plug, path: "..", override: true},
        {:phoenix, "1.8.19"},
        # The first release that knows Roadrunner, for the socket test.
        {:websock_adapter, "0.7.2"},
        {:jason, "1.4.5"}
      ]
    ]
  end

  def application, do: [extra_applications: [:inets]]
end
