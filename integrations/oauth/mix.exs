defmodule Snodo.OAuth.MixProject do
  use Mix.Project

  # release-please bumps the version between these markers.
  # x-release-please-start-version
  @version "0.5.0"
  # x-release-please-end
  @source_url "https://github.com/joshrotenberg/snodo"

  def project do
    [
      app: :snodo_oauth,
      version: @version,
      elixir: "~> 1.18",
      start_permanent: Mix.env() == :prod,
      description:
        "OAuth 2.1 authorization server, resource server plugs, and client flows for MCP",
      source_url: @source_url,
      package: [
        licenses: ["MIT"],
        links: %{"GitHub" => @source_url, "Changelog" => @source_url <> "/blob/main/CHANGELOG.md"},
        files: ~w(lib mix.exs README.md LICENSE .formatter.exs)
      ],
      docs: [
        logo: "../../assets/svg/snodo-icon-color.svg",
        favicon: "../../assets/svg/snodo-icon-color.svg",
        main: "readme",
        extras: ["README.md"],
        source_ref: "v#{@version}",
        source_url_pattern: "#{@source_url}/blob/v#{@version}/integrations/oauth/%{path}#L%{line}"
      ],
      elixirc_paths: elixirc_paths(Mix.env()),
      dialyzer: [
        # ex_unit for the fake servers under test/support, which the test
        # environment compiles.
        plt_add_apps: [:ex_unit, :inets, :mix],
        plt_local_path: "priv/plts",
        flags: [:unmatched_returns, :error_handling]
      ],
      aliases: aliases(),
      deps: deps()
    ]
  end

  def cli do
    [preferred_envs: [quality: :test, "quality.types": :dev, "example.oauth": :dev]]
  end

  # :inets supplies the JWKS fetcher's HTTP client; :ssl and :public_key
  # supply peer verification for it.
  def application do
    [extra_applications: [:inets, :logger, :public_key, :ssl]]
  end

  defp deps do
    [
      snodo_dep(:snodo, "../.."),
      {:plug, "~> 1.20"},
      {:jose, "~> 1.11"},
      {:mint, "~> 1.12.1"},
      # The integration tests drive Snodo.Transport.Plug on a real Bandit
      # listener. Neither is needed at runtime.
      {:snodo_plug, path: "../plug", only: [:dev, :test]},
      {:bandit, "~> 1.13", only: [:dev, :test]},
      {:credo, "~> 1.7.19", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4.7", only: [:dev, :test], runtime: false},
      {:ex_doc, "~> 0.40", only: :dev, runtime: false}
    ]
  end

  defp aliases do
    [
      quality: [
        "hex.audit",
        "format --check-formatted",
        "compile --warnings-as-errors",
        "credo --strict",
        "test --warnings-as-errors --raise",
        "example.oauth"
      ],
      "example.oauth": [&run_oauth_examples/1],
      "example.oauth.resource_server": ["run ../../examples/33_oauth_resource_server.exs --check"],
      "example.oauth.authorization_server": [
        "run ../../examples/37_oauth_authorization_server.exs --check"
      ],
      "quality.types": ["dialyzer --force-check --format short --list-unused-filters"]
    ]
  end

  defp run_oauth_examples([]) do
    mix = System.find_executable("mix") || Mix.raise("mix executable was not found")
    env = [{"MIX_ENV", Atom.to_string(Mix.env())}]

    for task <- ["example.oauth.resource_server", "example.oauth.authorization_server"] do
      case System.cmd(mix, [task],
             env: env,
             into: IO.stream(:stdio, :line),
             stderr_to_stdout: true
           ) do
        {_output, 0} -> :ok
        {_output, status} -> Mix.raise("#{task} failed with status #{status}")
      end
    end
  end

  defp run_oauth_examples(_args), do: Mix.raise("usage: mix example.oauth")

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_env), do: ["lib"]

  # Inside this repository the snodo packages are path dependencies. Hex does
  # not accept those, so publishing sets SNODO_HEX=1 to depend on the released
  # packages instead. All snodo packages share one version.
  defp snodo_dep(app, path) do
    if System.get_env("SNODO_HEX") == "1",
      do: {app, "~> " <> @version},
      else: {app, path: path}
  end
end
