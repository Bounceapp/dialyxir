defmodule Mix.Tasks.Dialyzer do
  @shortdoc "Runs dialyzer with default or project-defined flags."

  @moduledoc """
  This task compiles the mix project, creates a PLT with dependencies if needed and runs `dialyzer`. Much of its behavior can be managed in configuration as described below.

  If executed outside of a mix project, it will build the core PLT files and exit.

  ## Command line options

    * `--no-compile` - do not compile even if needed
    * `--no-check` - do not perform (quick) check to see if PLT needs update
    * `--force-check` - force PLT check also if lock file is unchanged useful
      when dealing with local deps.
    * `--ignore-exit-status` - display warnings but do not halt the VM or
      return an exit status code
    * `--list-unused-filters` - list unused ignore filters useful for CI. do
      not use with `mix do`.
    * `--plt` - only build the required PLT(s) and exit
    * `--format <name>`        - Specify the format for the warnings, can be specified multiple times to print warnings multiple times in different output formats. Defaults to `dialyxir`.
      * `--format short`       - format the warnings in a compact format, suitable for ignore file using Elixir term format.
      * `--format raw`         - format the warnings in format returned before Dialyzer formatting
      * `--format dialyxir`    - format the warnings in a pretty printed format (default)
      * `--format dialyzer`    - format the warnings in the original Dialyzer format
      * `--format github`      - format the warnings in the Github Actions message format
      * `--format ignore_file` - format warnings as `{file, warning_type}` entries for an Elixir term ignore file
      * `--format ignore_file_strict` - format warnings as `{file, warning_description}` entries for an Elixir term ignore file.
    * `--quiet` - suppress all informational messages
    * `--quiet-with-result` - suppress all informational messages except for the final result message
    * `--no-cache` - run the analysis even if nothing changed since the last run (see "Result cache" below)
    * `--full` - with early cutoff on, analyse every module (see "Early cutoff" below)
    * `--incremental` / `--no-incremental` - use Dialyzer's incremental mode (OTP 26+), overriding
      the `:incremental` config. See "Incremental mode" below.

  Warning flags passed to this task are passed on to `:dialyzer` - e.g.

      mix dialyzer --unmatched_returns

  ## Configuration

  All configuration is included under a dialyzer key in the mix project keyword list.

  ### Flags

  You can specify any `dialyzer` command line argument with the :flags keyword.

  Dialyzer supports a number of warning flags used to enable or disable certain kinds of analysis features. Until version 0.4, `dialyxir` used by default the additional warning flags shown in the example below. However some of these create warnings that are often more confusing than helpful, particularly to new users of Dialyzer. As of 0.4, there are no longer any flags used by default. To get the old behavior, specify them in your Mix project file. For compatibility reasons you can use either the `-Wwarning` convention of the dialyzer CLI, or (preferred) the `WarnOpts` atoms supported by the [API](http://erlang.org/doc/man/dialyzer.html#gui-1).  e.g.

  ```elixir
  def project do
    [
      app: :my_app,
      version: "0.0.1",
      deps: deps,
      dialyzer: [flags: ["-Wunmatched_returns", :error_handling, :underspecs]]
    ]
  end
  ```

  ### PLT Configuration

  The task will build a PLT with default core Erlang applications: `:erts :kernel :stdlib :crypto` and re-use this core file in multiple projects - another core file is created for Elixir.

  OTP application dependencies are (transitively) added to your project's PLT by default. The applications added are the same as you would see displayed with the command `mix app.tree`. There is also a `:plt_add_deps` option you can set to control the dependencies added. The following options are supported:

  * `:apps_direct` - Only Direct OTP runtime application dependencies - not the entire tree
  * `:app_tree` - Transitive OTP runtime application dependencies e.g. `mix app.tree` (default)

  ```
  def project do
    [
      app: :my_app,
      version: "0.0.1",
      deps: deps,
      dialyzer: [plt_add_deps: :apps_direct, plt_add_apps: [:wx]]
    ]
  end
  ```

  You can also configure applications to include in the PLT more directly:

  * `dialyzer: :plt_add_apps` - applications to include
  *in addition* to the core applications and project dependencies.

  * `dialyzer: :plt_ignore_apps` - applications to ignore from the list of core
  applications and dependencies.

  * `dialyzer: :plt_apps` - a list of applications to include that will replace the default,
  include all the apps you need e.g.

  ### Other Configuration

  * `dialyzer: :plt_file` - Deprecated - specify the PLT file name to create and use - default is to create one in the project's current build environment (e.g. _build/dev/) specific to the Erlang/Elixir version used. Note that use of this key in version 0.4 or later will produce a deprecation warning - you can silence the warning by providing a pair with key :no_warn e.g. `plt_file: {:no_warn,"filename"}`.

  * `dialyzer: :plt_local_path` - specify the PLT directory name to create and use - default is the project's current build environment (e.g. `_build/dev/`).

  * `dialyzer: :plt_core_path` - specify an alternative to `MIX_HOME` to use to store the Erlang and Elixir core files.

  * `dialyzer: :ignore_warnings` - specify file path to filter well-known warnings.

  ### Incremental mode

  With `dialyzer: [incremental: true]` (or `--incremental`), Dialyxir uses Dialyzer's incremental
  mode, available on OTP 26 and later. Dialyzer then keeps a single PLT that holds the project and
  all of its dependencies, along with the warnings found in each module. A later run re-analyses
  only the modules that changed and the modules that depend on them, and returns the stored
  warnings for the rest.

  The first run analyses everything, so it takes about as long as building the classic PLTs.
  The PLT is written next to the classic one, as a `.iplt` file named after the project's app.
  Only the project's own modules are reported on. `--plt` builds the PLT without printing
  warnings, and `--no-check` and `--force-check` have no effect.

  ### Dialyzer internals

  With `dialyzer: [internals: true]`, Dialyxir calls Dialyzer below its public API where that
  is faster. A classic analysis then skips Dialyzer's PLT kind check, which decodes the whole
  PLT twice before loading it. On Dialyzer versions other than 5.1 to 6.x (OTP 26 to 29), and
  on any Dialyzer error, Dialyxir uses the public API. The `DIALYXIR_INTERNALS` environment
  variable (`true` or `false`) overrides the setting.

  ### Early cutoff

  With `dialyzer: [cutoff: true]`, a classic analysis re-analyses only what an edit affects.
  This calls Dialyzer below its public API. The first run analyses every module and stores
  each module's results, warnings and call edges next to the PLT. A later run re-analyses the
  modules whose code changed, then, wave by wave, the callers of every function whose
  inferred type or spec changed, and reuses the stored warnings for the rest.

  The warnings matched a full analysis in every case tested, but a stored result can differ
  from a full analysis's for a recursive type at Dialyzer's depth limit. `--full` runs a full
  analysis and prints a line when its results differ from the stored ones, as does the first
  run after the options, the deps PLT or the Dialyzer version change. A run where a quarter or
  more of the modules changed is a full analysis too, because that is faster.
  On Dialyzer versions other than 5.1 to 6.0 (OTP 26 to 29), and on any error, Dialyxir runs
  a normal analysis. The `DIALYXIR_CUTOFF` environment variable (`true` or `false`) overrides
  the setting.

  ### Result cache

  After each analysis, Dialyxir stores Dialyzer's warnings next to the PLT, with a fingerprint
  of what produced them: the Dialyzer and OTP versions, the options, the debug info of the
  analysed beam files (the only part Dialyzer reads) and the classic PLT. When the next run has the same fingerprint,
  Dialyxir reuses the stored warnings and skips the analysis. Ignore files and output formats
  still apply on every run. `--no-cache` always runs the analysis.
  """

  use Mix.Task
  import System, only: [user_home!: 0]
  import Dialyxir.Output
  alias Dialyxir.Project
  alias Dialyxir.Plt
  alias Dialyxir.Dialyzer

  defmodule Build do
    @shortdoc "Build the required PLT(s) and exit."

    @moduledoc """
    This task compiles the mix project and creates a PLT with dependencies if needed.
    It is equivalent to running `mix dialyzer --plt`

    ## Command line options

    * `--no-compile` - do not compile even if needed.
    """
    use Mix.Task

    def run(args) do
      Mix.Tasks.Dialyzer.run(["--plt" | args])
    end
  end

  defmodule Clean do
    @shortdoc "Delete PLT(s) and exit."

    @moduledoc """
    This task deletes PLT files and hash files.

    ## Command line options

      * `--all` - delete also core PLTs.
    """
    use Mix.Task

    @command_options [all: :boolean]
    def run(args) do
      {opts, _, _dargs} = OptionParser.parse(args, strict: @command_options)
      Mix.Tasks.Dialyzer.clean(opts)
    end
  end

  @default_warnings [:unknown]

  @old_options [
    halt_exit_status: :boolean
  ]

  @command_options Keyword.merge(@old_options,
                     force_check: :boolean,
                     ignore_exit_status: :boolean,
                     incremental: :boolean,
                     cache: :boolean,
                     full: :boolean,
                     list_unused_filters: :boolean,
                     no_check: :boolean,
                     no_compile: :boolean,
                     plt: :boolean,
                     quiet: :boolean,
                     quiet_with_result: :boolean,
                     raw: :boolean,
                     format: [:string, :keep]
                   )

  def run(args) do
    {opts, _, dargs} = OptionParser.parse(args, strict: @command_options)
    original_shell = Mix.shell()
    if opts[:quiet] || opts[:quiet_with_result], do: Mix.shell(Mix.Shell.Quiet)
    opts = Keyword.delete(opts, :quiet)
    check_dialyzer()
    compatibility_notice()

    if Mix.Project.get() do
      Project.check_config()

      unless opts[:no_compile], do: Mix.Task.run("compile")

      incremental? = incremental?(opts)

      _ =
        unless incremental? or no_check?(opts) do
          info("Finding suitable PLTs")
          force_check? = Keyword.get(opts, :force_check, false)
          check_plt(force_check?)
        end

      default = Dialyxir.Project.default_ignore_warnings()
      ignore_warnings = Dialyxir.Project.dialyzer_ignore_warnings()

      cond do
        !ignore_warnings && File.exists?(default) ->
          info("""
          No :ignore_warnings opt specified in mix.exs. Using default: #{default}.
          """)

        ignore_warnings && File.exists?(ignore_warnings) &&
            match?(%{size: size} when size == 0, File.stat!(ignore_warnings)) ->
          info("""
          :ignore_warnings opt specified in mix.exs: #{ignore_warnings}, but file is empty.
          """)

        ignore_warnings && File.exists?(ignore_warnings) ->
          info("""
          ignore_warnings: #{ignore_warnings}
          """)

        ignore_warnings ->
          info("""
          :ignore_warnings opt specified in mix.exs: #{ignore_warnings}, but file does not exist.
          """)

        true ->
          info("""
          No :ignore_warnings opt specified in mix.exs and default does not exist.
          """)
      end

      warn_old_options(opts)

      cond do
        incremental? and opts[:plt] -> build_incremental_plt(dargs)
        opts[:plt] -> nil
        true -> run_dialyzer(opts, dargs, incremental?)
      end
    else
      info("No mix project found - checking core PLTs...")
      Project.plts_list([], false) |> Plt.check()
    end

    Mix.shell(original_shell)
  end

  def clean(opts, fun \\ &delete_plt/4) do
    check_dialyzer()
    compatibility_notice()
    if opts[:all], do: Project.plts_list([], false) |> Plt.check(fun)

    if Mix.Project.get() do
      {apps, _hash} = dependency_hash()
      info("Deleting PLTs")
      Project.plts_list(apps, true, true) |> Plt.check(fun)

      _ =
        for file <- [
              Project.incremental_plt_file(),
              Project.result_cache_file(:classic),
              Project.result_cache_file(:incremental),
              Project.result_cache_file(:cutoff)
            ],
            File.exists?(file),
            do: fun.(file, nil, nil, nil)

      _ =
        if File.dir?(Project.cutoff_dir()) do
          info("About to delete early cutoff state: #{Project.cutoff_dir()}")
          File.rm_rf!(Project.cutoff_dir())
        end

      info("About to delete PLT hash file: #{plt_hash_file()}")
      File.rm(plt_hash_file())
    end
  end

  def delete_plt(plt, _, _, _) do
    info("About to delete PLT file: #{plt}")
    File.rm(plt)
  end

  defp no_check?(opts) do
    case {in_child?(), no_plt?()} do
      {true, true} ->
        info("In an Umbrella child and no PLT found - building that first.")
        build_parent_plt()
        true

      {true, false} ->
        info("In an Umbrella child, not checking PLT...")
        true

      _ ->
        opts[:no_check]
    end
  end

  defp check_plt(force_check?) do
    info("Checking PLT...")
    {apps, hash} = dependency_hash()

    if not force_check? and check_hash?(hash) do
      info("PLT is up to date!")
    else
      Project.plts_list(apps) |> Plt.check()
      File.write(plt_hash_file(), hash)
    end
  end

  defp run_dialyzer(opts, dargs, incremental?) do
    args =
      analysis_args(incremental?, opts, dargs) ++
        [
          {:format, Keyword.get_values(opts, :format)},
          {:raw, opts[:raw]},
          {:list_unused_filters, opts[:list_unused_filters]},
          {:ignore_exit_status, opts[:ignore_exit_status]},
          {:quiet_with_result, opts[:quiet_with_result]},
          {:result_cache, result_cache(opts, incremental?)},
          {:internals, Project.internals?()},
          {:cutoff, cutoff_options(opts)}
        ]

    {status, exit_status, [time | result]} = Dialyzer.dialyze(args)
    info(time)

    quiet_with_result? = opts[:quiet_with_result]

    report =
      cond do
        status == :ok && quiet_with_result? ->
          fn text ->
            Mix.shell(Mix.Shell.IO)
            info(text)
            Mix.shell(Mix.Shell.Quiet)
          end

        status == :ok ->
          &info/1

        true ->
          &error/1
      end

    Enum.each(result, report)

    unless exit_status == 0 || opts[:ignore_exit_status] do
      error("Halting VM with exit status #{exit_status}")
      System.halt(exit_status)
    end
  end

  defp analysis_args(false = _incremental?, opts, dargs) do
    [
      {:check_plt, opts[:force_check] || false},
      {:init_plt, String.to_charlist(Project.plt_file())},
      {:files, Project.dialyzer_files()},
      {:warnings, dialyzer_warnings(dargs)}
    ]
  end

  defp analysis_args(true = _incremental?, _opts, dargs) do
    {files, warning_files} = Project.incremental_files()

    report_mode =
      if Mix.shell() == Mix.Shell.Quiet, do: :quiet, else: :normal

    [
      {:analysis_type, :incremental},
      {:init_plt, String.to_charlist(Project.incremental_plt_file())},
      {:files, files},
      {:warning_files, warning_files},
      {:warnings, dialyzer_warnings(dargs)},
      {:report_mode, report_mode}
    ]
  end

  defp build_incremental_plt(dargs) do
    info("Building #{Path.basename(Project.incremental_plt_file())}")

    {duration_us, _warnings} =
      :timer.tc(fn ->
        try do
          :dialyzer.run(analysis_args(true, [], dargs))
        catch
          {:dialyzer_error, msg} -> error(color(":dialyzer.run error: #{msg}", :red))
        end
      end)

    info(Dialyxir.Formatter.formatted_time(duration_us))
  end

  defp incremental?(opts) do
    requested? = Keyword.get(opts, :incremental, Project.incremental?())
    supported? = :erlang.system_info(:otp_release) |> List.to_integer() >= 26

    if requested? and not supported? do
      warning("Incremental mode needs OTP 26 or later; using the classic PLTs instead.")
    end

    requested? and supported?
  end

  # --full asks for an analysis, so it skips the result cache.
  defp result_cache(opts, incremental?) do
    kind =
      cond do
        incremental? -> :incremental
        Project.cutoff?() -> :cutoff
        true -> :classic
      end

    if opts[:cache] != false and opts[:full] != true, do: Project.result_cache_file(kind)
  end

  defp cutoff_options(opts) do
    if Project.cutoff?(), do: [dir: Project.cutoff_dir(), full: opts[:full] == true]
  end

  defp dialyzer_warnings(dargs) do
    raw_opts = Project.dialyzer_flags() ++ Enum.map(dargs, &elem(&1, 0))
    transform(raw_opts) ++ (@default_warnings -- Project.dialyzer_removed_defaults())
  end

  defp transform(options) when is_list(options), do: Enum.map(options, &transform/1)
  defp transform(option) when is_atom(option), do: option

  defp transform(option) when is_binary(option) do
    option
    |> String.replace_leading("-W", "")
    |> String.replace("--", "")
    |> String.to_atom()
  end

  defp in_child? do
    case Project.no_umbrella?() do
      true -> false
      false -> String.contains?(Mix.Project.config()[:lockfile], "..")
    end
  end

  defp no_plt? do
    not File.exists?(Project.deps_plt())
  end

  defp build_parent_plt() do
    parent = Mix.Project.config()[:lockfile] |> Path.expand() |> Path.dirname()
    opts = [into: IO.stream(:stdio, :line), stderr_to_stdout: true, cd: parent]
    # It would seem more natural to use Mix.in_project here to start in our parent project.
    # However part of the app.tree resolution includes loading all sub apps, and we will
    # hit an exception when we try to do that for *this* child, which is already loaded.
    {out, rc} = System.cmd("mix", ["dialyzer", "--plt"], opts)

    unless rc == 0 do
      info("Error building parent PLT, process returned code: #{rc}\n#{out}")
    end
  end

  if Version.match?(System.version(), ">= 1.15.0") do
    defp check_dialyzer do
      Mix.ensure_application!(:dialyzer)
    end
  else
    defp check_dialyzer do
      if not Code.ensure_loaded?(:dialyzer) do
        error("""
        DEPENDENCY MISSING
        ------------------------
        If you are reading this message, then Elixir and Erlang are installed but the
        Erlang Dialyzer is not available. Probably this is because you installed Erlang
        with your OS package manager and the Dialyzer package is separate.

        On Debian/Ubuntu:

          `apt-get install erlang-dialyzer`

        Fedora:

          `yum install erlang-dialyzer`

        Arch and Homebrew include Dialyzer in their base erlang packages. Please report a Github
        issue to add or correct distribution-specific information.
        """)

        :erlang.halt(3)
      end
    end
  end

  defp warn_old_options(opts) do
    for {opt, _} <- opts, @old_options[opt] do
      error("#{opt} is no longer a valid CLI argument.")
    end

    nil
  end

  defp compatibility_notice do
    old_plt = "#{user_home!()}/.dialyxir_core_*.plt"

    if File.exists?(old_plt) &&
         (!File.exists?(Project.erlang_plt()) || !File.exists?(Project.elixir_plt())) do
      info("""
      COMPATIBILITY NOTICE
      ------------------------
      Previous usage of a pre-0.4 version of Dialyxir detected. Please be aware that the 0.4 release
      makes a number of changes to previous defaults. Among other things, the PLT task is automatically
      run when dialyzer is run, PLT paths have changed,
      transitive dependencies are included by default in the PLT, and no additional warning flags
      beyond the dialyzer defaults are included. All these properties can be changed in configuration.
      (see `mix help dialyzer`).

      If you no longer use the older Dialyxir in any projects and do not want to see this notice each time you upgrade your Erlang/Elixir distribution, you can delete your old pre-0.4 PLT files. (`rm ~/.dialyxir_core_*.plt`)
      """)
    end
  end

  @spec check_hash?(binary()) :: boolean()
  defp check_hash?(hash) do
    case File.read(plt_hash_file()) do
      {:ok, stored_hash} -> hash == stored_hash
      _ -> false
    end
  end

  defp plt_hash_file, do: Project.plt_file() <> ".hash"

  @spec dependency_hash :: {[atom()], binary()}
  def dependency_hash do
    apps = Project.deps_plt_apps()
    apps |> inspect() |> info()
    hash = :crypto.hash(:sha, lock_file() <> :erlang.term_to_binary(apps))
    {apps, hash}
  end

  defp lock_file() do
    lockfile = Mix.Project.config()[:lockfile]
    read_res = File.read(lockfile)

    case read_res do
      {:ok, data} ->
        data

      {:error, :enoent} ->
        # If there is no lock file, an empty bitstring will do to indicate there is none there
        <<>>

      {:error, reason} ->
        raise File.Error,
          reason: reason,
          action: "read file",
          path: lockfile
    end
  end
end
