defmodule Cympho.MixProject do
  use Mix.Project

  def project do
    [
      app: :cympho,
      version: "0.1.0",
      elixir: "~> 1.19",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      aliases: aliases(),
      deps: deps(),
      dialyzer: [
        plt_add_apps: [:mix, :ex_unit],
        ignore_warnings: ".dialyzer_ignore.exs"
      ],
      listeners: [Phoenix.CodeReloader]
    ]
  end

  def application do
    [
      mod: {Cympho.Application, []},
      # :ssh backs the remote environment driver (Cympho.Workspaces.Drivers.Ssh).
      extra_applications: [:logger, :runtime_tools, :ssh, :os_mon]
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    [
      {:phoenix, "~> 1.8"},
      {:phoenix_ecto, "~> 4.4"},
      {:ecto_sql, "~> 3.10"},
      {:postgrex, ">= 0.0.0"},
      {:phoenix_html, "~> 4.1"},
      {:phoenix_live_view, "~> 1.1.33"},
      {:phoenix_live_reload, "~> 1.4", only: :dev},
      {:phoenix_live_dashboard, "~> 0.8"},
      {:esbuild, "~> 0.8", runtime: Mix.env() == :dev},
      {:tailwind, "~> 0.2"},
      {:swoosh, "~> 1.5"},
      {:finch, "~> 0.13"},
      {:sagents, "~> 0.21.8"},
      {:langchain, "~> 0.17.0"},
      {:gen_smtp, "~> 1.2"},
      # {:telegex, "~> 0.5"},
      {:telemetry_metrics, "~> 1.0"},
      {:telemetry_poller, "~> 1.0"},
      # Optional OTLP tracing is started explicitly only when configured.
      # Keep these out of the default application startup path so an absent or
      # broken collector can never prevent Cympho from booting.
      {:opentelemetry, "~> 1.7", runtime: false},
      {:opentelemetry_exporter, "~> 1.10", runtime: false},
      {:gettext, "~> 1.0"},
      {:jason, "~> 1.4"},
      {:yaml_elixir, "~> 2.9"},
      {:dns_cluster, "~> 0.1.1"},
      {:quantum, "~> 3.5"},
      {:bandit, "~> 1.5"},
      {:heroicons,
       github: "tailwindlabs/heroicons",
       tag: "v2.1.1",
       sparse: "optimized",
       app: false,
       compile: false,
       depth: 1},
      {:floki, ">= 0.30.0", only: :test},
      {:lazy_html, "~> 0.1", only: :test},
      {:argon2_elixir, "~> 4.0"},
      {:ex_aws, "~> 2.5"},
      {:ex_aws_s3, "~> 2.5"},
      {:sweet_xml, "~> 0.7"},
      {:file_system, "~> 1.0", only: [:dev, :test]},
      {:mock, "~> 0.3", only: :test},
      {:mdex, "~> 0.14"},
      {:sentry, "~> 10.0"},
      # Hackney is Sentry's default HTTP client at boot. Even with DSN unset
      # (no events sent), the SDK's Application.start/2 instantiates the
      # client, so the dep has to be available.
      {:hackney, "~> 1.20"},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev], runtime: false}
    ]
  end

  defp aliases do
    [
      setup: ["deps.get", "ecto.setup"],
      "ecto.setup": ["ecto.create", "ecto.migrate", "run priv/repo/seeds.exs"],
      "ecto.reset": ["ecto.drop", "ecto.setup"],
      "assets.setup": ["tailwind.install --if-missing", "esbuild.install --if-missing"],
      "assets.build": ["compile", "tailwind cympho", "esbuild cympho"],
      "assets.deploy": [
        "tailwind cympho --minify",
        "esbuild cympho --minify",
        "phx.digest"
      ],
      test: ["ecto.create --quiet", "ecto.migrate --quiet", "test"]
    ]
  end
end
