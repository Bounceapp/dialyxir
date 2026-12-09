defmodule Dialyxir.Cutoff.Dialyzer do
  @moduledoc false

  # Calls into Dialyzer below its public API for Dialyxir.Cutoff. Record layouts are read
  # from dialyzer.hrl at runtime; without that file, `records/1` returns :error and
  # Dialyxir.Cutoff falls back to a normal run.

  @tables [:info, :contracts, :callbacks, :types, :exported_types]
  @by_mfa [:info, :contracts, :exported_types]

  def records(hrl \\ Path.join(:code.lib_dir(:dialyzer), "src/dialyzer.hrl")) do
    if File.exists?(hrl) do
      layouts =
        Map.new([:analysis, :options, :plt], fn name ->
          {name, Record.extract(name, from: hrl)}
        end)

      {:ok, layouts}
    else
      :error
    end
  rescue
    _ -> :error
  end

  def field(layouts, record, tuple, name) do
    elem(tuple, index(layouts, record, name))
  end

  defp index(layouts, record, name) do
    1 + Enum.find_index(layouts[record], fn {field, _} -> field == name end)
  end

  defp new_record(layouts, record, values) do
    fields =
      for {name, default} <- layouts[record] do
        Keyword.get_lazy(values, name, fn -> default |> Code.eval_quoted() |> elem(0) end)
      end

    List.to_tuple([record | fields])
  end

  @doc """
  Options Dialyzer would use for `args`: legal warnings and error location. The PLT path is
  a placeholder that does not exist, so that building the options does not decode the PLT.
  """
  def options(layouts, args) do
    args =
      args
      |> Keyword.drop([:files, :init_plt, :check_plt])
      |> Keyword.put(:init_plt, ~c"/nonexistent/dialyxir.plt")

    case :dialyzer_options.build([report_mode: :quiet, erlang_mode: true] ++ args) do
      {:error, message} ->
        throw({:dialyzer_error, message})

      options ->
        %{
          legal: field(layouts, :options, options, :legal_warnings),
          error_location: field(layouts, :options, options, :error_location)
        }
    end
  end

  ## PLT

  def tables(layouts, plt), do: Map.new(@tables, &{&1, field(layouts, :plt, plt, &1)})

  @doc """
  Loads the classic PLT at `file`, from `copy` when it was made from the same PLT (`key`).
  Otherwise reads the PLT with Dialyzer, which checks that it fits this Dialyzer, and
  writes `copy`: every table split into compressed chunks, read back in parallel.
  """
  def load_plt(layouts, file, copy, key) do
    case read_copy(copy, key) do
      {:ok, chunks} ->
        plt_from_chunks(layouts, chunks)

      :error ->
        plt = :dialyzer_cplt.from_file(String.to_charlist(file))
        write_copy(copy, key, layouts, plt)
        plt
    end
  end

  defp read_copy(copy, key) do
    with {:ok, binary} <- File.read(copy),
         %{key: ^key, tables: chunks} <- :erlang.binary_to_term(binary) do
      {:ok, chunks}
    else
      _ -> :error
    end
  rescue
    ArgumentError -> :error
  end

  defp write_copy(copy, key, layouts, plt) do
    parts = 4 * System.schedulers_online()

    chunks =
      for {name, tab} <- tables(layouts, plt) do
        rows = :ets.tab2list(tab)

        encoded =
          rows
          |> Enum.chunk_every(max(div(length(rows), parts), 1))
          |> Task.async_stream(&:erlang.term_to_binary(&1, compressed: 1), timeout: :infinity)
          |> Enum.map(fn {:ok, binary} -> binary end)

        {name, :ets.info(tab, :compressed), encoded}
      end

    write_atomically(copy, :erlang.term_to_binary(%{key: key, tables: chunks}))
  end

  defp plt_from_chunks(layouts, chunks) do
    tabs =
      Map.new(chunks, fn {name, compressed?, encoded} ->
        options =
          [:public, write_concurrency: true] ++ if(compressed?, do: [:compressed], else: [])

        tab = :ets.new(name, options)

        encoded
        |> Task.async_stream(&:ets.insert(tab, :erlang.binary_to_term(&1)), timeout: :infinity)
        |> Stream.run()

        {name, tab}
      end)

    new_record(layouts, :plt, Map.to_list(tabs))
  end

  def write_atomically(path, binary) do
    File.mkdir_p!(Path.dirname(path))
    tmp = path <> ".tmp"
    File.write!(tmp, binary)
    File.rename!(tmp, path)
  end

  @doc """
  Each module's rows in the PLT tables, with one pass over each table keyed by MFA. Info
  and contracts are keyed by MFA, types and callbacks by module, exported types are
  {{M, Name, Arity}}.
  """
  def rows(layouts, plt, mods) do
    tabs = tables(layouts, plt)
    empty = Map.new(@by_mfa, &{&1, []})

    by_mfa =
      Map.new(@by_mfa, fn t ->
        rows =
          if length(mods) <= 64, do: select_rows(tabs[t], mods), else: fold_rows(tabs[t], mods)

        {t, Enum.group_by(rows, fn row -> row |> elem(0) |> elem(0) end)}
      end)

    Map.new(mods, fn m ->
      rows = Map.new(empty, fn {t, []} -> {t, Enum.sort(Map.get(by_mfa[t], m, []))} end)

      {m,
       Map.merge(rows, %{
         callbacks: :ets.lookup(tabs.callbacks, m),
         types: :ets.lookup(tabs.types, m)
       })}
    end)
  end

  # Rows whose key is an MFA-like {Module, _, _} of one of `mods`, matched inside ETS.
  defp select_rows(tab, mods) do
    key = {:element, 1, :"$1"}

    spec =
      for m <- mods do
        guard =
          {:andalso, {:is_tuple, key},
           {:andalso, {:==, {:tuple_size, key}, 3}, {:"=:=", {:element, 1, key}, m}}}

        {:"$1", [guard], [:"$1"]}
      end

    :ets.select(tab, spec)
  end

  defp fold_rows(tab, mods) do
    set = MapSet.new(mods)

    :ets.foldl(
      fn row, acc ->
        case elem(row, 0) do
          {m, _, _} -> if MapSet.member?(set, m), do: [row | acc], else: acc
          _ -> acc
        end
      end,
      [],
      tab
    )
  end

  def insert_rows(layouts, plt, rows) do
    tabs = tables(layouts, plt)
    for t <- @tables, do: :ets.insert(tabs[t], rows[t])
  end

  # Deletes the given rows' keys, and everything keyed by the modules.
  def delete_rows(layouts, plt, mods, rows_list) do
    tabs = tables(layouts, plt)

    for rows <- rows_list, t <- @by_mfa, row <- rows[t], do: :ets.delete(tabs[t], elem(row, 0))
    for m <- mods, t <- [:types, :callbacks], do: :ets.delete(tabs[t], m)
  end

  ## Analysis

  @doc """
  Analyses `files` against `plt`, which keeps their results. Returns the warnings by
  module, unknown functions and types included (as dialyzer_cl:unknown_warnings_by_module/1),
  and the module dependencies Dialyzer reports (calls, types, behaviours).
  """
  def analyse(layouts, plt, files, legal) do
    parent = self()

    analysis =
      new_record(layouts, :analysis,
        type: :succ_typings,
        files: files,
        start_from: :byte_code,
        plt: plt,
        solvers: [],
        timing: System.get_env("DIALYXIR_DEBUG") == "timing"
      )

    Process.flag(:trap_exit, true)
    pid = spawn_link(fn -> :dialyzer_analysis_callgraph.start(parent, legal, analysis) end)

    collect(pid, legal, %{
      warnings: [],
      ext_calls: [],
      ext_types: [],
      mod_deps: :dict.new(),
      cserver: nil
    })
  end

  defp collect(pid, legal, acc) do
    receive do
      {^pid, :warnings, w} -> collect(pid, legal, %{acc | warnings: acc.warnings ++ w})
      {^pid, :ext_calls, calls} -> collect(pid, legal, %{acc | ext_calls: calls})
      {^pid, :ext_types, types} -> collect(pid, legal, %{acc | ext_types: types})
      {^pid, :mod_deps, deps} -> collect(pid, legal, %{acc | mod_deps: deps})
      {^pid, :cserver, cserver, _plt} -> collect(pid, legal, %{acc | cserver: cserver})
      {^pid, :done, _plt, _doc_plt} -> finish(acc, legal)
      {:EXIT, ^pid, reason} when reason != :normal -> throw({:dialyzer_error, inspect(reason)})
      {^pid, _, _} -> collect(pid, legal, acc)
    end
  end

  defp finish(acc, legal) do
    unknown =
      if :ordsets.is_element(:warn_unknown, legal) do
        functions =
          for {mfa, info = {_, _, {mod, _, _} = from}} <- acc.ext_calls,
              not :dialyzer_codeserver.is_member_meta_info(from, acc.cserver),
              do: {mod, {:warn_unknown, info, {:unknown_function, mfa}}}

        types =
          for {mfa, info = {_, _, {mod, _, _}}} <- acc.ext_types,
              do: {mod, {:warn_unknown, info, {:unknown_type, mfa}}}

        Enum.sort(functions) ++ Enum.sort(types)
      else
        []
      end

    if acc.cserver, do: :dialyzer_codeserver.delete(acc.cserver)

    by_module =
      Enum.group_by(
        Enum.map(acc.warnings, fn {_, {_, _, from}, _} = w -> {module(from), w} end) ++ unknown,
        &elem(&1, 0),
        &elem(&1, 1)
      )

    {by_module, Map.new(:dict.to_list(acc.mod_deps))}
  end

  defp module({m, _, _}), do: m
  defp module(m) when is_atom(m), do: m

  @doc "As dialyzer_cl:process_warnings/1 and set_warning_id/2."
  def final_warnings(warnings, error_location) do
    warnings
    |> List.keysort(2)
    |> List.keysort(1)
    |> Enum.dedup()
    |> Enum.map(fn {tag, {file, location, _}, message} ->
      location =
        case {location, error_location} do
          {{line, _column}, :line} -> line
          _ -> location
        end

      {tag, {file, location}, message}
    end)
  end

  ## Modules

  @doc "{module, md5 of the debug info chunk}."
  def debug_info(file) do
    {:ok, {mod, [{_, chunk}]}} = :beam_lib.chunks(file, [~c"Dbgi"])
    {mod, :erlang.md5(chunk)}
  end

  @doc """
  md5 of the decoded debug info. Equal decoded debug info means Dialyzer gets the same
  input; the chunk's bytes can differ between compiles of the same code.
  """
  def decoded_md5(file) do
    {:ok, {_, [{_, chunk}]}} = :beam_lib.chunks(file, [~c"Dbgi"])
    chunk |> :erlang.binary_to_term() |> :erlang.term_to_binary([:deterministic]) |> :erlang.md5()
  end

  @doc """
  The call edges Dialyzer's call graph gets from a module
  (dialyzer_callgraph:scan_core_tree/2), with each fun replaced by the top-level function
  that contains it.
  """
  def edges(file) do
    {:ok, core} = :dialyzer_utils.get_core_from_beam(file)
    {tree, _} = :cerl_trees.label(:cerl.from_records(core), 1)
    mod = :cerl.concrete(:cerl.module_name(tree))

    owner =
      for {var, fun} <- :cerl.module_defs(tree),
          {name, arity} = :cerl.var_name(var),
          label <- fun_labels(fun),
          into: %{},
          do: {label, {mod, name, arity}}

    callgraph = :dialyzer_callgraph.new()

    try do
      {_vertices, edges} = :dialyzer_callgraph.scan_core_tree(tree, callgraph)
      resolve = &if(is_integer(&1), do: Map.fetch!(owner, &1), else: &1)
      for {a, b} <- edges, ra = resolve.(a), rb = resolve.(b), ra != rb, uniq: true, do: {ra, rb}
    after
      :dialyzer_callgraph.delete(callgraph)
    end
  end

  defp fun_labels(node) do
    :cerl_trees.fold(
      fn n, acc -> if :cerl.type(n) == :fun, do: [:cerl_trees.get_label(n) | acc], else: acc end,
      [],
      node
    )
  end
end
