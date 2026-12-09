defmodule Dialyxir.InternalsTest do
  use ExUnit.Case

  alias Dialyxir.Internals

  @moduletag :tmp_dir

  defp beam(dir, lines) do
    forms =
      for line <- lines do
        {:ok, tokens, _} = :erl_scan.string(String.to_charlist(line))
        {:ok, form} = :erl_parse.parse_form(tokens)
        form
      end

    {:ok, module, binary} = :compile.forms(forms, [:debug_info])
    path = Path.join(dir, "#{module}.beam")
    File.write!(path, binary)
    String.to_charlist(path)
  end

  defp analysis(dir) do
    callee = beam(dir, ["-module(callee).", "-export([one/0]).", "one() -> 1."])

    caller =
      beam(dir, ["-module(caller).", "-export([run/0]).", "run() -> 2 = callee:one()."])

    plt = String.to_charlist(Path.join(dir, "callee.plt"))
    _ = :dialyzer.run(analysis_type: :plt_build, files: [callee], output_plt: plt)
    [check_plt: false, init_plt: plt, files: [caller], warnings: [:unknown]]
  end

  test "gives the same warnings as the public API", %{tmp_dir: dir} do
    args = analysis(dir)
    warnings = Internals.run(args)

    assert Enum.any?(warnings, &match?({:warn_matching, _, _}, &1))
    assert warnings == :dialyzer.run(args)
  end

  test "does not decode the PLT to check its kind", %{tmp_dir: dir} do
    args = analysis(dir)

    assert kind_checks(fn -> :dialyzer.run(args) end) > 0
    assert kind_checks(fn -> Internals.run(args) end) == 0
  end

  defp kind_checks(fun) do
    check = {:dialyzer_cplt, :is_cplt, 1}
    {:module, _} = :code.ensure_loaded(:dialyzer_cplt)
    1 = :erlang.trace_pattern(check, true, [:call_count])

    try do
      fun.()
      {:call_count, count} = :erlang.trace_info(check, :call_count)
      count
    after
      :erlang.trace_pattern(check, false, [:call_count])
    end
  end

  test "reports errors as the public API does", %{tmp_dir: dir} do
    args = analysis(dir)
    File.write!(args[:init_plt], "not a PLT")

    assert catch_throw(Internals.run(args)) == catch_throw(:dialyzer.run(args))
  end
end
