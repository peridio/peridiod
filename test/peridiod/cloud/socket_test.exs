defmodule Peridiod.Cloud.SocketTest do
  use ExUnit.Case, async: true

  alias Peridiod.Cloud.Socket
  alias Slipstream.Socket, as: SSocket

  defp socket(misses \\ 0) do
    SSocket.new() |> SSocket.assign(:watchdog_misses, misses)
  end

  describe "watchdog" do
    test "counts a miss while the device channel is not joined" do
      assert {:noreply, socket} = Socket.handle_info(:watchdog, socket())
      assert socket.assigns.watchdog_misses == 1
    end

    test "stops the process once the device channel stays unjoined" do
      result =
        Enum.reduce_while(1..100, socket(), fn _, socket ->
          case Socket.handle_info(:watchdog, socket) do
            {:noreply, socket} -> {:cont, socket}
            {:stop, reason, _socket} -> {:halt, {:stop, reason}}
          end
        end)

      assert result == {:stop, {:shutdown, :watchdog}}
    end
  end
end
