defmodule CinderWeb.CrashReportFilter do
  @moduledoc """
  A primary `:logger` filter for the `GenServer ... terminating` report of a LiveView's channel
  process. It runs Phoenix's parameter filter over a form event's decoded fields in the report's
  `Last message:` line (#1851), and drops the arguments from its stack trace's frames (#2007).

  A form event (`phx-submit`, `phx-change`) sends its fields as one URL-encoded string, the
  `"value"` of the `Phoenix.Socket.Message` payload that the LiveView's channel process handles.
  When that process crashes, `Logger.Translator` prints the message with `inspect/2`. Phoenix's
  `Inspect` impl for the struct runs `Phoenix.Logger.filter_values/1` on the payload map, which
  reads that string as one value: it hides the string only when it holds a listed name followed by
  `=`, such as `password=`. A bracketed field such as `user[password]=` or `secrets[1][api_key]=`
  printed in clear.

  `filter/2` rewrites only a `{:gen_server, :terminate}` report whose `last_message` is a
  `%Phoenix.Socket.Message{}`. It makes two changes there, each on its own.

  A binary `"value"` in the message's payload becomes its decoded params, run through
  `Phoenix.Logger.filter_values/1`, which applies `config :phoenix, :filter_parameters` as
  Phoenix's own event log line does. A value that does not decode, such as one with a field that
  is not valid UTF-8 or that nests too deep, prints as `"[FILTERED]"` whole.

  A `reason` of `{exception, stacktrace}` with a list loses the arguments of each frame (#2007).
  On some errors the BEAM records the call's arguments in the stack trace's top frame, and
  `Logger.Translator` prints them. Two such errors: a `handle_event/3` with no clause for a form's
  params, whose frame holds the params and the socket with its assigns, and a form event whose
  `"meta"` is not a map, whose `:maps.merge/2` frame in LiveView's channel holds the decoded
  fields. Each frame `{module, function, args, location}` or `{fun, args, location}` whose `args`
  is a list gets the list's length in place of `args`, so it prints its function with an arity,
  such as `handle_event/3`. This holds for every exception and every payload shape, a map
  `"value"` or none included. Every other log event passes unchanged.

  `filter/2` never raises: `:logger` removes a primary filter that raises, and later reports would
  go out without it. The frame rewrite walks each list one cell at a time, so an improper stack
  trace keeps its tail and an improper argument list counts its cells.

  Other parts of such a report still print this data. An exception's message can hold a value,
  such as the right-hand side a `MatchError` prints. The exit of a failed `GenServer.call/3` is
  the reason `{{callee_reason, {GenServer, :call, args}}, stacktrace}`, where only `stacktrace`,
  the page process's own frames, gets the rewrite. Its `exited in:` line prints the call's message
  and why the call failed, such as `:timeout`, `:noproc`, the reason the called process stopped
  with, or, when it raised, `{exception, callee_stacktrace}` with the arguments of each frame that
  holds them. The `State:` line, which `Logger.Translator` adds only at the `:debug` level, prints
  the socket.
  """

  alias Phoenix.Socket.Message
  alias Plug.Conn.Query

  @id :cinder_crash_report_filter

  @doc "The filter's id in `:logger.get_primary_config().filters`."
  @spec id() :: atom()
  def id, do: @id

  @doc """
  Adds the filter as a primary `:logger` filter. `:logger.add_primary_filter/2` puts it first, ahead
  of `Logger.Translator`'s `:logger_translator`, which turns the report into text. A second call
  leaves the installed filter in place and returns `:ok`.
  """
  @spec install() :: :ok
  def install do
    case :logger.add_primary_filter(@id, {&__MODULE__.filter/2, []}) do
      :ok -> :ok
      {:error, {:already_exist, @id}} -> :ok
    end
  end

  @doc "The filter function `install/0` adds. It returns every event, rewritten or as it came."
  @spec filter(:logger.log_event(), term()) :: :logger.log_event()
  def filter(
        %{
          msg:
            {:report,
             %{label: {:gen_server, :terminate}, last_message: %Message{} = message} = report}
        } = event,
        _arg
      ) do
    report = drop_frame_args(%{report | last_message: filter_value(message)})
    %{event | msg: {:report, report}}
  end

  def filter(event, _arg), do: event

  defp filter_value(%Message{payload: %{"value" => value} = payload} = message)
       when is_binary(value),
       do: %{message | payload: %{payload | "value" => filtered_params(value)}}

  defp filter_value(message), do: message

  defp drop_frame_args(%{reason: {exception, stacktrace}} = report) when is_list(stacktrace),
    do: %{report | reason: {exception, frames_to_arity(stacktrace)}}

  defp drop_frame_args(report), do: report

  defp frames_to_arity([frame | rest]), do: [frame_to_arity(frame) | frames_to_arity(rest)]
  defp frames_to_arity(tail), do: tail

  defp frame_to_arity({module, function, args, location}) when is_list(args),
    do: {module, function, count_cells(args, 0), location}

  defp frame_to_arity({fun, args, location}) when is_list(args),
    do: {fun, count_cells(args, 0), location}

  defp frame_to_arity(frame), do: frame

  defp count_cells([_ | rest], count), do: count_cells(rest, count + 1)
  defp count_cells(_tail, count), do: count

  # Plug.Conn.Query.decode/1 raises on a value that is not valid UTF-8 or nests too deep. Any
  # failure prints the whole value as filtered rather than letting the raise remove the filter.
  defp filtered_params(value) do
    value |> Query.decode() |> Phoenix.Logger.filter_values()
  catch
    _kind, _reason -> "[FILTERED]"
  end
end
