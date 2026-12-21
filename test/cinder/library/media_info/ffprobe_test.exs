defmodule Cinder.Library.MediaInfo.FfprobeTest do
  use ExUnit.Case, async: false

  alias Cinder.Acquisition.Language
  alias Cinder.BoundedCommand
  alias Cinder.CallTrace
  alias Cinder.ConfigCase
  alias Cinder.Library.{MediaInfo.Ffprobe, PolicyVerifier}
  alias Cinder.Test.OsProcess

  import Cinder.Test.PriorityShims,
    only: [put_shims: 3, write_stub!: 4, recorded: 2, priority: 1]

  setup do
    ffmpeg_bin = Application.get_env(:cinder, :ffmpeg_bin)
    ffprobe_bin = Application.get_env(:cinder, :ffprobe_bin)

    on_exit(fn ->
      restore_bin(:ffmpeg_bin, ffmpeg_bin)
      restore_bin(:ffprobe_bin, ffprobe_bin)
    end)
  end

  # For the tests that read the stub's pid file: wide enough for the stub to start and write it
  # before the bound kills it on most loaded CI runs (#636). When the bound kills the command
  # first, the stub writes none, and those tests then pass without checking the kill (#1401).
  # Tests that only assert `{:error, :timeout}` keep their 150 ms bound, since a slow start can't
  # change their result.
  @pid_bound_ms 1_000

  @tag :tmp_dir
  test "health/0 is :ok when the binary runs and exits zero", %{tmp_dir: tmp} do
    path = Path.join(tmp, "ffprobe")
    File.write!(path, "#!/bin/sh\nexit 0\n")
    File.chmod!(path, 0o755)
    Application.put_env(:cinder, :ffprobe_bin, path)

    assert Ffprobe.health() == :ok
  end

  @tag :tmp_dir
  test "health/0 surfaces a non-zero exit", %{tmp_dir: tmp} do
    path = Path.join(tmp, "ffprobe")
    File.write!(path, "#!/bin/sh\nprintf 'boom' >&2\nexit 3\n")
    File.chmod!(path, 0o755)
    Application.put_env(:cinder, :ffprobe_bin, path)

    assert Ffprobe.health() == {:error, {:ffprobe_exit, 3, "boom"}}
  end

  test "health/0 surfaces a missing binary as an error instead of crashing" do
    Application.put_env(:cinder, :ffprobe_bin, "definitely-not-a-real-binary")

    assert {:error, %ErlangError{original: :enoent}} = Ffprobe.health()
  end

  test "parse dedups repeated audio/subtitle languages, preserving first-seen order" do
    out = "audio,1,eng\naudio,0,eng\naudio,0,fre\nsubtitle,0,eng\nsubtitle,0,eng\n"
    assert %{audio: ["eng", "fre"], subtitles: ["eng"]} = Ffprobe.parse(out)
  end

  # An `und` entry in :audio would trip Language.audio_satisfies?/2's unrecognised-code escape and
  # silently disable wrong-language parks for the whole file, so it stays out.
  test "an untagged default track never leaks into :audio" do
    out = "audio,1,und\naudio,0,tur\n"
    assert %{audio: ["tur"]} = Ffprobe.parse(out)
    refute Language.audio_satisfies?("en", ["tur"])
  end

  # The container line real ffprobe 9.0 prints after the stream rows for `format=duration`: the
  # bare seconds, or "N/A" when the input doesn't say. Neither may be read as a stream.
  test "parse reads the container duration line apart from the stream rows" do
    out = "video,0\naudio,1,eng\n7.023000\n"

    assert Ffprobe.parse(out) == %{
             audio: ["eng"],
             subtitles: [],
             default_audio: "eng",
             duration: 7.023
           }

    assert %{audio: ["eng"], audio_unknown?: false} = Ffprobe.parse_policy(out)

    assert %{audio: ["eng"], duration: nil} = Ffprobe.parse("video,0\naudio,1,eng\nN/A\n")
  end

  @tag :tmp_dir
  test "probe asks ffprobe for the default disposition, not just codec_type + language", %{
    tmp_dir: tmp
  } do
    argv = Path.join(tmp, "argv")
    path = Path.join(tmp, "ffprobe")
    File.write!(path, "#!/bin/sh\nprintf '%s\\n' \"$@\" > #{argv}\n")
    File.chmod!(path, 0o755)
    Application.put_env(:cinder, :ffprobe_bin, path)

    assert {:ok, _} = Ffprobe.probe("/media/m.mkv")

    # Pins the arity contract parse_row/1's three-field split depends on.
    assert File.read!(argv) =~
             "stream=codec_type:stream_disposition=default:stream_tags=language"
  end

  test "parse_policy preserves whether audio and subtitle streams have unknown tags" do
    out = "video,0,\naudio,1,eng\naudio,0,und\nsubtitle,0,fre\nsubtitle,0,\n"

    assert Ffprobe.parse_policy(out) == %{
             audio: ["eng"],
             subtitles: ["fre"],
             audio_unknown?: true,
             subtitle_unknown?: true,
             default_audio: "eng"
           }

    assert %{audio: ["eng"], subtitles: ["fre"]} = Ffprobe.parse(out)
  end

  @tag :tmp_dir
  test "policy failure evidence strips ffprobe stderr while Standard probe keeps diagnostics", %{
    tmp_dir: tmp
  } do
    source = "/downloads/private/anime.mkv"
    stderr = "#{source}: token=secret: invalid data"
    path = Path.join(tmp, "ffprobe")
    File.write!(path, "#!/bin/sh\nprintf '#{stderr}\\n' >&2\nexit 7\n")
    File.chmod!(path, 0o755)
    Application.put_env(:cinder, :ffprobe_bin, path)

    assert Ffprobe.probe(source) == {:error, {:ffprobe_exit, 7, stderr}}

    assert {:unavailable, {:probe_failed, "anime.mkv", {:ffprobe_exit, 7}}} =
             result = PolicyVerifier.verify_sources([source], policy_snapshot(), Ffprobe)

    refute inspect(result) =~ source
    refute inspect(result) =~ stderr
    refute inspect(result) =~ "secret"
  end

  test "parse_subtitle_tracks/1 keeps supported text tracks in ffprobe order" do
    assert Ffprobe.parse_subtitle_tracks(%{
             "streams" => [
               %{
                 "index" => 2,
                 "codec_name" => "subrip",
                 "tags" => %{"language" => "eng"},
                 "disposition" => %{"default" => 1, "forced" => 0}
               },
               %{
                 "index" => 3,
                 "codec_name" => "hdmv_pgs_subtitle",
                 "tags" => %{"language" => "fra"},
                 "disposition" => %{"default" => 0, "forced" => 0}
               }
             ]
           }) == [
             %{
               index: 2,
               language: "eng",
               default?: true,
               forced?: false,
               hearing_impaired?: false,
               packet_count: 0
             }
           ]
  end

  test "parse_subtitle_tracks/1 exposes packet counts for broadest-reference selection" do
    assert Ffprobe.parse_subtitle_tracks(%{
             "streams" => [
               %{
                 "index" => 2,
                 "codec_name" => "subrip",
                 "nb_read_packets" => "18",
                 "disposition" => %{"forced" => 0}
               },
               %{
                 "index" => 4,
                 "codec_name" => "ass",
                 "nb_read_packets" => "N/A",
                 "disposition" => %{"forced" => 0}
               }
             ]
           }) == [
             %{
               index: 2,
               language: "und",
               default?: false,
               forced?: false,
               hearing_impaired?: false,
               packet_count: 18
             },
             %{
               index: 4,
               language: "und",
               default?: false,
               forced?: false,
               hearing_impaired?: false,
               packet_count: 0
             }
           ]
  end

  # The average rate is the real frame duration; a telecined file can report 60000/1001 as
  # `r_frame_rate`, which would make every frame-based subtitle rule 2.5x too tight. Cover art is
  # also a video stream, and an unknown average ("0/0") must fall back rather than divide by zero.
  test "parse_frame_rate/1 reads the real video's average rate, skipping cover art" do
    assert Ffprobe.parse_frame_rate(%{
             "streams" => [
               %{
                 "avg_frame_rate" => "90000/1",
                 "r_frame_rate" => "90000/1",
                 "disposition" => %{"attached_pic" => 1}
               },
               %{
                 "avg_frame_rate" => "24000/1001",
                 "r_frame_rate" => "60000/1001",
                 "disposition" => %{"attached_pic" => 0}
               }
             ]
           }) == 24_000 / 1001

    assert Ffprobe.parse_frame_rate(%{
             "streams" => [%{"avg_frame_rate" => "0/0", "r_frame_rate" => "25/1"}]
           }) == 25.0

    assert Ffprobe.parse_frame_rate(%{"streams" => [%{"avg_frame_rate" => "0/0"}]}) == nil
  end

  # ffmpeg's scdet reports each cut on stderr among its other log lines; a cut can be reported
  # twice and out of order when filters flush. What comes back is each cut once, in ms, ascending.
  @tag :tmp_dir
  test "shot_changes/1 reads the cuts scdet logs, once each, in milliseconds", %{tmp_dir: tmp} do
    use_ffmpeg_bin(tmp, """
    printf 'Input #0, matroska,webm\\n' >&2
    printf '[Parsed_scdet_1 @ 0x1] lavfi.scd.score: 42.1, lavfi.scd.time: 50.592\\n' >&2
    printf '[Parsed_scdet_1 @ 0x1] lavfi.scd.score: 23.4, lavfi.scd.time: 40.374\\n' >&2
    printf '[Parsed_scdet_1 @ 0x1] lavfi.scd.score: 23.4, lavfi.scd.time: 40.374\\n' >&2
    """)

    assert Ffprobe.shot_changes("/media/movie.mkv") == {:ok, [40_374, 50_592]}
  end

  @tag :tmp_dir
  test "extract_subtitle/2 returns trimmed stderr on a failed process", %{tmp_dir: tmp} do
    use_ffmpeg_bin(tmp, "printf 'partial output'; printf 'cannot decode\\n' >&2; exit 7")

    assert Ffprobe.extract_subtitle("/media/movie.mkv", 2) ==
             {:error, {:ffmpeg_exit, 7, "cannot decode"}}
  end

  # #861: ffprobe logs a damaged block on stderr and still exits 0. Merged into stdout, that line
  # broke the JSON, and the failed probe read the whole file again on every sweep.
  @tag :tmp_dir
  test "subtitle_tracks/1 parses stdout's JSON when ffprobe also logs to stderr", %{tmp_dir: tmp} do
    use_ffprobe_bin(tmp, """
    printf '[matroska,webm @ 0x1] Invalid block\\n' >&2
    printf '{"streams":[{"index":2,"codec_name":"subrip","nb_read_packets":"900"}]}'
    """)

    assert {:ok, [%{index: 2, packet_count: 900}]} = Ffprobe.subtitle_tracks("/media/movie.mkv")
  end

  @tag :tmp_dir
  test "subtitle_tracks/1 returns trimmed stderr on a failed process", %{tmp_dir: tmp} do
    use_ffprobe_bin(tmp, "printf '{'; printf 'Invalid data found\\n' >&2; exit 1")

    assert Ffprobe.subtitle_tracks("/media/movie.mkv") ==
             {:error, {:ffprobe_exit, 1, "Invalid data found"}}
  end

  @tag :tmp_dir
  test "probe/1 kills a hung ffprobe process and returns {:error, :timeout} within its bound", %{
    tmp_dir: tmp
  } do
    use_hanging_ffprobe(tmp)
    with_short_timeout(:ffprobe_probe_timeout_ms, 150)

    t0 = System.monotonic_time(:millisecond)
    assert Ffprobe.probe("/media/movie.mkv") == {:error, :timeout}
    assert System.monotonic_time(:millisecond) - t0 < 3000
  end

  @tag :tmp_dir
  test "frame_rate/1 kills a hung ffprobe process and returns {:error, :timeout} within its bound",
       %{tmp_dir: tmp} do
    use_hanging_ffprobe(tmp)
    with_short_timeout(:ffprobe_probe_timeout_ms, 150)

    t0 = System.monotonic_time(:millisecond)
    assert Ffprobe.frame_rate("/media/movie.mkv") == {:error, :timeout}
    assert System.monotonic_time(:millisecond) - t0 < 3000
  end

  # `shot_changes/1` runs ffmpeg under `nice`, which `exec`s it in place: the pid the stub records
  # is the pid the bound kills.
  @tag :tmp_dir
  test "shot_changes/1 kills a hung ffmpeg process and returns {:error, :timeout} within its bound",
       %{tmp_dir: tmp} do
    pidfile = Path.join(tmp, "ffmpeg.pid")
    use_ffmpeg_bin(tmp, "echo $$ > #{pidfile}\nexec sleep 30")
    with_short_timeout(:ffmpeg_shot_changes_timeout_ms, @pid_bound_ms)

    t0 = System.monotonic_time(:millisecond)
    assert Ffprobe.shot_changes("/media/movie.mkv") == {:error, :timeout}
    assert System.monotonic_time(:millisecond) - t0 < 3000

    assert_gone_if_recorded(pidfile)
  end

  # Proves the deadline is an ABSOLUTE bound, not a per-message poll tick that a chatty process
  # can keep resetting: this stub emits `:data` continuously, as fast as the shell can write, so
  # a loop that only re-checks the deadline in its `after` branch — the module's actual shape
  # before this test was added, with a fixed 100ms poll interval — would have that timer's clock
  # perpetually reset by a message already waiting in the mailbox by the time each `receive` is
  # re-entered, and would never time out at all: confirmed directly against the pre-fix
  # `supervise/4` (calling `Ffprobe.extract_subtitle/2` outside ExUnit, with this exact stub) —
  # it hung indefinitely rather than returning `{:error, :timeout}`. A slower, sleep-throttled
  # version of this same stub was tried first and did not reliably fail under `mix test`'s own
  # scheduler load (many concurrent test processes introduce enough incidental scheduling gaps
  # to occasionally let a 100ms `after` fire "by accident"); this max-speed, no-sleep version
  # leaves no such gap and fails deterministically instead. `extract_subtitle/2` (ffmpeg piping
  # SRT to stdout) is the real-world path most exposed to this: a corrupt/pathological stream can
  # make ffmpeg emit output continuously.
  @tag :tmp_dir
  @tag timeout: 15_000
  test "extract_subtitle/2 still times out when the process emits data faster than any poll tick",
       %{tmp_dir: tmp} do
    pidfile = Path.join(tmp, "ffmpeg.pid")
    use_ffmpeg_bin(tmp, "echo $$ > #{pidfile}\nwhile :; do printf spam; done")
    with_short_timeout(:ffmpeg_extract_timeout_ms, @pid_bound_ms)

    t0 = System.monotonic_time(:millisecond)
    assert Ffprobe.extract_subtitle("/media/movie.mkv", 2) == {:error, :timeout}
    elapsed = System.monotonic_time(:millisecond) - t0

    # Close to the configured bound (not merely "eventually finite") — proves the deadline fired
    # on schedule rather than being starved indefinitely by the continuous stream of data. The
    # ceiling sits 5 s past the deadline because `elapsed` also counts the work outside it, which
    # a loaded runner slows: the executable lookups and `Port.open/2` before the deadline starts,
    # and after it fires the kill, the reap and the mailbox drain, while the stub burns a core and
    # floods this mailbox until the kill lands. Run 2520 measured 3458 ms (#984). A deadline that
    # never fires still fails, on the 15 s tag timeout above.
    assert elapsed >= @pid_bound_ms
    assert elapsed < @pid_bound_ms + 5_000

    assert_gone_if_recorded(pidfile)
  end

  # #2233: once the extraction finds a drawing in its ASS copy, a second ffmpeg run converts that
  # copy without the drawing, under its own deadline of one minute. A strip past it is the
  # extraction's error, never the SRT with the drawing in it, and the copy is removed.
  @tag :tmp_dir
  @tag timeout: 30_000
  test "extract_subtitle/2 kills a hung drawing strip and removes its ASS copy", %{tmp_dir: tmp} do
    use_drawing_ffmpeg(tmp, "printf stripped")

    {result, calls} =
      CallTrace.calls({BoundedCommand, :run, 4}, fn ->
        Ffprobe.extract_subtitle("/media/movie.mkv", 2)
      end)

    assert result == {:ok, "stripped"}
    assert [_extraction, %{args: [_executable, _args, 60_000, _opts]}] = calls

    pidfile = Path.join(tmp, "ffmpeg.pid")
    use_drawing_ffmpeg(tmp, "echo $$ > \"$0.pid\"\nexec sleep 30")
    ConfigCase.put_env(:ffmpeg_drawing_strip_timeout_ms, @pid_bound_ms)

    assert Ffprobe.extract_subtitle("/media/movie.mkv", 2) == {:error, :timeout}

    assert_gone_if_recorded(pidfile)
    refute File.exists?(tmp |> Path.join("ffmpeg.ass-path") |> File.read!())
  end

  test "subtitle_tracks/1 surfaces a missing binary as an error instead of crashing" do
    Application.put_env(:cinder, :ffprobe_bin, "definitely-not-a-real-binary")
    assert {:error, %ErlangError{original: :enoent}} = Ffprobe.subtitle_tracks("/media/movie.mkv")
  end

  # #862: the three whole-file reads run as `ionice -c3 -t nice -n 10 <reader> ...`, so a subtitle
  # sweep leaves the disk and the CPU to playback and imports first. `Cinder.Test.PriorityShims`
  # says how the shims and the stub reader pin it.
  @whole_file_reads [
    %{
      fun: :subtitle_tracks,
      args: ["/media/movie.mkv"],
      bin: :ffprobe_bin,
      timeout: :ffprobe_subtitle_tracks_timeout_ms,
      success: ~S|printf '{"streams":[]}'|
    },
    %{
      fun: :extract_subtitle,
      args: ["/media/movie.mkv", 2],
      bin: :ffmpeg_bin,
      timeout: :ffmpeg_extract_timeout_ms,
      success: ":"
    },
    %{
      fun: :shot_changes,
      args: ["/media/movie.mkv"],
      bin: :ffmpeg_bin,
      timeout: :ffmpeg_shot_changes_timeout_ms,
      success: ":"
    }
  ]

  describe "whole-file reads" do
    @describetag :tmp_dir
    setup {Cinder.Test.PriorityShims, :real_priority_tools}

    for read <- @whole_file_reads do
      @read read

      test "#{read.fun} runs the bare reader when PATH has neither ionice nor nice", %{
        tmp_dir: tmp,
        tools: tools
      } do
        put_shims(tmp, tools, [])

        assert {:ok, _out} = run_read(@read, tmp, tools)

        assert "/media/movie.mkv" in recorded(tmp, "reader")
        assert priority(tmp) == {tools.class, tools.niceness}
      end
    end
  end

  defp reader(tmp), do: Path.join(tmp, "reader")

  # Calls `read` through a stub reader that records its pid and arguments in `reader.log` and its
  # niceness and I/O class in `priority`, then runs `script` (by default, output the read parses
  # as a success). Returns the read's result.
  defp run_read(read, tmp, tools, script \\ nil) do
    write_stub!(tmp, tools, "reader", script || read.success)
    ConfigCase.put_env(read.bin, reader(tmp))
    apply(Ffprobe, read.fun, read.args)
  end

  defp use_ffmpeg_bin(tmp, script), do: use_bin(tmp, :ffmpeg_bin, "ffmpeg", script)
  defp use_ffprobe_bin(tmp, script), do: use_bin(tmp, :ffprobe_bin, "ffprobe", script)

  defp use_bin(tmp, key, name, script) do
    path = Path.join(tmp, name)
    File.write!(path, "#!/bin/sh\n#{script}\n")
    File.chmod!(path, 0o755)
    ConfigCase.put_env(key, path)
  end

  # An ffmpeg whose extraction prints one cue and writes an ASS copy holding a drawing, with the
  # copy's path in `ffmpeg.ass-path`. Its second run, the one with no `-map`, runs `strip`. The
  # stub names its own files through `$0`, which an apostrophe in `tmp_dir` cannot break.
  defp use_drawing_ffmpeg(tmp, strip) do
    use_ffmpeg_bin(tmp, """
    case " $* " in
      *" -map "*)
        for arg; do ass=$arg; done
        printf '%s' "$ass" > "$0.ass-path"
        printf '1\\n00:00:01,000 --> 00:00:02,000\\nm 0 0 l 1 1\\n\\n'
        printf 'Dialogue: 0,0:00:01.00,0:00:02.00,Default,,0,0,0,,{\\\\p1}m 0 0 l 1 1\\n' > "$ass"
        ;;
      *)
        #{strip}
        ;;
    esac
    """)
  end

  defp use_hanging_ffprobe(tmp) do
    path = Path.join(tmp, "ffprobe")
    File.write!(path, "#!/bin/sh\nexec sleep 30\n")
    File.chmod!(path, 0o755)
    Application.put_env(:cinder, :ffprobe_bin, path)
  end

  defp with_short_timeout(key, ms) do
    previous = Application.get_env(:cinder, key)
    Application.put_env(:cinder, key, ms)
    on_exit(fn -> restore_bin(key, previous) end)
  end

  # The stub writes its pid file before anything else it runs. On a loaded runner the bound can
  # kill the command before the stub starts, leaving no pid to check (#1401), so a missing pid
  # file passes. A stub the bound left alive writes it once it starts, and fails `process_gone?/1`
  # when it starts within the wait.
  defp assert_gone_if_recorded(pidfile) do
    case OsProcess.await_record(pidfile) do
      {:ok, pid} -> assert process_gone?(pid |> String.trim() |> String.to_integer())
      :none -> :ok
    end
  end

  # `kill -0` sends no signal, just checks the pid is reachable; a real OS SIGKILL is not
  # instantaneous from the caller's point of view, so this polls a short bounded window rather
  # than asserting on the very first check.
  defp process_gone?(pid, attempts \\ 50)
  defp process_gone?(_pid, 0), do: false

  defp process_gone?(pid, attempts) do
    case System.cmd("kill", ["-0", Integer.to_string(pid)], stderr_to_stdout: true) do
      {_out, 0} ->
        Process.sleep(20)
        process_gone?(pid, attempts - 1)

      {_out, _nonzero} ->
        true
    end
  end

  defp policy_snapshot do
    %{
      "required_audio_languages" => ["ja"],
      "required_embedded_subtitle_languages" => []
    }
  end

  defp restore_bin(key, nil), do: Application.delete_env(:cinder, key)
  defp restore_bin(key, value), do: Application.put_env(:cinder, key, value)
end
