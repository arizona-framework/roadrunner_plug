# Contributing to Roadrunner.Plug

How to report a bug, request a feature and submit your changes is in the
[contributing guide of arizona-framework](https://github.com/arizona-framework/.github/blob/main/CONTRIBUTING.md).
This page has what is special here.

## Setup

You need Erlang/OTP 27 or later and Elixir 1.18 or later. `.tool-versions`
has the versions to develop with (install via
[mise](https://mise.jdx.dev/) or [asdf](https://asdf-vm.com/)).

```bash
git clone https://github.com/arizona-framework/roadrunner_plug.git
cd roadrunner_plug
mix deps.get
```

## Workflow

Run these before every commit and before pushing. CI runs the same
checks:

- `mix format --check-formatted`
- `mix compile --warnings-as-errors`
- `mix test --warnings-as-errors`, and the same in `phoenix_test` after `mix deps.get`
- `mix docs --warnings-as-errors`
- `mix deps.unlock --check-unused`
- `mix hex.build`
