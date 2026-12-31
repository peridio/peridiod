defmodule Peridiod.Cloud.Socket do
  use Slipstream
  require Logger

  alias Peridiod.{Client, Distribution, LogSanitizer, RemoteConsole, Utils, Cloud}
  alias Peridiod.Binary.Installer.Fwup
  alias PeridiodPersistence.KV

  @rejoin_after Application.compile_env(:peridiod, :rejoin_after, 5_000)
  # The product of interval and miss count is the time a socket gets to connect and join
  # before the watchdog restarts it, so it must outlast the reconnect backoff cap and the
  # connect timeout.
  @watchdog_settings (
                       interval =
                         Application.compile_env(:peridiod, :socket_watchdog_interval, 60_000)

                       max_misses =
                         Application.compile_env(:peridiod, :socket_watchdog_max_misses, 10)

                       if is_integer(interval) and is_integer(max_misses) and interval >= 1_000 and
                            max_misses >= 1 and interval * max_misses >= 120_000 do
                         {interval, max_misses}
                       else
                         IO.warn(
                           "invalid :socket_watchdog_interval (#{inspect(interval)}) or " <>
                             ":socket_watchdog_max_misses (#{inspect(max_misses)}); " <>
                             "both must be integers, the interval at least 1000 ms and their product at " <>
                             "least 120000 ms. Using 60000 ms and 10 misses."
                         )

                         {60_000, 10}
                       end
                     )
  @watchdog_interval elem(@watchdog_settings, 0)
  @watchdog_max_misses elem(@watchdog_settings, 1)
  @device_api_version "1.0.0"
  @console_version "1.0.0"

  defmodule State do
    @type t :: %__MODULE__{
            channel: pid(),
            connected?: boolean(),
            params: map(),
            socket: pid(),
            topic: String.t()
          }

    defstruct socket: nil,
              topic: "device",
              channel: nil,
              params: %{},
              connected?: false
  end

  @console_topic "console"
  @device_topic "device"

  def start_link(config) do
    GenServer.start_link(__MODULE__, config, name: __MODULE__)
  end

  def stop() do
    try_cast(__MODULE__, :stop)
  end

  def reconnect() do
    try_cast(__MODULE__, :reconnect)
  end

  @doc """
  Rejoins the device channel so the cloud sends the pending update again.

  Used when the URL of the firmware being downloaded has expired. The cloud signs
  the URL in the update it sends on join. The join reports the firmware being
  downloaded (`currently_downloading_uuid`), so the cloud doesn't count it as another
  attempt to update the device. The update arrives through `handle_join/3`.
  """
  def refresh_update() do
    try_cast(__MODULE__, :refresh_update)
  end

  def send_binary_progress(binary_progress_map) do
    try_cast(__MODULE__, {:send_binary_progress, binary_progress_map})
  end

  def send_distribution_progress(progress) do
    try_cast(__MODULE__, {:send_distribution_progress, progress})
  end

  def send_distribution_status(status) do
    try_cast(__MODULE__, {:send_distribution_status, status})
  end

  def check_connection(type) do
    GenServer.call(__MODULE__, {:check_connection, type})
  end

  def try_cast(pid_or_name, message) do
    case GenServer.whereis(pid_or_name) do
      nil -> :ok
      pid -> GenServer.cast(pid, message)
    end
  end

  @impl Slipstream
  def init(config) do
    peridio_uuid =
      KV.get_active("peridio_uuid") || KV.get_active("nerves_fw_uuid")

    params =
      KV.get_all_active()
      |> Map.put("nerves_fw_uuid", peridio_uuid)
      |> Map.put("device_api_version", @device_api_version)
      |> Map.put("console_version", @console_version)

    params =
      case Utils.exec_installed?("fwup") do
        true -> Map.put(params, "fwup_version", Fwup.version())
        false -> params
      end

    socket =
      new_socket()
      |> assign(params: params)
      |> assign(socket_opts: config.socket)
      |> assign(device_api_host: config.device_api_host)
      |> assign(device_api_ip: nil)
      |> assign(device_api_port: config.device_api_port)
      |> assign(remote_iex: config.remote_iex)
      |> assign(remote_shell: config.remote_shell)
      |> assign(remote_access_tunnels: config.remote_access_tunnels)
      |> assign(remote_console_pid: nil)
      |> assign(remote_console_timer: nil)
      |> assign(rejoin_for_update: false)
      |> assign(mode: :host)
      |> assign(watchdog_misses: 0)
      |> connect!(opts(config.device_api_host, config.device_api_port, config.socket))
      |> then(&assign(&1, hostname_config: &1.channel_config))

    Process.flag(:trap_exit, true)
    # Randomizing the first tick keeps devices that started together from restarting in
    # lockstep during an outage.
    Process.send_after(self(), :watchdog, @watchdog_interval + :rand.uniform(@watchdog_interval))

    {:ok, socket}
  end

  @impl Slipstream
  def handle_connect(socket) do
    socket =
      socket
      |> join(@device_topic, device_join_params(socket))
      |> maybe_join_console()

    {:ok, socket}
  end

  @impl Slipstream
  def handle_join(@device_topic, reply, socket) do
    Logger.info("[Cloud Socket] Joined Device channel")
    Cloud.Connection.connected()
    _ = handle_join_reply(reply)
    send(self(), :tunnel_synchronize)
    {:ok, assign(socket, rejoin_for_update: false)}
  end

  def handle_join(@console_topic, _reply, socket) do
    protocol = if socket.assigns.remote_iex, do: "IEx", else: "getty"
    Logger.info("[Cloud Socket] Joined Console channel: #{protocol}")
    {:ok, socket}
  end

  @impl Slipstream
  def handle_call({:check_connection, :console}, _from, socket) do
    {:reply, joined?(socket, @console_topic), socket}
  end

  def handle_call({:check_connection, :device}, _from, socket) do
    {:reply, joined?(socket, @device_topic), socket}
  end

  def handle_call({:check_connection, :socket}, _from, socket) do
    {:reply, connected?(socket), socket}
  end

  @impl Slipstream
  def handle_cast(:reconnect, socket) do
    # See handle_disconnect/2 for the reconnect call once the connection is
    # closed.
    {:noreply, disconnect(socket)}
  end

  def handle_cast(:refresh_update, socket) do
    if Slipstream.Socket.joined?(socket, @device_topic) do
      Logger.info("[Cloud Socket] Rejoining Device channel to get a fresh firmware URL")
      # joining a topic that is already joined does nothing, so leave first and join in
      # handle_leave/2 once the cloud has acknowledged
      {:noreply, socket |> assign(rejoin_for_update: true) |> leave(@device_topic)}
    else
      # nothing to leave, and a leave that never happens would leave the flag set. The
      # join that follows reports the firmware being downloaded and delivers the update.
      Logger.info("[Cloud Socket] Device channel is not joined, its next join gets the update")
      {:noreply, socket}
    end
  end

  def handle_cast({:send_binary_progress, binary_progress_map}, socket)
      when is_map(binary_progress_map) and map_size(binary_progress_map) == 0 do
    {:noreply, socket}
  end

  def handle_cast({:send_binary_progress, binary_progress_map}, socket) do
    _ =
      push(socket, @device_topic, "binary_progress", %{
        id: UUID.uuid4(),
        published_at: DateTime.utc_now() |> DateTime.to_iso8601(),
        type: "binary_progress",
        binaries: binary_progress_map
      })

    {:noreply, socket}
  end

  def handle_cast({:send_distribution_progress, progress}, socket) do
    _ = push(socket, @device_topic, "fwup_progress", %{value: progress})
    {:noreply, socket}
  end

  def handle_cast({:send_distribution_status, status}, socket) do
    _ = push(socket, @device_topic, "status_update", %{status: status})
    {:noreply, socket}
  end

  def handle_cast(:stop, socket) do
    {:stop, :normal, disconnect(socket)}
  end

  @impl Slipstream
  ##
  # Device API messages
  #
  def handle_message(@device_topic, "reboot", _params, socket) do
    Logger.warning("[Cloud Socket] Reboot Request")
    _ = push(socket, @device_topic, "rebooting", %{})

    System.cmd("reboot", [], stderr_to_stdout: true)
    {:ok, socket}
  end

  def handle_message(
        @console_topic,
        "window_size",
        %{"height" => height, "width" => width},
        socket
      ) do
    if socket.assigns.remote_iex do
      RemoteConsole.IEx.window_change(socket.assigns.remote_console_pid, width, height)
    end

    {:ok, socket}
  end

  def handle_message(@device_topic, "update", update, socket) do
    case Peridiod.Distribution.parse(update) do
      {:ok, %Peridiod.Distribution{} = info} ->
        _ = Distribution.Server.apply_update(info)
        {:ok, socket}

      error ->
        Logger.error(
          "[Cloud Socket] Error parsing update data: #{inspect(LogSanitizer.sanitize_update(update))} error: #{inspect(error)}"
        )

        {:ok, socket}
    end
  end

  def handle_message(
        @device_topic,
        "tunnel_request",
        %{"tunnel_prn" => tunnel_prn},
        %{assigns: %{remote_access_tunnels: %{enabled: false}}} = socket
      ) do
    Logger.warning(
      "[Cloud Socket] Remote Access Tunnel requested but not enabled on the device: tunnel_prn=#{LogSanitizer.sanitize_prn(tunnel_prn)}"
    )

    Cloud.Tunnel.close(tunnel_prn, "feature_not_enabled")
    {:ok, socket}
  end

  def handle_message(
        @device_topic,
        "tunnel_request",
        %{"tunnel_prn" => tunnel_prn, "device_tunnel_port" => dport},
        socket
      ) do
    service_ports = socket.assigns.remote_access_tunnels.service_ports

    if dport in service_ports do
      device_client = api_client(socket)

      case Cloud.Tunnel.create(
             device_client,
             tunnel_prn,
             dport,
             socket.assigns.remote_access_tunnels
           ) do
        {:ok, _state} ->
          :ok

        error ->
          Logger.error("[Socket] Tunnel Open Error: #{inspect(error)}")
          Cloud.Tunnel.close(tunnel_prn, "server_error_create")
      end
    else
      Logger.warning(
        "[Cloud Socket] Remote Access Tunnel requested for port #{dport} but not enabled in service port list: #{inspect(service_ports)}"
      )

      Cloud.Tunnel.close(tunnel_prn, "dport_not_allowed")
    end

    {:ok, socket}
  end

  def handle_message(
        @device_topic,
        "tunnel_extend",
        _request,
        %{assigns: %{remote_access_tunnels: %{enabled: false}}} = socket
      ) do
    {:ok, socket}
  end

  def handle_message(
        @device_topic,
        "tunnel_extend",
        %{"tunnel_prn" => tunnel_prn, "expires_at" => expires_at},
        socket
      ) do
    {:ok, expires_at, _offset} = DateTime.from_iso8601(expires_at)
    Logger.info("[Cloud Socket] Tunnel Server requested extend")
    Peridio.RAT.extend_tunnel(tunnel_prn, expires_at)
    {:ok, socket}
  end

  def handle_message(
        @device_topic,
        "tunnel_close",
        _request,
        %{assigns: %{remote_access_tunnels: %{enabled: false}}} = socket
      ) do
    {:ok, socket}
  end

  def handle_message(@device_topic, "tunnel_close", %{"tunnel_prn" => tunnel_prn}, socket) do
    Logger.info("[Cloud Socket] Tunnel Server requested close")
    Cloud.Tunnel.close(tunnel_prn, "server_requested_close")
    {:ok, socket}
  end

  ##
  # Console API messages
  #
  def handle_message(@console_topic, "restart", _payload, socket) do
    protocol = if socket.assigns.remote_iex, do: "IEx", else: "getty"
    Logger.warning("[Cloud Socket] Restarting #{protocol} process from web request")
    _ = push(socket, @console_topic, "up", %{data: "\r*** Restarting #{protocol} ***\r"})

    socket =
      socket
      |> stop_remote_console()
      |> start_remote_console()

    {:ok, socket}
  end

  def handle_message(
        @console_topic,
        message,
        payload,
        %{assigns: %{remote_console_pid: nil}} = socket
      ) do
    stop_remote_console(socket)
    handle_message(@console_topic, message, payload, start_remote_console(socket))
  end

  def handle_message(
        @console_topic,
        "dn",
        %{"data" => data},
        %{assigns: %{remote_shell: true}} = socket
      ) do
    RemoteConsole.Getty.send_data(socket.assigns.remote_console_pid, data)
    {:ok, socket}
  end

  def handle_message(
        @console_topic,
        "dn",
        %{"data" => data},
        %{assigns: %{remote_iex: true}} = socket
      ) do
    RemoteConsole.IEx.send_data(socket.assigns.remote_console_pid, data)
    {:ok, socket}
  end

  @impl Slipstream
  def handle_info({:remote_console, _, :timeout}, socket) do
    msg = """
    \r
    ****************************************\r
    *   Session timeout due to inactivity  *\r
    *                                      *\r
    *   Press any key to continue...       *\r
    ****************************************\r
    """

    _ = push(socket, @console_topic, "up", %{data: msg})

    {:noreply, stop_remote_console(socket)}
  end

  def handle_info({:remote_console, _, {:error, error}}, socket) do
    msg = "\r******* Remote Console stopped: #{inspect(error)} *******\r"
    _ = push(socket, @console_topic, "up", %{data: msg})
    Logger.warning("[Cloud Socket] Remote console stopped #{inspect(msg)}")

    socket =
      socket
      |> stop_remote_console()
      |> start_remote_console()

    {:noreply, socket}
  end

  def handle_info({:remote_console, _pid, data}, socket) do
    data = remove_unwanted_chars(data)
    _ = push(socket, @console_topic, "up", %{data: data})
    {:noreply, socket}
  end

  # Slipstream reports a lost connection only when its connection process sends an
  # event. A connection attempt that never gets an upgrade response, or a connection
  # process that dies silently, produces none, so nothing would reconnect. Restarting
  # this process (permanent child) ends any stale connection process and starts a
  # fresh connection.
  def handle_info(:watchdog, socket) do
    Process.send_after(self(), :watchdog, @watchdog_interval)

    if connected?(socket) and joined?(socket, @device_topic) do
      {:noreply, assign(socket, watchdog_misses: 0)}
    else
      misses = socket.assigns.watchdog_misses + 1

      if misses >= @watchdog_max_misses do
        Logger.warning(
          "[Cloud Socket] Device channel not joined for #{misses} checks, restarting socket"
        )

        {:stop, {:shutdown, :watchdog}, socket}
      else
        {:noreply, assign(socket, watchdog_misses: misses)}
      end
    end
  end

  def handle_info(:tunnel_synchronize, socket) do
    Logger.info("[Cloud Socket] Tunnels synchronizing")
    device_client = api_client(socket)
    Cloud.Tunnel.synchronize(device_client, socket.assigns.remote_access_tunnels)
    {:noreply, socket}
  end

  # The client callbacks and the server report progress and errors themselves
  def handle_info({Peridiod.Distribution.Server, :install, _event}, socket) do
    {:noreply, socket}
  end

  def handle_info({:EXIT, _pid, :normal}, socket) do
    {:noreply, socket}
  end

  def handle_info(msg, socket) do
    Logger.warning("[Cloud Socket] Unhandled handle_info: #{inspect(msg, limit: 50)}")
    {:noreply, socket}
  end

  @impl Slipstream
  def handle_leave(@device_topic, %{assigns: %{rejoin_for_update: true}} = socket) do
    socket =
      socket
      |> assign(rejoin_for_update: false)
      |> join(@device_topic, device_join_params(socket))

    {:ok, socket}
  end

  def handle_leave(_topic, socket), do: {:ok, socket}

  @impl Slipstream
  def handle_topic_close(topic, reason, socket) when reason != :left do
    if topic == @device_topic do
      _ = Cloud.Connection.disconnected()
      _ = Client.handle_error(reason)
    end

    # a refresh that was waiting for its leave is over, the rejoin below replaces it
    socket = if topic == @device_topic, do: assign(socket, rejoin_for_update: false), else: socket

    params =
      if topic == @device_topic,
        do: device_join_params(socket),
        else: socket.assigns.params

    rejoin(socket, topic, params)
  end

  @impl Slipstream
  def handle_disconnect({:error, %{reason: :nxdomain} = reason}, socket) do
    Logger.warning("[Cloud Socket] DNS resolution error")
    _ = Client.handle_error(reason)

    case Cloud.get_device_api_ip_cache() do
      [] ->
        Logger.info("[Cloud Socket] DNS cache empty, attempting reconnect with hostname")
        reconnect_or_stop(use_hostname(socket))

      addresses ->
        address = Enum.random(addresses)

        Logger.info(
          "[Cloud Socket] Attempting reconnect with IP #{LogSanitizer.sanitize_ip(address)}"
        )

        updated_socket =
          socket
          |> assign(:mode, :ip)
          |> assign(:device_api_ip, address)
          |> use_ip(address)

        reconnect_or_stop(updated_socket)
    end
  end

  def handle_disconnect(reason, socket) do
    _ = Client.handle_error(reason)

    case socket.assigns.mode do
      :ip ->
        Logger.info(
          "[Cloud Socket] Switching back to device api host #{socket.assigns.device_api_host}"
        )

        reconnect_or_stop(use_hostname(socket))

      :host ->
        reconnect_or_stop(socket)
    end
  end

  @impl Slipstream
  def terminate(_reason, socket) do
    _ = Cloud.Connection.disconnected()
    disconnect(socket)
  end

  # The connection config is fixed when the socket connects, and `reconnect/1` reuses it,
  # so the target host is switched by replacing the config. Mint dials the address and uses
  # the hostname for the `Host` header, the server name indication and the certificate check.
  defp use_ip(socket, address) do
    config = socket.assigns.hostname_config
    mint_opts = Keyword.put(config.mint_opts, :hostname, socket.assigns.device_api_host)

    %{
      socket
      | channel_config: %{config | uri: %{config.uri | host: address}, mint_opts: mint_opts}
    }
  end

  defp use_hostname(socket) do
    socket
    |> assign(:mode, :host)
    |> then(&%{&1 | channel_config: &1.assigns.hostname_config})
  end

  # A reconnect that cannot be scheduled leaves nothing to retry, so the process stops and
  # its supervisor starts a new one.
  defp reconnect_or_stop(socket) do
    case reconnect(socket) do
      {:ok, socket} ->
        {:noreply, socket}

      {:error, :connected} ->
        {:noreply, socket}

      {:error, reason} ->
        Logger.warning("[Cloud Socket] Reconnect failed: #{inspect(reason)}, restarting socket")
        {:stop, {:shutdown, {:reconnect_failed, reason}}, socket}
    end
  end

  # Reporting the firmware being downloaded tells the cloud not to count the join as
  # another attempt to update the device.
  defp device_join_params(socket) do
    Map.put(
      socket.assigns.params,
      "currently_downloading_uuid",
      Distribution.Server.currently_downloading_uuid()
    )
  end

  defp handle_join_reply(%{"firmware_url" => url} = update) when is_binary(url) do
    case Peridiod.Distribution.parse(update) do
      {:ok, %Peridiod.Distribution{} = info} ->
        Distribution.Server.apply_update(info)

      error ->
        Logger.error(
          "[Cloud Socket] Error parsing update data: #{inspect(LogSanitizer.sanitize_update(update))} error: #{inspect(error)}"
        )

        :noop
    end
  end

  defp handle_join_reply(_), do: :noop

  defp maybe_join_console(socket) do
    if socket.assigns.remote_iex || socket.assigns.remote_shell do
      join(socket, @console_topic, socket.assigns.params)
    else
      socket
    end
  end

  defp start_remote_console(%{assigns: %{remote_iex: true}} = socket) do
    Logger.info("[Cloud Socket] Remote Console: Starting IEx")
    {:ok, iex_pid} = RemoteConsole.IEx.start_link([])
    assign(socket, remote_console_pid: iex_pid)
  end

  defp start_remote_console(%{assigns: %{remote_shell: true}} = socket) do
    Logger.info("[Cloud Socket] Remote Console: Starting shell")
    {:ok, getty_pid} = RemoteConsole.Getty.start_link([])
    assign(socket, remote_console_pid: getty_pid)
  end

  defp stop_remote_console(%{assigns: %{remote_console_pid: nil}} = socket), do: socket

  defp stop_remote_console(%{assigns: %{remote_iex: true, remote_console_pid: iex_pid}} = socket) do
    _ = if Process.alive?(iex_pid), do: RemoteConsole.IEx.stop(iex_pid)

    socket
    |> assign(remote_console_pid: nil)
  end

  defp stop_remote_console(
         %{assigns: %{remote_shell: true, remote_console_pid: getty_pid}} = socket
       ) do
    _ = if Process.alive?(getty_pid), do: RemoteConsole.Getty.stop(getty_pid)

    socket
    |> assign(remote_console_pid: nil)
  end

  defp remove_unwanted_chars(input) when is_binary(input) do
    input
    |> String.codepoints()
    |> Enum.filter(&valid_codepoint?/1)
    |> Enum.join()
  end

  defp valid_codepoint?(<<_::utf8>>), do: true
  defp valid_codepoint?(_), do: false

  defp url(host, port) do
    "wss://#{host}:#{port}/socket/websocket"
  end

  defp opts(host, port, socket) do
    [
      mint_opts: [protocols: [:http1], transport_opts: Cloud.get_tls_opts()],
      uri: url(host, port),
      rejoin_after_msec: [@rejoin_after],
      reconnect_after_msec: socket[:reconnect_after_msec]
    ]
  end

  defp api_client(%{assigns: %{mode: :ip, device_api_ip: device_api_ip}}) do
    Cloud.get_client()
    |> Cloud.put_device_api_ip(device_api_ip)
  end

  defp api_client(_socket) do
    Cloud.get_client()
  end
end
