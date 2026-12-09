defmodule Incremental.Mixfile do
  use Mix.Project

  def project do
    [
      app: :incremental,
      prune_code_paths: false,
      version: "0.1.0",
      deps: [],
      dialyzer: [incremental: true, internals: true, cutoff: true]
    ]
  end

  def application do
    [applications: [:logger]]
  end
end
