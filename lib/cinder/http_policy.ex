defmodule Cinder.HTTPPolicy do
  @moduledoc """
  Shared validation and response-size limits for outbound HTTP clients.

  Configured service origins use `same_origin?/2` and the `:same_origin` redirect policy.
  Remote-supplied URLs use `validate_untrusted_url/2` and a resolver-backed redirect policy.
  `validate_untrusted_host/2` does the same address check for a non-HTTP endpoint (e.g. a
  torrent tracker's `udp://` announce URL) that can't go through the HTTP-specific validator.

  Remote-supplied HTTP URLs are converted to request targets that pin the transport to the
  validated address while preserving the original hostname for Host, SNI, and certificate checks.
  """

  alias Cinder.Download.PollerProgress
  alias Cinder.HTTPPolicy.PinnedAdapter

  @max_log_bytes 500
  @default_request_timeout_ms 60_000
  @max_deadline_ms 4_294_967_295
  @text_refusals [
    :invalid_url,
    :unsupported_scheme,
    :missing_host,
    :invalid_port,
    :userinfo_not_allowed,
    :fragment_not_allowed
  ]

  @type address :: :inet.ip_address()
  @type resolver :: (String.t() -> {:ok, [address()]} | {:error, term()})
  @type request_target :: %{
          uri: URI.t(),
          url: URI.t(),
          connect_options: keyword()
        }

  @doc "Returns whether two HTTP(S) URLs have the same normalized origin."
  @spec same_origin?(String.t() | URI.t(), String.t() | URI.t()) :: boolean()
  def same_origin?(left, right) do
    with {:ok, left_origin} <- origin(left),
         {:ok, right_origin} <- origin(right) do
      left_origin == right_origin
    else
      _ -> false
    end
  end

  @doc "Validates a remote-supplied HTTP(S) URL against all resolved addresses."
  @spec validate_untrusted_url(String.t() | URI.t(), resolver()) ::
          {:ok, URI.t()} | {:error, atom() | String.t()}
  def validate_untrusted_url(url, resolver \\ &resolve_host/1) when is_function(resolver, 1) do
    with {:ok, uri} <- validated_uri(url),
         {:ok, addresses} <- addresses(uri.host, resolver),
         :ok <- validate_addresses(addresses) do
      {:ok, uri}
    end
  end

  @doc """
  Validates a remote-supplied host against the same forbidden-address policy as
  `validate_untrusted_url/2`, without requiring an HTTP(S) URL.

  For endpoints embedded in torrent/magnet metadata (trackers, web seeds), which are
  frequently non-HTTP (e.g. `udp://tracker.example:1337/announce`) and so can't be checked
  through the HTTP-specific validator above.
  """
  @spec validate_untrusted_host(String.t(), resolver()) :: :ok | {:error, atom()}
  def validate_untrusted_host(host, resolver \\ &resolve_host/1)
      when is_binary(host) and is_function(resolver, 1) do
    with {:ok, normalized_host} <- normalize_host(host),
         {:ok, addresses} <- addresses(normalized_host, resolver),
         do: validate_addresses(addresses)
  end

  @doc "Builds a request target pinned to one address from the validated DNS answer set."
  @spec untrusted_request_target(String.t() | URI.t(), resolver()) ::
          {:ok, request_target()} | {:error, atom() | String.t()}
  def untrusted_request_target(url, resolver \\ &resolve_host/1)
      when is_function(resolver, 1) do
    with {:ok, uri} <- validated_uri(url),
         {:ok, addresses} <- addresses(uri.host, resolver),
         :ok <- validate_addresses(addresses) do
      {:ok, pinned_target(uri, hd(addresses))}
    end
  end

  @doc "Builds a request target, allowing an exact configured source origin to stay unpinned."
  @spec source_request_target(String.t() | URI.t(), String.t() | nil, resolver()) ::
          {:ok, request_target()} | {:error, atom() | String.t()}
  def source_request_target(url, source_origin, resolver \\ &resolve_host/1)

  def source_request_target(%URI{} = url, source_origin, resolver)
      when is_binary(source_origin) and is_function(resolver, 1) do
    with {:ok, uri} <- validated_uri(url) do
      if same_origin?(uri, source_origin),
        do: {:ok, unpinned_target(uri)},
        else: untrusted_request_target(uri, resolver)
    end
  end

  def source_request_target(url, source_origin, resolver)
      when is_binary(source_origin) and is_function(resolver, 1) do
    case resolve_redirect(source_origin, url, :same_origin) do
      {:ok, uri} -> {:ok, unpinned_target(uri)}
      {:error, :cross_origin_redirect} -> untrusted_request_target(url, resolver)
      error -> error
    end
  end

  def source_request_target(url, _source_origin, resolver) when is_function(resolver, 1),
    do: untrusted_request_target(url, resolver)

  @doc """
  Returns a configured service URL as a source origin that `source_request_target/3` accepts from
  its text. A URL with neither user info nor a fragment comes back as the same text. Otherwise
  both parts are removed, which leaves its origin as `same_origin?/2` reads it unchanged. Returns
  `nil` for text `URI.new/1` rejects.
  """
  @spec source_origin(String.t()) :: String.t() | nil
  def source_origin(url) when is_binary(url) do
    case new_uri(url) do
      {:ok, %URI{userinfo: nil, fragment: nil}} -> url
      {:ok, uri} -> URI.to_string(%{uri | userinfo: nil, fragment: nil})
      {:error, _reason} -> nil
    end
  end

  @doc """
  Returns a configured service base URL without its fragment, for a client to hand Req as
  `base_url` or to append a path to. Req joins a request's path onto the base URL as text, so a
  fragment would take the path in. Req never sends a fragment, so the cut URL names the same
  server, path and query. The text is cut at its first `#`, which is where `URI.new/1` starts the
  fragment too. A URL with no `#` comes back as the same text, and any string, even one
  `URI.new/1` rejects, comes back as a string. `nil`, for a URL that is not set, comes back as
  `""`, which fails the request inside `bounded_request/2,3` as `nil` did, so the caller gets
  `{:error, _}` either way.
  """
  @spec without_fragment(String.t() | nil) :: String.t()
  def without_fragment(nil), do: ""

  def without_fragment(url) when is_binary(url) do
    case :binary.split(url, "#") do
      [base, _fragment] -> base
      [^url] -> url
    end
  end

  @doc """
  Whether `reason` is one the URL checks of this module give from a URL's text, before any DNS
  lookup: the part `URI.new/1` rejected (a binary), `:invalid_url`, `:unsupported_scheme`,
  `:missing_host`, `:invalid_port`, `:userinfo_not_allowed` or `:fragment_not_allowed`. It is
  false for the reasons that depend on DNS (`:dns_resolution_failed`, `:forbidden_address`) and for
  `:https_downgrade`.
  """
  @spec text_refusal?(term()) :: boolean()
  def text_refusal?(reason) when is_binary(reason), do: true
  def text_refusal?(reason), do: reason in @text_refusals

  @doc "Resolves a redirect and pins its validated destination address."
  @spec untrusted_redirect_target(
          String.t() | URI.t(),
          String.t(),
          resolver()
        ) :: {:ok, request_target()} | {:error, atom() | String.t()}
  def untrusted_redirect_target(current, location, resolver \\ &resolve_host/1)
      when is_function(resolver, 1) do
    with {:ok, current_uri} <- validated_uri(current),
         {:ok, next_uri} <- merge_uri(current_uri, location),
         {:ok, next_uri} <- validated_uri(next_uri),
         :ok <- prevent_downgrade(current_uri, next_uri) do
      untrusted_request_target(next_uri, resolver)
    end
  end

  @doc """
  Applies a request target without discarding caller connection options.

  A pinned target also installs `Cinder.HTTPPolicy.PinnedAdapter`, which connects to the vetted
  address over a one-shot connection instead of Req's Finch pool (Req starts a permanent pool and
  a new atom for every distinct `connect_options`, i.e. for every untrusted hostname).
  """
  @spec request_options(request_target(), keyword()) :: keyword()
  def request_options(target, options) do
    connect_options =
      options
      |> Keyword.get(:connect_options, [])
      |> Keyword.merge(target.connect_options)

    headers =
      options
      |> Keyword.get(:headers, [])
      |> Enum.reject(fn {name, _value} -> String.downcase(to_string(name), :ascii) == "host" end)
      |> List.insert_at(0, {"host", host_header(target.uri)})

    options
    |> Keyword.put(:url, target.url)
    |> Keyword.put(:connect_options, connect_options)
    |> Keyword.put(:headers, headers)
    |> put_pinned_adapter(target)
  end

  defp put_pinned_adapter(options, %{connect_options: connect_options}) do
    if Keyword.has_key?(connect_options, :hostname),
      do: Keyword.put(options, :adapter, &PinnedAdapter.run/1),
      else: options
  end

  @doc """
  Resolves and validates a redirect.

  Pass `:same_origin` for configured services. Pass `:untrusted` or a resolver function for a
  remote-supplied destination. HTTPS-to-HTTP redirects are always rejected.
  """
  @spec resolve_redirect(
          String.t() | URI.t(),
          String.t(),
          :same_origin | :untrusted | resolver()
        ) ::
          {:ok, URI.t()} | {:error, atom() | String.t()}
  def resolve_redirect(current, location, policy)

  def resolve_redirect(current, location, :same_origin) do
    with {:ok, current_uri} <- validated_uri(current),
         {:ok, next_uri} <- merge_uri(current_uri, location),
         {:ok, next_uri} <- validated_uri(next_uri),
         :ok <- prevent_downgrade(current_uri, next_uri) do
      if same_origin?(current_uri, next_uri),
        do: {:ok, next_uri},
        else: {:error, :cross_origin_redirect}
    end
  end

  def resolve_redirect(current, location, :untrusted),
    do: resolve_redirect(current, location, &resolve_host/1)

  def resolve_redirect(current, location, resolver) when is_function(resolver, 1) do
    with {:ok, current_uri} <- validated_uri(current),
         {:ok, next_uri} <- merge_uri(current_uri, location),
         {:ok, next_uri} <- validated_uri(next_uri),
         :ok <- prevent_downgrade(current_uri, next_uri) do
      validate_untrusted_url(next_uri, resolver)
    end
  end

  @doc """
  Marks `request` so the `[:cinder, :http, :request_task]` telemetry of `bounded_request/2,3`
  carries `path: nil` for it: a Cardigann search path can hold a setting's value (#1671).
  """
  @spec redact_path(Req.Request.t()) :: Req.Request.t()
  def redact_path(%Req.Request{} = request),
    do: Req.Request.put_private(request, :cinder_redact_path, true)

  @doc """
  Runs a Req request with total-time and retained-response-body limits.

  The request runs in a task under `Cinder.HTTPPolicy.TaskSupervisor`, which is killed once the
  calling process exits, so a caller killed mid-request leaves no request running.

  A request that sets no `retry:` option is sent once, whatever its method and whatever comes
  back. Req's own default, `:safe_transient`, would send a GET or HEAD that gets a 408, 429, 500,
  502, 503 or 504, or whose connection times out, is refused or closes, up to three more times,
  1, 2 and 4 s apart when the server sends no `Retry-After` (#1429). A request that sets `retry:`
  itself keeps that value.

  A response with a non-empty body whose `content-type` media type is `application/json` or ends
  in `+json`, in any letter case, comes back with that body decoded by `Jason.decode/1`, whatever
  its status. Such a body that does not decode is `{:error, :invalid_json}`, so a 4xx, a 5xx or a
  3xx that Req does not follow loses its status when its JSON body is malformed. An empty body
  stays `""`, and a body that decodes to a JSON string comes back as that string. A client that
  needs the raw bytes deletes the header in a response step, as
  `Cinder.Indexers.Definitions.Source.GitHub` does.

  A request has two time budgets. Req's `receive_timeout` bounds each wait for the server's next
  chunk, and Finch applies it per chunk. The total deadline bounds the whole request and ends it
  with `{:error, :request_timeout}`. It starts once the caller lets the request task run, after
  the `[:cinder, :http, :request_task]` handlers have run in the caller, so a stall in those
  handlers does not count against it. The deadline here is the longer of 60 s and the request's
  own integer `receive_timeout`:

  - A receive_timeout past 60 s is the deadline, up to 4,294,967,295 ms, the largest timeout
    Erlang accepts. So a client sets one value and gets both. A
    shorter deadline would end the request during a wait that the receive_timeout still allows.
    The deadline starts before Req connects, so a server that accepts the connection and then
    sends nothing ends on it.
    A poller request still running at `/healthz`'s stuck bound (`@stuck_after_ms` in
    `CinderWeb.HealthController`, 10 minutes) reads as a stuck tick, so a poller client keeps its
    receive_timeout under that bound.
  - A shorter receive_timeout leaves the deadline at 60 s, so a server that keeps sending can
    finish, and the receive_timeout alone ends a server that stops sending.
  - Any other receive_timeout, `:infinity` or none, leaves the deadline at 60 s, so no request
    runs without one.
  """
  @spec bounded_request(Req.Request.t() | String.t() | keyword(), pos_integer()) ::
          {:ok, Req.Response.t()} | {:error, term()}
  def bounded_request(request, max_bytes) do
    request = request_struct(request)
    bounded_request(request, max_bytes, default_deadline_ms(request))
  end

  @doc """
  Like `bounded_request/2`, with an explicit total request deadline in milliseconds. The caller's
  deadline wins over the request's `receive_timeout`, even when the receive_timeout is longer.
  """
  @spec bounded_request(
          Req.Request.t() | String.t() | keyword(),
          pos_integer(),
          pos_integer()
        ) :: {:ok, Req.Response.t()} | {:error, term()}
  def bounded_request(request, max_bytes, timeout_ms)
      when is_integer(max_bytes) and max_bytes > 0 and is_integer(timeout_ms) and timeout_ms > 0 do
    # A poller tick in this process counts each request's start and end as progress, so a unit
    # that runs many requests in series reads healthy on /healthz while each one ends in time.
    PollerProgress.beat()
    request = request_struct(request)
    started_at = System.monotonic_time()
    gate = make_ref()
    owner = self()

    task =
      Task.Supervisor.async_nolink(Cinder.HTTPPolicy.TaskSupervisor, fn ->
        watch_owner(owner)

        receive do
          {^gate, :run} -> run_bounded_request(request, max_bytes, timeout_ms)
        end
      end)

    emit_request_task_telemetry(request, task, timeout_ms)

    result =
      case allow_req_test(request, owner, task.pid) do
        :ok ->
          send(task.pid, {gate, :run})
          await_request(task, timeout_ms)

        {:error, reason} ->
          Task.shutdown(task, :brutal_kill)
          {:error, reason}
      end

    emit_http_telemetry(request, result, started_at)
    PollerProgress.beat()
    result
  end

  # The request task ends with the process that called `bounded_request/2,3`. A watcher under the
  # same supervisor monitors both and kills the request task once the caller is gone, whether the
  # task still waits for its gate message or runs the request. So a caller killed at its own
  # deadline, such as a search process of `Cinder.Acquisition.IndexerSource.Native`, leaves no
  # request behind. The watcher ends with the request task.
  defp watch_owner(owner) do
    request = self()

    {:ok, _watcher} =
      Task.Supervisor.start_child(Cinder.HTTPPolicy.TaskSupervisor, fn ->
        owner_ref = Process.monitor(owner)
        request_ref = Process.monitor(request)

        receive do
          {:DOWN, ^owner_ref, :process, _pid, _reason} -> Process.exit(request, :kill)
          {:DOWN, ^request_ref, :process, _pid, _reason} -> :ok
        end
      end)

    :ok
  end

  # `[:cinder, :http, :request_task]` fires once per `bounded_request/2,3` call, in the caller,
  # as soon as the request task exists. The task still waits for its gate message and the deadline
  # has not started, so a slow handler cannot eat into the deadline. The metadata carries the
  # task's pid and the caller's: a test finds its own call's task through it, even when the
  # deadline kills that task before the request reaches its stub (#1092). It also carries the URL's
  # path, nil for a request `redact_path/1` marks, and the total deadline the task and its await
  # run under, so a test reads the deadline a client's request got (#1414).
  defp emit_request_task_telemetry(request, task, deadline_ms) do
    :telemetry.execute(
      [:cinder, :http, :request_task],
      %{system_time: System.system_time()},
      %{
        host: request_host(request),
        path: request_path(request),
        caller: self(),
        task_pid: task.pid,
        deadline_ms: deadline_ms
      }
    )
  end

  # Capped at the largest timeout `Task.yield/2` accepts.
  defp default_deadline_ms(%Req.Request{options: %{receive_timeout: receive_timeout}})
       when is_integer(receive_timeout) and receive_timeout > @default_request_timeout_ms,
       do: min(receive_timeout, @max_deadline_ms)

  defp default_deadline_ms(_request), do: @default_request_timeout_ms

  # `[:cinder, :http, :request]` fires once per `bounded_request/2,3` call, timing the whole
  # gated Task round-trip — never at a caller, so every outbound service call (TMDB, Prowlarr,
  # a download client) is covered without touching any of them.
  defp emit_http_telemetry(request, result, started_at) do
    :telemetry.execute(
      [:cinder, :http, :request],
      %{duration: System.monotonic_time() - started_at},
      %{host: request_host(request), status: request_status(result)}
    )
  end

  defp request_host(%Req.Request{url: %URI{host: host}}), do: host
  defp request_host(_request), do: nil

  defp request_path(%Req.Request{private: %{cinder_redact_path: true}}), do: nil
  defp request_path(%Req.Request{url: %URI{path: path}}), do: path
  defp request_path(_request), do: nil

  defp request_status({:ok, _response}), do: :ok
  defp request_status({:error, _reason}), do: :error

  defp run_bounded_request(request, max_bytes, timeout_ms) do
    started_at = System.monotonic_time(:millisecond)

    into = fn {:data, chunk}, {req, resp} ->
      collect_chunk(chunk, {req, resp}, max_bytes, started_at, timeout_ms)
    end

    request
    |> Req.Request.put_new_option(:retry, false)
    |> Req.request(decode_body: false, into: into)
    |> finish_bounded_request(started_at, timeout_ms)
  end

  @doc "Removes line breaks and limits a remote value before logging it."
  @spec sanitize_log(term()) :: binary()
  def sanitize_log(value) do
    value
    |> log_string()
    |> :binary.replace(["\r", "\n"], "", [:global])
    |> truncate(@max_log_bytes)
  end

  defp validated_uri(url) do
    with {:ok, uri} <- new_uri(url),
         {:ok, uri} <- normalize_http_uri(uri),
         :ok <- reject_userinfo(uri),
         :ok <- reject_fragment(uri) do
      {:ok, uri}
    end
  end

  defp new_uri(%URI{} = uri), do: {:ok, uri}

  # `URI.new/1` raises `FunctionClauseError` on a byte that is not valid UTF-8 anywhere in the URL.
  defp new_uri(url) when is_binary(url) do
    if String.valid?(url), do: URI.new(url), else: {:error, :invalid_url}
  end

  defp new_uri(_url), do: {:error, :invalid_url}

  # The checks run in this order: scheme, host, port. The download clients turn a redirect's
  # `:unsupported_scheme` into the permanent `:unsupported_download_url`, so a bad host or port
  # behind a non-HTTP scheme still reads as that scheme.
  defp normalize_http_uri(%URI{} = uri) do
    scheme = uri.scheme && String.downcase(uri.scheme, :ascii)

    with :ok <- supported_scheme(scheme),
         {:ok, host} <- normalize_host(uri.host) do
      uri = %{uri | scheme: scheme, host: host}
      if valid_port?(uri), do: {:ok, uri}, else: {:error, :invalid_port}
    end
  end

  defp supported_scheme(scheme) when scheme in ["http", "https"], do: :ok
  defp supported_scheme(_scheme), do: {:error, :unsupported_scheme}

  # A redirect's Location comes from a remote server, and `URI.parse/1` keeps its host bytes as
  # they came. `String.to_charlist/1` raises on bytes that are not valid UTF-8, so such a host is
  # refused before it (#1158).
  defp normalize_host(host) when host in [nil, ""], do: {:error, :missing_host}

  defp normalize_host(host) do
    if String.valid?(host) do
      host = String.downcase(host, :ascii)

      case :inet.parse_address(String.to_charlist(host)) do
        {:ok, address} -> {:ok, address |> :inet.ntoa() |> List.to_string()}
        {:error, :einval} -> {:ok, host}
      end
    else
      {:error, :invalid_url}
    end
  end

  defp reject_userinfo(%URI{userinfo: nil}), do: :ok
  defp reject_userinfo(_uri), do: {:error, :userinfo_not_allowed}

  defp reject_fragment(%URI{fragment: nil}), do: :ok
  defp reject_fragment(_uri), do: {:error, :fragment_not_allowed}

  defp origin(url) do
    with {:ok, uri} <- new_uri(url),
         {:ok, uri} <- normalize_http_uri(uri) do
      {:ok, {uri.scheme, uri.host, effective_port(uri)}}
    end
  end

  defp effective_port(%URI{port: nil, scheme: "http"}), do: 80
  defp effective_port(%URI{port: nil, scheme: "https"}), do: 443
  defp effective_port(%URI{port: port}), do: port

  defp valid_port?(uri) do
    port = effective_port(uri)
    is_integer(port) and port in 1..65_535
  end

  # Since Elixir 1.20.5, `URI.parse/1` sets `port: nil` for a port outside 0..65535, so the merged
  # URI has no port and `effective_port/1` reads it as the scheme's default. `URI.new/1` keeps such
  # a port but rejects Locations the merge accepts, such as `/files/a b`. So a dropped port is
  # refused here, after the scheme and host checks as `normalize_http_uri/1` orders them:
  # `ftp://host:70000/` still reads `:unsupported_scheme`, which the download clients turn into
  # the permanent `:unsupported_download_url`.
  defp merge_uri(current, location) when is_binary(location) do
    with {:ok, merged, port_dropped} <- parse_and_merge(current, location),
         {:ok, _uri} <- normalize_http_uri(merged) do
      if port_dropped, do: {:error, :invalid_port}, else: {:ok, merged}
    end
  end

  defp merge_uri(_current, _location), do: {:error, :invalid_url}

  defp parse_and_merge(current, location) do
    relative = URI.parse(location)
    {:ok, URI.merge(current, relative), dropped_port?(relative)}
  rescue
    _error -> {:error, :invalid_url}
  end

  # Only the deprecated `authority` field keeps the port text that parse dropped. Under `http`, an
  # authority without a port parses to port 80, so `nil` means it named a port that parse dropped.
  # A scheme-relative Location parses to `port: nil` with no port or a dropped one, hence the
  # re-parse. The merge ignores a scheme-relative authority with no host (`//:70000/x`), port
  # included, and an absolute one (`https://:70000/x`) fails the host check first.
  defp dropped_port?(%URI{host: host, authority: authority}) when is_binary(host),
    do: URI.parse("http://" <> authority).port == nil

  defp dropped_port?(%URI{}), do: false

  defp prevent_downgrade(%URI{scheme: "https"}, %URI{scheme: "http"}),
    do: {:error, :https_downgrade}

  defp prevent_downgrade(_current, _next), do: :ok

  defp pinned_target(uri, address) do
    %{
      uri: uri,
      url: %{uri | host: address_string(address)},
      connect_options: [hostname: uri.host]
    }
  end

  defp unpinned_target(uri), do: %{uri: uri, url: uri, connect_options: []}

  defp address_string(address), do: address |> :inet.ntoa() |> List.to_string()

  defp host_header(uri) do
    host = if String.contains?(uri.host, ":"), do: "[#{uri.host}]", else: uri.host
    port = effective_port(uri)
    if URI.default_port(uri.scheme) == port, do: host, else: "#{host}:#{port}"
  end

  defp addresses(host, resolver) do
    case :inet.parse_address(String.to_charlist(host)) do
      {:ok, address} -> {:ok, [address]}
      {:error, :einval} -> normalize_resolution(resolver.(host))
    end
  end

  defp normalize_resolution({:ok, addresses}) when is_list(addresses) and addresses != [],
    do: {:ok, addresses}

  defp normalize_resolution(_result), do: {:error, :dns_resolution_failed}

  defp resolve_host(host) do
    char_host = String.to_charlist(host)

    addresses =
      [:inet, :inet6]
      |> Enum.flat_map(fn family ->
        case :inet.getaddrs(char_host, family) do
          {:ok, found} -> found
          {:error, _reason} -> []
        end
      end)
      |> Enum.uniq()

    normalize_resolution({:ok, addresses})
  end

  defp validate_addresses(addresses) do
    if Enum.any?(addresses, &forbidden_address?/1),
      do: {:error, :forbidden_address},
      else: :ok
  end

  # IPv4 special-use networks that must never be reached through a remote-supplied URL.
  defp forbidden_address?({0, _, _, _}), do: true
  defp forbidden_address?({10, _, _, _}), do: true
  defp forbidden_address?({100, b, _, _}) when b in 64..127, do: true
  defp forbidden_address?({127, _, _, _}), do: true
  defp forbidden_address?({169, 254, _, _}), do: true
  defp forbidden_address?({172, b, _, _}) when b in 16..31, do: true
  defp forbidden_address?({192, 0, 0, _}), do: true
  defp forbidden_address?({192, 0, 2, _}), do: true
  defp forbidden_address?({192, 31, 196, _}), do: true
  defp forbidden_address?({192, 52, 193, _}), do: true
  defp forbidden_address?({192, 88, 99, _}), do: true
  defp forbidden_address?({192, 168, _, _}), do: true
  defp forbidden_address?({192, 175, 48, _}), do: true
  defp forbidden_address?({198, b, _, _}) when b in 18..19, do: true
  defp forbidden_address?({198, 51, 100, _}), do: true
  defp forbidden_address?({203, 0, 113, _}), do: true
  defp forbidden_address?({a, _, _, _}) when a >= 224, do: true

  defp forbidden_address?({a, b, c, d})
       when a in 1..223 and b in 0..255 and c in 0..255 and d in 0..255,
       do: false

  # IPv4-mapped IPv6 must inherit the embedded IPv4 classification.
  defp forbidden_address?({0, 0, 0, 0, 0, 0xFFFF, high, low}),
    do: forbidden_address?(embedded_ipv4(high, low))

  # Deprecated IPv4-compatible IPv6, unspecified, and loopback all live in ::/96.
  defp forbidden_address?({0, 0, 0, 0, 0, 0, _, _}), do: true

  # The well-known NAT64 prefix embeds IPv4 in its final 32 bits.
  defp forbidden_address?({0x64, 0xFF9B, 0, 0, 0, 0, high, low}),
    do: forbidden_address?(embedded_ipv4(high, low))

  defp forbidden_address?({0x64, 0xFF9B, 1, _, _, _, _, _}), do: true
  defp forbidden_address?({0x100, 0, 0, 0, _, _, _, _}), do: true

  defp forbidden_address?({0x2001, second, _, _, _, _, _, _}) when second in 0x0000..0x01FF,
    do: true

  defp forbidden_address?({0x2001, 0x0DB8, _, _, _, _, _, _}), do: true

  defp forbidden_address?({0x2002, high, low, _, _, _, _, _}),
    do: forbidden_address?(embedded_ipv4(high, low))

  defp forbidden_address?({0x3FFF, second, _, _, _, _, _, _}) when second in 0x0000..0x0FFF,
    do: true

  defp forbidden_address?({first, _, _, _, _, _, _, _}) when first in 0xFC00..0xFDFF, do: true
  defp forbidden_address?({first, _, _, _, _, _, _, _}) when first in 0xFE80..0xFEFF, do: true
  defp forbidden_address?({first, _, _, _, _, _, _, _}) when first in 0xFF00..0xFFFF, do: true

  defp forbidden_address?({a, b, c, d, e, f, g, h})
       when a in 0x2000..0x3FFF and b in 0..0xFFFF and c in 0..0xFFFF and d in 0..0xFFFF and
              e in 0..0xFFFF and f in 0..0xFFFF and g in 0..0xFFFF and h in 0..0xFFFF,
       do: false

  defp forbidden_address?(_address), do: true

  defp embedded_ipv4(high, low) do
    {div(high, 256), rem(high, 256), div(low, 256), rem(low, 256)}
  end

  defp decode_json(%Req.Response{body: body} = response) when is_binary(body) and body != "" do
    if json_content_type?(response) do
      case Jason.decode(body) do
        {:ok, decoded} -> {:ok, %{response | body: decoded}}
        {:error, _exception} -> {:error, :invalid_json}
      end
    else
      {:ok, response}
    end
  end

  defp decode_json(response), do: {:ok, response}

  defp json_content_type?(response) do
    response
    |> Req.Response.get_header("content-type")
    |> Enum.any?(fn value ->
      media_type =
        value
        |> String.split(";", parts: 2)
        |> hd()
        |> String.trim()
        |> String.downcase(:ascii)

      media_type == "application/json" or String.ends_with?(media_type, "+json")
    end)
  end

  defp log_string(value) when is_binary(value), do: value
  defp log_string(value), do: inspect(value)

  defp truncate(value, max_bytes) when byte_size(value) <= max_bytes, do: value

  defp truncate(value, max_bytes) do
    prefix = binary_part(value, 0, max_bytes)

    case :unicode.characters_to_binary(prefix) do
      valid when is_binary(valid) -> valid
      {_status, valid, _rest} -> valid
    end
  end

  defp request_expired?(started_at, timeout_ms),
    do: System.monotonic_time(:millisecond) - started_at >= timeout_ms

  defp collect_chunk(chunk, {req, resp}, max_bytes, started_at, timeout_ms) do
    cond do
      request_expired?(started_at, timeout_ms) ->
        {:halt, {req, %{resp | body: {:error, :request_timeout}}}}

      byte_size(resp.body) + byte_size(chunk) > max_bytes ->
        {:halt, {req, %{resp | body: {:error, :response_too_large}}}}

      true ->
        {:cont, {req, %{resp | body: resp.body <> chunk}}}
    end
  end

  defp finish_bounded_request({:ok, %{body: {:error, reason}}}, _started_at, _timeout_ms)
       when reason in [:request_timeout, :response_too_large],
       do: {:error, reason}

  defp finish_bounded_request({:ok, response}, started_at, timeout_ms) do
    if request_expired?(started_at, timeout_ms),
      do: {:error, :request_timeout},
      else: decode_json(response)
  end

  defp finish_bounded_request(result, _started_at, _timeout_ms), do: result

  defp request_struct(%Req.Request{} = request), do: request
  defp request_struct(%URI{} = url), do: Req.new(url: url)
  defp request_struct(url) when is_binary(url), do: Req.new(url: url)
  defp request_struct(options) when is_list(options), do: Req.new(options)

  defp allow_req_test(%Req.Request{options: %{plug: {Req.Test, name}}}, owner, request_pid),
    do: allow_req_test_result(Req.Test.allow(name, owner, request_pid))

  defp allow_req_test(_request, _owner, _request_pid), do: :ok

  defp allow_req_test_result(:ok), do: :ok
  defp allow_req_test_result({:error, %{reason: :cant_allow_in_shared_mode}}), do: :ok

  # `:not_allowed` means the caller has no access of its own to grant, as a `Cinder.Health` probe
  # in a sweep task has none. When the caller reaches the stub's owner through `$callers`, the
  # request task inherits that chain and `Req.Test` finds the owner through it. With no owner
  # anywhere, the plug lookup raises in the task and the request is an `{:error, _}` all the same.
  defp allow_req_test_result({:error, %{reason: :not_allowed}}), do: :ok
  defp allow_req_test_result({:error, reason}), do: {:error, reason}

  defp await_request(task, timeout_ms) do
    case Task.yield(task, timeout_ms) do
      {:ok, result} ->
        result

      {:exit, reason} ->
        {:error, reason}

      nil ->
        Task.shutdown(task, :brutal_kill)
        {:error, :request_timeout}
    end
  end
end
