defmodule Dialyxir.ProjectTest do
  alias Dialyxir.Project

  use ExUnit.Case
  import ExUnit.CaptureIO, only: [capture_io: 1, capture_io: 2]

  defp in_project(app, f) when is_atom(app) do
    in_project(app, "test/fixtures/#{Atom.to_string(app)}", f)
  end

  defp in_project(apps, f) when is_list(apps) do
    path = Enum.map_join(apps, "/", &Atom.to_string/1)
    app = List.last(apps)
    in_project(app, "test/fixtures/#{path}", f)
  end

  defp in_project(app, path, f) do
    Mix.Project.in_project(app, path, fn _ -> f.() end)
  end

  test "Default Project PLT File in _build dir" do
    in_project(:default_apps, fn ->
      assert Regex.match?(~r/_build\/.*plt/, Project.plt_file())
    end)
  end

  test "Can specify a different local PLT path" do
    in_project(:alt_local_path, fn ->
      assert Regex.match?(~r/dialyzer\/.*plt/, Project.plt_file())
    end)
  end

  test "Can specify a different PLT file name" do
    in_project(:local_plt, fn ->
      assert Regex.match?(~r/local\.plt/, Project.plt_file())
    end)
  end

  test "Deprecation warning on use of bare :plt_file" do
    in_project(:local_plt, fn ->
      out = capture_io(&Project.check_config/0)
      assert Regex.match?(~r/.*plt_file.*deprecated.*/, out)
    end)
  end

  test "Can specify a different PLT file name along with :no_warn" do
    in_project(:local_plt_no_warn, fn ->
      assert Regex.match?(~r/local\.plt/, Project.plt_file())
    end)
  end

  test "No deprecation warning on use of plt_file: {:no_warn, myfile}" do
    in_project(:local_plt_no_warn, fn ->
      out = capture_io(&Project.check_config/0)
      refute Regex.match?(~r/.*plt_path.*deprecated.*/, out)
    end)
  end

  test "Deps PLT leaves out the project's own app" do
    in_project(:default_apps, fn ->
      assert :default_apps in Project.cons_apps()
      refute :default_apps in Project.deps_plt_apps()
      assert :public_key in Project.deps_plt_apps()
    end)
  end

  test "Deps PLT keeps umbrella children for runs from a child" do
    in_project(:umbrella, fn ->
      assert Enum.all?([:first_one, :second_one], &(&1 in Project.deps_plt_apps()))
    end)
  end

  test "Incremental mode is read from config" do
    in_project(:incremental, fn -> assert Project.incremental?() end)
    in_project(:default_apps, fn -> refute Project.incremental?() end)
  end

  test "Early cutoff is read from config, and DIALYXIR_CUTOFF overrides it" do
    in_project(:incremental, fn -> assert Project.cutoff?() end)
    in_project(:default_apps, fn -> refute Project.cutoff?() end)

    try do
      System.put_env("DIALYXIR_CUTOFF", "false")
      in_project(:incremental, fn -> refute Project.cutoff?() end)
      System.put_env("DIALYXIR_CUTOFF", "true")
      in_project(:default_apps, fn -> assert Project.cutoff?() end)
    after
      System.delete_env("DIALYXIR_CUTOFF")
    end
  end

  test "Internals are read from config, and DIALYXIR_INTERNALS overrides it" do
    in_project(:incremental, fn -> assert Project.internals?() end)
    in_project(:default_apps, fn -> refute Project.internals?() end)

    try do
      System.put_env("DIALYXIR_INTERNALS", "false")
      in_project(:incremental, fn -> refute Project.internals?() end)
      System.put_env("DIALYXIR_INTERNALS", "true")
      in_project(:default_apps, fn -> assert Project.internals?() end)
    after
      System.delete_env("DIALYXIR_INTERNALS")
    end
  end

  test "Incremental PLT is named after the project app" do
    in_project(:incremental, fn ->
      assert Project.incremental_plt_file() =~ ~r/_build\/.*_incremental-test\.iplt$/
    end)
  end

  test "Incremental files hold each module once and warn only on the project" do
    in_project(:incremental, fn ->
      {files, warning_files} = Project.incremental_files()
      basenames = Enum.map(files, &Path.basename/1)

      assert warning_files == Project.dialyzer_files()
      assert basenames == Enum.uniq(basenames)
      assert Enum.all?(warning_files, &(&1 in files))
      assert "Elixir.Enum.beam" in basenames
      assert "lists.beam" in basenames
      assert "Elixir.Logger.beam" in basenames

      [protocol] = Enum.filter(files, &(Path.basename(&1) == "Elixir.Incremental.Shape.beam"))
      assert to_string(protocol) =~ "consolidated"
    end)
  end

  test "App list for default contains direct and
        indirect :application dependencies" do
    in_project(:default_apps, fn ->
      apps = Project.cons_apps()
      # direct
      assert Enum.member?(apps, :logger)
      # direct
      assert Enum.member?(apps, :public_key)
      # indirect
      assert Enum.member?(apps, :asn1)
    end)
  end

  test "App list for umbrella contains child dependencies
  indirect :application dependencies" do
    in_project(:umbrella, fn ->
      apps = Project.cons_apps()
      # direct
      assert Enum.member?(apps, :logger)
      # direct, child1
      assert Enum.member?(apps, :public_key)
      # indirect
      assert Enum.member?(apps, :asn1)
      # direct, child2
      assert Enum.member?(apps, :mix)
    end)
  end

  @tag :skip
  test "App list for umbrella contains all child dependencies
  when run from child directory" do
    in_project([:umbrella, :apps, :second_one], fn ->
      apps = Project.cons_apps()
      # direct
      assert Enum.member?(apps, :logger)
      # direct, child1
      assert Enum.member?(apps, :public_key)
      # indirect
      assert Enum.member?(apps, :asn1)
      # direct, child2
      assert Enum.member?(apps, :mix)
    end)
  end

  test "App list for :apps_direct contains only direct dependencies" do
    in_project(:direct_apps, fn ->
      apps = Project.cons_apps()
      # direct
      assert Enum.member?(apps, :logger)
      # direct
      assert Enum.member?(apps, :public_key)
      # indirect
      refute Enum.member?(apps, :asn1)
    end)
  end

  test "App list for :plt_ignore_apps does not contain the ignored dependency" do
    in_project(:ignore_apps, fn ->
      apps = Project.cons_apps()

      refute Enum.member?(apps, :logger)
    end)
  end

  test "Core PLT files located in mix home by default" do
    in_project(:default_apps, fn ->
      assert String.contains?(Project.erlang_plt(), Mix.Utils.mix_home())
    end)
  end

  test "Core PLT file paths can be specified with :plt_core_path" do
    in_project(:alt_core_path, fn ->
      assert String.contains?(Project.erlang_plt(), "_build")
    end)
  end

  test "By default core elixir and erlang plts are in mix.home" do
    in_project(:default_apps, fn ->
      assert String.contains?(Project.erlang_plt(), Mix.Utils.mix_home())
    end)
  end

  test "By default a dialyzer ignore file is nil" do
    in_project(:default_apps, fn ->
      assert Project.dialyzer_ignore_warnings() == nil
    end)
  end

  test "Filtered dialyzer warnings" do
    in_project(:default_apps, fn ->
      output_list =
        ~S"""
        project.ex:9 This should still be here
        project.ex:9: Guard test is_atom(_@5::#{'__exception__':='true', '__struct__':=_, _=>_}) can never succeed
        project.ex:9: Guard test is_binary(_@4::#{'__exception__':='true', '__struct__':=_, _=>_}) can never succeed
        """
        |> String.trim_trailing("\n")
        |> String.split("\n")

      pattern = ~S"""
      Guard test is_atom(_@5::#{'__exception__':='true', '__struct__':=_, _=>_}) can never succeed

      Guard test is_binary(_@4::#{'__exception__':='true', '__struct__':=_, _=>_}) can never succeed
      """

      lines = Project.filter_legacy_warnings(output_list, pattern)
      assert lines == ["project.ex:9 This should still be here"]
    end)
  end

  test "Project with non-existent dependency" do
    in_project(:nonexistent_deps, fn ->
      out = capture_io(:stderr, &Project.cons_apps/0)
      assert Regex.match?(~r/Error loading nonexistent, dependency list may be incomplete/, out)
    end)
  end

  test "igonored apps are removed in umbrella projects" do
    in_project(:umbrella_ignore_apps, fn ->
      refute Enum.member?(Project.cons_apps(), :logger)
    end)
  end

  test "Deprecation warning on use of plt_add_deps: true" do
    in_project(:plt_add_deps_deprecations, fn ->
      out = capture_io(&Project.cons_apps/0)
      assert Regex.match?(~r/.*deprecated.*plt_add_deps.*/, out)
    end)
  end

  test "list_unused_filters? works as intended" do
    assert Project.list_unused_filters?(list_unused_filters: true)
    refute Project.list_unused_filters?(list_unused_filters: nil)

    # Override in mix.exs
    in_project(:ignore, fn ->
      assert Project.list_unused_filters?(list_unused_filters: nil)
    end)
  end

  test "plt_add_apps actually loads the configured applications" do
    # :dummy_app is not a real dependency of the fixture project (its deps
    # list is empty) and isn't an OTP app either, so nothing but
    # `plt_add_apps` could cause it to be loaded. Its .app file lives outside
    # of _build so it isn't subject to `prune_code_paths`.
    dummy_app_ebin =
      Path.expand("test/fixtures/plt_add_apps_precedence/dummy_app/ebin", File.cwd!())

    Code.prepend_path(dummy_app_ebin)
    Application.unload(:dummy_app)

    on_exit(fn ->
      Code.delete_path(dummy_app_ebin)
      Application.unload(:dummy_app)
    end)

    in_project(:plt_add_apps_precedence, fn ->
      Project.cons_apps()

      # `plt_add_apps` is documented to load the apps configured. After `cons_apps/0`,
      # we expect `:dummy_app` to be loaded. A second load attempt is expected to
      # return an `:already_loaded`
      assert Application.load(:dummy_app) == {:error, {:already_loaded, :dummy_app}}
    end)
  end

  test "no_umbrella? works as expected" do
    in_project(:umbrella, fn ->
      refute Project.no_umbrella?()
    end)

    in_project(:no_umbrella, fn ->
      assert Project.no_umbrella?()
    end)
  end
end
