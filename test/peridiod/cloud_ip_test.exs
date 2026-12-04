defmodule Peridiod.CloudIPTest do
  use ExUnit.Case, async: true

  alias Peridiod.Cloud

  defp client(device_api_host, adapter_opts \\ []) do
    %{device_api_host: device_api_host, adapter: {Tesla.Adapter.Mint, adapter_opts}}
  end

  describe "put_device_api_ip/2" do
    test "points the client at the address and keeps the hostname for Mint" do
      client =
        "https://device.example.com"
        |> client(transport_opts: [verify: :verify_peer])
        |> Cloud.put_device_api_ip("192.0.2.10")

      assert client.device_api_host == "https://192.0.2.10"
      assert {Tesla.Adapter.Mint, opts} = client.adapter
      assert opts[:hostname] == "device.example.com"
      assert opts[:transport_opts] == [verify: :verify_peer]
    end

    test "leaves the original client without a hostname option" do
      original = client("https://device.example.com")
      _ = Cloud.put_device_api_ip(original, "192.0.2.10")

      assert {Tesla.Adapter.Mint, opts} = original.adapter
      refute Keyword.has_key?(opts, :hostname)
    end

    test "returns the client unchanged when the host has no scheme or host" do
      for device_api_host <- ["device.example.com", "https://", ""] do
        original = client(device_api_host, transport_opts: [verify: :verify_peer])

        assert Cloud.put_device_api_ip(original, "192.0.2.10") == original
      end
    end

    test "sends the hostname as the Host header of the request" do
      {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
      on_exit(fn -> :gen_tcp.close(listener) end)
      {:ok, port} = :inet.port(listener)

      server =
        Task.async(fn ->
          {:ok, socket} = :gen_tcp.accept(listener, 5_000)
          {:ok, request} = :gen_tcp.recv(socket, 0, 5_000)

          :ok =
            :gen_tcp.send(
              socket,
              "HTTP/1.1 200 OK\r\ncontent-length: 2\r\nconnection: close\r\n\r\n{}"
            )

          :gen_tcp.close(socket)
          request
        end)

      client =
        "http://device.example.com"
        |> client()
        |> Cloud.put_device_api_ip("127.0.0.1:#{port}")

      tesla = Tesla.client([{Tesla.Middleware.BaseUrl, client.device_api_host}], client.adapter)
      assert {:ok, %Tesla.Env{status: 200}} = Tesla.get(tesla, "/update")

      request = Task.await(server, 5_000)
      assert request =~ ~r/^host: device\.example\.com(:\d+)?\r$/mi
      refute request =~ "127.0.0.1"
    end
  end
end
