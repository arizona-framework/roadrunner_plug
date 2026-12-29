defmodule Roadrunner.Plug.SSLDataTest do
  # What a plug gets of the connection holds none of the listener's options:
  # `:ssl` keeps the private key and the password among them.
  use ExUnit.Case, async: false

  alias Roadrunner.Plug.TestPlug

  @password "S3cr3tPassw0rd"
  @charlist String.to_charlist(@password)
  @items [
    :protocol,
    :selected_cipher_suite,
    :selected_group,
    :ecc,
    :sni_hostname,
    :session_id,
    :session_resumption,
    :srp_username
  ]

  setup_all do
    key = fn -> :public_key.generate_key({:rsa, 2048, 65537}) end

    chain = fn ->
      %{root: [key: key.(), digest: :sha256], peer: [key: key.(), digest: :sha256]}
    end

    %{server_config: config, client_config: client} =
      :public_key.pkix_test_data(%{server_chain: chain.(), client_chain: chain.()})

    dir =
      Path.join(
        System.tmp_dir!(),
        "roadrunner_plug_ssl_data_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    {type, der} = config[:key]
    decoded = :public_key.der_decode(type, der)
    # `privateExponent` of the record, as `:ssl` holds a key it has decoded.
    exponent = elem(decoded, 4)

    files = [keyfile: Path.join(dir, "key.pem"), certfile: Path.join(dir, "cert.pem")]
    File.write!(files[:keyfile], :public_key.pem_encode([{type, der, :not_encrypted}]))

    File.write!(
      files[:certfile],
      :public_key.pem_encode([{:Certificate, config[:cert], :not_encrypted}])
    )

    {:ok,
     inline: Keyword.take(config, [:key, :cert]),
     files: files,
     der: der,
     exponent: exponent,
     client: client}
  end

  for source <- [:inline, :files], version <- [:"tlsv1.2", :"tlsv1.3"] do
    test "holds no key, #{source}, #{version}", context do
      source = unquote(source)
      name = :"ssl_data_#{source}_#{unquote(version)}"

      start_supervised!(
        {Roadrunner.Plug,
         [plug: {TestPlug, report: self()}, port: 0, name: name, scheme: :https] ++
           [password: @password] ++ context[source]}
      )

      {:ok, sock} =
        :ssl.connect(
          ~c"127.0.0.1",
          Roadrunner.Plug.port(name),
          [active: false, verify: :verify_none, versions: [unquote(version)]],
          5000
        )

      :ok = :ssl.send(sock, "GET /info HTTP/1.1\r\nhost: localhost\r\nconnection: close\r\n\r\n")
      assert_receive {:info, %{ssl_data: data}}, 5000

      assert data[:protocol] == unquote(version)
      # Which secret is there comes first: it says more than a list of items.
      assert found(data, context) == []
      assert Keyword.keys(data) -- @items == []
    end
  end

  defp found(data, %{der: der, exponent: exponent}) do
    for {item, value} <- data,
        term <- terms(value),
        secret = secret(term, der, exponent),
        uniq: true do
      {item, secret}
    end
  end

  defp secret(exponent, _der, exponent), do: :decoded_key
  defp secret(der, der, _exponent), do: :key
  defp secret(term, _der, _exponent) when term in [@password, @charlist], do: :password
  defp secret(_term, _der, _exponent), do: nil

  # The term and all it holds, a fun's environment too.
  defp terms(term) when is_list(term), do: [term | walk(term)]
  defp terms(term) when is_tuple(term), do: [term | term |> Tuple.to_list() |> walk()]
  defp terms(term) when is_map(term), do: [term | term |> Map.to_list() |> walk()]

  defp terms(term) when is_function(term) do
    {:env, env} = :erlang.fun_info(term, :env)
    [term | terms(env)]
  end

  # `:ssl` packs the session with `term_to_binary/1`, the decoded key in it.
  defp terms(<<131, _::binary>> = packed) do
    [packed | packed |> :erlang.binary_to_term() |> terms()]
  rescue
    ArgumentError -> [packed]
  end

  defp terms(term), do: [term]

  defp walk([head | tail]), do: terms(head) ++ walk(tail)
  defp walk([]), do: []
  defp walk(tail), do: terms(tail)
end
