defmodule Peridiod.Binary.InstallerTest do
  use PeridiodTest.Case
  doctest Peridiod.Binary.Installer

  alias Peridiod.{Binary, TestFixtures}
  alias Peridiod.Binary.Installer

  describe "fwup rejects the binary" do
    setup :start_cache
    setup :start_kv

    @tag capture_log: true
    test "sends only the error and records nothing as installed", %{
      cache_pid: cache_pid,
      kv_pid: kv_pid,
      test: test
    } do
      binary_metadata = TestFixtures.binary_manifest_fwup() |> Binary.metadata_from_manifest()
      working_dir = "test/workspace/install/#{test}"
      File.mkdir_p!(working_dir)
      devpath = Path.join(working_dir, "fwup.img")
      :os.cmd(~c"fwup -a -t complete -i test/fixtures/binaries/fwup.fw -d \"#{devpath}\"")

      opts = %{
        "devpath" => devpath,
        "task" => "does_not_exist",
        "extra_args" => ["--unsafe"],
        "env" => %{},
        :fwup_public_keys => [],
        :cache_pid => cache_pid,
        :kv_pid => kv_pid,
        :callback => self()
      }

      {:ok, pid} = Installer.start_link(binary_metadata, Installer.Fwup, opts)
      ref = Process.monitor(pid)

      Installer.stream_init(pid)

      Installer.stream_update(
        pid,
        File.read!(Path.join(TestFixtures.binary_fixture_path(), "fwup.fw"))
      )

      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 5_000

      prn = binary_metadata.prn
      assert_received {Installer, ^prn, {:error, error}}
      assert error =~ "does_not_exist"
      refute_received {Installer, ^prn, _}

      refute Binary.installed?(cache_pid, binary_metadata)
      refute Binary.kv_installed?(kv_pid, binary_metadata, :progress)
      refute Binary.cached?(cache_pid, binary_metadata)
    end
  end
end
