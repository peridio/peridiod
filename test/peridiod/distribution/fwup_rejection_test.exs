defmodule Peridiod.Distribution.FwupRejectionTest do
  use PeridiodTest.Case

  alias Peridiod.{Config, Distribution}
  alias Peridiod.Binary.{ChunkDownloader, Downloader, Downloader.Supervisor, ParallelDownloader}
  alias Peridiod.Binary.Installer.Fwup

  # fwup refuses this firmware, and the server never finishes sending it
  @rejected_url "http://localhost:4001/held/fwup-reject.fw"
  @silent_url "http://localhost:4001/silent/fwup.fw"
  @chunk_bytes 16_384

  @paths [
    streamed: %{distributions_cache_download: false, distributions_download_parallel_count: 0},
    cached: %{distributions_cache_download: true, distributions_download_parallel_count: 0},
    parallel: %{distributions_cache_download: true, distributions_download_parallel_count: 2}
  ]

  # reports the fwup messages the client is given
  defmodule ReportingClient do
    @behaviour Peridiod.Client

    @impl true
    def update_available(_distribution), do: :apply

    @impl true
    def handle_fwup_message(message), do: send(:fwup_client_test, {:client, message})

    @impl true
    def handle_error(_error), do: :ok
  end

  # holds the server in the success callback, where the default client reboots
  defmodule RebootingClient do
    @behaviour Peridiod.Client

    @impl true
    def update_available(_distribution), do: :apply

    @impl true
    def handle_fwup_message({:ok, 0, _message}) do
      send(:fwup_client_test, {:rebooting, self()})

      receive do
        :carry_on -> :ok
      after
        5_000 -> :ok
      end
    end

    def handle_fwup_message(_message), do: :ok

    @impl true
    def handle_error(_error), do: :ok
  end

  setup context do
    context = start_cache(context)
    devpath = Path.join("test/workspace/install/#{context.test}", "fwup.img")
    File.mkdir_p!(Path.dirname(devpath))

    config =
      struct(Config, Application.get_all_env(:peridiod))
      |> Config.new()
      |> Map.merge(%{
        fwup_devpath: devpath,
        fwup_extra_args: ["--unsafe", "-q"],
        cache_dir: context.cache_dir,
        cache_pid: context.cache_pid,
        distributions_download_parallel_chunk_bytes: @chunk_bytes
      })

    # other test files leave downloads running
    stop_downloads()
    on_exit(&stop_downloads/0)

    {:ok, config: config, existing: downloads()}
  end

  for {path, settings} <- @paths do
    describe "fwup rejects a #{path} download" do
      @describetag capture_log: true
      @describetag settings: settings

      test "the download stops and the firmware is forgotten", context do
        server = start_server(context)

        Distribution.Server.apply_update(server, distribution("rejected", @rejected_url))

        assert_receive {Distribution.Server, :install, {:error, message}}, 5_000
        assert message =~ "cannot install this firmware"

        assert Distribution.Server.currently_downloading_uuid(server) == nil
        assert {:fwup_error, ^message} = Distribution.Server.status(server)
        assert started_downloads(context) == []
        refute_receive {Distribution.Server, :install, {:error, _}}, 500
      end

      test "a later offer of the same firmware starts over", context do
        server = start_server(context)
        offer = distribution("offered-again", @rejected_url)

        for _attempt <- 1..3 do
          Distribution.Server.apply_update(server, offer)

          assert_receive {Distribution.Server, :install, {:error, message}}, 5_000
          assert message =~ "cannot install this firmware"
          assert Distribution.Server.currently_downloading_uuid(server) == nil
          assert started_downloads(context) == []
        end

        refute_receive {Distribution.Server, :install, {:error, _}}, 500
      end

      test "a successful install stops a download that is still running", context do
        server = start_server(context)
        Distribution.Server.apply_update(server, distribution("installed", @silent_url))
        %{download_file_path: path, config: %{cache_pid: cache_pid}} = :sys.get_state(server)
        partial = path && Peridiod.Cache.abs_path(cache_pid, path)

        if partial do
          File.mkdir_p!(Path.dirname(partial))
          File.write!(partial, "part of the firmware")
        end

        send(server, {:fwup, {:ok, 0, ""}})

        assert %{status: :idle, download: nil, download_ref: nil} = :sys.get_state(server)
        assert Enum.reject(started_downloads(context), &fwup_or_exited?/1) == []
        # an incomplete file would be resumed by a later offer
        if partial && String.ends_with?(partial, ".part"), do: refute(File.exists?(partial))
      end

      test "a successful install drops the download still waiting on pre-streaming", context do
        server = start_server(context)
        Distribution.Server.apply_update(server, distribution("prestreamed", @silent_url))
        stop_downloads()

        partial = Peridiod.Cache.abs_path(context.config.cache_pid, "prestreamed.part")
        File.mkdir_p!(Path.dirname(partial))
        File.write!(partial, "part of the firmware")

        # where the server is while it streams a .part file to fwup
        :sys.replace_state(server, fn state ->
          %{
            state
            | download: nil,
              download_file_path: "prestreamed.part",
              async_streaming: %{file_path: partial, file_size: 0},
              pending_download_plan: {:non_parallel_fresh, state.distribution, fn _ -> :ok end}
          }
        end)

        :ok = :sys.suspend(server)
        send(server, {:fwup, {:ok, 0, ""}})
        send(server, {:async_stream_file, partial, 0})
        :ok = :sys.resume(server)

        assert %{status: :idle, pending_download_plan: nil, async_streaming: nil} =
                 :sys.get_state(server)

        assert Enum.reject(started_downloads(context), &fwup_or_exited?/1) == []
        refute File.exists?(partial)
      end

      test "a restarted download that hasn't sent anything is stopped too", context do
        server = start_server(context)
        Distribution.Server.apply_update(server, distribution("restarted", @silent_url))
        %{download: first} = :sys.get_state(server)

        :ok = :sys.terminate(first, :crashed)

        assert Enum.any?(1..100, fn _ ->
                 Process.sleep(10)
                 Enum.reject(started_downloads(context) -- [first], &fwup_or_exited?/1) != []
               end)

        send(server, {:fwup, {:error, 1, "rejected"}})

        assert_receive {Distribution.Server, :install, {:error, "rejected"}}, 1_000
        assert started_downloads(context) == []
      end

      test "fwup exiting without a word fails the update", context do
        server = start_server(context)

        Distribution.Server.apply_update(server, distribution("killed", @silent_url))
        %{fwup: fwup} = :sys.get_state(server)
        Process.exit(fwup, :kill)

        assert_receive {Distribution.Server, :install, {:error, _}}, 5_000
        assert Distribution.Server.currently_downloading_uuid(server) == nil
        assert started_downloads(context) == []
        refute_receive {Distribution.Server, :install, {:error, _}}, 500
      end
    end
  end

  describe "the .part file of a disk cached download" do
    @describetag capture_log: true
    @describetag settings: %{
                   distributions_cache_download: true,
                   distributions_download_parallel_count: 0
                 }

    test "is removed when the install fails", context do
      server = start_server(context)
      partial = part_path(context, "failed")

      Distribution.Server.apply_update(server, distribution("failed", @rejected_url))

      assert_receive {Distribution.Server, :install, {:error, _}}, 5_000
      refute File.exists?(partial)
    end

    test "that is small doesn't keep the rest from being downloaded", context do
      server = start_server(context)
      partial = part_path(context, "leftover")
      File.mkdir_p!(Path.dirname(partial))
      File.write!(partial, binary_part(File.read!("test/fixtures/binaries/fwup.fw"), 0, 64))

      url = "http://localhost:4001/fwup.fw"
      Distribution.Server.apply_update(server, distribution("leftover", url))

      assert_receive {Distribution.Server, :install, :complete}, 10_000
    end
  end

  describe "what a parallel download leaves behind" do
    @describetag capture_log: true
    @describetag settings: %{
                   distributions_cache_download: true,
                   distributions_download_parallel_count: 2
                 }

    test "has its chunk files removed when the install fails", context do
      server = start_server(context)
      directory = Path.dirname(part_path(context, "failed-chunks"))

      Distribution.Server.apply_update(server, distribution("failed-chunks", @rejected_url))

      assert_receive {Distribution.Server, :install, {:error, _}}, 5_000
      assert chunk_files(directory) == []
    end
  end

  describe "a successful install" do
    @describetag capture_log: true
    @describetag settings: %{
                   distributions_cache_download: true,
                   distributions_download_parallel_count: 0
                 }

    test "is cleaned up before the client is told, since the client reboots", context do
      client = Application.get_env(:peridiod, :client)
      Application.put_env(:peridiod, :client, RebootingClient)
      Process.register(self(), :fwup_client_test)

      on_exit(fn ->
        if client,
          do: Application.put_env(:peridiod, :client, client),
          else: Application.delete_env(:peridiod, :client)
      end)

      server = start_server(context)
      partial = part_path(context, "rebooting")
      Distribution.Server.apply_update(server, distribution("rebooting", @silent_url))
      File.mkdir_p!(Path.dirname(partial))
      File.write!(partial, "part of the firmware")

      send(server, {:fwup, {:ok, 0, ""}})

      assert_receive {:rebooting, ^server}, 1_000
      refute File.exists?(partial)
      assert Enum.reject(started_downloads(context), &fwup_or_exited?/1) == []
      send(server, :carry_on)
    end
  end

  defp chunk_files(directory) do
    case File.ls(directory) do
      {:ok, names} -> Enum.filter(names, &(&1 =~ ~r/\.part\d+$/))
      {:error, :enoent} -> []
    end
  end

  defp part_path(context, uuid) do
    part = Peridiod.Distribution.DownloadCache.part_file(uuid)
    Peridiod.Cache.abs_path(context.config.cache_pid, part)
  end

  describe "messages that aren't about the current update" do
    @describetag capture_log: true
    @describetag settings: %{
                   distributions_cache_download: false,
                   distributions_download_parallel_count: 0
                 }

    test "an exit of some other linked process isn't an install error", context do
      server = start_server(context)
      Distribution.Server.apply_update(server, distribution("unrelated", @silent_url))

      send(server, {:EXIT, spawn(fn -> :ok end), :normal})

      assert {:updating, _} = Distribution.Server.status(server)
      refute_receive {Distribution.Server, :install, {:error, _}}, 300
    end

    test "fwup finishing with a non-zero code fails the update", context do
      server = start_server(context)
      Distribution.Server.apply_update(server, distribution("non-zero", @silent_url))

      client = Application.get_env(:peridiod, :client)
      Application.put_env(:peridiod, :client, ReportingClient)
      Process.register(self(), :fwup_client_test)

      on_exit(fn ->
        if client,
          do: Application.put_env(:peridiod, :client, client),
          else: Application.delete_env(:peridiod, :client)
      end)

      send(server, {:fwup, {:ok, 1, "halted"}})

      # the client, which reports to the cloud, is told it failed
      assert_receive {:client, {:error, 1, "fwup finished with code 1: halted"}}, 1_000
      refute_received {:client, {:ok, _, _}}

      assert_receive {Distribution.Server, :install, {:error, message}}, 1_000
      assert message =~ "fwup finished with code 1"
      assert Distribution.Server.currently_downloading_uuid(server) == nil
      assert started_downloads(context) == []
      refute_receive {Distribution.Server, :install, _}, 300
    end

    test "a late event from a replaced process doesn't displace its replacement", context do
      server = start_server(context)
      Distribution.Server.apply_update(server, distribution("replaced", @silent_url))
      %{download: first, download_ref: ref} = :sys.get_state(server)
      replacement = spawn(fn -> Process.sleep(:infinity) end)
      on_exit(fn -> Process.exit(replacement, :kill) end)

      # what the server receives when the supervisor restarts the download
      send(server, {:download_event, ref, replacement, :started})
      send(server, {:download_event, ref, first, {:error, :late}})

      assert :sys.get_state(server).download == replacement
    end

    test "data from a download that was replaced doesn't reach fwup", context do
      server = start_server(context)
      Distribution.Server.apply_update(server, distribution("current", @silent_url))
      stale_sender = spawn(fn -> Process.sleep(:infinity) end)

      send(server, {:download_event, make_ref(), stale_sender, {:stream, "stale bytes"}})

      assert %{downloaded_bytes: 0} = :sys.get_state(server)
      assert {:updating, _} = Distribution.Server.status(server)
      Process.exit(stale_sender, :kill)
    end
  end

  defp start_server(context) do
    config = Map.merge(context.config, context.settings)
    start_supervised!(%{id: :server, start: {Distribution.Server, :start_link, [config, []]}})
  end

  defp distribution(uuid, url) do
    firmware_meta = %{
      "uuid" => uuid,
      "version" => "1.0.0",
      "platform" => "test",
      "architecture" => "test",
      "product" => "test"
    }

    {:ok, dist} = Distribution.parse(%{"firmware_meta" => firmware_meta, "firmware_url" => url})
    dist
  end

  # true for what isn't a running download: fwup, or a process that has since exited
  defp fwup_or_exited?(pid) do
    case Process.info(pid, :dictionary) do
      {:dictionary, dictionary} ->
        match?({Fwup.Stream, :init, _}, dictionary[:"$initial_call"])

      nil ->
        true
    end
  end

  # download processes created by this test and still alive
  defp started_downloads(context), do: downloads() -- context.existing

  # every download process alive, chunk downloaders included
  defp downloads do
    modules = [Downloader, ParallelDownloader, ChunkDownloader, Fwup.Stream]

    Enum.filter(Process.list(), fn pid ->
      case Process.info(pid, :dictionary) do
        {:dictionary, dictionary} ->
          match?({module, :init, _} when is_atom(module), dictionary[:"$initial_call"]) and
            elem(dictionary[:"$initial_call"], 0) in modules

        nil ->
          false
      end
    end)
  end

  # Terminated through the supervisor, which would restart a download that was killed
  defp stop_downloads do
    for {_, pid, _, _} <- DynamicSupervisor.which_children(Downloader.Supervisor) do
      DynamicSupervisor.terminate_child(Downloader.Supervisor, pid)
    end
  end
end
