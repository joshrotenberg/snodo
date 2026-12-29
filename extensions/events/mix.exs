defmodule Snodo.Extensions.Events.MixProject do
  use Mix.Project

  # The Events extension is available as a path dependency during development.
  def project do
    [
      app: :snodo_events,
      version: "0.0.0",
      elixir: "~> 1.18",
      deps: [
        {:snodo, path: "../.."},
        {:credo, "~> 1.7.19", only: [:dev, :test], runtime: false},
        {:dialyxir, "~> 1.4.7", only: [:dev, :test], runtime: false}
      ],
      dialyzer: [plt_add_apps: [:mix, :ex_unit], plt_local_path: "priv/plts"],
      test_ignore_filters: [~r{^test/fixtures/}],
      aliases: [
        quality: [
          "hex.audit",
          "format --check-formatted",
          "compile --warnings-as-errors",
          "credo --strict",
          "test --warnings-as-errors --raise"
        ],
        "quality.types": ["dialyzer --force-check --format short --list-unused-filters"]
      ]
    ]
  end

  def application, do: [extra_applications: [:crypto]]

  def cli do
    [preferred_envs: [quality: :test, "quality.types": :dev]]
  end
end
