defmodule Peridiod.Plan.StepTest do
  use PeridiodTest.Case
  doctest Peridiod.Plan.Step

  alias Peridiod.{Binary, Cache}
  alias Peridiod.Binary.Installer
  alias Peridiod.Plan.Step

  # Path-only test installer — exercises the Cache.decrypt_to_tempfile code path.
  defmodule PathOnlyInstaller do
    use Peridiod.Binary.Installer
    def execution_model, do: :parallel
    def interfaces, do: [:path]

    def path_install(_meta, path, _opts) do
      if File.regular?(path),
        do: {:stop, :normal, nil},
        else: {:error, "file not found: #{path}", nil}
    end
  end

  # The step's id comes from the binary prn, so wait for it to stop before a retry.
  defp run_install_step(step_opts) do
    {:ok, step_pid} = Step.start_link({Step.BinaryInstall, step_opts})
    ref = Process.monitor(step_pid)
    Step.execute(step_pid)

    assert_receive {Step, ^step_pid, result}, 5_000
    assert_receive {:DOWN, ^ref, :process, ^step_pid, _}, 5_000
    result
  end

  describe "binary cache" do
    setup :start_cache
    setup :load_release_metadata_from_manifest

    test "complete", %{
      cache_pid: cache_pid,
      release_metadata: %{bundle: %{binaries: binaries}}
    } do
      binary_metadata = List.first(binaries)
      step_mod = Step.BinaryCache
      step_opts = %{binary_metadata: binary_metadata, cache_pid: cache_pid, callback: self()}
      {:ok, step_pid} = Step.start_link({step_mod, step_opts})
      Step.execute(step_pid)
      cache_file = Binary.cache_file(binary_metadata)
      assert_receive {Step, ^step_pid, :complete}
      assert Binary.cached?(cache_pid, binary_metadata)
      assert Cache.exists?(cache_pid, cache_file)
    end

    test "error", %{
      cache_pid: cache_pid,
      release_metadata: %{bundle: %{binaries: binaries}}
    } do
      binary_metadata = List.first(binaries)
      step_mod = Step.BinaryCache
      {:ok, uri} = URI.new("http://localhost:4001/1M-error.bin")

      step_opts = %{
        binary_metadata: binary_metadata,
        uri: uri,
        cache_pid: cache_pid,
        callback: self()
      }

      {:ok, step_pid} = Step.start_link({step_mod, step_opts})
      Step.execute(step_pid)

      assert_receive {Step, ^step_pid, {:error, {:checksum_mismatch, _}}}
    end
  end

  describe "binary install" do
    setup :start_cache
    setup :start_kv
    setup :load_release_metadata_from_manifest

    test "complete uri", %{
      cache_pid: cache_pid,
      kv_pid: kv_pid,
      cache_dir: cache_dir,
      release_metadata: %{bundle: %{binaries: binaries}}
    } do
      binary_metadata = List.first(binaries)
      step_mod = Step.BinaryInstall

      step_opts = %{
        binary_metadata: binary_metadata,
        cache_pid: cache_pid,
        kv_pid: kv_pid,
        callback: self(),
        installer_mod: Installer.File,
        installer_opts: %{"name" => "test", "path" => cache_dir},
        source: binary_metadata.uri
      }

      {:ok, step_pid} = Step.start_link({step_mod, step_opts})
      Step.execute(step_pid)

      assert_receive {Step, ^step_pid, :complete}
      assert Binary.installed?(cache_pid, binary_metadata)
    end

    test "error uri", %{
      cache_pid: cache_pid,
      kv_pid: kv_pid,
      cache_dir: cache_dir,
      release_metadata: %{bundle: %{binaries: binaries}}
    } do
      binary_metadata = List.first(binaries)
      step_mod = Step.BinaryInstall

      {:ok, uri} = URI.new("http://localhost:4001/1M-error.bin")

      step_opts = %{
        binary_metadata: binary_metadata,
        cache_pid: cache_pid,
        kv_pid: kv_pid,
        callback: self(),
        installer_mod: Installer.File,
        installer_opts: %{"name" => "test", "path" => cache_dir},
        source: uri
      }

      {:ok, step_pid} = Step.start_link({step_mod, step_opts})
      Step.execute(step_pid)

      assert_receive {Step, ^step_pid, {:error, {:checksum_mismatch, _}}}
      refute Binary.installed?(cache_pid, binary_metadata)
    end

    test "complete cache", %{
      cache_pid: cache_pid,
      kv_pid: kv_pid,
      cache_dir: cache_dir,
      release_metadata: %{bundle: %{binaries: binaries}}
    } do
      binary_metadata = List.first(binaries)
      test_file = Peridiod.TestFixtures.binary_fixture_path() |> Path.join("1M.bin")
      content = File.read!(test_file)
      cache_file = Binary.cache_file(binary_metadata)
      :ok = Cache.write(cache_pid, cache_file, content)
      :ok = Binary.stamp_cached(cache_pid, binary_metadata)

      step_mod = Step.BinaryInstall

      step_opts = %{
        binary_metadata: binary_metadata,
        cache_pid: cache_pid,
        kv_pid: kv_pid,
        callback: self(),
        installer_mod: Installer.File,
        installer_opts: %{"name" => "test", "path" => cache_dir},
        source: :cache
      }

      {:ok, step_pid} = Step.start_link({step_mod, step_opts})
      Step.execute(step_pid)

      assert_receive {Step, ^step_pid, :complete}
      assert Binary.installed?(cache_pid, binary_metadata)
    end

    test "complete cache path-only installer", %{
      cache_pid: cache_pid,
      kv_pid: kv_pid,
      cache_dir: cache_dir,
      release_metadata: %{bundle: %{binaries: binaries}}
    } do
      binary_metadata = List.first(binaries)
      test_file = Peridiod.TestFixtures.binary_fixture_path() |> Path.join("1M.bin")
      content = File.read!(test_file)
      cache_file = Binary.cache_file(binary_metadata)
      :ok = Cache.write(cache_pid, cache_file, content)
      :ok = Binary.stamp_cached(cache_pid, binary_metadata)

      step_opts = %{
        binary_metadata: binary_metadata,
        cache_pid: cache_pid,
        kv_pid: kv_pid,
        callback: self(),
        installer_mod: PathOnlyInstaller,
        installer_opts: %{},
        source: :cache
      }

      {:ok, step_pid} = Step.start_link({Step.BinaryInstall, step_opts})
      Step.execute(step_pid)

      assert_receive {Step, ^step_pid, :complete}
      assert Binary.installed?(cache_pid, binary_metadata)
      # All decrypted temp files must be cleaned up after install
      assert Path.wildcard(Path.join([cache_dir, ".tmp", ".tmp_*"])) == []
    end

    test "path-only installer clears stale pre-encryption plaintext from cache", %{
      cache_pid: cache_pid,
      kv_pid: kv_pid,
      release_metadata: %{bundle: %{binaries: binaries}}
    } do
      binary_metadata = List.first(binaries)
      test_file = Peridiod.TestFixtures.binary_fixture_path() |> Path.join("1M.bin")
      content = File.read!(test_file)

      # Simulate the upgrade path: a cached binary written before encryption was
      # enabled. Plaintext on disk with a signature over the plaintext bytes.
      cache_file = Binary.cache_file(binary_metadata)
      abs_path = Cache.abs_path(cache_pid, cache_file)
      File.mkdir_p!(Path.dirname(abs_path))
      File.write!(abs_path, content)

      %{private_key: private_key} = :sys.get_state(cache_pid)
      hash = Peridiod.Crypto.hash(abs_path, :sha256)
      sig_hex = Peridiod.Crypto.sign(hash, :sha256, private_key)
      File.write!(abs_path <> ".sig", sig_hex)

      :ok = Binary.stamp_cached(cache_pid, binary_metadata)
      assert Binary.cached?(cache_pid, binary_metadata)

      step_opts = %{
        binary_metadata: binary_metadata,
        cache_pid: cache_pid,
        kv_pid: kv_pid,
        callback: self(),
        installer_mod: PathOnlyInstaller,
        installer_opts: %{},
        source: :cache
      }

      {:ok, step_pid} = Step.start_link({Step.BinaryInstall, step_opts})
      Step.execute(step_pid)

      assert_receive {Step, ^step_pid, {:error, :invalid_format}}
      # Stale plaintext entry must be removed so next attempt re-downloads
      # instead of looping on the same decrypt failure.
      refute Binary.cached?(cache_pid, binary_metadata)
    end

    for {name, installer_mod} <- [file: Installer.File, avocado_ext: Installer.AvocadoExt] do
      @tag capture_log: true
      test "failed uri install with the #{name} installer can be retried", %{
        cache_pid: cache_pid,
        kv_pid: kv_pid,
        cache_dir: cache_dir,
        release_metadata: %{bundle: %{binaries: binaries}}
      } do
        binary_metadata = List.first(binaries)
        install_dir = Path.join(cache_dir, "install")
        final_dest = Path.join(install_dir, "test")

        # A non-empty directory at the destination fails the final link or rename
        File.mkdir_p!(Path.join(final_dest, "blocker"))

        step_opts = %{
          binary_metadata: binary_metadata,
          cache_pid: cache_pid,
          kv_pid: kv_pid,
          callback: self(),
          installer_mod: unquote(installer_mod),
          installer_opts: %{"name" => "test", "path" => install_dir},
          source: binary_metadata.uri
        }

        assert {:error, _} = run_install_step(step_opts)
        refute Binary.cached?(cache_pid, binary_metadata)
        refute Binary.installed?(cache_pid, binary_metadata)

        File.rm_rf!(final_dest)

        assert :complete = run_install_step(step_opts)
        assert Binary.installed?(cache_pid, binary_metadata)

        expected = File.read!(Path.join(Peridiod.TestFixtures.binary_fixture_path(), "1M.bin"))
        assert File.read!(final_dest) == expected
      end
    end

    for {name, installer_mod} <- [stream: Installer.File, path_only: PathOnlyInstaller] do
      test "a cached stamp without a cached file is removed (#{name} installer)", %{
        cache_pid: cache_pid,
        kv_pid: kv_pid,
        cache_dir: cache_dir,
        release_metadata: %{bundle: %{binaries: binaries}}
      } do
        binary_metadata = List.first(binaries)
        :ok = Binary.stamp_cached(cache_pid, binary_metadata)

        step_opts = %{
          binary_metadata: binary_metadata,
          cache_pid: cache_pid,
          kv_pid: kv_pid,
          callback: self(),
          installer_mod: unquote(installer_mod),
          installer_opts: %{"name" => "test", "path" => cache_dir},
          source: :cache
        }

        assert {:error, :cache_file_missing} = run_install_step(step_opts)
        refute Binary.cached?(cache_pid, binary_metadata)
      end
    end

    @tag capture_log: true
    test "failed install from cache keeps the cached binary", %{
      cache_pid: cache_pid,
      kv_pid: kv_pid,
      cache_dir: cache_dir,
      release_metadata: %{bundle: %{binaries: binaries}}
    } do
      binary_metadata = List.first(binaries)
      test_file = Peridiod.TestFixtures.binary_fixture_path() |> Path.join("1M.bin")
      cache_file = Binary.cache_file(binary_metadata)
      :ok = Cache.write(cache_pid, cache_file, File.read!(test_file))
      :ok = Binary.stamp_cached(cache_pid, binary_metadata)

      install_dir = Path.join(cache_dir, "install")
      File.mkdir_p!(Path.join([install_dir, "test", "blocker"]))

      step_opts = %{
        binary_metadata: binary_metadata,
        cache_pid: cache_pid,
        kv_pid: kv_pid,
        callback: self(),
        installer_mod: Installer.File,
        installer_opts: %{"name" => "test", "path" => install_dir},
        source: :cache
      }

      assert {:error, _} = run_install_step(step_opts)
      assert Binary.cached?(cache_pid, binary_metadata)
      assert Cache.exists?(cache_pid, cache_file)
    end
  end

  describe "system reboot" do
    test "complete" do
      step_mod = Step.SystemReboot

      step_opts = %{
        reboot_cmd: "",
        reboot_opts: [],
        reboot_delay: 0,
        reboot_sync_cmd: "",
        reboot_sync_opts: [],
        callback: self()
      }

      {:ok, step_pid} = Step.start_link({step_mod, step_opts})
      Step.execute(step_pid)

      assert_receive :reboot
      assert_receive {Step, ^step_pid, :complete}
    end
  end

  describe "avocado extension enable" do
    test "enable with version" do
      step_mod = Step.AvocadoExtensionEnable

      step_opts = %{
        extension_names: ["app1", "app2"],
        os_version: "v1.0.0",
        callback: self(),
        avocadoctl_cmd: "echo"
      }

      {:ok, step_pid} = Step.start_link({step_mod, step_opts})
      Step.execute(step_pid)

      assert_receive {Step, ^step_pid, :complete}
    end

    test "enable without version" do
      step_mod = Step.AvocadoExtensionEnable

      step_opts = %{
        extension_names: ["app1"],
        os_version: nil,
        callback: self(),
        avocadoctl_cmd: "echo"
      }

      {:ok, step_pid} = Step.start_link({step_mod, step_opts})
      Step.execute(step_pid)

      assert_receive {Step, ^step_pid, :complete}
    end

    test "enable with multiple extensions" do
      step_mod = Step.AvocadoExtensionEnable

      step_opts = %{
        extension_names: ["app1", "app2", "app3"],
        os_version: "v2.0.0",
        callback: self(),
        avocadoctl_cmd: "echo"
      }

      {:ok, step_pid} = Step.start_link({step_mod, step_opts})
      Step.execute(step_pid)

      assert_receive {Step, ^step_pid, :complete}
    end

    @tag capture_log: true
    test "enable failure handling" do
      step_mod = Step.AvocadoExtensionEnable

      step_opts = %{
        extension_names: ["app1"],
        os_version: nil,
        callback: self(),
        avocadoctl_cmd: "false"
      }

      {:ok, step_pid} = Step.start_link({step_mod, step_opts})
      Step.execute(step_pid)

      assert_receive {Step, ^step_pid, {:error, _}}
    end
  end

  describe "avocado refresh" do
    test "refresh success" do
      step_mod = Step.AvocadoRefresh

      step_opts = %{
        callback: self(),
        avocadoctl_cmd: "echo"
      }

      {:ok, step_pid} = Step.start_link({step_mod, step_opts})
      Step.execute(step_pid)

      assert_receive {Step, ^step_pid, :complete}
    end

    @tag capture_log: true
    test "refresh failure handling" do
      step_mod = Step.AvocadoRefresh

      step_opts = %{
        callback: self(),
        avocadoctl_cmd: "false"
      }

      {:ok, step_pid} = Step.start_link({step_mod, step_opts})
      Step.execute(step_pid)

      assert_receive {Step, ^step_pid, {:error, _}}
    end
  end
end
