defmodule Peridiod.Distribution.Server do
  @moduledoc """
  GenServer responsible for brokering messages between:
    * an external controlling process
    * FWUP
    * HTTP

  Should be started in a supervision tree
  """
  use GenServer

  alias Peridiod.{Client, Cloud, Distribution, Cache, LogSanitizer}
  alias Peridiod.Distribution.UrlRefresh

  alias Peridiod.Binary.{
    Downloader,
    ParallelDownloader,
    Downloader.RetryConfig,
    Downloader.Supervisor,
    Installer.Fwup
  }

  alias Peridiod.Distribution.DownloadCache
  alias PeridiodPersistence.KV

  require Logger

  defmodule State do
    @moduledoc """
    Structure for the state of the `Distribution.Server`.
    Contains types that describe status and different states the
    `Distribution.Server` can be in
    """

    @type status ::
            :idle
            | {:fwup_error, String.t()}
            | :update_rescheduled
            | {:updating, integer()}

    @type t :: %__MODULE__{
            status: status(),
            update_reschedule_timer: nil | :timer.tref(),
            download: nil | GenServer.server(),
            download_ref: nil | reference(),
            fwup: nil | GenServer.server(),
            fwup_config: Fwup.Config.t(),
            distribution: nil | Distribution.t(),
            callback: pid(),
            distributions_cache_download: boolean(),
            download_file_path: nil | String.t(),
            config: Peridiod.Config.t(),
            async_streaming:
              nil
              | %{file_path: String.t(), offset: non_neg_integer(), file_size: non_neg_integer()},
            pending_download_plan: nil | any(),
            url_refresh: nil | UrlRefresh.t(),
            url_refresh_requester: (-> any()),
            awaiting_url: nil | reference(),
            expired_url: nil | URI.t(),
            url_wait_timer: nil | reference(),
            downloaded_bytes: non_neg_integer(),
            parallel_progress_bytes: non_neg_integer(),
            parallel_total_size: nil | pos_integer()
          }

    defstruct status: :idle,
              update_reschedule_timer: nil,
              fwup: nil,
              download: nil,
              download_ref: nil,
              fwup_config: nil,
              distribution: nil,
              callback: nil,
              distributions_cache_download: false,
              download_file_path: nil,
              next_chunk_to_stream: nil,
              ready_chunk_files: %{},
              total_chunks: nil,
              config: nil,
              async_streaming: nil,
              pending_download_plan: nil,
              url_refresh: nil,
              url_refresh_requester: &Cloud.Socket.refresh_update/0,
              awaiting_url: nil,
              expired_url: nil,
              url_wait_timer: nil,
              downloaded_bytes: 0,
              parallel_progress_bytes: 0,
              parallel_total_size: nil
  end

  @doc """
  Must be called when an update payload is dispatched from
  Peridio. the map must contain a `"firmware_url"` key.
  """
  @spec apply_update(GenServer.server(), Distribution.t()) :: State.status()
  def apply_update(pid_or_name \\ __MODULE__, %Distribution{} = distribution) do
    GenServer.call(pid_or_name, {:apply_update, distribution})
  end

  @doc """
  Returns the current status of the update server
  """
  @spec status(GenServer.server()) :: State.status()
  def status(pid_or_name \\ __MODULE__) do
    GenServer.call(pid_or_name, :status)
  end

  @doc """
  Returns the UUID of the currently downloading firmware, or nil.
  """
  @spec currently_downloading_uuid(GenServer.server()) :: uuid :: String.t() | nil
  def currently_downloading_uuid(pid_or_name \\ __MODULE__) do
    GenServer.call(pid_or_name, :currently_downloading_uuid)
  end

  @doc """
  Add a FWUP Public key
  """
  @spec add_fwup_public_key(GenServer.server(), String.t()) :: :ok
  def add_fwup_public_key(pid_or_name \\ __MODULE__, pubkey) do
    GenServer.call(pid_or_name, {:fwup_public_key, :add, pubkey})
  end

  @doc """
  Remove a FWUP public key
  """
  @spec remove_fwup_public_key(GenServer.server(), String.t()) :: :ok
  def remove_fwup_public_key(pid_or_name \\ __MODULE__, pubkey) do
    GenServer.call(pid_or_name, {:fwup_public_key, :remove, pubkey})
  end

  @doc false
  @spec child_spec(any) :: Supervisor.child_spec()
  def child_spec(args) do
    %{
      start: {__MODULE__, :start_link, [args, [name: __MODULE__]]},
      id: __MODULE__
    }
  end

  @doc false
  @spec start_link(any(), GenServer.options()) :: GenServer.on_start()
  def start_link(config, opts \\ []) do
    GenServer.start_link(__MODULE__, config, opts)
  end

  @impl GenServer
  def init(config) do
    fwup_devpath =
      config.fwup_devpath || KV.get("peridio_disk_devpath") ||
        KV.get("nerves_fw_devpath")

    fwup_config = %Fwup.Config{
      fwup_public_keys: config.fwup_public_keys,
      fwup_devpath: fwup_devpath,
      fwup_env: Fwup.Config.parse_fwup_env(config.fwup_env),
      fwup_extra_args: config.fwup_extra_args,
      handle_fwup_message: &Client.handle_fwup_message/1,
      update_available: &Client.update_available/1
    }

    fwup_config =
      fwup_config
      |> Fwup.Config.validate_base!()
      |> Fwup.Config.validate_callbacks!()

    Process.flag(:trap_exit, true)

    {:ok,
     %State{
       fwup_config: fwup_config,
       distributions_cache_download: config.distributions_cache_download,
       config: config
     }}
  end

  @impl GenServer
  def handle_call(
        {:apply_update, %Distribution{} = distribution},
        {from, _ref},
        %State{} = state
      ) do
    state = maybe_update_firmware(distribution, %{state | callback: from})
    {:reply, state.status, state}
  end

  def handle_call(:currently_downloading_uuid, _from, %State{distribution: nil} = state) do
    {:reply, nil, state}
  end

  def handle_call(:currently_downloading_uuid, _from, %State{} = state) do
    {:reply, state.distribution.firmware_meta.uuid, state}
  end

  def handle_call(:status, _from, %State{} = state) do
    {:reply, state.status, state}
  end

  def handle_call({:fwup_public_key, action, pubkey}, _from, %State{} = state) do
    pubkey = String.trim(pubkey)
    keys = state.fwup_config.fwup_public_keys

    updated =
      case action do
        :add -> [pubkey | keys]
        :remove -> for i <- keys, i != pubkey, do: i
      end

    state = put_in(state.fwup_config.fwup_public_keys, Enum.uniq(updated))
    {:reply, :ok, state}
  end

  @impl GenServer
  def handle_info({:update_reschedule, response}, state) do
    {:noreply, maybe_update_firmware(response, %State{state | update_reschedule_timer: nil})}
  end

  # Ignore stale fwup messages after update has been cancelled/reset
  def handle_info({:fwup, _message}, %State{fwup: nil} = state) do
    Logger.debug("[Distributions] Ignoring stale fwup message - update was cancelled")
    {:noreply, state}
  end

  # messages from FWUP
  def handle_info({:fwup, message}, state) do
    message = normalize_fwup_message(message)
    # before the client hears of a success, since it may reboot straight away
    state = if match?({:ok, 0, _}, message), do: finish_update(state), else: state
    _ = state.fwup_config.handle_fwup_message.(message)

    case message do
      {:ok, 0, _message} ->
        Logger.info("[Distributions] FWUP Finished")
        try_send(state.callback, {__MODULE__, :install, :complete})

        {:noreply, %State{state | status: :idle}}

      {:progress, percent} ->
        try_send(state.callback, {__MODULE__, :install, {:percent, percent}})
        {:noreply, %State{state | status: {:updating, percent}}}

      {:error, _, message} ->
        {:noreply, fail_update(state, message)}

      _ ->
        {:noreply, state}
    end
  end

  # Download events are tagged with the ref of the download they belong to. Only
  # :started, which comes from start_announced/3, says which process to stop: an event
  # from a replaced process can arrive after its replacement has started.
  def handle_info({:download_event, ref, sender, :started}, %State{download_ref: ref} = state) do
    {:noreply, %State{state | download: sender}}
  end

  def handle_info({:download_event, ref, _sender, event}, %State{download_ref: ref} = state) do
    handle_info({:download, event}, state)
  end

  # An event from a download that is no longer current. Only processes under
  # Downloader.Supervisor are reported as the sender.
  def handle_info({:download_event, _ref, sender, _event}, state) do
    _ = DynamicSupervisor.terminate_child(Downloader.Supervisor, sender)
    {:noreply, state}
  end

  # messages from Download
  def handle_info({:download, :complete}, state) do
    if state.distributions_cache_download do
      handle_cached_download_complete(state)
    else
      handle_streamed_download_complete(state)
    end
  end

  def handle_info({:download, {:fatal_http_error, status, uri, detail}}, state) do
    case refresh_decision(state, status, detail) do
      {:retry, wait, url_refresh} ->
        Logger.warning(
          "[Distributions] Firmware URL expired (HTTP #{status}#{error_code_suffix(detail)}), " <>
            "asking for a new one (attempt #{url_refresh.attempts}/#{url_refresh.max_attempts})"
        )

        {:noreply, request_new_url(%State{state | expired_url: uri}, url_refresh, wait)}

      {:abort, reason} ->
        Logger.error(
          "[Distributions] Fatal HTTP error #{status}#{error_code_suffix(detail)} downloading firmware " <>
            "(#{inspect(reason)}). URL: #{LogSanitizer.sanitize_uri(uri)} - Update aborted, ready for new update."
        )

        {:noreply, reset_update_state(state)}
    end
  end

  # No new URL arrived in time, ask again or give up
  def handle_info({:url_wait_timeout, wait_ref}, %State{awaiting_url: wait_ref} = state) do
    case UrlRefresh.next_after_timeout(state.url_refresh) do
      {:retry, wait, url_refresh} ->
        Logger.warning(
          "[Distributions] No new firmware URL yet, asking again " <>
            "(attempt #{url_refresh.attempts}/#{url_refresh.max_attempts})"
        )

        {:noreply, request_new_url(state, url_refresh, wait)}

      {:abort, reason} ->
        Logger.error(
          "[Distributions] Could not get a new firmware URL (#{inspect(reason)}) - Update aborted, ready for new update."
        )

        {:noreply, reset_update_state(state)}
    end
  end

  # A timeout for an attempt that already got its answer, or an update that ended
  def handle_info({:url_wait_timeout, _wait_ref}, state), do: {:noreply, state}

  def handle_info({:download, {:error, reason}}, state) do
    Logger.warning(
      "[Distributions] Transient HTTP download error (will retry): #{inspect(reason)}"
    )

    {:noreply, state}
  end

  # Handle parallel download progress. The total includes what was already on disk, so
  # only a total above the highest seen is new data and restores the refresh budget.
  def handle_info({:download, {:progress, %{downloaded: downloaded}}}, state)
      when is_integer(downloaded) and downloaded > state.parallel_progress_bytes do
    {:noreply, %State{url_refresh_succeeded(state) | parallel_progress_bytes: downloaded}}
  end

  def handle_info({:download, {:progress, _progress_info}}, state) do
    {:noreply, state}
  end

  # Handle parallel chunk completion: stream in-order to fwup
  # A restarted parallel download announces the chunks it already had again. They
  # were streamed to fwup the first time.
  def handle_info(
        {:download, {:chunk_complete, chunk_number, _rel_path}},
        %State{next_chunk_to_stream: next} = state
      )
      when is_integer(next) and chunk_number < next do
    {:noreply, state}
  end

  def handle_info({:download, {:chunk_complete, chunk_number, rel_path}}, %State{} = state) do
    Logger.info("[Distributions] Chunk ##{chunk_number} completed: #{Path.basename(rel_path)}")

    state =
      if is_map(state.ready_chunk_files) do
        %{state | ready_chunk_files: Map.put(state.ready_chunk_files, chunk_number, rel_path)}
      else
        %{state | ready_chunk_files: %{chunk_number => rel_path}}
      end

    Logger.debug(
      "[Distributions] Ready chunks: #{inspect(Map.keys(state.ready_chunk_files))}, next to stream: #{state.next_chunk_to_stream}"
    )

    {:noreply, stream_ready_chunks_in_order(state)}
  end

  # Data from the download is sent to fwup
  def handle_info({:download, {:stream, data}}, state) do
    updated_state =
      if state.distributions_cache_download do
        # Write to cache .part and stream to FWUP
        rel_path = state.download_file_path

        case Cache.write_stream_update(state.config.cache_pid, rel_path, data) do
          :ok ->
            stream_to_fwup(state, data)

          {:error, reason} ->
            Logger.error("[Distributions] Failed to cache download data: #{inspect(reason)}")
            {:ok, state}
        end
      else
        # Stream download data directly to fwup
        stream_to_fwup(state, data)
      end

    case updated_state do
      {:ok, state} -> {:noreply, count_downloaded(state, data)}
      # fwup missed the chunk, so it wasn't sent and must not move the resume offset
      {:fwup_failed, state} -> {:noreply, state}
    end
  end

  # fwup normally reports how it ended before it exits. Reaching here with it still
  # current means it went away without a word.
  def handle_info({:EXIT, pid, reason}, %State{fwup: pid} = state) do
    message = "fwup exited: #{inspect(reason)}"
    Logger.error("[Distributions] #{message}")
    {:noreply, fail_update(state, message)}
  end

  def handle_info({:EXIT, _pid, _reason}, state), do: {:noreply, state}

  def handle_info({:async_stream_small_chunk_file, _file_path}, %State{fwup: nil} = state) do
    Logger.debug("[Distributions] Ignoring chunk for an update that has ended")
    {:noreply, state}
  end

  def handle_info({:async_stream_small_chunk_file, file_path}, %State{} = state) do
    case File.read(file_path) do
      {:ok, data} ->
        case send_to_fwup(state.fwup, data, fwup_chunk_timeout_ms()) do
          :ok ->
            Logger.debug(
              "[Distributions] Small chunk streamed successfully: #{Path.basename(file_path)}"
            )

            {:noreply, continue_after_cached_file(state)}

          # its exit is on the way
          :gone ->
            {:noreply, state}

          {:error, message} ->
            Logger.error("[Distributions] Failed to send small chunk to FWUP: #{message}")
            {:noreply, fail_update(state, message)}
        end

      {:error, reason} ->
        Logger.error("[Distributions] Failed to read small chunk file: #{inspect(reason)}")
        {:noreply, fail_update(state, "Small chunk read failed: #{inspect(reason)}")}
    end
  end

  def handle_info({:async_stream_file, file_path, offset}, %State{} = state) do
    case state.async_streaming do
      %{file_path: ^file_path, file_size: file_size} when offset >= file_size ->
        # Streaming complete for this large chunk
        Logger.info(
          "[Distributions] Async streaming complete for large chunk: #{Path.basename(file_path)}"
        )

        {:noreply, continue_after_cached_file(%{state | async_streaming: nil})}

      %{file_path: ^file_path} ->
        # Continue streaming this file
        handle_async_stream_chunk(file_path, offset, state)

      _ ->
        # Different file or invalid state - this should not happen with proper ordering
        Logger.warning(
          "[Distributions] Async stream chunk for unexpected file: #{file_path}, expected: #{inspect(state.async_streaming)}"
        )

        {:noreply, state}
    end
  end

  def handle_info({:async_stream_file, _file_path, _offset}, %State{async_streaming: nil} = state) do
    # Streaming was cancelled or completed, ignore
    Logger.debug("[Distributions] Ignoring async stream chunk for cancelled streaming")
    {:noreply, state}
  end

  @spec maybe_update_firmware(Distribution.t(), State.t()) :: State.t()
  # The cloud sends the pending update again when the device rejoins its channel. If
  # it is the firmware we are already downloading, its URL is freshly signed.
  defp maybe_update_firmware(
         %Distribution{firmware_meta: %{uuid: uuid}} = distribution,
         %State{
           status: {:updating, _percent},
           distribution: %Distribution{firmware_meta: %{uuid: uuid}}
         } = state
       ) do
    adopt_firmware_url(distribution, state)
  end

  defp maybe_update_firmware(
         %Distribution{} = _distribution,
         %State{status: {:updating, _percent}} = state
       ) do
    # Received an update message from Peridio, but we're already in progress.
    # It could be because the deployment/device was edited making a duplicate
    # update message or a new deployment was created. Either way, lets not
    # interrupt FWUP and let the task finish. After update and reboot, the
    # device will check-in and get an update message if it was actually new and
    # required
    Logger.info("[Distributions] Received update message but already updating, ignoring")
    state
  end

  defp maybe_update_firmware(%Distribution{} = distribution, %State{} = state) do
    # Cancel an existing timer if it exists.
    # This prevents rescheduled updates`
    # from compounding.
    state = maybe_cancel_timer(state)

    # possibly offload update decision to an external module.
    # This will allow application developers
    # to control exactly when an update is applied.
    # note: update_available is a behaviour function
    case state.fwup_config.update_available.(distribution) do
      :apply ->
        do_apply_firmware(distribution, state)

      :ignore ->
        state

      {:reschedule, ms} ->
        timer = Process.send_after(self(), {:update_reschedule, distribution}, ms)
        Logger.info("[Distributions] rescheduling firmware update in #{ms} milliseconds")
        %{state | status: :update_rescheduled, update_reschedule_timer: timer}
    end
  end

  defp maybe_update_firmware(_, state), do: state

  defp maybe_cancel_timer(%{update_reschedule_timer: nil} = state), do: state

  defp maybe_cancel_timer(%{update_reschedule_timer: timer} = state) do
    _ = Process.cancel_timer(timer)

    %{state | update_reschedule_timer: nil}
  end

  @spec do_apply_firmware(Distribution.t(), State.t()) :: State.t()
  defp do_apply_firmware(
         %Distribution{} = distribution,
         %{distributions_cache_download: true} = state
       ) do
    state = cancel_url_wait(state)
    download_ref = make_ref()
    handler_fun = download_handler_fun(download_ref)
    firmware_uuid = distribution.firmware_meta.uuid
    firmware_url = distribution.firmware_url

    state = %{
      state
      | status: {:updating, 0},
        download_ref: download_ref,
        distribution: distribution,
        url_refresh: UrlRefresh.new(state.config),
        downloaded_bytes: 0,
        parallel_progress_bytes: 0
    }

    Logger.info(
      "[Distributions] Downloading firmware to disk cache (with live FWUP stream): #{LogSanitizer.sanitize_uri(firmware_url)}"
    )

    :ok = cleanup_download_cache(state.config.cache_pid, firmware_uuid)
    {plan, file_path} = plan_cached_download(distribution, state)

    case plan do
      :complete ->
        # File already fully cached; apply directly via fwup using the existing file
        final_abs_path = Cache.abs_path(state.config.cache_pid, file_path)

        Logger.info("[Distributions] Cached file present, applying via FWUP: #{final_abs_path}")

        case Fwup.apply(
               state.fwup_config.fwup_devpath,
               state.fwup_config.fwup_task,
               final_abs_path,
               state.fwup_config.fwup_extra_args
             ) do
          {:ok, fwup_pid} ->
            %State{state | fwup: fwup_pid, download_file_path: file_path}

          {:error, reason} ->
            Logger.error(
              "[Distributions] Failed to start fwup for cached file: #{inspect(reason)}"
            )

            fail_update(state, "Failed to apply cached firmware: #{inspect(reason)}")
        end

      _ ->
        # Start FWUP streaming session up front to provide progress throughout download
        {:ok, fwup} =
          Fwup.stream(self(), Fwup.Config.to_cmd_args(state.fwup_config),
            fwup_env: state.fwup_config.fwup_env
          )

        # Initialize state for parallel downloads if needed
        {next_chunk, total_chunks} =
          case plan do
            {:parallel, total_size, _final_rel_path} ->
              # Calculate number of chunks for parallel downloads
              chunk_size = state.config.distributions_download_parallel_chunk_bytes

              num_chunks =
                div(total_size, chunk_size) + if rem(total_size, chunk_size) > 0, do: 1, else: 0

              Logger.info(
                "[Distributions] Initialized parallel streaming: expecting #{num_chunks} chunks, starting from chunk #0"
              )

              {0, num_chunks}

            _ ->
              {nil, nil}
          end

        # a restarted parallel download needs the size again
        parallel_total_size =
          case plan do
            {:parallel, total_size, _final_rel_path} -> total_size
            _ -> nil
          end

        state_with_fwup =
          %State{
            state
            | fwup: fwup,
              download_file_path: file_path,
              next_chunk_to_stream: next_chunk,
              ready_chunk_files: %{},
              total_chunks: total_chunks,
              parallel_total_size: parallel_total_size
          }

        # Check if we need pre-streaming and handle accordingly
        case plan do
          {:non_parallel_resume, _existing_size} ->
            # Start async pre-streaming and store the download plan to execute after completion
            case pre_stream_existing_if_needed(plan, state_with_fwup) do
              # the update failed before it could be streamed
              %State{fwup: nil} = failed ->
                failed

              state_with_prestream ->
                %State{
                  state_with_prestream
                  | pending_download_plan: {plan, distribution, handler_fun}
                }
            end

          _ ->
            # No pre-streaming needed, start download immediately
            download =
              execute_cached_download_plan(plan, distribution, state_with_fwup, handler_fun)

            %State{state_with_fwup | download: download}
        end
    end
  end

  @spec do_apply_firmware(Distribution.t(), State.t()) :: State.t()
  defp do_apply_firmware(%Distribution{} = distribution, state) do
    state = cancel_url_wait(state)
    download_ref = make_ref()
    handler_fun = download_handler_fun(download_ref)
    firmware_uuid = distribution.firmware_meta.uuid
    firmware_url = distribution.firmware_url

    Logger.info(
      "[Distributions] Downloading and streaming firmware to fwup: #{LogSanitizer.sanitize_uri(firmware_url)}"
    )

    {:ok, download} = start_downloader(firmware_uuid, firmware_url, handler_fun, download_ref)

    {:ok, fwup} =
      Fwup.stream(self(), Fwup.Config.to_cmd_args(state.fwup_config),
        fwup_env: state.fwup_config.fwup_env
      )

    Logger.info(
      "[Distributions] Downloading firmware: #{LogSanitizer.sanitize_uri(firmware_url)}"
    )

    %State{
      state
      | status: {:updating, 0},
        download: download,
        download_ref: download_ref,
        fwup: fwup,
        distribution: distribution,
        url_refresh: UrlRefresh.new(state.config),
        downloaded_bytes: 0,
        parallel_progress_bytes: 0
    }
  end

  defp rename_completed_download(state, firmware_uuid) do
    # Only rename if the current relative path ends with .part
    current_rel = state.download_file_path

    if is_binary(current_rel) and String.ends_with?(current_rel, ".part") do
      final_rel = DownloadCache.cache_file(%{uuid: firmware_uuid})
      current_abs = Cache.abs_path(state.config.cache_pid, current_rel)
      final_abs = Cache.abs_path(state.config.cache_pid, final_rel)

      case File.rename(current_abs, final_abs) do
        :ok ->
          Logger.info(
            "[Distributions] Renamed completed download from #{current_abs} to #{final_abs}"
          )

          final_rel

        {:error, reason} ->
          Logger.error("[Distributions] Failed to rename completed download: #{inspect(reason)}")
          # Return the original path if rename fails
          current_rel
      end
    else
      # File doesn't end with .part, return as-is
      current_rel
    end
  end

  defp get_file_info(file_path) when is_binary(file_path) do
    try do
      case File.stat(file_path) do
        {:ok, %File.Stat{size: size}} ->
          # Calculate SHA256 hash of the file
          hash =
            case File.read(file_path) do
              {:ok, content} ->
                :crypto.hash(:sha256, content) |> Base.encode16(case: :lower)

              _ ->
                "error reading file"
            end

          %{size: size, hash: hash}

        {:error, _reason} ->
          %{size: "file not found", hash: "file not found"}
      end
    rescue
      _ -> %{size: "error", hash: "error"}
    end
  end

  defp get_file_info(_), do: %{size: "invalid path", hash: "invalid path"}

  # fwup can exit on its own, for example when it refuses the firmware, and a chunk can
  # be on its way to it. `:gone` leaves the outcome to fwup's own report, which is next
  # in the mailbox. A timeout means fwup is alive and missed the chunk: carrying on would
  # feed it a stream with a hole.
  defp send_to_fwup(fwup, data, timeout) do
    :ok = Fwup.Stream.send_chunk(fwup, data, timeout)
  catch
    :exit, {:timeout, _call} = reason ->
      {:error, "fwup did not take a chunk of firmware: #{inspect(reason)}"}

    :exit, _reason ->
      :gone
  end

  defp stream_to_fwup(%State{fwup: nil} = state, _data), do: {:ok, state}

  defp stream_to_fwup(%State{fwup: fwup} = state, data) do
    case send_to_fwup(fwup, data, fwup_chunk_timeout_ms()) do
      {:error, message} ->
        Logger.error("[Distributions] #{message}")
        {:fwup_failed, fail_update(state, message)}

      _ok_or_gone ->
        {:ok, state}
    end
  end

  # how long fwup gets to take a chunk
  defp fwup_chunk_timeout_ms, do: Application.get_env(:peridiod, :fwup_chunk_timeout_ms, 60_000)

  defp error_code_suffix(%{code: code}) when is_binary(code), do: " (#{code})"
  defp error_code_suffix(_detail), do: ""

  defp start_downloader(firmware_uuid, firmware_url, updater_fun, download_ref) do
    firmware_uuid
    |> Downloader.child_spec(URI.parse(firmware_url), updater_fun, %RetryConfig{})
    |> start_download_child(download_ref)
  end

  defp start_downloader_with_resume(
         firmware_uuid,
         firmware_url,
         updater_fun,
         existing_size,
         download_ref
       ) do
    child_spec = %{
      id: Module.concat(Downloader, firmware_uuid),
      start:
        {Downloader, :start_link_with_resume,
         [firmware_uuid, URI.parse(firmware_url), updater_fun, %RetryConfig{}, existing_size]},
      shutdown: 5000,
      type: :worker,
      restart: :transient
    }

    start_download_child(child_spec, download_ref)
  end

  defp start_parallel_downloader(
         firmware_uuid,
         distribution_url,
         handler_fun,
         total_size,
         config,
         download_ref
       ) do
    parallel_downloader_spec =
      ParallelDownloader.child_spec(
        firmware_uuid,
        distribution_url,
        total_size,
        config.distributions_download_parallel_chunk_bytes,
        config.distributions_download_parallel_count,
        DownloadCache.cache_file(%{uuid: firmware_uuid}),
        config.cache_pid,
        handler_fun,
        %RetryConfig{}
      )

    start_download_child(parallel_downloader_spec, download_ref)
  end

  # Wraps the start so that every process the supervisor starts for this download,
  # restarts included, is reported to the server
  defp start_download_child(%{start: start} = child_spec, download_ref) do
    child_spec = %{
      child_spec
      | start: {__MODULE__, :start_announced, [start, self(), download_ref]}
    }

    DynamicSupervisor.start_child(Downloader.Supervisor, child_spec)
  end

  @doc false
  def start_announced({module, function, args}, server, download_ref) do
    with {:ok, pid} <- apply(module, function, args) do
      send(server, {:download_event, download_ref, pid, :started})
      {:ok, pid}
    end
  end

  defp plan_cached_download(%Distribution{} = distribution, %State{} = state) do
    firmware_uuid = distribution.firmware_meta.uuid
    final_rel_path = DownloadCache.cache_file(%{uuid: firmware_uuid})
    part_rel_path = DownloadCache.part_file(firmware_uuid)

    case File.stat(Cache.abs_path(state.config.cache_pid, final_rel_path)) do
      {:ok, %File.Stat{size: size}} when size > 0 ->
        Logger.info(
          "[Distributions] Found completed cached download: #{Cache.abs_path(state.config.cache_pid, final_rel_path)} (#{size} bytes)"
        )

        {:complete, final_rel_path}

      _ ->
        if should_use_parallel_download?(state) do
          case get_content_length(distribution.firmware_url) do
            total_file_size when is_integer(total_file_size) and total_file_size > 0 ->
              Logger.info(
                "[Distributions] Starting parallel download: #{total_file_size} bytes in #{state.config.distributions_download_parallel_chunk_bytes} byte chunks"
              )

              {{:parallel, total_file_size, final_rel_path}, final_rel_path}

            _ ->
              Logger.warning(
                "[Distributions] Cannot use parallel download without file size, falling back to single download"
              )

              plan_non_parallel_download(state, part_rel_path)
          end
        else
          plan_non_parallel_download(state, part_rel_path)
        end
    end
  end

  defp plan_non_parallel_download(%State{} = state, part_rel_path) do
    case File.stat(Cache.abs_path(state.config.cache_pid, part_rel_path)) do
      {:ok, %File.Stat{size: size}} when size > 0 ->
        Logger.info(
          "[Distributions] Found incomplete cached file: #{Cache.abs_path(state.config.cache_pid, part_rel_path)} (#{size} bytes), resuming download"
        )

        {{:non_parallel_resume, size}, part_rel_path}

      {:ok, %File.Stat{size: 0}} ->
        Logger.info("[Distributions] Found empty cached file, removing and starting fresh")

        File.rm(Cache.abs_path(state.config.cache_pid, part_rel_path))
        {:non_parallel_fresh, part_rel_path}

      {:error, :enoent} ->
        Logger.info("[Distributions] No existing cached file found, starting new download")

        {:non_parallel_fresh, part_rel_path}

      {:error, reason} ->
        Logger.warning(
          "[Distributions] Error checking cached file: #{inspect(reason)}, starting new download"
        )

        {:non_parallel_fresh, part_rel_path}
    end
  end

  defp should_use_parallel_download?(%State{} = state) do
    state.config.distributions_download_parallel_count > 1
  end

  # Executes a previously chosen plan. Returns the download pid or nil.
  defp execute_cached_download_plan(plan, distribution, state, handler_fun) do
    firmware_uuid = distribution.firmware_meta.uuid
    firmware_url = distribution.firmware_url

    case plan do
      :complete ->
        Logger.info("[Distributions] Download already complete")
        send(self(), {:download, :complete})
        nil

      {:non_parallel_resume, existing_size} ->
        Logger.info(
          "[Distributions] Found existing cached file (#{existing_size} bytes), attempting to resume non-parallel download"
        )

        {:ok, download} =
          start_downloader_with_resume(
            firmware_uuid,
            firmware_url,
            handler_fun,
            existing_size,
            state.download_ref
          )

        download

      :non_parallel_fresh ->
        Logger.info("[Distributions] Starting new non-parallel download")

        {:ok, download} =
          start_downloader(firmware_uuid, firmware_url, handler_fun, state.download_ref)

        download

      {:parallel, total_size, _final_rel_path} ->
        Logger.info(
          "[Distributions] Starting parallel file download: #{LogSanitizer.sanitize_uri(firmware_url)} (#{total_size} bytes) with #{state.config.distributions_download_parallel_count} parallel connections, #{state.config.distributions_download_parallel_chunk_bytes} bytes per chunk"
        )

        {:ok, download} =
          start_parallel_downloader(
            firmware_uuid,
            firmware_url,
            handler_fun,
            total_size,
            state.config,
            state.download_ref
          )

        download
    end
  end

  defp download_handler_fun(download_ref) do
    pid = self()
    # self() is evaluated by the download process that calls the function
    &send(pid, {:download_event, download_ref, self(), &1})
  end

  defp get_content_length(url) do
    case Req.head(url) do
      {:ok, response} ->
        case Req.Response.get_header(response, "content-length") do
          [value | _] ->
            case Integer.parse(value) do
              {size, _} -> size
              :error -> nil
            end

          _ ->
            nil
        end

      {:error, _error} ->
        nil
    end
  end

  defp cleanup_download_cache(cache_pid, current_uuid) when is_binary(current_uuid) do
    downloads_rel = DownloadCache.cache_path()
    downloads_abs = Cache.abs_path(cache_pid, downloads_rel)

    Logger.info(
      "[Distributions] Cache cleanup: inspecting '#{downloads_abs}', keeping current UUID #{current_uuid}"
    )

    case Cache.ls(cache_pid, downloads_rel) do
      {:ok, entries} ->
        others = Enum.filter(entries, fn entry -> entry != current_uuid end)

        if others == [] do
          Logger.info("[Distributions] Cache cleanup: no other entries to delete")
          :ok
        else
          Logger.info(
            "[Distributions] Cache cleanup: found #{length(others)} old entr" <>
              if(length(others) == 1, do: "y", else: "ies") <>
              ": #{Enum.join(others, ", ")}"
          )

          Enum.each(others, fn entry ->
            target_rel = Path.join(downloads_rel, entry)
            target_abs = Cache.abs_path(cache_pid, target_rel)
            Logger.info("[Distributions] Cache cleanup: deleting '#{target_abs}'")

            case Cache.rm_rf(cache_pid, target_rel) do
              {:ok, _removed} ->
                Logger.info("[Distributions] Cache cleanup: deleted '#{target_abs}'")

              {:error, failed, _acc} ->
                Logger.warning(
                  "[Distributions] Cache cleanup: failed deleting '#{target_abs}': #{inspect(failed)}"
                )

              other ->
                Logger.warning(
                  "[Distributions] Cache cleanup: unexpected response deleting '#{target_abs}': #{inspect(other)}"
                )
            end
          end)

          :ok
        end

      {:error, :enoent} ->
        Logger.info(
          "[Distributions] Cache cleanup: downloads directory does not exist at '#{downloads_abs}'"
        )

        :ok

      {:error, reason} ->
        Logger.warning(
          "[Distributions] Cache cleanup: unable to list '#{downloads_abs}': #{inspect(reason)}"
        )

        :ok
    end
  end

  defp try_send(nil, _msg), do: :ok

  defp try_send(pid, msg) do
    if Process.alive?(pid) do
      send(pid, msg)
    end
  end

  # fwup only finishes with a zero code when it succeeded
  defp normalize_fwup_message({:ok, code, message}) when code != 0,
    do: {:error, code, "fwup finished with code #{code}: #{message}"}

  defp normalize_fwup_message(message), do: message

  # For an update fwup has finished. A download may still be running or waiting to
  # start.
  defp finish_update(%State{download_file_path: path} = state) do
    # fwup is left to exit on its own
    state = clear_update(%State{state | fwup: nil})
    :ok = remove_partial_files(state, path)
    state
  end

  # For an update fwup has decided on, one way or the other. A later offer would
  # resume from a partial file left behind, the single .part file or the chunk files
  # of a parallel download, and a bad one would fail every offer.
  defp remove_partial_files(%State{config: %{cache_pid: cache_pid}}, path)
       when is_binary(path) do
    abs_path = Cache.abs_path(cache_pid, path)

    if String.ends_with?(abs_path, ".part") do
      _ = File.rm(abs_path)
    end

    directory = Path.dirname(abs_path)
    chunk_prefix = Path.basename(abs_path) <> ".part"

    with {:ok, names} <- File.ls(directory) do
      for name <- names, chunk_file?(name, chunk_prefix) do
        _ = File.rm(Path.join(directory, name))
      end
    end

    :ok
  end

  defp remove_partial_files(_state, _path), do: :ok

  # named as ParallelDownloader names them: the prefix and then the chunk number
  defp chunk_file?(name, prefix) do
    String.starts_with?(name, prefix) and
      name |> String.replace_prefix(prefix, "") |> String.match?(~r/^\d+$/)
  end

  defp stop_download(%State{download: nil} = state), do: state

  defp stop_download(%State{download: download} = state) do
    # :not_found when it has already finished
    _ = DynamicSupervisor.terminate_child(Downloader.Supervisor, download)
    %State{state | download: nil}
  end

  # Killed, not stopped: fwup may already be exiting with an error of its own, which
  # `GenServer.stop/3` would raise here, and it may be too busy to answer.
  defp stop_fwup(%State{fwup: nil} = state), do: state

  defp stop_fwup(%State{fwup: fwup} = state) do
    monitor = Process.monitor(fwup)
    Process.unlink(fwup)
    Process.exit(fwup, :kill)

    receive do
      {:DOWN, ^monitor, :process, ^fwup, _reason} -> %State{state | fwup: nil}
    end
  end

  # Messages the ended update left behind, which the next one must not act on
  defp flush_update_messages() do
    receive do
      {:fwup, _message} -> flush_update_messages()
      {:download, _event} -> flush_update_messages()
      {:async_stream_file, _file_path, _offset} -> flush_update_messages()
      {:async_stream_small_chunk_file, _file_path} -> flush_update_messages()
    after
      0 -> :ok
    end
  end

  # Ends the update in progress. Nothing of it keeps running and the firmware is no
  # longer reported as downloading.
  defp clear_update(%State{} = state) do
    state =
      state
      |> stop_download()
      |> stop_fwup()
      |> maybe_cancel_timer()
      |> cancel_url_wait()

    :ok = flush_update_messages()

    %State{
      state
      | download_ref: nil,
        distribution: nil,
        download_file_path: nil,
        async_streaming: nil,
        pending_download_plan: nil,
        next_chunk_to_stream: nil,
        ready_chunk_files: %{},
        total_chunks: nil,
        url_refresh: nil,
        downloaded_bytes: 0,
        parallel_progress_bytes: 0,
        parallel_total_size: nil
    }
  end

  # fwup can't take, or wouldn't take, this firmware
  defp fail_update(%State{download_file_path: path} = state, message) do
    state = clear_update(state)
    :ok = remove_partial_files(state, path)
    try_send(state.callback, {__MODULE__, :install, {:error, message}})
    %State{state | status: {:fwup_error, message}}
  end

  defp reset_update_state(%State{} = state) do
    state = clear_update(state)

    # Notify callback of the failure
    try_send(state.callback, {__MODULE__, :install, {:error, :http_download_failed}})

    %State{state | status: :idle}
  end

  defp refresh_decision(%State{url_refresh: %UrlRefresh{} = url_refresh}, status, detail),
    do: UrlRefresh.next(url_refresh, status, detail)

  # no update in progress to refresh
  defp refresh_decision(%State{}, status, detail),
    do: UrlRefresh.next(%UrlRefresh{max_attempts: 0}, status, detail)

  # Ask the cloud for a new URL, and give up waiting for the answer after `wait` ms.
  # The answer arrives as an update for the same firmware, see `adopt_firmware_url/2`.
  defp request_new_url(%State{} = state, %UrlRefresh{} = url_refresh, wait) do
    if state.url_wait_timer, do: Process.cancel_timer(state.url_wait_timer)
    _ = state.url_refresh_requester.()
    # The attempt number can't tell waits apart: it goes back to 0 whenever data flows, and
    # a timeout already in the mailbox can't be cancelled. A ref per wait can.
    wait_ref = make_ref()
    timer = Process.send_after(self(), {:url_wait_timeout, wait_ref}, wait)

    %State{
      state
      | url_refresh: url_refresh,
        awaiting_url: wait_ref,
        url_wait_timer: timer
    }
  end

  defp cancel_url_wait(%State{url_wait_timer: timer} = state) do
    if timer, do: Process.cancel_timer(timer)
    %State{state | awaiting_url: nil, url_wait_timer: nil, expired_url: nil}
  end

  # Use the URL from an update for the firmware being downloaded. If the download
  # stopped for want of one, carry on with it.
  defp adopt_firmware_url(
         %Distribution{firmware_url: url},
         %State{distribution: current, awaiting_url: nil} = state
       ) do
    Logger.info("[Distributions] Received a fresh URL for the firmware being downloaded")
    %State{state | distribution: %{current | firmware_url: url}}
  end

  # the same URL that just failed isn't the answer
  defp adopt_firmware_url(%Distribution{firmware_url: url}, %State{expired_url: url} = state),
    do: state

  defp adopt_firmware_url(%Distribution{firmware_url: url}, %State{distribution: current} = state) do
    Logger.info("[Distributions] Received a new firmware URL, resuming download")
    state = cancel_url_wait(%State{state | distribution: %{current | firmware_url: url}})

    case resume_download(state) do
      {:ok, state} ->
        state

      {:error, reason} ->
        Logger.error(
          "[Distributions] Could not resume firmware download: #{inspect(reason)} - Update aborted, ready for new update."
        )

        reset_update_state(state)
    end
  end

  # data flowing again means the URL works
  defp url_refresh_succeeded(%State{url_refresh: %UrlRefresh{} = url_refresh} = state),
    do: %State{state | url_refresh: UrlRefresh.reset(url_refresh)}

  defp url_refresh_succeeded(%State{} = state), do: state

  defp count_downloaded(%State{} = state, data) do
    state = url_refresh_succeeded(state)
    %State{state | downloaded_bytes: state.downloaded_bytes + byte_size(data)}
  end

  # Starts the download again with the new URL, from the bytes already received.
  # Parallel downloads pick up the chunk files already on disk by themselves.
  defp resume_download(%State{distribution: distribution} = state) do
    firmware_uuid = distribution.firmware_meta.uuid
    firmware_url = distribution.firmware_url
    download_ref = make_ref()
    handler_fun = download_handler_fun(download_ref)

    result =
      if state.parallel_total_size do
        start_parallel_downloader(
          firmware_uuid,
          firmware_url,
          handler_fun,
          state.parallel_total_size,
          state.config,
          download_ref
        )
      else
        case resume_offset(state) do
          offset when offset > 0 ->
            start_downloader_with_resume(
              firmware_uuid,
              firmware_url,
              handler_fun,
              offset,
              download_ref
            )

          _ ->
            start_downloader(firmware_uuid, firmware_url, handler_fun, download_ref)
        end
      end

    with {:ok, download} <- result do
      {:ok, %State{state | download: download, download_ref: download_ref}}
    end
  end

  # With a disk cache the .part file is what has been kept, otherwise it is what was
  # streamed to fwup.
  defp resume_offset(%State{distributions_cache_download: true} = state) do
    abs_path = Cache.abs_path(state.config.cache_pid, state.download_file_path)

    case File.stat(abs_path) do
      {:ok, %File.Stat{size: size}} -> size
      _ -> 0
    end
  end

  # A download that is only streamed to fwup always starts at zero (start_downloader), so
  # the bytes counted are the offset. Only the cached download starts at a nonzero offset,
  # and it takes its offset from the .part file above.
  defp resume_offset(%State{downloaded_bytes: downloaded_bytes}), do: downloaded_bytes

  defp handle_cached_download_complete(%State{} = state) do
    firmware_uuid = state.distribution && state.distribution.firmware_meta.uuid

    # For parallel downloads, we don't rename files since we're streaming chunks directly
    final_state =
      if state.next_chunk_to_stream != nil do
        # This was a parallel download - log completion but don't try to process a final file
        Logger.info(
          "[Distributions] Parallel download complete - all chunks have been downloaded and are being streamed to FWUP"
        )

        state
      else
        # This was a regular download - handle normally
        final_rel_path =
          if state.download_file_path do
            rename_completed_download(state, firmware_uuid)
          else
            state.download_file_path
          end

        if final_rel_path do
          final_abs_path = Cache.abs_path(state.config.cache_pid, final_rel_path)
          %{size: file_size, hash: file_hash} = get_file_info(final_abs_path)

          Logger.info(
            "[Distributions] Firmware cached complete path=#{final_abs_path} size=#{file_size} sha256=#{file_hash}"
          )

          %State{state | download_file_path: final_rel_path}
        else
          state
        end
      end

    {:noreply, %State{final_state | download: nil}}
  end

  defp handle_streamed_download_complete(%State{} = state) do
    Logger.info("[Distributions] Firmware download complete (streamed to fwup)")
    {:noreply, %State{state | download: nil, download_file_path: state.download_file_path}}
  end

  defp pre_stream_existing_if_needed(plan, %State{} = state) do
    case plan do
      {:non_parallel_resume, _existing_size} ->
        # Stream existing .part file to FWUP before resuming network
        rel = state.download_file_path

        if is_binary(rel) do
          abs = Cache.abs_path(state.config.cache_pid, rel)
          Logger.info("[Distributions] Pre-streaming existing cached bytes to FWUP from #{abs}")
          # Use async streaming for pre-streaming too, to prevent blocking
          initiate_async_chunk_stream(abs, state)
        else
          state
        end

      {:parallel, total_size, _final_rel_path} ->
        # Initialize ordering state; existing completed chunks will be notified by downloader init
        num_chunks =
          div(total_size, state.config.distributions_download_parallel_chunk_bytes) +
            if(rem(total_size, state.config.distributions_download_parallel_chunk_bytes) > 0,
              do: 1,
              else: 0
            )

        %State{state | next_chunk_to_stream: 0, total_chunks: num_chunks, ready_chunk_files: %{}}

      _ ->
        state
    end
  end

  # A cached file has been streamed to fwup. Start the download that was waiting for
  # it, or stream the next chunk.
  defp continue_after_cached_file(%State{pending_download_plan: nil} = state),
    do: stream_ready_chunks_in_order(state)

  defp continue_after_cached_file(%State{pending_download_plan: pending} = state) do
    {plan, distribution, handler_fun} = pending
    download = execute_cached_download_plan(plan, distribution, state, handler_fun)
    %State{state | download: download, pending_download_plan: nil}
  end

  defp stream_ready_chunks_in_order(%State{next_chunk_to_stream: nil} = state), do: state

  defp stream_ready_chunks_in_order(%State{async_streaming: %{}} = state) do
    # Already streaming a chunk, wait for it to complete
    state
  end

  defp stream_ready_chunks_in_order(%State{} = state) do
    next = state.next_chunk_to_stream

    case Map.get(state.ready_chunk_files, next) do
      nil ->
        # Next chunk in sequence is not ready yet
        state

      rel_path ->
        # Next chunk is ready, stream it
        abs = Cache.abs_path(state.config.cache_pid, rel_path)

        Logger.info("[Distributions] Streaming completed chunk ##{next + 1} -> FWUP from #{abs}")

        # Remove this chunk from ready list and increment counter
        updated_ready = Map.delete(state.ready_chunk_files, next)

        state_with_updated_ready = %State{
          state
          | ready_chunk_files: updated_ready,
            next_chunk_to_stream: next + 1
        }

        # Use async streaming for chunks to prevent blocking
        initiate_async_chunk_stream(abs, state_with_updated_ready)
    end
  end

  defp initiate_async_chunk_stream(abs_path, %State{} = state) do
    # Check file size and decide streaming strategy
    case File.stat(abs_path) do
      {:ok, %File.Stat{size: file_size}} ->
        chunk_size = state.config.fwup_stream_chunk_bytes

        Logger.debug(
          "[Distributions] Processing chunk file: #{Path.basename(abs_path)}, file size: #{file_size} bytes, FWUP stream chunk size: #{chunk_size} bytes"
        )

        if file_size <= chunk_size do
          # Small file - read and stream entire file at once (non-blocking)
          Logger.debug(
            "[Distributions] Small chunk file (#{file_size} bytes ≤ #{chunk_size} bytes) - streaming entire file"
          )

          send(self(), {:async_stream_small_chunk_file, abs_path})
          state
        else
          # Large file - use incremental streaming to prevent blocking
          Logger.info(
            "[Distributions] Large chunk file (#{file_size} bytes > #{chunk_size} bytes) - using incremental streaming"
          )

          # Only start incremental streaming if not already streaming something else
          case state.async_streaming do
            nil ->
              async_streaming = %{
                file_path: abs_path,
                offset: 0,
                file_size: file_size
              }

              send(self(), {:async_stream_file, abs_path, 0})
              %{state | async_streaming: async_streaming}

            _ ->
              # This should not happen with proper sequential ordering
              Logger.error(
                "[Distributions] CRITICAL: Attempted to stream chunk while another stream is active"
              )

              fail_update(
                state,
                "Concurrent streaming attempted - this indicates a bug in sequential ordering"
              )
          end
        end

      {:error, reason} ->
        Logger.error("[Distributions] Cannot stat chunk file: #{inspect(reason)}")
        fail_update(state, "Chunk file stat failed: #{inspect(reason)}")
    end
  end

  # Helper function for incremental streaming of large files
  defp handle_async_stream_chunk(_file_path, _offset, %State{fwup: nil} = state) do
    Logger.debug("[Distributions] Ignoring chunk for an update that has ended")
    {:noreply, state}
  end

  defp handle_async_stream_chunk(file_path, offset, %State{} = state) do
    try do
      case File.open(file_path, [:read, :binary]) do
        {:ok, file} ->
          :file.position(file, offset)
          read = IO.binread(file, state.config.fwup_stream_chunk_bytes)
          File.close(file)

          case read do
            data when is_binary(data) ->
              Logger.info("[Distributions] Sending chunk to FWUP: #{byte_size(data)} bytes")

              case send_to_fwup(state.fwup, data, 60_000) do
                :ok ->
                  # Schedule next chunk
                  send(self(), {:async_stream_file, file_path, offset + byte_size(data)})
                  {:noreply, state}

                # its exit is on the way
                :gone ->
                  {:noreply, state}

                {:error, message} ->
                  Logger.error("[Distributions] Failed to send chunk to FWUP: #{message}")
                  {:noreply, fail_update(state, message)}
              end

            :eof ->
              Logger.info("[Distributions] Reached EOF during async streaming")
              send(self(), {:async_stream_file, file_path, state.async_streaming.file_size})
              {:noreply, state}

            {:error, reason} ->
              Logger.error(
                "[Distributions] Failed to read chunk during async streaming: #{inspect(reason)}"
              )

              {:noreply, fail_update(state, "Read failed: #{inspect(reason)}")}
          end

        {:error, reason} ->
          Logger.error(
            "[Distributions] Failed to open file for async streaming: #{inspect(reason)}"
          )

          {:noreply, fail_update(state, "File open failed: #{inspect(reason)}")}
      end
    rescue
      e ->
        Logger.error("[Distributions] Exception during async streaming: #{inspect(e)}")
        {:noreply, fail_update(state, "Streaming exception: #{inspect(e)}")}
    end
  end
end
