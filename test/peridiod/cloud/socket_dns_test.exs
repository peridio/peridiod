defmodule Peridiod.Cloud.SocketDnsTest do
  # Sets the DNS cache of the application's globally named Peridiod.Cloud process.
  use ExUnit.Case, async: false

  alias Peridiod.Cloud.Socket
  alias Slipstream.Commands.OpenConnection
  alias Slipstream.Configuration
  alias Slipstream.Socket, as: SSocket

  @host "device.example.com"

  defp socket do
    config = Configuration.validate!(uri: "wss://#{@host}:443/socket/websocket")

    SSocket.new()
    |> Map.put(:channel_config, config)
    |> SSocket.assign(:mode, :host)
    |> SSocket.assign(:device_api_host, @host)
    |> SSocket.assign(:device_api_ip, nil)
    |> SSocket.assign(:hostname_config, config)
  end

  defp put_ip_cache(addresses) do
    previous = :sys.get_state(Peridiod.Cloud).device_api_ip_cache

    :sys.replace_state(Peridiod.Cloud, &%{&1 | device_api_ip_cache: addresses})
    on_exit(fn -> :sys.replace_state(Peridiod.Cloud, &%{&1 | device_api_ip_cache: previous}) end)
  end

  # The command `reconnect/1` schedules for the socket process carries the config the
  # connection dials. `mint_hostname` is the name Mint uses for the `Host` header, the
  # server name indication and the certificate check, or nil when Mint uses the address.
  defp assert_dials(host, mint_hostname \\ nil) do
    assert_receive {:__slipstream_command__,
                    %OpenConnection{config: %{uri: %{host: ^host}, mint_opts: mint_opts}}},
                   1_000

    assert Keyword.get(mint_opts, :hostname) == mint_hostname
  end

  defp host(socket), do: socket.channel_config.uri.host

  defp nxdomain, do: {:error, %{reason: :nxdomain}}

  test "an nxdomain with cached addresses reconnects to the cached IP" do
    put_ip_cache(["192.0.2.10"])

    assert {:noreply, socket} = Socket.handle_disconnect(nxdomain(), socket())
    assert host(socket) == "192.0.2.10"
    assert socket.assigns.mode == :ip
    assert socket.assigns.device_api_ip == "192.0.2.10"
    assert_dials("192.0.2.10", @host)
  end

  test "a disconnect while on the IP returns to the hostname" do
    put_ip_cache(["192.0.2.10"])

    {:noreply, socket} = Socket.handle_disconnect(nxdomain(), socket())
    assert host(socket) == "192.0.2.10"

    assert_dials("192.0.2.10", @host)

    assert {:noreply, socket} = Socket.handle_disconnect(:closed, socket)
    assert host(socket) == @host
    assert socket.assigns.mode == :host
    assert_dials(@host)
  end

  test "an nxdomain with an empty cache reconnects to the hostname" do
    put_ip_cache([])

    assert {:noreply, socket} = Socket.handle_disconnect(nxdomain(), socket())
    assert host(socket) == @host
    assert socket.assigns.mode == :host
    assert_dials(@host)
  end

  test "an nxdomain with an empty cache returns to the hostname after an IP connection" do
    put_ip_cache(["192.0.2.10"])
    {:noreply, ip_socket} = Socket.handle_disconnect(nxdomain(), socket())
    assert host(ip_socket) == "192.0.2.10"
    assert_dials("192.0.2.10", @host)

    put_ip_cache([])
    assert {:noreply, socket} = Socket.handle_disconnect(nxdomain(), ip_socket)
    assert host(socket) == @host
    assert socket.assigns.mode == :host
    assert_dials(@host)
  end
end
