defmodule Cinder.Download.Client.SabnzbdTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Cinder.Download.Client.{Fetch, Sabnzbd}
  alias Cinder.NzbFixture

  defp stub(fun), do: Req.Test.stub(Cinder.SabnzbdStub, fun)

  # status/1 hits queue first, then history. This stub answers an empty queue and
  # the given history body, asserting both calls scope by nzo_ids (without it,
  # SABnzbd's default page limit could hide the job and yield a false :not_found).
  defp stub_queue_then_history(history_body) do
    stub(fn conn ->
      assert conn.request_path == "/api"
      assert conn.params["nzo_ids"] == "nzo-1"
      assert conn.params["apikey"] == "test-key"

      case conn.params["mode"] do
        "queue" -> Req.Test.json(conn, %{"queue" => %{"slots" => []}})
        "history" -> Req.Test.json(conn, history_body)
      end
    end)
  end

  # Since add/2 fetches the NZB through its `fetch:` option before calling SABnzbd, every add stub
  # must answer both the (arbitrary-host) fetch request and the `/api` addfile call. This one
  # differentiates by request_path, which is enough since none of these tests' fetch URLs share
  # the api path.
  defp stub_fetch_then_addfile(respond) do
    stub(fn conn ->
      case conn.request_path do
        "/api" ->
          assert conn.params["mode"] == "addfile"
          respond.(conn)

        _ ->
          Req.Test.text(conn, NzbFixture.minimal())
      end
    end)
  end

  test "add/2 never tells SABnzbd the URL — addfile carries file bytes, not the URL" do
    stub(fn conn ->
      case conn.request_path do
        "/getnzb/1" ->
          Req.Test.text(conn, NzbFixture.minimal())

        "/api" ->
          # "name" is the addfile field for the uploaded content (an actual file, not a
          # string) — SABnzbd never learns the URL, so it can't resolve/redirect it itself.
          assert %Plug.Upload{} = conn.params["name"]
          refute conn.query_string =~ "getnzb"
          Req.Test.json(conn, %{"status" => true, "nzo_ids" => ["nzo-1"]})
      end
    end)

    assert {:ok, "nzo-1"} =
             Sabnzbd.add(%{download_url: "http://prowlarr/getnzb/1"}, fetch: &Fetch.bytes/3)
  end

  test "add/2 rejects an SSRF redirect during the NZB fetch before ever contacting SABnzbd" do
    stub(fn conn ->
      case conn.request_path do
        "/api" ->
          flunk("SABnzbd must not be contacted when the fetch redirect is unsafe")

        "/redirect" ->
          conn
          |> Plug.Conn.put_resp_header("location", "http://127.0.0.1/internal")
          |> Plug.Conn.send_resp(302, "")
      end
    end)

    assert {:error, :forbidden_address} =
             Sabnzbd.add(%{download_url: "http://provider.test/redirect"}, fetch: &Fetch.bytes/3)
  end

  test "add/2 names the job with the operation key when the release has no title" do
    stub_fetch_then_addfile(fn conn ->
      assert conn.params["nzbname"] == "cinder-op-123"
      Req.Test.json(conn, %{"status" => true, "nzo_ids" => ["nzo-123"]})
    end)

    assert {:ok, "nzo-123"} =
             Sabnzbd.add(%{download_url: "http://x/nzb"},
               operation_key: "op-123",
               fetch: &Fetch.bytes/3
             )
  end

  test "add/2 sanitizes filesystem-hostile characters out of the title" do
    stub_fetch_then_addfile(fn conn ->
      assert conn.params["nzbname"] == "A.B.C.D.cinder-op-123"
      Req.Test.json(conn, %{"status" => true, "nzo_ids" => ["nzo-123"]})
    end)

    assert {:ok, "nzo-123"} =
             Sabnzbd.add(
               %{download_url: "http://x/nzb", title: ~s(A/B\\C:D*?"<>|)},
               operation_key: "op-123",
               fetch: &Fetch.bytes/3
             )
  end

  test "add/2 caps the nzbname at 200 bytes for a long multi-byte (CJK) title" do
    long_title = String.duplicate("葬", 260)

    stub_fetch_then_addfile(fn conn ->
      nzbname = conn.params["nzbname"]
      assert byte_size(nzbname) <= 200
      assert String.ends_with?(nzbname, "cinder-op-123")
      assert String.valid?(nzbname)
      Req.Test.json(conn, %{"status" => true, "nzo_ids" => ["nzo-123"]})
    end)

    assert {:ok, "nzo-123"} =
             Sabnzbd.add(
               %{download_url: "http://x/nzb", title: long_title},
               operation_key: "op-123",
               fetch: &Fetch.bytes/3
             )
  end

  test "find_by_operation_key/1 does not match a slot whose name merely starts with the key" do
    stub(fn conn ->
      case {conn.params["mode"], conn.params["archive"]} do
        {"queue", _} ->
          Req.Test.json(conn, %{
            "queue" => %{
              "slots" => [%{"filename" => "cinder-op-123-extra", "nzo_id" => "wrong"}]
            }
          })

        {"history", _} ->
          Req.Test.json(conn, %{"history" => %{"slots" => []}})
      end
    end)

    assert :not_found = Sabnzbd.find_by_operation_key("op-123")
  end

  test "find_by_operation_key/1 rejects duplicate exact queue names" do
    stub(fn conn ->
      body =
        case conn.params["mode"] do
          "queue" ->
            %{
              "queue" => %{
                "slots" => [
                  %{"filename" => "cinder-op-123", "nzo_id" => "nzo-1"},
                  %{"filename" => "cinder-op-123", "nzo_id" => "nzo-2"}
                ]
              }
            }

          "history" ->
            %{"history" => %{"slots" => []}}
        end

      Req.Test.json(conn, body)
    end)

    assert {:error, :ambiguous_operation_key} = Sabnzbd.find_by_operation_key("op-123")
  end

  test "find_by_operation_key/1 propagates a bad API key instead of :not_found" do
    stub(fn conn ->
      Req.Test.json(conn, %{"status" => false, "error" => "API Key Incorrect"})
    end)

    assert {:error, {:sabnzbd_api_error, "API Key Incorrect"}} =
             Sabnzbd.find_by_operation_key("op-123")
  end

  test "add/2 returns :add_rejected when SABnzbd creates no job (duplicate)" do
    stub_fetch_then_addfile(fn conn ->
      Req.Test.json(conn, %{"status" => true, "nzo_ids" => []})
    end)

    assert {:error, :add_rejected} =
             Sabnzbd.add(%{download_url: "http://x/nzb"}, fetch: &Fetch.bytes/3)
  end

  test "add/2 returns :add_rejected when SABnzbd reports status false" do
    stub_fetch_then_addfile(fn conn ->
      Req.Test.json(conn, %{"status" => false, "error" => "nope"})
    end)

    assert {:error, :add_rejected} =
             Sabnzbd.add(%{download_url: "http://x/nzb"}, fetch: &Fetch.bytes/3)
  end

  test "add/1 rejects a non-binary download_url without calling SABnzbd" do
    assert {:error, :unsupported_download_url} = Sabnzbd.add(%{download_url: nil})
  end

  test "status/1 normalizes a queued download's progress and eta" do
    stub(fn conn ->
      assert conn.params["mode"] == "queue"
      assert conn.params["nzo_ids"] == "nzo-1"

      Req.Test.json(conn, %{
        "queue" => %{
          "slots" => [
            %{
              "nzo_id" => "nzo-1",
              "status" => "Downloading",
              "percentage" => "42",
              "timeleft" => "0:01:30"
            }
          ]
        }
      })
    end)

    assert {:ok, %{state: :downloading, progress: 0.42, speed: nil, eta: 90}} =
             Sabnzbd.status("nzo-1")
  end

  describe "status/1 under a queue-wide pause" do
    # What SABnzbd 5.1.3 answers for a job waiting in a paused queue: its own status stays
    # `Queued`, the header says `paused`, and every non-forced slot's `timeleft` is `0:00:00`.
    @waiting %{
      "nzo_id" => "nzo-1",
      "status" => "Queued",
      "priority" => "Normal",
      "percentage" => "0",
      "timeleft" => "0:00:00"
    }

    defp stub_queue(slot, header) do
      stub(fn conn ->
        assert conn.params["mode"] == "queue"
        assert conn.params["nzo_ids"] == "nzo-1"
        Req.Test.json(conn, %{"queue" => Map.put(header, "slots", [slot])})
      end)
    end

    test "reports a waiting job as paused by the client, with no estimate" do
      stub_queue(@waiting, %{"paused" => true, "status" => "Paused"})

      assert {:ok, %{state: :downloading, client_paused: true, progress: +0.0, eta: nil}} =
               Sabnzbd.status("nzo-1")
    end

    # SABnzbd keeps downloading a Force job through a global pause, so its clock must keep running.
    test "does not report a forced job as paused" do
      forced = %{
        @waiting
        | "priority" => "Force",
          "status" => "Downloading",
          "timeleft" => "0:02:00"
      }

      stub_queue(forced, %{"paused" => true})

      assert {:ok, %{state: :downloading, eta: 120} = report} = Sabnzbd.status("nzo-1")
      refute Map.has_key?(report, :client_paused)
    end

    test "keeps a job paused or failed on its own as an error" do
      for status <- ["Paused", "Failed"] do
        stub_queue(%{@waiting | "status" => status}, %{"paused" => true})

        result = Sabnzbd.status("nzo-1")
        assert match?({:ok, %{state: :error}}, result), status
        {:ok, report} = result
        refute Map.has_key?(report, :client_paused), status
      end
    end
  end

  test "status/1 reports a failed download as :error, carrying SABnzbd's fail_message" do
    stub_queue_then_history(%{
      "history" => %{
        "slots" => [%{"nzo_id" => "nzo-1", "status" => "Failed", "fail_message" => "boom"}]
      }
    })

    assert {:ok, %{state: :error, reason: "boom"}} = Sabnzbd.status("nzo-1")
  end

  test "status/1 returns :not_found when the nzo_id is in neither queue nor history" do
    stub_queue_then_history(%{"history" => %{"slots" => []}})

    assert {:error, :not_found} = Sabnzbd.status("nzo-1")
  end

  test "status/1 propagates a bad API key instead of :not_found" do
    stub(fn conn ->
      assert conn.params["nzo_ids"] == "nzo-1"
      Req.Test.json(conn, %{"status" => false, "error" => "API Key Incorrect"})
    end)

    assert {:error, {:sabnzbd_api_error, "API Key Incorrect"}} = Sabnzbd.status("nzo-1")
  end

  test "health/0 warns without marking reachable SABnzbd as an error" do
    stub(fn conn ->
      case conn.params["mode"] do
        "queue" ->
          Req.Test.json(conn, %{"queue" => %{"slots" => []}})

        "get_config" ->
          Req.Test.json(conn, %{
            "config" => %{
              "misc" => %{"folder_max_length" => 60, "no_dupes" => 0, "no_series_dupes" => 2}
            }
          })
      end
    end)

    log =
      capture_log(fn ->
        assert {:warning,
                {:sabnzbd_config,
                 [
                   {:folder_max_length, 60},
                   {:duplicate_handling, :series, 2}
                 ]}} = Sabnzbd.health()
      end)

    assert log =~ "folder_max_length is 60"
    assert log =~ "series duplicate detection"
    refute log =~ "Pause on Duplicates"
  end

  test "health/0 returns an error when SABnzbd rejects the api key (200 + status false)" do
    stub(fn conn ->
      Req.Test.json(conn, %{"status" => false, "error" => "API Key Incorrect"})
    end)

    assert {:error, :bad_api_key} = Sabnzbd.health()
  end

  test "status/1 falls through to history when the queue response omits slots" do
    # A queue payload without a "slots" key must not short-circuit to an error
    # that strands the poll — fall through to history (where a finished job lives).
    stub(fn conn ->
      case conn.params["mode"] do
        "queue" ->
          Req.Test.json(conn, %{"queue" => %{"paused" => false}})

        "history" ->
          Req.Test.json(conn, %{
            "history" => %{
              "slots" => [%{"nzo_id" => "nzo-1", "status" => "Completed", "storage" => "/d/M"}]
            }
          })
      end
    end)

    assert {:ok, %{state: :completed, content_path: "/d/M"}} = Sabnzbd.status("nzo-1")
  end

  test "remove/2 deletes from the queue with del_files=1 by default" do
    stub(fn conn ->
      assert conn.request_path == "/api"
      assert conn.params["mode"] == "queue"
      assert conn.params["name"] == "delete"
      assert conn.params["value"] == "nzo-1"
      assert conn.params["del_files"] == "1"
      assert conn.params["apikey"] == "test-key"
      Req.Test.json(conn, %{"status" => true})
    end)

    assert :ok = Sabnzbd.remove("nzo-1", [])
  end

  test "remove/2 falls through to history when the queue delete reports no match" do
    stub(fn conn ->
      case conn.params["mode"] do
        "queue" ->
          Req.Test.json(conn, %{"status" => false})

        "history" ->
          assert conn.params["name"] == "delete"
          assert conn.params["value"] == "nzo-1"
          Req.Test.json(conn, %{"status" => true})
      end
    end)

    assert :ok = Sabnzbd.remove("nzo-1", [])
  end

  test "remove/2 is idempotent: an unknown id (false in both lists) still returns :ok" do
    stub(fn conn -> Req.Test.json(conn, %{"status" => false}) end)
    assert :ok = Sabnzbd.remove("ghost", [])
  end

  test "remove/2 returns an error tuple on a non-2xx status" do
    stub(fn conn -> conn |> Plug.Conn.put_status(500) |> Req.Test.text("boom") end)
    assert {:error, {:sabnzbd_status, 500}} = Sabnzbd.remove("nzo-1", [])
  end

  test "remove/2 propagates a bad API key instead of :ok" do
    stub(fn conn ->
      Req.Test.json(conn, %{"status" => false, "error" => "API Key Incorrect"})
    end)

    assert {:error, {:sabnzbd_api_error, "API Key Incorrect"}} = Sabnzbd.remove("nzo-1", [])
  end

  test "add/2 rejects an unsafe provider URL before delegating the fetch" do
    stub(fn _conn -> flunk("unsafe provider URL must not reach SABnzbd") end)

    assert {:error, :forbidden_address} =
             Sabnzbd.add(%{download_url: "http://127.0.0.1/private.nzb"}, fetch: &Fetch.bytes/3)
  end

  test "status/1 rejects an oversized JSON response" do
    stub(fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, ~s({"padding":"#{String.duplicate("x", 4 * 1024 * 1024)}"}))
    end)

    assert {:error, :response_too_large} = Sabnzbd.status("nzo-1")
  end

  @key "3f2504e0-4f89-11d3-9a0c-0305e82c3301"

  test "files/1 returns the job's file names" do
    stub(fn conn ->
      assert conn.params["mode"] == "get_files"
      assert conn.params["value"] == "nzo-1"

      Req.Test.json(conn, %{
        "files" => [
          %{"filename" => "Movie.mkv", "bytes" => 1},
          %{"filename" => "Movie.nfo", "bytes" => 2},
          %{"bytes" => 3}
        ]
      })
    end)

    assert {:ok, ["Movie.mkv", "Movie.nfo"]} = Sabnzbd.files("nzo-1")
  end

  test "files/1 treats a job with no file list as no opinion, not a failure" do
    stub(fn conn -> Req.Test.json(conn, %{"error" => "no such job"}) end)

    assert {:ok, []} = Sabnzbd.files("nzo-gone")
  end

  test "list_managed/0 reports cinder-named queue and history jobs with their state" do
    stub(fn conn ->
      assert conn.params["search"] == "cinder-"

      body =
        case conn.params["mode"] do
          "queue" ->
            %{
              "queue" => %{
                "slots" => [
                  %{
                    "filename" => "Movie.cinder-#{@key}",
                    "nzo_id" => "nzo-q",
                    "status" => "Downloading"
                  },
                  # The household's own job — no cinder marker, so not ours.
                  %{
                    "filename" => "Some.Other.Job",
                    "nzo_id" => "nzo-mine",
                    "status" => "Downloading"
                  }
                ]
              }
            }

          "history" ->
            %{
              "history" => %{
                "slots" => [
                  %{
                    "name" => "Show.cinder-#{@key}.nzb",
                    "nzo_id" => "nzo-h",
                    "status" => "Failed"
                  }
                ]
              }
            }
        end

      Req.Test.json(conn, body)
    end)

    assert {:ok, entries} = Sabnzbd.list_managed()

    assert entries == [
             %{id: "nzo-q", operation_key: @key, state: :downloading},
             %{id: "nzo-h", operation_key: @key, state: :error}
           ]
  end

  test "list_managed/0 reports a finished job's completion time from its history slot" do
    stub(fn conn ->
      body =
        case conn.params["mode"] do
          "queue" ->
            %{"queue" => %{"slots" => [], "noofslots" => 0}}

          "history" ->
            %{
              "history" => %{
                "slots" => [
                  %{
                    "name" => "Show.cinder-#{@key}",
                    "nzo_id" => "nzo-h",
                    "status" => "Completed",
                    "completed" => 1_760_000_000
                  }
                ],
                "noofslots" => 1
              }
            }
        end

      Req.Test.json(conn, body)
    end)

    assert {:ok, [%{id: "nzo-h", state: :completed, completed_at: 1_760_000_000}]} =
             Sabnzbd.list_managed()
  end

  test "list_managed/0 stops paging when SABnzbd misreports its total" do
    stub(fn conn ->
      mode = conn.params["mode"]
      start = String.to_integer(conn.params["start"])

      # Always a full page of fresh slots and a total that never gets reached.
      slots =
        for i <- start..(start + String.to_integer(conn.params["limit"]) - 1) do
          %{"name" => "S.cinder-#{Ecto.UUID.generate()}", "nzo_id" => "nzo-#{i}"}
        end

      Req.Test.json(conn, %{mode => %{"slots" => slots, "noofslots" => 1_000_000_000}})
    end)

    # Returns (bounded) instead of looping forever; the exact cap is an implementation detail.
    assert {:ok, entries} = Sabnzbd.list_managed()
    assert length(entries) > 1_000
  end

  test "list_managed/0 tolerates a 200 with no slots" do
    stub(fn conn -> Req.Test.json(conn, %{}) end)

    assert {:ok, []} = Sabnzbd.list_managed()
  end
end
