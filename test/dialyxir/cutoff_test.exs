defmodule Dialyxir.CutoffTest do
  use ExUnit.Case

  import ExUnit.CaptureIO, only: [capture_io: 1]

  alias Dialyxir.Cutoff

  @moduletag :tmp_dir

  defp a(opts \\ []) do
    exports =
      Enum.join(
        ["f/1"] ++ if(opts[:no_g], do: [], else: ["g/0"]) ++ if(opts[:h], do: ["h/0"], else: []),
        ", "
      )

    """
    -module(a).
    -export([#{exports}]).
    -export_type([t/0]).
    -type t() :: #{opts[:type] || "ok | error"}.
    -callback run(#{opts[:callback_arg] || "integer()"}) -> t().
    -spec f(#{opts[:spec_arg] || "integer()"}) -> t().
    f(N) when is_integer(N), N > 0 -> ok;
    f(_) -> error.
    #{if opts[:no_g], do: "", else: "-spec g() -> integer().\ng() -> 1.\n"}#{if opts[:h], do: "h() -> 2.\n", else: ""}
    """
  end

  @others [
    b: """
    -module(b).
    -export([use_f/0, use_g/0]).
    -spec use_f() -> a:t().
    use_f() -> a:f(1).
    use_g() -> a:g() + 1.
    """,
    c: """
    -module(c).
    -behaviour(a).
    -export([run/1]).
    run(N) when is_integer(N) -> a:f(N).
    """,
    d: """
    -module(d).
    -behaviour(a).
    -export([run/1]).
    run(N) when is_integer(N) -> ok.
    """,
    e: """
    -module(e).
    -export([id/1]).
    -spec id(a:t()) -> a:t().
    id(X) -> X.
    """,
    g: """
    -module(g).
    -export([call_h/0]).
    call_h() -> a:h().
    """
  ]

  defp compile(dir, source) do
    forms =
      source
      |> String.split(~r/\.\n/)
      |> Enum.reject(&(String.trim(&1) == ""))
      |> Enum.map(fn form ->
        {:ok, tokens, _} = :erl_scan.string(String.to_charlist(form <> "."))
        {:ok, parsed} = :erl_parse.parse_form(tokens)
        parsed
      end)

    {:ok, module, beam} = :compile.forms(forms, [:debug_info])
    path = Path.join(dir, "#{module}.beam")
    File.write!(path, beam)
    {module, String.to_charlist(path)}
  end

  defp args(dir, beams) do
    [
      check_plt: false,
      init_plt: String.to_charlist(Path.join(dir, "base.plt")),
      files: Map.values(beams),
      warnings: [:unknown]
    ]
  end

  # Runs early cutoff and a normal analysis on the same files and returns both, with
  # early cutoff's output.
  defp both(dir, beams) do
    args = args(dir, beams)

    output =
      capture_io(fn ->
        send(self(), {:cutoff, Cutoff.run(args, dir: Path.join(dir, "cutoff"))})
      end)

    assert_received {:cutoff, cutoff}
    {Enum.sort(cutoff), Enum.sort(:dialyzer.run(args)), output}
  end

  defp build_plt(dir, files) do
    {_, base} = compile(dir, "-module(base).\n-export([x/0]).\nx() -> 1.\n")
    plt = String.to_charlist(Path.join(dir, "base.plt"))
    _ = :dialyzer.run(analysis_type: :plt_build, files: [base | files], output_plt: plt)
  end

  defp project(dir),
    do: Map.new([compile(dir, a()) | for({_, source} <- @others, do: compile(dir, source))])

  test "gives the warnings of a normal analysis through a sequence of edits", %{tmp_dir: dir} do
    build_plt(dir, [])
    beams = project(dir)
    {cutoff, normal, output} = both(dir, beams)
    assert cutoff == normal
    assert output =~ "full analysis"

    steps = [
      {"spec only", Map.put(beams, :a, a(spec_arg: "atom()"))},
      {"type only", Map.put(beams, :a, a(type: "ok"))},
      {"callback only", Map.put(beams, :a, a(callback_arg: "atom()"))},
      {"remove a called function", Map.put(beams, :a, a(no_g: true))},
      {"add a function only called as unknown", Map.put(beams, :a, a(no_g: true, h: true))},
      {"delete a module", beams |> Map.put(:a, a(no_g: true, h: true)) |> Map.delete(:b)},
      {"delete a used module", beams |> Map.delete(:a) |> Map.delete(:b)},
      {"add it back", Map.delete(beams, :b)}
    ]

    for {label, files} <- steps do
      files =
        Map.new(files, fn {m, file} ->
          {m, if(is_binary(file), do: elem(compile(dir, file), 1), else: file)}
        end)

      {cutoff, normal, output} = both(dir, files)
      assert cutoff == normal, label
      assert output =~ "modules changed", "#{label}: #{output}"
      refute output =~ "failed", "#{label}: #{output}"
    end
  end

  # An umbrella's deps PLT holds its apps' modules as they were when the PLT was built, so a
  # normal analysis still sees a function that an edit has since removed.
  test "gives the warnings of a normal analysis when the PLT holds the project's modules", %{
    tmp_dir: dir
  } do
    beams = project(dir)
    build_plt(dir, Map.values(beams))
    {cutoff, normal, _} = both(dir, beams)
    assert cutoff == normal

    for {label, files} <- [
          {"remove a called function", Map.put(beams, :a, a(no_g: true))},
          {"delete a used module", Map.delete(beams, :a)},
          {"add it back", beams}
        ] do
      files =
        Map.new(files, fn {m, file} ->
          {m, if(is_binary(file), do: elem(compile(dir, file), 1), else: file)}
        end)

      {cutoff, normal, output} = both(dir, files)
      assert cutoff == normal, label
      assert output =~ "modules changed", "#{label}: #{output}"
      refute output =~ "failed", "#{label}: #{output}"
    end
  end

  test "runs a full analysis when a quarter of the modules changed", %{tmp_dir: dir} do
    build_plt(dir, [])
    beams = project(dir)
    _ = both(dir, beams)

    edited =
      for {m, source} <- @others,
          m in [:b, :c],
          into: %{},
          do: compile(dir, source <> "extra() -> ok.\n")

    {cutoff, normal, output} =
      both(dir, beams |> Map.merge(edited) |> Map.put(:a, elem(compile(dir, a(type: "ok")), 1)))

    assert cutoff == normal
    assert output =~ "full analysis"
  end

  test "is not used without Dialyzer's record definitions" do
    assert Dialyxir.Cutoff.Dialyzer.records("/nonexistent/dialyzer.hrl") == :error
  end
end
