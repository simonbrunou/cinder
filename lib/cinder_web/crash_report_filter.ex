defmodule CinderWeb.CrashReportFilter do
  @moduledoc """
  A primary `:logger` filter that runs Phoenix's parameter filter over a LiveView form event's
  decoded fields in the `Last message:` line of a `GenServer ... terminating` report (#1851).

  A form event (`phx-submit`, `phx-change`) sends its fields as one URL-encoded string, the
  `"value"` of the `Phoenix.Socket.Message` payload that the LiveView's channel process handles.
  When that process crashes, `Logger.Translator` prints the message with `inspect/2`. Phoenix's
  `Inspect` impl for the struct runs `Phoenix.Logger.filter_values/1` on the payload map, which
  reads that string as one value: it hides the string only when it holds a listed name followed by
  `=`, such as `password=`. A bracketed field such as `user[password]=` or `secrets[1][api_key]=`
  printed in clear.

  `filter/2` rewrites only a `{:gen_server, :terminate}` report whose `last_message` is a
  `%Phoenix.Socket.Message{}` with a binary `"value"`: that value becomes its decoded params, run
  through `Phoenix.Logger.filter_values/1`, which applies `config :phoenix, :filter_parameters` as
  Phoenix's own event log line does. A value that does not decode, such as one with a field that
  is not valid UTF-8 or that nests too deep, prints as `"[FILTERED]"` whole. Every other log event
  passes unchanged.

  `filter/2` never raises: `:logger` removes a primary filter that raises, and later reports would
  go out without it.

  The filter reads `last_message` only. A `FunctionClauseError` report still prints the handler's
  arguments in its stack trace (#2007), and the `State:` line, which `Logger.Translator` adds only
  at the `:debug` level, prints the socket.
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
             %{
               label: {:gen_server, :terminate},
               last_message: %Message{payload: %{"value" => value} = payload} = message
             } = report}
        } = event,
        _arg
      )
      when is_binary(value) do
    message = %{message | payload: %{payload | "value" => filtered_params(value)}}
    %{event | msg: {:report, %{report | last_message: message}}}
  end

  def filter(event, _arg), do: event

  # Plug.Conn.Query.decode/1 raises on a value that is not valid UTF-8 or nests too deep. Any
  # failure prints the whole value as filtered rather than letting the raise remove the filter.
  defp filtered_params(value) do
    value |> Query.decode() |> Phoenix.Logger.filter_values()
  catch
    _kind, _reason -> "[FILTERED]"
  end
end
