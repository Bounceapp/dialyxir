defmodule Dialyxir.Cutoff do
  @moduledoc false

  import Dialyxir.Output
  alias Dialyxir.Cutoff.Dialyzer, as: D

  # Early cutoff (`dialyzer: [cutoff: true]`), a classic analysis that re-analyses only what
  # an edit affects. A full run stores, for each project module, its results in the PLT
  # tables, its warnings and its call edges. A later run re-analyses the modules whose debug
  # info changed, with every module they share a function-level call cycle with, then, wave
  # by wave, the callers of each function whose result changed (all dependents when types,
  # callbacks or exported types changed). Every other module keeps its stored warnings.
  #
  # Warnings matched full runs in every case tried, but a stored result can differ from a
  # full run's for a recursive type at Dialyzer's depth limit, because callers are solved
  # against their callees' final results; `--full` runs a full analysis and reports any
  # difference from the stored results.

  @version 3
  @supported_dialyzer [{5, 1}, {5, 2}, {5, 3}, {5, 4}, {6, 0}]

  @doc """
  Returns the warnings of a classic analysis, as `:dialyzer.run/1` does. Falls back to a
  normal run when `args` are not a classic analysis, on untested Dialyzer versions, and on
  any error.
  """
  def run(args, opts) do
    with true <- supported?(args), {:ok, layouts} <- D.records() do
      {pid, ref} = spawn_monitor(__MODULE__, :analyse_and_exit, [args, layouts, opts])

      receive do
        {:DOWN, ^ref, :process, ^pid, {:result, {:ok, warnings}}} ->
          warnings

        {:DOWN, ^ref, :process, ^pid, reason} ->
          info("Early cutoff failed, running a full analysis: " <> failure(reason))
          _ = File.rm_rf(opts[:dir])
          Dialyxir.Internals.run(args)
      end
    else
      _ -> Dialyxir.Internals.run(args)
    end
  end

  # Runs in its own process, which traps exits and owns the PLT tables.
  @doc false
  @spec analyse_and_exit(keyword(), map(), keyword()) :: no_return()
  def analyse_and_exit(args, layouts, opts) do
    result =
      try do
        {:ok, analyse(args, layouts, opts)}
      catch
        kind, reason -> {:error, {kind, reason, __STACKTRACE__}}
      end

    exit({:result, result})
  end

  defp failure({:result, {:error, {kind, reason, stacktrace}}}) do
    if System.get_env("DIALYXIR_DEBUG"),
      do: Exception.format(kind, reason, stacktrace),
      else: Exception.format_banner(kind, reason)
  end

  defp failure(reason), do: inspect(reason)

  defp supported?(args) do
    with true <- args[:analysis_type] in [nil, :succ_typings] and args[:check_plt] == false,
         true <- is_list(args[:init_plt]) and is_list(args[:files]),
         _ = Application.load(:dialyzer),
         vsn when is_list(vsn) <- Application.spec(:dialyzer, :vsn),
         [major, minor | _] <- vsn |> to_string() |> String.split("."),
         {major, ""} <- Integer.parse(major),
         {minor, ""} <- Integer.parse(minor) do
      {major, minor} in @supported_dialyzer
    else
      _ -> false
    end
  end

  defp analyse(args, layouts, opts) do
    dir = opts[:dir]
    plt_file = to_string(args[:init_plt])
    options = D.options(layouts, args)
    plt_hash = timed("hash the deps PLT", fn -> hash_file(plt_file) end)

    dialyzer =
      {Application.spec(:dialyzer, :vsn), :code.lib_dir(:dialyzer),
       :erlang.system_info(:otp_release)}

    plt =
      timed("load the deps PLT", fn ->
        D.load_plt(layouts, plt_file, Path.join(dir, "plt"), {dialyzer, plt_hash})
      end)

    key = {@version, dialyzer, System.version(), normalize(args), plt_hash}
    state = timed("read the state", fn -> read_state(Path.join(dir, "state"), key) end)
    files = args[:files] |> Enum.uniq() |> Enum.sort()

    raw =
      timed("hash debug info", fn ->
        files
        |> Task.async_stream(&{&1, D.debug_info(&1)}, timeout: :infinity)
        |> Map.new(fn {:ok, {file, {mod, md5}}} -> {mod, {file, md5}} end)
      end)

    {state, warnings} =
      cond do
        state == nil -> full(layouts, plt, raw, options, key, nil)
        opts[:full] -> full(layouts, plt, raw, options, key, state)
        many_changed?(raw, state) -> full(layouts, plt, raw, options, key, state)
        true -> partial(layouts, plt, raw, options, state)
      end

    timed("write the state", fn ->
      D.write_atomically(Path.join(dir, "state"), :erlang.term_to_binary(state))
    end)

    timed("final warnings", fn -> D.final_warnings(warnings, options.error_location) end)
  end

  # Prints how long `fun` took when DIALYXIR_DEBUG is set.
  defp timed(label, fun) do
    {us, result} = :timer.tc(fun)

    if System.get_env("DIALYXIR_DEBUG"),
      do: info("  #{label}: #{Float.round(us / 1_000_000, 2)} s")

    result
  end

  defp hash_file(file), do: :crypto.hash(:sha256, File.read!(file))

  # Map iteration order differs between VMs, so lists of options arrive in any order.
  defp normalize(args) do
    for {key, value} <- Keyword.drop(args, [:files, :init_plt, :check_plt]), into: %{} do
      if is_list(value), do: {key, Enum.sort(value)}, else: {key, value}
    end
  end

  defp read_state(file, key) do
    with {:ok, binary} <- File.read(file),
         %{key: ^key} = state <- :erlang.binary_to_term(binary) do
      state
    else
      _ -> nil
    end
  rescue
    ArgumentError -> nil
  end

  defp encode(term), do: :erlang.term_to_binary(term, compressed: 1)
  defp decode(nil), do: nil
  defp decode(binary), do: :erlang.binary_to_term(binary)

  ## Full run

  defp full(layouts, plt, raw, options, key, previous) do
    mods = Map.keys(raw)
    info("Early cutoff: full analysis of #{length(mods)} modules")
    in_plt = :dialyzer_plt.all_modules(plt)
    deps_rows = D.rows(layouts, plt, Enum.filter(mods, &:sets.is_element(&1, in_plt)))

    # Debug info hashes and call edges are computed alongside the analysis; a module whose
    # debug info is unchanged keeps the edges stored by the previous run.
    extra =
      Task.async(fn ->
        raw
        |> Task.async_stream(
          fn {m, {file, md5}} ->
            old = previous && previous.modules[m]

            if old && old.raw == md5,
              do: {m, {old.decoded, old.edges}},
              else: {m, {D.decoded_md5(file), encode(D.edges(file))}}
          end,
          timeout: :infinity
        )
        |> Map.new(fn {:ok, pair} -> pair end)
      end)

    files = raw |> Map.values() |> Enum.map(&elem(&1, 0))
    {warnings, mod_deps} = D.analyse(layouts, plt, files, options.legal)
    extra = Task.await(extra, :infinity)
    rows = D.rows(layouts, plt, mods)

    modules =
      Map.new(mods, fn m ->
        {decoded, edges} = extra[m]

        {m,
         %{
           raw: elem(raw[m], 1),
           decoded: decoded,
           edges: edges,
           rows: encode(rows[m]),
           warnings: Map.get(warnings, m, []),
           deps_rows: if(Map.has_key?(deps_rows, m), do: encode(deps_rows[m]))
         }}
      end)

    if previous, do: report_drift(previous, modules, mod_deps)
    groups = timed("function-level groups", fn -> groups(modules, MapSet.new(mods)) end)
    state = %{key: key, modules: modules, mod_deps: mod_deps, groups: groups}
    {state, all_warnings(modules)}
  end

  # Modules that neither changed nor depend on a changed module should get the results the
  # previous runs stored.
  # A partial run spends about as long per changed module on bookkeeping (decoding debug
  # info, call edges, resets, comparisons) as on analysis, which a full run skips or overlaps.
  # When a quarter of the modules changed (a new worktree, a large branch switch), a full run
  # is faster.
  defp many_changed?(raw, state) do
    changed =
      Enum.count(raw, fn {m, {_, md5}} ->
        state.modules[m] == nil or state.modules[m].raw != md5
      end)

    removed = Enum.count(state.modules, fn {m, _} -> not Map.has_key?(raw, m) end)
    4 * (changed + removed) > map_size(raw)
  end

  defp report_drift(previous, modules, mod_deps) do
    changed =
      for {m, entry} <- modules,
          previous.modules[m] == nil or previous.modules[m].raw != entry.raw,
          do: m

    affected = dependents(changed, mod_deps)

    differing =
      for {m, entry} <- modules,
          not MapSet.member?(affected, m),
          old = previous.modules[m],
          (old.rows != entry.rows and iface(decode(old.rows)) != iface(decode(entry.rows))) or
            Enum.sort(old.warnings) != Enum.sort(entry.warnings),
          do: m

    if differing != [] do
      info(
        "Early cutoff: the full analysis differs from the stored results in #{length(differing)} modules: " <>
          inspect(Enum.take(differing, 5))
      )
    end
  end

  defp dependents(mods, mod_deps) do
    Stream.iterate({mods, MapSet.new(mods)}, fn {frontier, seen} ->
      next =
        for m <- frontier,
            c <- Map.get(mod_deps, m, []),
            not MapSet.member?(seen, c),
            uniq: true,
            do: c

      {next, MapSet.union(seen, MapSet.new(next))}
    end)
    |> Enum.find(fn {frontier, _} -> frontier == [] end)
    |> elem(1)
  end

  ## Partial run

  defp partial(layouts, plt, raw, options, state) do
    candidates =
      for {m, {_, md5}} <- raw, state.modules[m] == nil or state.modules[m].raw != md5, do: m

    fresh =
      timed("decode debug info of #{length(candidates)} modules", fn ->
        candidates
        |> Task.async_stream(fn m -> {m, D.decoded_md5(elem(raw[m], 0))} end, timeout: :infinity)
        |> Map.new(fn {:ok, pair} -> pair end)
      end)

    changed =
      for m <- candidates, state.modules[m] == nil or state.modules[m].decoded != fresh[m], do: m

    removed = for m <- Map.keys(state.modules), not Map.has_key?(raw, m), do: m

    new_edges =
      timed("call edges of #{length(changed)} modules", fn ->
        changed
        |> Task.async_stream(fn m -> {m, encode(D.edges(elem(raw[m], 0)))} end,
          timeout: :infinity
        )
        |> Map.new(fn {:ok, pair} -> pair end)
      end)

    modules =
      Enum.reduce(candidates, Map.drop(state.modules, removed), fn m, acc ->
        entry =
          acc[m] || %{raw: nil, decoded: nil, rows: nil, warnings: [], deps_rows: nil, edges: nil}

        Map.put(acc, m, %{
          entry
          | raw: elem(raw[m], 1),
            decoded: fresh[m],
            edges: new_edges[m] || entry.edges
        })
      end)

    # Every project module's stored results go into the PLT; removed modules get back the
    # rows the deps PLT had for them, as a normal run would see.
    timed("insert stored results", fn ->
      state.modules
      |> Enum.chunk_every(64)
      |> Task.async_stream(
        fn entries ->
          Enum.each(entries, fn {_m, e} -> D.insert_rows(layouts, plt, decode(e.rows)) end)
        end,
        timeout: :infinity
      )
      |> Stream.run()
    end)

    reset(layouts, plt, removed, state.modules)

    project = MapSet.new(Map.keys(raw))

    # Groups depend only on call edges, so they are recomputed only when a changed module's
    # edges differ or a module was removed.
    edges_changed? =
      removed != [] or
        Enum.any?(
          changed,
          &(state.modules[&1] == nil or state.modules[&1].edges != new_edges[&1])
        )

    groups =
      if edges_changed?,
        do: timed("function-level groups", fn -> groups(modules, project) end),
        else: state.groups

    first = close(changed ++ MapSet.to_list(callers(removed, state.mod_deps, project)), groups)

    ctx = %{
      layouts: layouts,
      plt: plt,
      raw: raw,
      options: options,
      project: project,
      groups: groups
    }

    {modules, mod_deps, analysed, waves} = wave(ctx, {modules, state.mod_deps}, first, nil, 0, 0)

    info(
      "Early cutoff: #{length(changed)} modules changed, #{analysed} analysed in #{waves} waves"
    )

    state = %{state | modules: modules, mod_deps: mod_deps, groups: groups}
    {state, all_warnings(modules)}
  end

  defp wave(ctx, {modules, mod_deps}, todo, by_mfa, analysed, waves) do
    if MapSet.size(todo) == 0 do
      {modules, mod_deps, analysed, waves}
    else
      analyse_wave(ctx, {modules, mod_deps}, todo, by_mfa, analysed, waves)
    end
  end

  defp analyse_wave(ctx, {modules, mod_deps}, todo, by_mfa, analysed, waves) do
    mods = MapSet.to_list(todo)
    timed("reset #{length(mods)} modules", fn -> reset(ctx.layouts, ctx.plt, mods, modules) end)
    files = Enum.map(mods, &elem(ctx.raw[&1], 0))

    {warnings, new_deps} =
      timed("analyse #{length(mods)} modules", fn ->
        D.analyse(ctx.layouts, ctx.plt, files, ctx.options.legal)
      end)

    rows = timed("read results", fn -> D.rows(ctx.layouts, ctx.plt, mods) end)

    empty = %{info: [], contracts: [], callbacks: [], types: [], exported_types: []}

    {changes, modules} =
      timed("compare and store results", fn ->
        encoded = Map.new(mods, &{&1, encode(rows[&1])})

        # Equal bytes mean equal results; only differing bytes need the canonical comparison.
        changes =
          for m <- mods,
              encoded[m] != modules[m].rows,
              c = changes(decode(modules[m].rows) || empty, rows[m]),
              c != {[], false},
              into: %{},
              do: {m, c}

        modules =
          Enum.reduce(mods, modules, fn m, acc ->
            Map.update!(acc, m, &%{&1 | rows: encoded[m], warnings: Map.get(warnings, m, [])})
          end)

        {changes, modules}
      end)

    mod_deps = update_deps(mod_deps, todo, new_deps)
    # Typings and contracts are read by a function's callers; types, callbacks and exported
    # types by every module that depends on the module.
    whole = for {m, {_, true}} <- changes, do: m
    mfas = for {_, {list, _}} <- changes, mfa <- list, do: mfa

    by_mfa =
      if mfas != [] and by_mfa == nil,
        do: timed("callers by function", fn -> callers_by_mfa(modules) end),
        else: by_mfa

    by_function = for mfa <- mfas, m <- Map.get(by_mfa || %{}, mfa, []), into: MapSet.new(), do: m

    next =
      whole
      |> callers(mod_deps, ctx.project)
      |> MapSet.union(by_function)
      |> MapSet.difference(todo)
      |> Enum.to_list()
      |> close(ctx.groups)

    wave(ctx, {modules, mod_deps}, next, by_mfa, analysed + length(mods), waves + 1)
  end

  # Removes a module's stored rows from the PLT and puts back the rows the deps PLT had for
  # it (an umbrella's deps PLT holds its apps as they were when the PLT was built).
  defp reset(_layouts, _plt, [], _modules), do: :ok

  defp reset(layouts, plt, mods, modules) do
    entries = Enum.map(mods, &modules[&1])
    deps_rows = for e <- entries, e && e.deps_rows, do: decode(e.deps_rows)
    stored = for e <- entries, e && e.rows, do: decode(e.rows)
    _ = D.delete_rows(layouts, plt, mods, stored ++ deps_rows)
    Enum.each(deps_rows, &D.insert_rows(layouts, plt, &1))
  end

  # What changed between two modules' rows: MFAs whose success typing or contract changed,
  # and whether anything keyed by module (types, callbacks, exported types) did.
  defp changes(old, new) do
    keyed = fn rows -> Map.new(rows, &{elem(&1, 0), canon(&1)}) end

    mfas =
      for t <- [:info, :contracts],
          {a, b} = {keyed.(old[t]), keyed.(new[t])},
          key <- Enum.uniq(Map.keys(a) ++ Map.keys(b)),
          a[key] != b[key],
          uniq: true,
          do: key

    {mfas, iface(%{old | info: [], contracts: []}) != iface(%{new | info: [], contracts: []})}
  end

  # Callback lists follow map iteration order.
  defp iface(nil), do: nil

  defp iface(rows),
    do: canon(%{rows | callbacks: for({m, cbs} <- rows.callbacks, do: {m, Enum.sort(cbs)})})

  # Dicts with equal contents can differ in layout, and contract constraints follow map
  # iteration order. Contract forms keep their locations, so a moved spec counts as changed.
  # The PLT stores dicts, matched here by their record.
  @dialyzer {:no_opaque, canon: 1}
  defp canon({:dict, _, _, _, _, _, _, _, _} = d),
    do: d |> :dict.to_list() |> Enum.map(&canon/1) |> Enum.sort()

  defp canon({:contract, pairs, args, forms}),
    do:
      {:contract,
       Enum.map(pairs, fn {t, cs} -> {canon(t), cs |> Enum.map(&canon/1) |> Enum.sort()} end),
       canon(args), forms}

  defp canon(t) when is_tuple(t),
    do: t |> Tuple.to_list() |> Enum.map(&canon/1) |> List.to_tuple()

  defp canon(l) when is_list(l), do: Enum.map(l, &canon/1)
  defp canon(m) when is_map(m), do: Map.new(m, fn {k, v} -> {canon(k), canon(v)} end)
  defp canon(x), do: x

  defp callers(mods, mod_deps, project) do
    for m <- mods,
        caller <- Map.get(mod_deps, m, []),
        MapSet.member?(project, caller),
        into: MapSet.new(),
        do: caller
  end

  defp callers_by_mfa(modules) do
    for {m, entry} <- modules,
        {_from, {cm, _, _} = to} <- decode(entry.edges) || [],
        cm != m,
        reduce: %{} do
      acc -> Map.update(acc, to, [m], &[m | &1])
    end
  end

  defp update_deps(mod_deps, analysed, new_deps) do
    kept =
      Map.new(mod_deps, fn {callee, callers} ->
        {callee, Enum.reject(callers, &MapSet.member?(analysed, &1))}
      end)

    Map.merge(kept, new_deps, fn _callee, a, b -> Enum.uniq(a ++ b) end)
  end

  # Modules that share a function-level call cycle, from the stored call edges: module => group.
  defp groups(modules, project) do
    graph = :digraph.new()

    for {_m, entry} <- modules,
        {from, {cm, _, _} = to} <- decode(entry.edges) || [],
        MapSet.member?(project, cm) do
      :digraph.add_vertex(graph, from)
      :digraph.add_vertex(graph, to)
      :digraph.add_edge(graph, from, to)
    end

    cycles = :digraph_utils.cyclic_strong_components(graph)
    :digraph.delete(graph)

    for scc <- cycles,
        mods = scc |> Enum.map(&elem(&1, 0)) |> Enum.uniq(),
        length(mods) > 1,
        reduce: %{} do
      acc ->
        group = mods |> Enum.flat_map(&Map.get(acc, &1, [&1])) |> Enum.uniq()
        Enum.reduce(group, acc, &Map.put(&2, &1, group))
    end
  end

  defp close(mods, groups), do: mods |> Enum.flat_map(&Map.get(groups, &1, [&1])) |> MapSet.new()

  defp all_warnings(modules), do: Enum.flat_map(modules, fn {_, entry} -> entry.warnings end)
end
