defmodule Peridiod.Cloud.SocketTest do
  use ExUnit.Case, async: true

  alias Peridiod.Cloud.Socket
  alias Slipstream.Socket, as: SSocket
  alias Slipstream.Socket.Join

  defp socket(misses \\ 0) do
    SSocket.new() |> SSocket.assign(:watchdog_misses, misses)
  end

  defp joined(socket, channel_pid) do
    %{
      socket
      | channel_pid: channel_pid,
        joins: %{"device" => %Join{topic: "device", status: :joined}}
    }
  end

  defp dead_pid do
    pid = spawn(fn -> :ok end)
    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}
    pid
  end

  defp tick_until_stop(socket) do
    Enum.reduce_while(1..100, socket, fn _, socket ->
      case Socket.handle_info(:watchdog, socket) do
        {:noreply, socket} -> {:cont, socket}
        {:stop, reason, _socket} -> {:halt, {:stop, reason}}
      end
    end)
  end

  describe "watchdog" do
    test "counts a miss while the device channel is not joined" do
      assert {:noreply, socket} = Socket.handle_info(:watchdog, socket())
      assert socket.assigns.watchdog_misses == 1
    end

    test "stops the process once the device channel stays unjoined" do
      assert tick_until_stop(socket()) == {:stop, {:shutdown, :watchdog}}
    end

    test "resets the miss count while the device channel is joined on a live connection" do
      socket = socket(5) |> joined(self())

      assert {:noreply, socket} = Socket.handle_info(:watchdog, socket)
      assert socket.assigns.watchdog_misses == 0
    end

    test "counts a miss when the channel is joined but its connection process is dead" do
      socket = socket() |> joined(dead_pid())

      assert {:noreply, socket} = Socket.handle_info(:watchdog, socket)
      assert socket.assigns.watchdog_misses == 1
      assert tick_until_stop(socket) == {:stop, {:shutdown, :watchdog}}
    end
  end
end
