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

    # Every event raises, so the channel process dies on the message that carried it. A raise
    # leaves the handler's frame with its arity; ClauseLive below crashes on a clause mismatch,
    # whose frame holds the handler's arguments.
    @impl true
    def handle_event(event, _params, _socket), do: raise("boom on #{event}")
  end

  defmodule ClauseComponent do
    @moduledoc false
    use CinderWeb, :live_component

    @impl true
    def update(assigns, socket) do
      {:ok,
       socket
       |> assign(assigns)
       |> assign(marker: "COMPONENT-MARK-2007", form: to_form(%{}, id: "component"))}
    end

    @impl true
    def render(assigns) do
      ~H"""
      <div>
        <.form for={@form} id="component-creds" phx-submit="save" phx-target={@myself}>
          <.input field={@form[:name]} label="Name" />
          <.input field={@form["secrets[1][api_key]"]} label="API key" />
          <.input field={@form["user[password]"]} type="password" label="Password" />
        </.form>
      </div>
      """
    end

    # Only a "nomatch" param matches, so every event the test sends raises a FunctionClauseError,
    # whose top frame holds the handler's arguments, the component's socket among them.
    @impl true
    def handle_event(_event, %{"nomatch" => _}, socket), do: {:noreply, socket}
  end

  defmodule ClauseLive do
    @moduledoc false
    use CinderWeb, :live_view

    @impl true
    def mount(_params, _session, socket),
      do: {:ok, assign(socket, marker: "ASSIGN-MARK-2007", form: to_form(%{}))}

    @impl true
    def render(assigns) do
      ~H"""
      <.form for={@form} id="creds" phx-submit="save">
        <.input field={@form[:name]} label="Name" />
        <.input field={@form["secrets[1][api_key]"]} label="API key" />
        <.input field={@form["user[password]"]} type="password" label="Password" />
      </.form>
      <.live_component module={ClauseComponent} id="component" />
      """
    end

    # "parse" hands the password to a BIF that refuses it: an ArgumentError whose top frame,
    # :erlang.binary_to_integer/1, holds the password. Every other event, and a "parse" with no
    # password, matches only a "nomatch" param, as in ClauseComponent.
    @impl true
    def handle_event("parse", %{"user" => %{"password" => password}}, socket),
      do: {:noreply, assign(socket, parsed: String.to_integer(password))}

    def handle_event(_event, %{"nomatch" => _}, socket), do: {:noreply, socket}
  end

  defmodule CrashServer do
    @moduledoc false
    use GenServer

    @impl true
    def init(state), do: {:ok, state}

    @impl true
    def handle_call(_message, _from, _state), do: raise("boom")
  end

  defmodule ClauseServer do
    @moduledoc false
    use GenServer

    @impl true
    def init(state), do: {:ok, state}

    # Only :ping matches, so any other call raises a FunctionClauseError.
    @impl true
    def handle_call(:ping, _from, state), do: {:reply, :pong, state}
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

  # A handler with no clause for the params dies on a FunctionClauseError. Without the filter's
  # frame rewrite, Logger.Translator prints the top frame of its stack trace with the call's
  # arguments: the params and the socket, whose assigns hold the marker of the page, or of the
  # component whose handler crashed.
  describe "a LiveView crash on a handler with no matching clause" do
    test "a submit's report names the handler's arity and holds neither secret nor the assign", %{
      conn: conn
    } do
      {:ok, view, _html} = live_isolated(conn, ClauseLive)

      log = crash_log(view.pid, fn -> view |> form("#creds", @fields) |> render_submit() end)

      assert_report(log)
      assert log =~ "FunctionClauseError"
      assert log =~ "CrashReportFilterTest.ClauseLive.handle_event/3"
      assert log =~ ~s("name" => "visible-name")
      refute log =~ @key
      refute log =~ @password
      refute log =~ "ASSIGN-MARK-2007"
    end

    test "a click's report names the handler's arity and holds neither password nor assign", %{
      conn: conn
    } do
      {:ok, view, _html} = live_isolated(conn, ClauseLive)
      value = %{"user" => %{"password" => @password}, "id" => "7"}

      log = crash_log(view.pid, fn -> render_click(view, "pick", value) end)

      assert_report(log)
      assert log =~ "CrashReportFilterTest.ClauseLive.handle_event/3"
      assert log =~ ~s("id" => "7")
      refute log =~ @password
      refute log =~ "ASSIGN-MARK-2007"
    end

    test "a LiveComponent's submit report names its arity and holds neither secret nor its assign",
         %{
           conn: conn
         } do
      {:ok, view, _html} = live_isolated(conn, ClauseLive)

      log =
        crash_log(view.pid, fn ->
          view |> form("#component-creds", @fields) |> render_submit()
        end)

      assert_report(log)
      assert log =~ "CrashReportFilterTest.ClauseComponent.handle_event/3"
      assert log =~ ~s("name" => "visible-name")
      refute log =~ @key
      refute log =~ @password
      refute log =~ "COMPONENT-MARK-2007"
    end
  end

  test "a BIF's refusal in a LiveView handler shows the BIF's arity, not the param", %{
    conn: conn
  } do
    {:ok, view, _html} = live_isolated(conn, ClauseLive)
    value = %{"user" => %{"password" => @password}}

    log = crash_log(view.pid, fn -> render_click(view, "parse", value) end)

    assert_report(log)
    assert log =~ "ArgumentError"
    assert log =~ ":erlang.binary_to_integer/1"
    refute log =~ @password
  end

  test "a GenServer that is not a LiveView keeps its frame's arguments" do
    pid =
      start_supervised!(%{
        id: ClauseServer,
        start: {GenServer, :start_link, [ClauseServer, "SERVER-STATE-2007"]},
        restart: :temporary
      })

    log = crash_log(pid, fn -> GenServer.call(pid, %{"password" => "kept-2007"}) end)

    assert log =~ "FunctionClauseError"
    assert log =~ ~s|ClauseServer.handle_call(%{"password" => "kept-2007"}, |
    assert log =~ ~s|, "SERVER-STATE-2007")|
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

    test "each frame's argument list becomes its arity, whatever the payload holds" do
      fun = fn _x -> :ok end
      location = [file: ~c"lib/x.ex", line: 1]

      stack = [
        {Some.Live, :handle_event, ["save", %{"secrets" => @key}, :socket], location},
        {Some.Live, :other, 2, []},
        {fun, [@password], []},
        {Some.Live, :improper, [@key | @password], []},
        :not_a_frame
      ]

      dropped = [
        {Some.Live, :handle_event, 3, location},
        {Some.Live, :other, 2, []},
        {fun, 1, []},
        {Some.Live, :improper, 1, []},
        :not_a_frame
      ]

      message = form_event("save", "secrets=#{@key}")

      payloads = [
        message.payload,
        %{"value" => %{"secrets" => @key}},
        %{"event" => "save"},
        "secrets=#{@key}"
      ]

      for payload <- payloads,
          {stack, dropped} <- [{stack, dropped}, {[hd(stack) | :tail], [hd(dropped) | :tail]}] do
        event =
          put_in(
            terminate_event(%{message | payload: payload}),
            [:msg, Access.elem(1), :reason],
            {:function_clause, stack}
          )

        %{msg: {:report, report}} = CrashReportFilter.filter(event, [])
        assert report.reason == {:function_clause, dropped}, inspect(payload)
      end
    end

    test "a reason that is not an exception with a stack trace comes back as it came" do
      message = form_event("save", "secrets=#{@key}")
      frame = {Some.Live, :handle_event, ["save", %{"secrets" => @key}, :socket], []}
      %{msg: {:report, report}} = event = terminate_event(%{message | payload: %{"event" => "x"}})

      reasons = [
        :normal,
        {:shutdown, :closed},
        {:boom, :not_a_list},
        {:boom, [frame], :extra},
        [frame]
      ]

      events = [
        %{event | msg: {:report, Map.delete(report, :reason)}}
        | for(reason <- reasons, do: %{event | msg: {:report, %{report | reason: reason}}})
      ]

      for event <- events do
        assert CrashReportFilter.filter(event, []) === event
      end
    end

    test "a failed call's exit keeps the call and the called process's frames" do
      callee = {Some.Server, :handle_call, [%{"secrets" => @key}, :from, :state], []}
      call = {GenServer, :call, [self(), %{"secrets" => @key}, 5_000]}
      caller = {Some.Live, :handle_event, ["go", %{"secrets" => @key}, :socket], []}
      message = form_event("save", "secrets=#{@key}")

      event =
        put_in(
          terminate_event(message),
          [:msg, Access.elem(1), :reason],
          {{{:function_clause, [callee]}, call}, [caller]}
        )

      %{msg: {:report, report}} = CrashReportFilter.filter(event, [])

      assert report.reason ==
               {{{:function_clause, [callee]}, call}, [{Some.Live, :handle_event, 3, []}]}
    end

    test "a report with a last message other than a socket message keeps its frames" do
      frame = {Some.Live, :handle_event, ["save", %{"secrets" => @key}, :socket], []}

      for last_message <- [%{"password" => "kept-2007"}, {:"$gen_call", {self(), :ref}, :x}] do
        event =
          put_in(
            terminate_event(last_message),
            [:msg, Access.elem(1), :reason],
            {:function_clause, [frame]}
          )

        assert CrashReportFilter.filter(event, []) === event
      end
    end
  end

  defp filter_ids, do: Enum.map(:logger.get_primary_config().filters, &elem(&1, 0))
end
