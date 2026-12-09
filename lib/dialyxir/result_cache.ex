defmodule Dialyxir.ResultCache do
  @moduledoc false

  import Dialyxir.Output

  # Dialyzer's warnings depend only on its version, its options and the contents
  # of the files it reads, so a run whose inputs match the last run can reuse
  # that run's warnings. An incremental PLT is Dialyzer's own cache, not an input.
  def run(args, nil, dialyze), do: dialyze.(args)

  def run(args, file, dialyze) do
    key = fingerprint(args)

    case read(file) do
      {^key, warnings} ->
        info("No changes since the last run, reusing its warnings")
        warnings

      _ ->
        warnings = dialyze.(args)
        File.mkdir_p!(Path.dirname(file))
        File.write!(file, :erlang.term_to_binary({key, warnings}))
        warnings
    end
  end

  defp read(file) do
    with {:ok, binary} <- File.read(file) do
      try do
        :erlang.binary_to_term(binary)
      rescue
        ArgumentError -> nil
      end
    end
  end

  defp fingerprint(args) do
    plt =
      if args[:analysis_type] == :incremental or args[:init_plt] == nil,
        do: [],
        else: [args[:init_plt]]

    contents =
      (Keyword.get(args, :files, []) ++ plt)
      |> Enum.uniq()
      |> Enum.sort()
      |> Task.async_stream(&{&1, hash_file(&1)}, timeout: :infinity)
      |> Enum.map(fn {:ok, file_hash} -> file_hash end)

    dialyzer = {Application.spec(:dialyzer, :vsn), :code.lib_dir(:dialyzer)}
    otp = :erlang.system_info(:otp_release)
    # Map iteration order differs between VMs, so these lists arrive in any order.
    options =
      for {key, value} <- Keyword.delete(args, :report_mode) do
        if key in [:files, :warning_files, :warnings],
          do: {key, Enum.sort(value)},
          else: {key, value}
      end

    :crypto.hash(:sha256, :erlang.term_to_binary({dialyzer, otp, options, contents}))
  end

  # Dialyzer reads only a beam's debug info. Elixir can write the other chunks, such as its
  # type checker's, in a different order each time it consolidates protocols.
  defp hash_file(file) do
    with ".beam" <- Path.extname(file),
         {:ok, {_module, [{_id, debug_info}]}} <- :beam_lib.chunks(file, [~c"Dbgi"]) do
      :crypto.hash(:sha256, debug_info)
    else
      _ -> hash_bytes(file)
    end
  end

  defp hash_bytes(file) do
    case File.read(file) do
      {:ok, binary} -> :crypto.hash(:sha256, binary)
      {:error, reason} -> reason
    end
  end
end
