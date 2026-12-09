defmodule Dialyxir.ResultCacheTest do
  use ExUnit.Case

  import ExUnit.CaptureIO, only: [capture_io: 1]

  alias Dialyxir.ResultCache

  @moduletag :tmp_dir

  defp counting_dialyze do
    counter = :counters.new(1, [])

    dialyze = fn _args ->
      :counters.add(counter, 1, 1)
      [:a_warning]
    end

    {dialyze, fn -> :counters.get(counter, 1) end}
  end

  defp run(args, cache, dialyze) do
    capture_io(fn -> send(self(), {:result, ResultCache.run(args, cache, dialyze)}) end)
    assert_received {:result, result}
    result
  end

  defp compile(lines) do
    forms =
      for line <- lines do
        {:ok, tokens, _} = :erl_scan.string(String.to_charlist(line))
        {:ok, form} = :erl_parse.parse_form(tokens)
        form
      end

    {:ok, :fixture, beam} = :compile.forms(forms, [:debug_info])
    beam
  end

  defp put_chunk(beam, id, data) do
    {:ok, :fixture, chunks} = :beam_lib.all_chunks(beam)
    {:ok, rebuilt} = :beam_lib.build_module(List.keystore(chunks, id, 0, {id, data}))
    rebuilt
  end

  test "reuses the warnings while the inputs are unchanged", %{tmp_dir: dir} do
    beam = Path.join(dir, "a.beam")
    File.write!(beam, "one")
    cache = Path.join(dir, "results")
    args = [files: [String.to_charlist(beam)], warnings: [:unknown]]
    {dialyze, calls} = counting_dialyze()

    assert run(args, cache, dialyze) == [:a_warning]
    assert run(args, cache, dialyze) == [:a_warning]
    assert calls.() == 1

    File.write!(beam, "two")
    run(args, cache, dialyze)
    assert calls.() == 2

    run(Keyword.put(args, :warnings, [:unknown, :underspecs]), cache, dialyze)
    assert calls.() == 3
  end

  test "a classic PLT is an input, an incremental PLT is not", %{tmp_dir: dir} do
    plt = Path.join(dir, "deps.plt")
    File.write!(plt, "one")
    {dialyze, calls} = counting_dialyze()
    classic = [init_plt: String.to_charlist(plt), files: []]
    incremental = [{:analysis_type, :incremental} | classic]

    run(classic, Path.join(dir, "classic"), dialyze)
    run(incremental, Path.join(dir, "incremental"), dialyze)
    File.write!(plt, "two")
    run(classic, Path.join(dir, "classic"), dialyze)
    run(incremental, Path.join(dir, "incremental"), dialyze)

    assert calls.() == 3
  end

  test "the order of the files does not matter", %{tmp_dir: dir} do
    beams = for name <- ["a.beam", "b.beam"], do: Path.join(dir, name)
    Enum.each(beams, &File.write!(&1, &1))
    cache = Path.join(dir, "results")
    {dialyze, calls} = counting_dialyze()
    files = Enum.map(beams, &String.to_charlist/1)

    run([files: files], cache, dialyze)
    run([files: Enum.reverse(files)], cache, dialyze)

    assert calls.() == 1
  end

  test "only a beam's debug info is an input", %{tmp_dir: dir} do
    beam = Path.join(dir, "fixture.beam")
    original = compile(["-module(fixture).", "-export([a/0]).", "a() -> 1."])
    File.write!(beam, original)
    cache = Path.join(dir, "results")
    args = [files: [String.to_charlist(beam)]]
    {dialyze, calls} = counting_dialyze()

    run(args, cache, dialyze)
    File.write!(beam, put_chunk(original, ~c"ExCk", "rewritten"))
    run(args, cache, dialyze)
    assert calls.() == 1

    File.write!(beam, compile(["-module(fixture).", "-export([a/0]).", "a() -> 2."]))
    run(args, cache, dialyze)
    assert calls.() == 2
  end

  test "runs Dialyzer every time without a cache file" do
    {dialyze, calls} = counting_dialyze()
    run([files: []], nil, dialyze)
    run([files: []], nil, dialyze)
    assert calls.() == 2
  end
end
