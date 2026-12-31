defmodule Peridiod.Binary.DownloaderTest do
  use PeridiodTest.Case
  alias Peridiod.Binary.Downloader
  alias Peridiod.Binary.Downloader.RetryConfig
  alias Peridiod.Binary.Downloader.VerifyConfig
  alias Peridiod.Cloud.NetworkMonitor

  # SHA-256 of test/fixtures/binaries/1M.bin
  @bin_1m_hash Base.decode16!("a073ad730e540107fbb92ee48baab97c9bc16105333a42b15a53bcc183f6f5c2",
                 case: :lower
               )
  @bin_1m_size 1_048_576

  describe "a failed response whose body never finishes" do
    setup do
      Application.put_env(:peridiod, :error_body_wait_ms, 100)
      on_exit(fn -> Application.delete_env(:peridiod, :error_body_wait_ms) end)
    end

    @tag capture_log: true
    test "is reported after a short wait instead of the idle timeout" do
      test_pid = self()
      handler_fun = fn message -> send(test_pid, {:handler_received, message}) end
      url = URI.parse("http://localhost:4001/s3/stall-4xx")

      {:ok, pid} = Downloader.start_link("stalled-4xx", url, handler_fun, %RetryConfig{})
      ref = Process.monitor(pid)

      # nothing came after the status, so there is no S3 error document
      assert_receive {:handler_received, {:fatal_http_error, 400, %URI{}, nil}}, 3000
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 2000
    end
  end

  describe "S3 error detail" do
    for {path, status, code} <- [
          {"expired-token", 400, "ExpiredToken"},
          {"request-expired", 403, "AccessDenied"},
          {"invalid-argument", 400, "InvalidArgument"}
        ] do
      @tag capture_log: true
      test "reports #{code} from a #{status} response (#{path})" do
        test_pid = self()
        handler_fun = fn message -> send(test_pid, {:handler_received, message}) end
        url = URI.parse("http://localhost:4001/s3/#{unquote(path)}")

        {:ok, pid} =
          Downloader.start_link("s3-#{unquote(path)}", url, handler_fun, %RetryConfig{})

        ref = Process.monitor(pid)

        assert_receive {:handler_received,
                        {:fatal_http_error, unquote(status), %URI{}, %{code: unquote(code)}}},
                       2000

        assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 2000
      end
    end

    @tag capture_log: true
    test "detail is nil when the body isn't an S3 error document" do
      test_pid = self()
      handler_fun = fn message -> send(test_pid, {:handler_received, message}) end
      url = URI.parse("http://localhost:4001/error/400")

      {:ok, _pid} = Downloader.start_link("s3-plain-400", url, handler_fun, %RetryConfig{})

      assert_receive {:handler_received, {:fatal_http_error, 400, %URI{}, nil}}, 2000
    end

    @tag capture_log: true
    test "error body is not streamed as firmware" do
      test_pid = self()
      handler_fun = fn message -> send(test_pid, {:handler_received, message}) end
      url = URI.parse("http://localhost:4001/s3/expired-token")

      {:ok, _pid} = Downloader.start_link("s3-no-stream", url, handler_fun, %RetryConfig{})

      assert_receive {:handler_received, {:fatal_http_error, 400, _, _}}, 2000
      refute_received {:handler_received, {:stream, _}}
    end
  end

  describe "fatal HTTP error handling" do
    @tag capture_log: true
    test "sends fatal_http_error message on HTTP 400" do
      test_pid = self()
      handler_fun = fn message -> send(test_pid, {:handler_received, message}) end

      url = URI.parse("http://localhost:4001/error/400")
      {:ok, downloader_pid} = Downloader.start_link("test-400", url, handler_fun, %RetryConfig{})

      # Monitor the process to verify it exits normally
      ref = Process.monitor(downloader_pid)

      # Should receive fatal error message
      assert_receive {:handler_received, {:fatal_http_error, 400, %URI{} = uri, _detail}}, 2000
      assert URI.to_string(uri) =~ "/error/400"

      # Should exit with :normal (not crash)
      assert_receive {:DOWN, ^ref, :process, ^downloader_pid, :normal}, 2000
    end

    @tag capture_log: true
    test "sends fatal_http_error message on HTTP 403" do
      test_pid = self()
      handler_fun = fn message -> send(test_pid, {:handler_received, message}) end

      url = URI.parse("http://localhost:4001/error/403")
      {:ok, downloader_pid} = Downloader.start_link("test-403", url, handler_fun, %RetryConfig{})

      ref = Process.monitor(downloader_pid)

      assert_receive {:handler_received, {:fatal_http_error, 403, %URI{}, _detail}}, 2000
      assert_receive {:DOWN, ^ref, :process, ^downloader_pid, :normal}, 2000
    end

    @tag capture_log: true
    test "sends fatal_http_error message on HTTP 404" do
      test_pid = self()
      handler_fun = fn message -> send(test_pid, {:handler_received, message}) end

      url = URI.parse("http://localhost:4001/error/404")
      {:ok, downloader_pid} = Downloader.start_link("test-404", url, handler_fun, %RetryConfig{})

      ref = Process.monitor(downloader_pid)

      assert_receive {:handler_received, {:fatal_http_error, 404, %URI{}, _detail}}, 2000
      assert_receive {:DOWN, ^ref, :process, ^downloader_pid, :normal}, 2000
    end

    @tag capture_log: true
    test "downloader exits normally without supervisor restart" do
      test_pid = self()
      handler_fun = fn message -> send(test_pid, {:handler_received, message}) end

      url = URI.parse("http://localhost:4001/error/400")

      {:ok, downloader_pid} =
        Downloader.start_link("test-normal-exit", url, handler_fun, %RetryConfig{})

      ref = Process.monitor(downloader_pid)

      # Wait for exit
      assert_receive {:DOWN, ^ref, :process, ^downloader_pid, :normal}, 2000

      # Verify we got the error message before exit
      assert_received {:handler_received, {:fatal_http_error, 400, %URI{}, _detail}}
    end
  end

  describe "successful download handling" do
    @tag capture_log: true
    test "downloads file and sends stream events" do
      test_pid = self()

      handler_fun = fn
        {:stream, _data} ->
          send(test_pid, {:handler_received, :stream})

        :complete ->
          send(test_pid, {:handler_received, :complete})

        {:error, reason} ->
          send(test_pid, {:handler_received, {:error, reason}})

        {:fatal_http_error, status, uri, detail} ->
          send(test_pid, {:handler_received, {:fatal_http_error, status, uri, detail}})
      end

      url = URI.parse("http://localhost:4001/1M.bin")

      {:ok, downloader_pid} =
        Downloader.start_link("test-success", url, handler_fun, %RetryConfig{})

      ref = Process.monitor(downloader_pid)

      # Should receive stream events
      assert_receive {:handler_received, :stream}, 2000

      # Should eventually complete
      assert_receive {:handler_received, :complete}, 5000

      # Should exit normally after completion
      assert_receive {:DOWN, ^ref, :process, ^downloader_pid, :normal}, 2000
    end
  end

  describe "a link that goes quiet" do
    @tag capture_log: true
    test "the old connection closing doesn't stop the resumed download" do
      test_pid = self()
      handler_fun = &send(test_pid, {:handler_received, &1})
      url = URI.parse("http://localhost:4001/quiet/1M.bin")
      retry_config = %RetryConfig{idle_timeout: 500, time_between_retries: 50}

      {:ok, downloader} = Downloader.start_link("test-quiet", url, handler_fun, retry_config)
      ref = Process.monitor(downloader)

      assert_receive {:DOWN, ^ref, :process, ^downloader, reason}, 5_000
      assert reason == :normal
      assert received_data([]) == File.read!("test/fixtures/binaries/1M.bin")
    end

    defp received_data(acc) do
      receive do
        {:handler_received, {:stream, data}} -> received_data([acc, data])
        {:handler_received, _other} -> received_data(acc)
      after
        0 -> IO.iodata_to_binary(acc)
      end
    end
  end

  describe "integrity verification" do
    # Only forward terminal events (:complete, {:error, ...}) to the test mailbox,
    # not {:stream, data} chunks, to avoid flooding the mailbox with binary data.
    defp verify_handler(test_pid) do
      fn
        {:stream, _} -> :ok
        msg -> send(test_pid, {:handler_received, msg})
      end
    end

    @tag capture_log: true
    test "completes successfully with correct hash" do
      test_pid = self()
      verify_config = %VerifyConfig{expected_hash: @bin_1m_hash}
      url = URI.parse("http://localhost:4001/1M.bin")

      {:ok, pid} =
        Downloader.start_link(
          "test-hash-ok",
          url,
          verify_handler(test_pid),
          %RetryConfig{},
          verify_config
        )

      ref = Process.monitor(pid)

      assert_receive {:handler_received, :complete}, 5000
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 2000
    end

    @tag capture_log: true
    test "fails with checksum mismatch on wrong hash" do
      test_pid = self()
      wrong_hash = :crypto.hash(:sha256, "wrong")
      verify_config = %VerifyConfig{expected_hash: wrong_hash}
      url = URI.parse("http://localhost:4001/1M.bin")

      {:ok, pid} =
        Downloader.start_link(
          "test-hash-bad",
          url,
          verify_handler(test_pid),
          %RetryConfig{},
          verify_config
        )

      ref = Process.monitor(pid)

      assert_receive {:handler_received, {:error, {:checksum_mismatch, details}}}, 5000
      assert details[:expected] == wrong_hash
      assert details[:actual] == @bin_1m_hash
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 2000
      refute_received {:handler_received, :complete}
    end

    @tag capture_log: true
    test "completes successfully with correct size" do
      test_pid = self()
      verify_config = %VerifyConfig{expected_size: @bin_1m_size}
      url = URI.parse("http://localhost:4001/1M.bin")

      {:ok, pid} =
        Downloader.start_link(
          "test-size-ok",
          url,
          verify_handler(test_pid),
          %RetryConfig{},
          verify_config
        )

      ref = Process.monitor(pid)

      assert_receive {:handler_received, :complete}, 5000
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 2000
    end

    @tag capture_log: true
    test "fails with size mismatch on wrong expected size" do
      test_pid = self()
      verify_config = %VerifyConfig{expected_size: 999}
      url = URI.parse("http://localhost:4001/1M.bin")

      {:ok, pid} =
        Downloader.start_link(
          "test-size-bad",
          url,
          verify_handler(test_pid),
          %RetryConfig{},
          verify_config
        )

      ref = Process.monitor(pid)

      assert_receive {:handler_received, {:error, {:size_mismatch, details}}}, 5000
      assert details[:expected] == 999
      assert details[:actual] == @bin_1m_size
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 2000
      refute_received {:handler_received, :complete}
    end

    @tag capture_log: true
    test "completes successfully with both correct hash and size" do
      test_pid = self()
      verify_config = %VerifyConfig{expected_hash: @bin_1m_hash, expected_size: @bin_1m_size}
      url = URI.parse("http://localhost:4001/1M.bin")

      {:ok, pid} =
        Downloader.start_link(
          "test-hash-size-ok",
          url,
          verify_handler(test_pid),
          %RetryConfig{},
          verify_config
        )

      ref = Process.monitor(pid)

      assert_receive {:handler_received, :complete}, 5000
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 2000
    end

    @tag capture_log: true
    test "backward compatible without verify_config" do
      test_pid = self()
      url = URI.parse("http://localhost:4001/1M.bin")

      {:ok, pid} =
        Downloader.start_link("test-no-verify", url, verify_handler(test_pid), %RetryConfig{})

      ref = Process.monitor(pid)

      assert_receive {:handler_received, :complete}, 5000
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 2000
    end

    @tag capture_log: true
    test "partial resumed download skips hash verification but size still applies" do
      test_pid = self()

      # existing_size > 0 means this is a true partial resume — hash must be skipped
      # because the downloader only sees bytes from the resume point onward.
      # Size verification still works since downloaded_length tracks the running total.
      existing_size = 512
      verify_config = %VerifyConfig{expected_hash: @bin_1m_hash, expected_size: @bin_1m_size}
      url = URI.parse("http://localhost:4001/1M.bin")

      {:ok, pid} =
        Downloader.start_link_with_resume(
          "test-resume-hash-skip",
          url,
          verify_handler(test_pid),
          %RetryConfig{},
          existing_size,
          verify_config
        )

      ref = Process.monitor(pid)

      # Hash is skipped for partial resumes; size check passes since
      # downloaded_length (existing + new bytes) will equal expected_size.
      assert_receive {:handler_received, :complete}, 5000
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 2000
    end
  end

  describe "interface binding" do
    test "returns empty transport opts when no interface is bound" do
      # NetworkMonitor starts with bound_interface: nil in the test environment
      assert NetworkMonitor.get_bound_interface() == nil
      assert Downloader.bound_interface_transport_opts() == []
    end

    test "returns bind_to_device transport opt for the currently bound interface" do
      original = :sys.get_state(NetworkMonitor)

      on_exit(fn ->
        :sys.replace_state(NetworkMonitor, fn _ -> original end)
      end)

      :sys.replace_state(NetworkMonitor, fn state ->
        %{state | bound_interface: {"eth0", %NetworkMonitor.InterfaceInfo{}}}
      end)

      assert Downloader.bound_interface_transport_opts() == [bind_to_device: "eth0"]
    end

    test "returns empty transport opts when NetworkMonitor is not running" do
      pid = Process.whereis(NetworkMonitor)
      ref = Process.monitor(pid)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^ref, :process, ^pid, :killed}

      assert Downloader.bound_interface_transport_opts() == []
    end
  end
end
