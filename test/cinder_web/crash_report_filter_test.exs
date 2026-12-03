defmodule CinderWeb.CrashReportFilterTest do
  # async: false: the crash cases read the global log through capture_log/1, and the install/0
  # cases read the primary :logger filters that Cinder.Application installed at boot.
  use CinderWeb.ConnCase, async: false

  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest

  alias CinderWeb.CrashReportFilter

  @key "SYNTH-KEY-1851"
  @password "SYNTH-PW-1851"

  defmodule CrashLive do
    @moduledoc false
    use CinderWeb, :live_view

    @impl true
    def mount(_params, _session, socket), do: {:ok, assign(socket, form: to_form(%{}))}

    @impl true
    def render(assigns) do
      ~H"""
      <.form for={@form} id="creds" phx-submit="save" phx-change="validate">
        <.input field={@form[:name]} label="Name" />
        <.input field={@form["secrets[1][api_key]"]} label="API key" />
        <.input field={@form["user[password]"]} type="password" label="Password" />
      </.form>
      """
    end

    # Every event raises, so the channel process dies on the message that carried it. A clause
    # mismatch would also print the params in the stack trace, which #2007 tracks.
    @impl true
    def handle_event(event, _params, _socket), do: raise("boom on #{event}")
  end

  defmodule CrashServer do
    @moduledoc false
    use GenServer

    @impl true
    def init(state), do: {:ok, state}

    @impl true
    def handle_call(_message, _from, _state), do: raise("boom")
  end

  @fields %{
    "name" => "visible-name",
    "secrets" => %{"1" => %{"api_key" => @key}},
    "user" => %{"password" => @password}
  }

  # Runs `crash` against a process, waits for it to die and returns the log. The process logs its
  # report before it exits, so the :DOWN comes after the report reached the capture. A call to the
  # dying process exits the caller, and a plain send does not.
  defp crash_log(pid, crash) do
    Process.flag(:trap_exit, true)
    ref = Process.monitor(pid)

    capture_log(fn ->
      try do
        crash.()
      catch
        :exit, _reason -> :ok
      end

      assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 5_000
    end)
  end

  defp assert_report(log) do
    assert log =~ "terminating"
    assert log =~ "Last message"
  end

  defp form_event(event, value),
    do: %Phoenix.Socket.Message{
      topic: "lv:phx-1",
      event: "event",
      payload: %{"type" => "form", "event" => event, "value" => value},
      ref: "1",
      join_ref: 0
    }

  defp terminate_event(last_message),
    do: %{
      level: :error,
      meta: %{},
      msg:
        {:report,
         %{
           label: {:gen_server, :terminate},
           name: self(),
           last_message: last_message,
           state: :state,
           reason: {:boom, []},
           client_info: nil
         }}
    }

  defp filtered_value(event) do
    %{msg: {:report, %{last_message: %{payload: %{"value" => value}}}}} = event
    value
  end

  describe "a LiveView crash report" do
    test "a submit's report names the event and the plain fields, and holds no secret", %{
      conn: conn
    } do
      {:ok, view, _html} = live_isolated(conn, CrashLive)

      log = crash_log(view.pid, fn -> view |> form("#creds", @fields) |> render_submit() end)

      assert_report(log)
      refute log =~ @key
      refute log =~ @password
      assert log =~ ~s("event" => "save")
      assert log =~ ~s("name" => "visible-name")
      assert log =~ ~s("secrets" => "[FILTERED]")
    end

    test "a change's report names the event and the plain fields, and holds no secret", %{
      conn: conn
    } do
      {:ok, view, _html} = live_isolated(conn, CrashLive)

      log = crash_log(view.pid, fn -> view |> form("#creds", @fields) |> render_change() end)

      assert_report(log)
      refute log =~ @key
      refute log =~ @password
      assert log =~ ~s("event" => "validate")
      assert log =~ ~s("name" => "visible-name")
      assert log =~ ~s("user" => %{"password" => "[FILTERED]"})
    end

    test "a value the channel cannot decode prints as [FILTERED], and the filter stays", %{
      conn: conn
    } do
      {:ok, view, _html} = live_isolated(conn, CrashLive)

      message = %{
        form_event("save", "secrets[1][api_key]=#{@key}&a=%FF")
        | topic: "lv:" <> view.id
      }

      log = crash_log(view.pid, fn -> send(view.pid, message) end)

      assert_report(log)
      assert log =~ "Plug.Conn.InvalidQueryError"
      refute log =~ @key
      assert log =~ ~s("value" => "[FILTERED]")
      assert CrashReportFilter.id() in filter_ids()
    end

    test "a map value prints its secrets key as [FILTERED] and its id as sent", %{conn: conn} do
      {:ok, view, _html} = live_isolated(conn, CrashLive)
      value = %{"secrets" => %{"api_key" => @key}, "id" => "7"}

      log = crash_log(view.pid, fn -> render_click(view, "pick", value) end)

      assert_report(log)
      assert log =~ ~s("secrets" => "[FILTERED]")
      assert log =~ ~s("id" => "7")
      refute log =~ @key
    end
  end

  test "a GenServer that is not a LiveView logs its last message unchanged" do
    pid =
      start_supervised!(%{
        id: CrashServer,
        start: {GenServer, :start_link, [CrashServer, nil]},
        restart: :temporary
      })

    test_pid = inspect(self())

    log = crash_log(pid, fn -> GenServer.call(pid, %{"password" => "kept-1851"}) end)

    assert log =~ ~s|Last message (from #{test_pid}): %{"password" => "kept-1851"}|
  end

  describe "install/0" do
    test "the application installed the filter ahead of Logger's translator" do
      ids = filter_ids()

      assert CrashReportFilter.id() in ids
      assert :logger_translator in ids

      assert Enum.find_index(ids, &(&1 == CrashReportFilter.id())) <
               Enum.find_index(ids, &(&1 == :logger_translator))
    end

    test "a second install returns :ok and leaves the filters as they were" do
      before = :logger.get_primary_config().filters
      assert CrashReportFilter.id() in filter_ids()

      assert CrashReportFilter.install() == :ok
      assert :logger.get_primary_config().filters == before
    end
  end

  describe "filter/2" do
    test "a form value becomes its decoded params, each filtered key [FILTERED]" do
      value = "name=visible-name&secrets[1][api_key]=#{@key}&user[password]=#{@password}"
      event = terminate_event(form_event("save", value))

      filtered = CrashReportFilter.filter(event, [])

      assert filtered_value(filtered) == %{
               "name" => "visible-name",
               "secrets" => "[FILTERED]",
               "user" => %{"password" => "[FILTERED]"}
             }

      %{msg: {:report, report}} = filtered
      %{msg: {:report, original}} = event
      assert Map.delete(report, :last_message) == Map.delete(original, :last_message)
      assert %{report.last_message | payload: nil} == %{original.last_message | payload: nil}

      assert Map.delete(report.last_message.payload, "value") == %{
               "type" => "form",
               "event" => "save"
             }

      assert Map.delete(filtered, :msg) == Map.delete(event, :msg)
    end

    test "a value that does not decode becomes [FILTERED]" do
      too_deep = "a" <> String.duplicate("[x]", 40) <> "=1"

      for value <- ["secrets=#{@key}&a=%FF", "a=%E9t%C3", too_deep] do
        event = terminate_event(form_event("save", value))
        assert filtered_value(CrashReportFilter.filter(event, [])) == "[FILTERED]", value
      end
    end

    test "every other event comes back as it came" do
      message = form_event("save", "secrets=#{@key}")

      events = [
        %{level: :error, meta: %{}, msg: {:string, "secrets=#{@key}"}},
        %{level: :error, meta: %{}, msg: {"~p", [message]}},
        %{level: :error, meta: %{}, msg: {:report, [last_message: message]}},
        put_in(
          terminate_event(message),
          [:msg, Access.elem(1), :label],
          {:gen_event, :terminate}
        ),
        terminate_event(%{"password" => "kept-1851"}),
        terminate_event(%{message | payload: %{"value" => %{"secrets" => @key}}}),
        terminate_event(%{message | payload: %{"event" => "save"}}),
        terminate_event(%{message | payload: "secrets=#{@key}"}),
        terminate_event(%{message | payload: %{"value" => nil}}),
        terminate_event(%{message | payload: %{"value" => 7}}),
        terminate_event(%{message | payload: %{"value" => ["secrets=#{@key}"]}}),
        %{level: :error, meta: %{}, msg: {:report, %{label: {:gen_server, :terminate}}}}
      ]

      for event <- events do
        assert CrashReportFilter.filter(event, []) === event
      end
    end
  end

  defp filter_ids, do: Enum.map(:logger.get_primary_config().filters, &elem(&1, 0))
end
