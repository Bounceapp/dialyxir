defmodule Dialyxir.Internals do
  @moduledoc false

  # Calls into Dialyzer below its public API, for speed (`dialyzer: [internals: true]`).
  # Every function here falls back to the public API on Dialyzer versions it was not checked
  # against (5.1 to 6.x, OTP 26 to 29).

  @doc """
  Same as `:dialyzer.run/1`, without the PLT kind check for a classic analysis.

  Before an analysis, Dialyzer finds out whether each initial PLT is classic or incremental
  by decoding the whole file, twice for a classic PLT, and then decodes it again to load it.
  Here the options are built with a placeholder PLT that does not exist, which the check
  accepts at once, and the real PLT is put back before the analysis starts.
  """
  def run(args) do
    with true <- supported?(),
         plt when is_list(plt) <- args[:init_plt],
         true <- args[:analysis_type] in [nil, :succ_typings] and args[:check_plt] == false,
         {:ok, options} <- options_with_plt(args, plt) do
      try do
        analyse(options)
      catch
        # The public API reports the error, so that it reads the same as without this module.
        :throw, {:dialyzer_error, _} -> :dialyzer.run(args)
      end
    else
      _ -> :dialyzer.run(args)
    end
  end

  defp options_with_plt(args, plt) do
    placeholder = plt ++ ~c".dialyxir-unchecked"
    args = Keyword.put(args, :init_plt, placeholder)

    case :dialyzer_options.build([report_mode: :quiet, erlang_mode: true] ++ args) do
      {:error, _} ->
        :error

      options ->
        slots = for i <- 0..(tuple_size(options) - 1), elem(options, i) == [placeholder], do: i

        case slots do
          [slot] -> {:ok, put_elem(options, slot, [plt])}
          _ -> :error
        end
    end
  end

  # Return codes from dialyzer.hrl: ?RET_NOTHING_SUSPICIOUS and ?RET_DISCREPANCIES.
  defp analyse(options) do
    case :dialyzer_cl.start_report_modules_changed_and_analyzed(options) do
      {{2, warnings}, _changed, _analysed} -> warnings
      {{0, _}, _changed, _analysed} -> []
    end
  end

  defp supported? do
    _ = Application.load(:dialyzer)

    with vsn when is_list(vsn) <- Application.spec(:dialyzer, :vsn),
         [major, minor | _] <- vsn |> to_string() |> String.split("."),
         {major, ""} <- Integer.parse(major),
         {minor, ""} <- Integer.parse(minor) do
      {major, minor} >= {5, 1} and major <= 6
    else
      _ -> false
    end
  end
end
