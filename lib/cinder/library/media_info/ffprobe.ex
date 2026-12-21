defmodule Cinder.Library.MediaInfo.Ffprobe do
  @moduledoc """
  `Cinder.Library.MediaInfo` via the `ffprobe` CLI (FFmpeg). Reads every stream's `codec_type`,
  `default` disposition and `language` tag in one call, buckets audio vs subtitle streams, and
  drops untagged/`und` streams. `default_audio` reports the default audio track's language
  separately — `nil` unless every default-flagged track names the same language, since Matroska's
  FlagDefault means "eligible for automatic selection", not "this one plays" (issue #197).

  Returns `{:ok, %{audio: codes, subtitles: codes, default_audio: code | nil, duration: seconds | nil}}` or
  `{:error, reason}` when `ffprobe` is missing, exits non-zero, or is killed for exceeding its
  bound. The two probes degrade differently on that error: a `probe/1` error (or empty lists) is
  "can't verify" and the name-based audio check imports anyway, so a host without `ffprobe` never
  blocks that path; a `probe_policy/1` error becomes `{:unavailable, _}` in
  `Cinder.Library.PolicyVerifier` and holds the item as "needs verification" whenever the frozen
  release-policy snapshot names a required audio or embedded-subtitle language.

  The binary is `ffprobe` on `PATH` by default; override with `config :cinder, :ffprobe_bin`. The
  companion `ffmpeg` binary (used by `extract_subtitle/2` and `shot_changes/1`) defaults to
  `ffmpeg` on `PATH`; override with `config :cinder, :ffmpeg_bin`. Those two calls and
  `subtitle_tracks/1` read the whole file, so they run at the idle I/O class when `ionice` is on
  `PATH` and under `nice -n 10` when `nice` is (#862).

  ## Bounded subprocess execution (issue #447)

  `probe/1`, `probe_policy/1`, `subtitle_tracks/1` and `extract_subtitle/2` all shell out to
  inspect an actual file's bytes, unlike `health/0`'s cheap `-version` no-file call.
  `probe/1`/`probe_policy/1` (via `Cinder.Library.capture_media/1`, `verify_audio/2`,
  `reject_wrong_audio/2`, and `Cinder.Library.PolicyVerifier.verify_release/3` /
  `verify_runtime/3`) run synchronously inside
  `Cinder.Download.Poller`/`Cinder.Download.TvPoller`'s single-process tick, and `isolate/2`'s
  bare `rescue` is not a timeout boundary — a hung `ffprobe` there used to stall every subsequent
  tick, import, and park for every movie and TV target, indefinitely.

  `subtitle_tracks/1` and `extract_subtitle/2` are reached only through `Cinder.Subtitles` —
  never from the movie/TV import poller's own tick. `Cinder.Library.PostImport.fetch_subtitles/4`
  deliberately dispatches onto `Cinder.Subtitles.Fetcher`, a dedicated serializing `GenServer`,
  *specifically* so a slow subtitle round-trip can't stall the import poller; the periodic
  `Cinder.Subtitles.Sweeper` backfill is likewise its own independent poller process. A hang
  there stalls only that worker's own queue/tick, not `Poller`/`TvPoller` — but it is still a
  real, unbounded hang (an orphaned `ffprobe`/`ffmpeg` leaking a staging-file fd forever), so it
  still needs a bound. Both are, despite appearances, full-file demux passes rather than cheap
  reads — `subtitle_tracks/1`'s `-count_packets` must read every packet of the selected stream
  to EOF, and `extract_subtitle/2` must demux the whole container to EOF to extract a complete,
  interleaved subtitle track — so both get the same much larger bound,
  `@subtitle_tracks_timeout_ms` / `@extract_timeout_ms`, instead of `probe/1`/`probe_policy/1`'s
  10s: see those two attributes' comments for the measurements and worst-case arithmetic behind
  the split. The two 10s calls are the ones that actually run inside the poller tick, which is
  where a tight bound matters; the two 30-minute calls never do.

  Every call this module makes (`probe/1`, `probe_policy/1`, `subtitle_tracks/1`,
  `extract_subtitle/2`, `frame_rate/1`, `shot_changes/1` and `health/0`) runs through
  `Cinder.BoundedCommand.run/4`: a supervised `Port` whose process group gets `SIGKILL` at the
  bound (#510, #876: `health/0`'s own `-version` no-file call used the lighter
  `Task.async`/`Task.yield`/`Task.shutdown(:brutal_kill)` idiom until it was found to leak).
  `Task.shutdown(:brutal_kill)` only kills the *Elixir* task; closing a port does not kill the
  child OS process on the other end when that child never reads stdin, which is exactly `ffmpeg`
  and `ffprobe`'s situation here (`ffmpeg` is invoked with `-nostdin`). Since both the poller and
  `Cinder.Subtitles.Fetcher`/`Sweeper` retry (every tick, or every enqueued/swept file), that
  lighter idiom would leak one orphaned `ffprobe`/`ffmpeg` per retry, each holding an open file
  descriptor on the staging file being probed, which is worse than the original hang.

  Neither `Poller`, `TvPoller`, nor `Cinder.Subtitles.Sweeper` (all three built on the same
  `PollerSkeleton`) traps exits or has a catch-all `handle_info/2`, so a stray port message
  reaching them after a call returned would crash them. `BoundedCommand.run/4` drains every port
  message before it returns, timeout or not.
  """
  @behaviour Cinder.Library.MediaInfo

  alias Cinder.Acquisition.Language
  alias Cinder.BoundedCommand
  alias Cinder.Library.MediaInfo.AssDrawings
  alias Cinder.LowPriority

  @ignored ~w(und unknown)
  @text_codecs ~w(subrip ass ssa mov_text text webvtt)
  @stderr_env "CINDER_FFMPEG_STDERR"
  @health_timeout 3_000

  # `probe/1`/`probe_policy/1` read stream metadata only — codec_type/disposition/language tags,
  # no decoding, no packet counting — matching `Cinder.Library.AudioProbe.Ffprobe`'s own
  # `@probe_timeout 10_000` for the same class of call. `subtitle_tracks/1` looks like the same
  # class of call but is NOT: see `@subtitle_tracks_timeout_ms` below.
  @probe_timeout_ms 10_000

  # `subtitle_track_args/1` passes `-count_packets`, which ffprobe's own docs describe as
  # counting packets per stream: the demuxer must read every packet of the selected stream from
  # start to EOF, not just parse the container header, so this is NOT a cheap metadata-only read
  # despite `-select_streams s` narrowing what gets *reported*. Measured directly against
  # `subtitle_track_args/1`'s exact argument list (ffprobe 9.0.1, synthetic MKVs with one
  # embedded SRT track, page cache warm so the numbers isolate CPU/demux cost from disk I/O): the
  # same command WITHOUT `-count_packets` held flat at ~30-40ms from a 31KB/10s file up to a
  # 249MB/24h file (an 8000x size range — a pure header read), while WITH `-count_packets` grew
  # from ~31ms (4 packets) to ~84ms (28,800 packets) over that same range. The cost scales with
  # content, confirming the documented behaviour rather than assuming it. `-count_packets` cannot
  # be dropped to dodge this: `Cinder.Subtitles.Sync.Reference.resolver/2` sorts candidate tracks
  # by `packet_count` to pick the broadest-reference one, so the count is load-bearing.
  #
  # That warm-cache run only isolates CPU/demux cost — not what a 30-minute bound needs to prove,
  # I/O is. Measured again at real scale, cold cache, to close that gap: three real H.264/AAC/SRT
  # MKVs (1.02GB/4.03GB/10.05GB, ffmpeg-encoded, not the tiny synthetic files above), page cache
  # evicted per file with `posix_fadvise(fd, 0, 0, POSIX_FADV_DONTNEED)` (no root needed; verified
  # 0 resident pages via `fincore` before each run) so every read actually hits disk. This exact
  # `subtitle_track_args/1` command, cold: 0.31s/0.66s/1.48s across the three sizes — linear in
  # file size, user-CPU alone holding at ~0.02-0.03s/GB throughout; the extraction command (then
  # SRT output only, before #2233 added the ASS copy of `ffmpeg_args/3`) showed
  # the identical linear, CPU-negligible shape (0.27s/0.68s/1.50s cold). So this bound is sized by
  # I/O THROUGHPUT, not CPU or packet count — extrapolating the measured CPU rate to 80GB adds
  # only ~2s against the ~1024s I/O term below. The one number that arithmetic still can't touch —
  # no household NAS exists to test against here — is the assumed ~80MB/s sustained throughput
  # itself: a conservative, commonly-cited real-world SMB/NFS-over-gigabit figure, not a
  # measurement, and the single input that would change this bound if it's wrong. Real deployment
  # telemetry (this household's actual largest file, its actual sustained transfer rate) is what
  # should recalibrate it, not a lab run against synthetic content on local disk.
  #
  # Unlike `probe/1`/`probe_policy/1`, `subtitle_tracks/1` never runs inside
  # `Poller`/`TvPoller`'s tick (see the moduledoc) — only inside `Cinder.Subtitles.Fetcher`'s own
  # serialized queue or `Cinder.Subtitles.Sweeper`'s own independent tick — so a generous bound
  # here only delays the next queued subtitle fetch or the rest of one sweep pass, never an
  # import/grab/park cycle. Nothing can turn that delay into a crash: `Fetcher` defines no
  # `handle_call` (nothing ever blocks waiting on it), and `Cinder.Subtitles.Sync.Worker` never
  # blocks on the probe either — `Worker.start_next/1` spawns it `Task.Supervisor.async_nolink` and
  # returns immediately, and every `handle_call` the Worker answers (e.g.
  # `Worker.managed_video_paths/1`) replies straight from `state`, never from the in-flight task —
  # so no LiveView or HTTP request can hang or crash behind a long probe. Worst realistic case for
  # this deployment: a 60-80GB 4K UHD remux (Cinder's own target deployment serves media over a
  # household NAS) read over a gigabit link — at the assumed ~80MB/s above, ~1024s (~17 minutes) of
  # I/O plus ~2s of CPU. 30 minutes leaves comfortable headroom over that projected worst case while
  # still turning a genuinely hung/corrupt probe into a finite failure instead of parking
  # `Fetcher`'s queue (or one `Sweeper` pass) forever. The asymmetry favors staying generous: a
  # bound below a legitimate scan gets the call killed and `Reference.resolver/2` silently falls
  # back to `&Reference.audio/1` (reference.ex:11) — degraded sync quality with no visible error —
  # while a bound above one only delays background work by the time that work would legitimately
  # have taken anyway.
  #
  # `extract_subtitle/2` shares this exact bound and reasoning, not `probe/1`/`probe_policy/1`'s
  # 10s: `ffmpeg_args/3` (`-i <path> -map 0:<index> -c:s srt -f srt pipe:1 ...`) has to demux the
  # whole input from start to EOF to extract a COMPLETE subtitle track, for the same reason
  # `-count_packets` does — a subtitle stream's packets are interleaved with every other stream's
  # throughout the container, not stored contiguously. The cold-cache measurement above (0.27s/
  # 0.68s/1.50s across 1.02GB/4.03GB/10.05GB) shows the identical linear, I/O-dominated shape, so
  # it gets the identical 30-minute bound. One property worth recording, not changing here:
  # `Cinder.Subtitles.Sync.Reference.select/4` calls this inside `Enum.find_value/3`
  # (reference.ex:22-27), trying each same-language non-forced candidate track until one succeeds
  # — every attempt is its own full-file demux, so a file with several candidate tracks
  # legitimately costs several full passes per sync unit, not only on a timeout. The per-call
  # bound compounds across tracks; that's inherent to the caller's retry loop, orthogonal to this
  # bound's value.
  @subtitle_tracks_timeout_ms 1_800_000
  @extract_timeout_ms 1_800_000
  # Shot detection decodes every frame of the video: 51 s per 300 s of 1080p h264 on the 2-core
  # prod box (measured 2026-10-13), so about 7 minutes per 45-minute episode and 20+ for a long
  # film. 90 minutes leaves room for a 3-hour film on a busy box.
  @shot_changes_timeout_ms 5_400_000
  # The second step of `extract_subtitle/2` converts the extracted ASS, with its drawings removed,
  # and never reads the video. Monogatari S00E18's `en` sidecar, drawings included, held 14.3 MB
  # (#2233). On the dev host, during a full `mix test`, ffmpeg 9.1 converted an 18 MB ASS of
  # 150,000 events in 2.2 s.
  @drawing_strip_timeout_ms 60_000

  @impl true
  def probe(path), do: run_probe(path, &parse/1)

  @impl true
  def probe_policy(path), do: run_probe(path, &parse_policy/1)

  # `-version` is a cheap no-file call, but that does not make a hung binary harmless (#510): it
  # must still not stall /status or "Test connection" indefinitely, and a killed Elixir task must
  # not leave the OS process behind. Bounded the same way as the file-inspecting calls below; see
  # the moduledoc's "Bounded subprocess execution" section. `run_bounded/4` already returns the
  # exact `{:error, %ErlangError{original: :enoent}}` shape a missing binary needs, so no separate
  # rescue is required here.
  @impl true
  def health do
    case run_bounded(bin(), ["-version"], health_timeout_ms(), stderr_to_stdout: true) do
      {:ok, _out, 0} -> :ok
      {:ok, out, code} -> {:error, {:ffprobe_exit, code, String.trim(out)}}
      {:error, _reason} = error -> error
    end
  end

  defp run_probe(path, parser) do
    case run_bounded(bin(), args(path), probe_timeout_ms(), stderr_to_stdout: true) do
      {:ok, out, 0} -> {:ok, parser.(out)}
      {:ok, out, code} -> {:error, {:ffprobe_exit, code, String.trim(out)}}
      {:error, _reason} = error -> error
    end
  rescue
    e -> {:error, e}
  end

  # ffprobe logs a damaged block as a `[matroska,webm @ 0x...]` line on stderr and still exits 0,
  # so stderr stays out of the JSON it prints on stdout (#861).
  @impl true
  def subtitle_tracks(path) do
    with {:ok, {executable, args}} <- low_priority(bin(), subtitle_track_args(path)),
         {:ok, out} <- run_stderr_apart(executable, args, subtitle_tracks_timeout_ms()),
         {:ok, metadata} <- Jason.decode(out) do
      {:ok, parse_subtitle_tracks(metadata)}
    else
      {:exit, code, stderr} -> {:error, {:ffprobe_exit, code, stderr}}
      {:error, _reason} = error -> error
    end
  rescue
    e -> {:error, e}
  end

  # One read of the video writes the track twice: as SRT on stdout, and as ASS to a temporary file,
  # where the `\\p` tags that mark a vector drawing survive (#2233). The SRT comes back as it is
  # when the ASS holds no drawing text. Otherwise the drawings leave the ASS, and a second ffmpeg
  # run, under its own deadline, converts that small file to SRT. ASS times hold hundredths of a
  # second, so that SRT's times are rounded to 10 ms. Any failure of that step is the extraction's
  # error: the SRT with the drawings in it never comes back.
  @impl true
  def extract_subtitle(path, index) do
    ass_path = temp_path("ass")

    try do
      with {:ok, {executable, args}} <-
             low_priority(ffmpeg_bin(), ffmpeg_args(path, index, ass_path)),
           {:ok, srt} <- run_ffmpeg(executable, args, extract_timeout_ms()) do
        without_drawings(srt, ass_path)
      end
    after
      File.rm(ass_path)
    end
  rescue
    e -> {:error, e}
  end

  # No cue, so no drawing to remove: the ASS is not read.
  defp without_drawings("", _ass_path), do: {:ok, ""}

  defp without_drawings(srt, ass_path) do
    with {:ok, ass} <- read_ass(ass_path) do
      case AssDrawings.strip(ass) do
        :unchanged -> {:ok, srt}
        {:ok, stripped} -> convert_stripped(stripped, ass_path)
      end
    end
  end

  defp read_ass(ass_path) do
    case File.read(ass_path) do
      {:ok, ass} -> {:ok, ass}
      {:error, reason} -> {:error, {:ass_copy, reason}}
    end
  end

  defp convert_stripped(stripped, ass_path) do
    with :ok <- write_ass(ass_path, stripped),
         {:ok, {executable, args}} <- low_priority(ffmpeg_bin(), stripped_args(ass_path)) do
      run_ffmpeg(executable, args, drawing_strip_timeout_ms())
    end
  end

  defp write_ass(ass_path, stripped) do
    case File.write(ass_path, stripped) do
      :ok -> :ok
      {:error, reason} -> {:error, {:ass_copy, reason}}
    end
  end

  defp run_ffmpeg(executable, args, timeout_ms) do
    case run_stderr_apart(executable, args, timeout_ms) do
      {:ok, out} -> {:ok, out}
      {:exit, code, stderr} -> {:error, {:ffmpeg_exit, code, stderr}}
      {:error, _reason} = error -> error
    end
  end

  # `unique_integer/1` starts over with each VM, so the time keeps a name apart from a file that a
  # killed VM left behind.
  defp temp_path(extension) do
    name = "cinder-ffmpeg-#{System.os_time()}-#{System.unique_integer([:positive])}.#{extension}"
    Path.join(System.tmp_dir!(), name)
  end

  # Runs the command with its stderr in a temporary file, so stdout holds only what it prints
  # there. A non-zero exit comes back with that stderr, trimmed.
  #
  # The wrapper's `exec "$@"` replaces `/bin/sh` with the command under the same pid, and `ionice`
  # and `nice` exec the reader in turn, so the pid the bound kills and waits on is the reader
  # itself, not a shell. The bound kills the whole process group too (#876), which would also
  # reach a reader the shell ran without `exec`.
  defp run_stderr_apart(executable, args, timeout_ms) do
    stderr_path = temp_path("stderr")

    try do
      case run_bounded(
             "/bin/sh",
             ["-c", "exec \"$@\" 2> \"$#{@stderr_env}\"", "--", executable | args],
             timeout_ms,
             env: [{@stderr_env, stderr_path}]
           ) do
        {:ok, out, 0} -> {:ok, out}
        {:ok, _out, code} -> {:exit, code, read_stderr(stderr_path)}
        {:error, _reason} = error -> error
      end
    after
      File.rm(stderr_path)
    end
  end

  @impl true
  def frame_rate(path) do
    case run_bounded(bin(), frame_rate_args(path), probe_timeout_ms(), stderr_to_stdout: true) do
      {:ok, out, 0} ->
        with {:ok, metadata} <- Jason.decode(out),
             fps when is_float(fps) <- parse_frame_rate(metadata),
             do: {:ok, fps},
             else: (_ -> {:error, :unknown_frame_rate})

      {:ok, out, code} ->
        {:error, {:ffprobe_exit, code, String.trim(out)}}

      {:error, _reason} = error ->
        error
    end
  rescue
    e -> {:error, e}
  end

  defp frame_rate_args(path) do
    ~w(-v error -select_streams v
      -show_entries stream=avg_frame_rate,r_frame_rate:stream_disposition=attached_pic
      -of json) ++ [path]
  end

  @impl true
  def shot_changes(path) do
    with {:ok, {executable, args}} <- low_priority(ffmpeg_bin(), shot_change_args(path)) do
      case run_bounded(executable, args, shot_changes_timeout_ms(), stderr_to_stdout: true) do
        {:ok, out, 0} -> {:ok, parse_shot_changes(out)}
        {:ok, out, code} -> {:error, {:ffmpeg_exit, code, tail(out)}}
        {:error, _reason} = error -> error
      end
    end
  rescue
    e -> {:error, e}
  end

  # The main picture only (`V` skips cover art), scaled down before `scdet` compares frames, with
  # the loop filter skipped: none of that moves a cut, all of it saves decode time. `-nostats`
  # keeps the progress line out of the output, so what comes back is the cut log.
  defp shot_change_args(path) do
    ~w(-nostdin -hide_banner -nostats -v info -skip_loop_filter all -flags2 +fast -i) ++
      [path] ++ ~w(-map 0:V:0 -an -sn -dn -vf scale=320:-2,scdet=threshold=10 -f null -)
  end

  @doc false
  def parse_shot_changes(out) do
    ~r/lavfi\.scd\.time: (\d+(?:\.\d+)?)/
    |> Regex.scan(out, capture: :all_but_first)
    |> Enum.map(fn [seconds] ->
      {value, _rest} = Float.parse(seconds)
      round(value * 1000)
    end)
    |> Enum.sort()
    |> Enum.dedup()
  end

  # A whole-file read or decode runs at the idle I/O class and under `nice -n 10` (#862), through
  # `Cinder.LowPriority`, whose moduledoc says when that class reaches the disk (#953). Both tools
  # exec their command, so the pid the bound kills stays the reader's own.
  #
  # The reader is resolved first: spawned through `ionice` or `nice`, a missing one would come
  # back as a non-zero exit (127) instead of the `{:error, %ErlangError{original: :enoent}}` that
  # `Cinder.BoundedCommand.run/4` returns for a bare binary, and that each caller returns here.
  defp low_priority(bin, args) do
    case System.find_executable(bin) do
      nil -> {:error, %ErlangError{original: :enoent}}
      executable -> {:ok, LowPriority.command(executable, args)}
    end
  end

  defp tail(out) do
    out = String.trim(out)
    if byte_size(out) > 1000, do: binary_part(out, byte_size(out) - 1000, 1000), else: out
  end

  # The average rate is the real frame duration; `r_frame_rate` is only the timebase-friendly rate
  # (60000/1001 for some telecined 23.976 content), so it is the fallback when the container does
  # not know the average ("0/0"). Cover art is a video stream too, flagged `attached_pic`.
  @doc false
  def parse_frame_rate(%{"streams" => streams}) when is_list(streams) do
    streams
    |> Enum.reject(&disposition?(&1, "attached_pic"))
    |> Enum.find_value(fn stream ->
      rational(stream["avg_frame_rate"]) || rational(stream["r_frame_rate"])
    end)
  end

  def parse_frame_rate(_metadata), do: nil

  defp rational(value) when is_binary(value) do
    with [numerator, denominator] <- String.split(value, "/"),
         {n, ""} <- Integer.parse(numerator),
         {d, ""} <- Integer.parse(denominator),
         true <- d > 0 and n > 0,
         fps when fps >= 1.0 and fps <= 300.0 <- n / d do
      fps
    else
      _ -> nil
    end
  end

  defp rational(_value), do: nil

  # One line per stream: "codec_type,default,language" — `default` is the disposition flag (1/0),
  # `language` empty (or the field absent) when the stream has no tag. Then one line for the
  # container: its duration in seconds ("7263.456000"), which the movie runtime check reads.
  defp args(path),
    do: ~w(-v error
        -show_entries stream=codec_type:stream_disposition=default:stream_tags=language:format=duration
        -of csv=p=0) ++ [path]

  @doc false
  def parse(out) do
    {rows, duration} = parse_output(out)

    %{
      audio: Enum.uniq(for({"audio", _default?, lang} <- rows, lang != nil, do: lang)),
      subtitles: Enum.uniq(for({"subtitle", _default?, lang} <- rows, lang != nil, do: lang)),
      default_audio: default_audio(rows),
      duration: duration
    }
  end

  @doc false
  def parse_policy(out) do
    {rows, _duration} = parse_output(out)

    %{
      audio: Enum.uniq(for({"audio", _default?, lang} <- rows, is_binary(lang), do: lang)),
      subtitles: Enum.uniq(for({"subtitle", _default?, lang} <- rows, is_binary(lang), do: lang)),
      audio_unknown?: Enum.any?(rows, &match?({"audio", _default?, nil}, &1)),
      subtitle_unknown?: Enum.any?(rows, &match?({"subtitle", _default?, nil}, &1)),
      default_audio: default_audio(rows)
    }
  end

  # The language of the default audio track: what a player selects absent a viewer preference, and
  # the one fact `:audio` cannot express — a MULTi release with the dub flagged default is, as a set
  # of languages, identical to one with the original flagged default (issue #197).
  #
  # Established ONLY when the default-flagged audio tracks all name one language. Everything else is
  # nil, and the caller must not warn on nil:
  #
  #   * nothing flagged — no evidence at all;
  #   * the lone flagged track untagged — it may well BE the wanted language, so naming any other
  #     track as what plays would state the opposite of the fact;
  #   * several flagged tracks DISAGREEING — Matroska's FlagDefault marks a track "eligible for
  #     automatic selection", not "this one plays" (RFC 9559 §5.1.4.1.5; §19.1's own example flags
  #     three audio tracks). The player chooses among the eligible ones by the viewer's language
  #     preference, so a file flagging both fre and eng is correct and must not be warned about,
  #     and stream order is no proxy for that choice.
  #
  # Enum.uniq is what makes that last rule about *languages* rather than track count: the common
  # MULTi shape of one dub in 5.1 plus the same dub in 2.0, both flagged, is unambiguous — every
  # eligible track is French — and is exactly issue #197's failure mode, so it must still warn.
  #
  # Kept out of `:audio` deliberately — an `und` entry there would trip
  # `Language.audio_satisfies?/2`'s unrecognised-code escape and silently disable wrong-language
  # parks for the whole file.
  defp default_audio(rows) do
    case Enum.uniq(for {"audio", true, lang} <- rows, do: lang) do
      [lang] -> lang
      _none_or_disagreeing -> nil
    end
  end

  @doc false
  def parse_subtitle_tracks(%{"streams" => streams}) when is_list(streams) do
    for %{"index" => index, "codec_name" => codec_name} = stream <- streams,
        is_integer(index) and index >= 0,
        codec_name in @text_codecs do
      %{
        index: index,
        language: subtitle_language(stream),
        default?: disposition?(stream, "default"),
        forced?: disposition?(stream, "forced"),
        hearing_impaired?: hearing_impaired?(stream),
        packet_count: packet_count(stream)
      }
    end
  end

  def parse_subtitle_tracks(_), do: []

  # The disposition flag where the muxer set it, else the track title: most releases mark their SDH
  # track only by name ("English (SDH)", "English [CC]", "Anglais (malentendants)").
  @hearing_impaired_title ~r/\b(sdh|cc|hi|hoh|hearing|deaf|malentendants?|sme)\b/i

  defp hearing_impaired?(stream) do
    disposition?(stream, "hearing_impaired") or
      Regex.match?(@hearing_impaired_title, get_in(stream, ["tags", "title"]) || "")
  end

  # "audio,1,eng" -> {"audio", true, "eng"}; "video,0" / "audio,0,und" -> {_, _, nil}
  # (dropped downstream). The container line is the bare duration: a stream row always leads with
  # its codec_type, never a number. A container with no known duration prints "N/A", which lands
  # as a typeless row every consumer ignores, so the duration stays nil.
  defp parse_output(out) do
    out
    |> String.split(["\r\n", "\n"], trim: true)
    |> Enum.reduce({[], nil}, fn line, {rows, duration} ->
      case Float.parse(String.trim(line)) do
        {seconds, ""} -> {rows, seconds}
        _stream_row -> {[parse_row(line) | rows], duration}
      end
    end)
    |> then(fn {rows, duration} -> {Enum.reverse(rows), duration} end)
  end

  defp parse_row(line) do
    case String.split(line, ",", parts: 3) do
      [type, default, lang] -> {String.trim(type), default?(default), normalize(lang)}
      [type, default] -> {String.trim(type), default?(default), nil}
      [type] -> {String.trim(type), false, nil}
    end
  end

  defp default?(flag), do: String.trim(flag) == "1"

  defp normalize(lang) do
    code = lang |> String.trim() |> String.downcase()
    if code == "" or code in @ignored, do: nil, else: code
  end

  defp subtitle_track_args(path) do
    ~w(-v error -count_packets -select_streams s
      -show_entries stream=index,codec_name,nb_read_packets:stream_disposition=default,forced,hearing_impaired:stream_tags=language,title
      -of json) ++ [path]
  end

  defp packet_count(%{"nb_read_packets" => count}) when is_binary(count) do
    case Integer.parse(count) do
      {value, ""} when value >= 0 -> value
      _ -> 0
    end
  end

  defp packet_count(_stream), do: 0

  # No `-y`: the ASS path is new, and ffmpeg refuses to write over a file that appeared there.
  defp ffmpeg_args(path, index, ass_path) do
    ["-nostdin", "-v", "error", "-i", path] ++
      ["-map", "0:#{index}", "-c:s", "srt", "-f", "srt", "pipe:1"] ++
      ["-map", "0:#{index}", "-c:s", "ass", "-f", "ass", ass_path]
  end

  defp stripped_args(ass_path),
    do: ["-nostdin", "-v", "error", "-i", ass_path, "-c:s", "srt", "-f", "srt", "pipe:1"]

  # Deliberately NOT canonicalized through Language.normalize/1: that collapses "chi"/"zho"
  # (ambiguous between "zh" and Cantonese's "cn") down to one value, indistinguishable from an
  # explicitly Mandarin-only "cmn" track once both land on "zh" — exactly the precision
  # Cinder.Subtitles.Sync.Reference.select/4 and Cinder.Subtitles.local_source/4 need to tell a
  # merely-generic Chinese track from a definitively-Mandarin one when matching a Cantonese
  # request (#573). Language.known?/1 still validates the code is one this registry recognises;
  # the value returned is the raw, lowercased, trimmed tag itself.
  defp subtitle_language(%{"tags" => %{"language" => language}}) when is_binary(language) do
    code = language |> String.trim() |> String.downcase()
    if Language.known?(code), do: code, else: "und"
  end

  defp subtitle_language(_), do: "und"

  defp disposition?(%{"disposition" => disposition}, key) when is_map(disposition) do
    Map.get(disposition, key, 0) == 1
  end

  defp disposition?(_, _), do: false

  defp bin, do: Application.get_env(:cinder, :ffprobe_bin, "ffprobe")
  defp ffmpeg_bin, do: Application.get_env(:cinder, :ffmpeg_bin, "ffmpeg")

  # Test seam only — production never sets these, matching `AudiobookSources.max_tracks/0`'s own
  # `Application.get_env/3`-with-module-attribute-default convention (itself mirroring this
  # module's own `:ffprobe_bin` override). A behaviour callback's arity is fixed, so unlike
  # `BookArchive.Rar.extract/3` these bounds cannot be threaded through as an `opts` argument.
  defp probe_timeout_ms,
    do: Application.get_env(:cinder, :ffprobe_probe_timeout_ms, @probe_timeout_ms)

  defp health_timeout_ms,
    do: Application.get_env(:cinder, :ffprobe_health_timeout_ms, @health_timeout)

  defp subtitle_tracks_timeout_ms,
    do:
      Application.get_env(
        :cinder,
        :ffprobe_subtitle_tracks_timeout_ms,
        @subtitle_tracks_timeout_ms
      )

  defp extract_timeout_ms,
    do: Application.get_env(:cinder, :ffmpeg_extract_timeout_ms, @extract_timeout_ms)

  defp drawing_strip_timeout_ms,
    do: Application.get_env(:cinder, :ffmpeg_drawing_strip_timeout_ms, @drawing_strip_timeout_ms)

  defp shot_changes_timeout_ms,
    do: Application.get_env(:cinder, :ffmpeg_shot_changes_timeout_ms, @shot_changes_timeout_ms)

  defp read_stderr(path) do
    case File.read(path) do
      {:ok, stderr} -> String.trim(stderr)
      {:error, _} -> ""
    end
  end

  # Every call here goes through `Cinder.BoundedCommand.run/4`; see the moduledoc's "Bounded
  # subprocess execution" section for why. Its timeout carries the partial output, but this
  # module's contract is the bare `{:error, :timeout}`, which `/dashboard` shows as "Timed out"
  # for `health/0` (`CinderWeb.CoreComponents.health_reason/1`).
  defp run_bounded(bin, args, timeout_ms, opts) do
    case BoundedCommand.run(bin, args, timeout_ms, opts) do
      {:error, {:timeout, _output}} -> {:error, :timeout}
      result -> result
    end
  end
end
