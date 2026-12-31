# peridiod releases

## Unreleased

* Bug fixes
  * [Update] When fwup rejects a binary during a bundle install, don't record it as installed. Before, a later bundle containing the same binary could skip it and report success.
  * [Update] When fwup rejects the firmware of a distribution update, or exits, stop the download at once. Before, the whole file was still downloaded.
  * [Update] After a failed install, stop reporting the firmware as `currently_downloading_uuid`. Peridio Cloud then counts a later offer of it as a new update attempt, which counts toward quarantine.
  * [Cloud] Report an fwup error once, without `Unhandled handle_info` warnings or a `GenServer terminating` log.
  * [Update] A download that retried after going quiet no longer stops when the connection it replaced closes. Before, it stopped and was started again from the first byte, which fwup could not read.
  * [Update] After a failed install with the disk cache on, remove the `.part` file, or the chunk files of a parallel download, so a later offer downloads the firmware again. A small `.part` file left by a restart no longer stalls the next update.
  * [Update] A failed install no longer marks a binary as cached when there is no cached file, so the next attempt downloads it again. Before, every later attempt failed with `cache_file_missing`. On a device that is already in this state, one more attempt fails and removes the mark, and the attempt after it downloads the binary.
  * [Update] The `file` and `avocado-ext` installers remove the file left by an earlier attempt before they stream a binary. Before, a retry appended to it.
  * [Update] The `file` installer streams a binary to a `.part` file and renames it after verification. Before, streaming a binary that was already installed wrote into the installed file.

* Security
  * [Core] Update `mint` to 1.12.2, `hpax` to 1.1.1 and `uboot_env` to 1.0.3, and the test-only dependency `plug` to 1.21.0, to fix newly disclosed advisories. They include a critical one in `mint`, where the TLS hostname check is skipped when the trust store holds an end-entity certificate. `castore` and `telemetry` are updated along with them.

## 3.5.2

* Upgrade notes
  * peridiod restarts its cloud socket process (`Peridiod.Cloud.Socket`) when it has not had a live connection with a joined device channel for about 10 minutes. This includes a connection process that died while the channel still looks joined. The first check is randomized, so a restart comes about 10 to 11 minutes after the socket process starts. A device with no network restarts the socket process about every 10 to 11 minutes. On a restart, peridiod marks the cloud connection as disconnected. peridiod itself does not set a heart callback. If your build sets one that uses `Peridiod.Cloud.Connection.check/0`, the check fails when the connection has been disconnected for longer than `connection_timeout` (default 900 seconds). If the watchdog is the first to mark the connection as disconnected, that is about 25 minutes after the WebSocket outage starts. If something marked it earlier, for example a closed channel, the timeout counts from that earlier time. What happens after a failed check depends on your heart callback and command (the example in `rel/env.sh` restarts peridiod).
  * The watchdog settings are build-time Mix options, for example `config :peridiod, socket_watchdog_interval: 60_000` in a build of peridiod: `:socket_watchdog_interval` (default 60000 ms) and `:socket_watchdog_max_misses` (default 10). `peridio-config.json` and runtime configuration do not set them. Both must be integers, the interval must be at least 1000 ms, the miss count must be at least 1, and the product of the two must be at least 120000 ms. Other values print a compile warning and use the defaults.
  * A device that already has a stalled WebSocket stays stalled until peridiod restarts. The remote console and update notifications need the WebSocket. A device with `update_poll_enabled` set to `true` still checks for updates over HTTP. The built-in default is `false`, and the config file in the deb and rpm packages (`release/pkg-peridio.json`) sets it to `true`. With polling off, a device with a stalled WebSocket receives no update notification, so restart peridiod on it or update it manually to get 3.5.2. After the update is installed, restart peridiod if the old process is still running.

* Bug fixes
  * [Cloud] Restart the cloud socket when its connection stalls without an event. A connection attempt that gets no upgrade response, or a connection process that dies, left the device with no WebSocket until peridiod restarted, while HTTP polling continued and the device showed as offline. The first watchdog check is randomized, so devices that start together do not restart their sockets at the same time.
  * [Cloud] After a DNS lookup fails with `nxdomain` and a device API address is cached, try to reconnect the WebSocket through that address. Before, only HTTP requests used the cached address, and the WebSocket dialed the hostname again on every attempt. peridiod connects to the cached address but keeps the device API hostname as the `Host` header of the WebSocket request and for the TLS server name and certificate check. If the attempt through the IP address fails or the connection closes, peridiod tries the hostname again. HTTP requests through the cached address, the update check and the tunnel API calls, also send the device API hostname as the `Host` header. Before, they sent the IP address.

## 3.5.1

peridiod has no code changes in this release. For the upgrade notes, see 3.5.0.

* Bug fixes
  * [Release] Build the rhel9 rpm packages with Erlang/OTP 27.3, the same version as the other packages. OTP 27.1.3 cannot connect to builds.hex.pm, so 3.5.0 has no rpm packages.
  * [Release] Push the container image for each architecture without a provenance attestation. The release workflow can then create the multi-architecture `peridio/peridiod` image and move `latest`. 3.5.0 has no multi-architecture image.

## 3.5.0

* Upgrade notes
  * Cache encryption is on by default. At first start, peridiod creates a data encryption key (DEK) in `cache_dir/.dek` and `cache_dir/.dek.sig`, and encrypts the bundle binaries it writes to the cache. Firmware cached by legacy distribution updates (`distributions_cache_download`) is not encrypted. To turn it off, set `"cache_encryption_enabled": false` in `peridio-config.json`.
  * With cache encryption on (the default), 3.5.0 cannot read the bundle binaries that 3.4.x cached, because those files are not encrypted. The first install from such a cache entry fails with `invalid_format` or `invalid_signature`, and peridiod deletes the entry. The next attempt downloads the binary again. With `"cache_encryption_enabled": false`, 3.5.0 reads these entries as before.
  * After a rollback to 3.4.x, the result depends on the installer. Installers that take a file path fail the hash check on binaries that 3.5.0 encrypted, delete them, and download them again. Streaming installers such as `fwup` can fail on every retry. To fix this, in each affected entry under `{cache_dir}/binary/`, delete the `binary` and `.stamp_cached` files and their `.sig` files. Do not delete `.stamp_installed`.
  * Production builds ignore `"verify": false` in `peridio-config.json`. peridiod always verifies the server certificate, and logs a warning when the config asks it not to.
  * peridiod stops at startup if the device certificate or private key is missing or cannot be parsed. Before, it started and failed later during the TLS handshake. Make sure the key pair source is correct before you update devices.
  * At startup, peridiod sets `cache_dir` and `{cache_dir}/log` to mode `0700` if their mode is different. If `cache_dir` is a symlink, peridiod logs a warning but does not change the mode of the target, and skips the log directory. Set the mode of the target yourself.
  * The deb and rpm packages set `/var/peridiod` to mode `0700` and `peridiod-state` to mode `0600`. Users other than root can no longer read `/var/peridiod/peridiod-state`.

* Enhancements
  * [SOC2] Encrypt cached bundle binaries at rest with AES-256-GCM. Firmware cached by legacy distribution updates is not encrypted. Each device has its own DEK, signed with the device key, so peridiod detects changes to the key at startup. Installers that need a file path get a decrypted temporary file. Streaming installers decrypt as they read.
  * [SOC2] Remove sensitive data from log output: signed URL query parameters, key material, PRNs, IP addresses, update payloads and PKCS#11 key IDs.
  * [SOC2] In production builds, peridiod uses `verify_peer` even when `peridio-config.json` sets `"verify": false`, and logs a warning.
  * [SOC2] peridiod stops at startup with a clear error when a certificate or key is missing or cannot be parsed. The error gives the field, the key pair source (`file`, `env`, `uboot-env` or `pkcs11`), the path or variable, and the reason.
  * [SOC2] Add TLS 1.3 for HTTP and WebSocket connections. TLS 1.2 is still supported.
  * [SOC2] For bundle binary downloads, the downloader checks the SHA-256 hash and the size while it receives the data. The hash check is skipped for resumed downloads. The size check still applies. Legacy distribution firmware downloads do not get these checks, because the distribution payload has no hash.
  * [SOC2] At startup, peridiod checks that `cache_dir` and `{cache_dir}/log` have mode `0700` and belong to the user that runs peridiod. It logs a warning if they do not, and corrects the mode. For a symlinked `cache_dir`, peridiod checks the path but does not change its mode, and skips the log directory.
  * [SOC2] Set `/var/peridiod` to mode `0700` and `peridiod-state` to mode `0600` in the deb and rpm packages.
  * [Core] Failed firmware downloads log the S3 error code (for example `ExpiredToken`) with the HTTP status. peridiod reads and parses the body of a failed response, and never uses it as firmware data. The `fatal_http_error` download event has the parsed error as a fourth element.
  * [Distributions] Refresh expired firmware download URLs. When a download fails because its signed URL has expired (S3 `ExpiredToken` or `Request has expired`), peridiod rejoins the device channel to get the pending update with a new signed URL. It then continues from the bytes it already has, in streamed, cached and parallel downloads. The rejoin reports the firmware being downloaded (`currently_downloading_uuid`), so the cloud does not count it as another update attempt. Configure with `distributions_url_refresh_max_attempts` (default `3`) and `distributions_url_refresh_wait_ms` (default `5000`). The wait is for the first attempt and doubles for each attempt, up to 60s. A value that is not a non-negative integer uses the default, with a warning. Other 4xx errors still stop the update. A new URL that arrives for the firmware being downloaded is kept for later resumes.
  * [Distributions] When the device channel closes unexpectedly during a firmware download, for example because the cloud channel process crashes, it rejoins with `currently_downloading_uuid` set. It already did this on connect.

* Bug fixes
  * [Core] If the DEK files are damaged or incomplete, for example after a power loss at the first start, peridiod makes a new DEK, removes the cached files encrypted with the old DEK, and downloads them again. Before, peridiod stopped and systemd restarted it again and again. DEK files are now written atomically.
  * [Core] Bundle binary downloads and single-connection firmware downloads use the network interface that the network monitor selected, the same as the cloud connection. Before, they used the default route and could stop when that interface lost its connection. Parallel firmware downloads (`distributions_download_parallel_count` greater than 1) still use the default route.
  * [Network Monitor] Update `peridio_net_mon` to fix a memory leak in the `if_monitor` process. On devices with frequent network interface changes, its memory grew to about 200 MB after 40 to 50 days.
  * [Distributions] A firmware download no longer crashes the distribution server when fwup exits early (for example because it refuses the firmware) while chunks are still arriving. Before, the server restarted without the firmware it was downloading, so the next channel join reported none.
  * [Distributions] When parallel chunk downloads stop after an HTTP error, the parallel downloader no longer crashes if a chunk has already exited. Before, this could prevent the error from being reported.

* Security
  * [Core] Update `mint`, `tesla`, `req`, `hpax`, `plug`, `plug_cowboy`, `cowboy` and `cowlib` to releases that fix published advisories (for example, memory exhaustion and response smuggling in `mint`). Remove the unused `hackney` dependency, which had six advisories.
  * [Core] Update `plug_crypto` to 2.2.1 for EEF-CVE-2026-105963.
  * [Core] Update the test-only dependencies `cowboy` to 2.21.0, `cowlib` to 2.22.0, `plug` to 1.20.4 and `ranch` to 2.4.0 for EEF-CVE-2026-115701, EEF-CVE-2026-113431 and EEF-CVE-2026-120287. `cowlib` 2.22.0 also fixes CVE-2026-43966 and CVE-2026-43969, so `hex.audit` no longer ignores any advisories. These packages are not part of the peridiod release.

## 3.4.1

* Bug fixes
  * [Core] Update debian installer to change directories before installing for wider apt support

## 3.4.0

* Enhancements
  * [Distributions] Backported configurable sync and reboot commands to distribution updates. The `reboot_cmd`, `reboot_opts`, `reboot_sync_cmd`, and `reboot_sync_opts` configuration options are now respected by distribution (FWUP-based) updates, matching the existing behavior in releases.

## 3.3.2

* Bug fixes
  * [Build] Switched ARM64 CI builds to use GitHub-hosted runners

## 3.3.1

* Bug fixes
  * [Build] Fixed CI container builds failing due to `.tool-versions` conflict

## 3.3.0

* Enhancements
  * [Core] Added `avocado-os` and `avocado-ext` binary installers for Avocado platform support
  * [Core] Added support for verifying raw and hex-encoded binary signatures
* Bug fixes
  * [Core] Fixed download failure handling where fatal HTTP errors (4xx/5xx) could cause supervisor restart loops with stale URLs
  * [Core] Fixed various parallel downloader reliability and recovery issues

## 3.2.2

* Bug fixes
  * [Core] Debian installer ensures the file has a .deb extension

## 3.2.1

* Bug fixes
  * [Network Monitor] Fixed lack of backoff strategy in certain network reconnect scenarios

## 3.2.0

* Enhancements
  * [Core] Added opt-in distribution firmware download caching, resumption, and parallel downloading
* Bug fixes
  * [Network Monitor] Fixed potential crash in some status change scenarios

## 3.1.5

* Bug fixes
  * [Core] Allow PKCS#11 public certificate to be passed as a .pem file
    by specifying `certificate_path`
  * [Core] Fixed crash when download cache signing key uses an HSM

## 3.1.4

* Bug fixes
  * [Core] Fixed file installer cleanup of old files
  * [Core] Fixed failure of install completion to stamp cached file
  * [Ubuntu] Fixed default locations for certificate key paths

## 3.1.4-rc.1

* Bug fixes
  * [Core] Fixed file installer cleanup of old files
  * [Core] Fixed failure of install completion to stamp cached file
  * [Ubuntu] Fixed default locations for certificate key paths

## 3.1.3

* Bug fixes
  * [Core] Fixed persisted state can become corrupted when performing `get_and_update`

## 3.1.2

* Bug fixes
  * [Ubuntu | Red Hat] Updated peridiod deb / rpm packages to include additional dependency recommends for remote access tunnels.
  * [Ubuntu | Red Hat] When installing Peridiod for the first time from deb / rpm package default peridio_vsn_current to 0.1.0. If you would like installs provisioned with this version to adopt into the release graph, configure your first build in the graph with a version requirement of `~> 0.1` or similar

## 3.1.1

* Bug fixes
  * [Network Monitor] Updated internet host list to monitor peridio infrastructure over 443 to closely represent "healthy" conditions.
    Previously, internet connectivity health was determined from checks on port 50 to common internet dns server addresses. This would yield false results.

## 3.1.0

* Enhancements
  * [Network Monitor] Added network monitoring options for devices with multi-wan connected network interfaces. Linux will route requests to the internet using the route with the lowest metric. If the default route with the lowest metric is unable to access the internet but other interfaces can, we should try to use those other interfaces. This feature enables peridiod to monitor a specified list of priority network interfaces for connectivity. It will bind network communications to a prioritized route and fail over if it no longer can connect to the internet.

  Add the following to your peridio config to enable:

  ```json
  "network_monitor": {
    ["eth0", "eth1", {"ppp0": {"disconnect_on_higher_priority": true}}]
  }
  ```

    * The list is in order of highest priority to lowest priority.
    * It can contain `string` network device names, or, an object with a single key of the interface name and options `{"ppp0": {}}`
    * Specifying the option `"disconnect_on_higher_priority": true` will forcefully disconnect from that interface when a higher priority interface becomes * available. This is helpful for preventing long lived socket connections from persisting on metered data links like cellular.
    * In the example above, if we are bound to `eth1` and `eth0` regains connectivity to the internet, we will not disconnect from eth1

  * [Change Plans] The underlying binary installer engine has been rewritten to prepare support for complex bundle installation cases such as
    * Inter-bundle binary dependencies
    * Custom lifecycle script execution
    * Better handling of sequential and parallel installers
    * Multi-stage updates that require multiple update reboots

* Bug fixes
  * Fixes issue installing multiple binaries in a bundle in parallel using installers that only support sequential execution
    * Affected installers: `swupdate`, `dpkg`, `apt`, `opkg`
  * Fixes issue where installers that can only install from path would not cache the binary before running the installer
    * Affected installers: `swupdate`, `dpkg`, `apt`, `opkg`

## 3.0.1

* Bug fixes
  * [Bundles] Fix issue with bundle update resolution where all binaries may be installed instead of only binaries that are not installed.

## 3.0.0

Added Support for Bundle Distributions

**Backwards compatible with firmware deployments**

### Added `peridiod` config keys introduced:

* `update_poll_enabled`: true | false
* `update_poll_interval`: the interval in ms to automatically check for updates
* `update_resume_max_boot_count`: Max restart / reboots before failing an resumed bundle install. Defaults to `10`
* `cache_dir`: a writable path where `peridiod` can store release metadata
* `targets`: A list of string target names for peridiod to install as part of a release update
* `trusted_signing_keys`: A list of base64 encoded ed25519 public signing key strings
* `reboot_delay`: Number of milliseconds to wait before rebooting the system Defaults to 5000.
* `reboot_cmd`: The system reboot command. Defaults `reboot`
* `reboot_opts`: Extra args to be passed to the reboot command. Defaults `[]`
* `reboot_sync_cmd`: The system sync command to force filesystem writes. Defaults `sync`
* `reboot_sync_opts`: Extra args to be passed to the sync command. Defaults `[]`
* `cache_log_enabled`: Enable writing logs to the cache_dir. Default `true`
* `cache_log_max_bytes`: Max bytes for log file storage. Default `10485760` (10mb)
* `cache_log_max_files`: Max number of rotating log files to store. Default `5`
* `cache_log_compress`: Compress logs on rotation. Default `true`
* `cache_log_level`: Default `debug` Options `debug` | `info` | `warning` | `error`

More information can be found in the [Peridiod Configuration docs](https://docs.peridio.com/integration/linux/peridiod/configuration)

### U-Boot Environment additions

peridiod releases will track and expose release metadata in the uboot environment under the following new keys.

**If you are using UBoot environment variable whitelisting features in your bootloader it is important that these values be added.**

* `peridio_via_current`: the PRN of the current installed release or bundle override
* `peridio_via_previous`: the PRN of the previous installed release or bundle override
* `peridio_via_progress`: the PRN of the release or bundle override in progress
* `peridio_vsn_current`: the semantic version of the current installed release
* `peridio_vsn_previous`: the semantic version of the previous installed release
* `peridio_vsn_progress`: the semantic version of the release in progress
* `peridio_bin_current`: an concatenated key / value paired encoded string of `<binary_id><custom_metadata_sha256_hash>` internally used to diff installed binaries from bundle to bundle
* `peridio_bin_previous`: an concatenated key / value paired encoded string of `<binary_id><custom_metadata_sha256_hash>` internally used to diff installed binaries from bundle to bundle
* `peridio_bin_progress`: an concatenated key / value paired encoded string of `<binary_id><custom_metadata_sha256_hash>` internally used to diff installed binaries from bundle to bundle
* `peridio_bun_current`: the PRN of the current installed bundle
* `peridio_bun_previous`: the PRN of the previous installed bundle
* `peridio_bun_progress`: the PRN of the bundle install in progress
* `peridio_bc_progress`: Boot / restart counter for peridiod for in progress bundle installation resumption
* `peridio_bc_current`: Reserved for future use

More information can be found in the [Peridiod Configuration docs](https://docs.peridio.com/integration/linux/peridiod/configuration)

### Installing Bundles and Binaries

Releases allow greater control and flexibility to managing devices in the field. You can package and bundle many binaries with a release enabling workflows for use in embedded products, empowering app stores, and managing connected peripheral device firmware. It offers advanced deployment options for scheduled and phased rollouts.

To use releases, binaries must be configured to use an installer. An Installer is a module that can handle the last mile of deploying your binary onto your device. The following installer modules are currently supported:

  * `fwup`: Binary in the (fwup)[https://github.com/fwup-home/fwup] format.
  * `file`: Writes individual files to a writeable location on the system.
  * `deb`: (Debian package manager)[https://www.debian.org/doc/manuals/debian-faq/pkg-basics.en.html] install format.
  * `rpm`: (RPM Package manager)[https://rpm.org/] install format.
  * `opkg`: (OPkg Package manager)[https://openwrt.org/docs/guide-user/additional-software/opkg] installer format.
  * `swupdate`: (SWUpdate)[https://sbabic.github.io/swupdate/swupdate.html] package format.


See the [Peridiod Packaging Updates integration docs](https://docs.peridio.com/integration/linux/peridiod/updates) for more information.

## 3.0.0-rc.7

* Enhancements
  * Full support for installing via bundle overrides and releases in cohort workflows
  * Improved log messaging
* Bug fixes
  * Fixed issue with Cache downloader appending to existing cache file instead of starting over on restart. This was causing the cache download file to fail signature checks and grow the cache to unreasonable size.
  * Allow custom_metadata installer_opts key to be optional. Caused Installer process to crash if omitted.

## 3.0.0-rc.6

* Bug fixes
  * Fix issues with `swupdate`, `deb`, `apt`, and `opkg` installers writing intermediate files outside peridiod cache dir.
  * Improved error handling for responses from release server check for update when a device is not in a cohort.
  * Improved error handling for erroneous responses from the release server.
  * Fixed issue with release server crashing peridiod on start if `release_poll_enabled` is enabled and the server responds abnormally.
  * Improvements to installers for verifying system executable dependencies are present.
  * Trim plain text from the preamble of certificates in ubootenv and env. This was causing `SERVER ALERT: Fatal - Handshake Failure`.
  * Remote Access Tunnels: Fix issue where CIDR and Port negotiation may fail if a tunnel is in the process of closing when the system is queried for used resources.

## 3.0.0-rc.5

* Enhancements
  * Support for migrating from v2 to v3 peridiod
  * Binary Installers
    * Added swupdate installer
    * Added opkg installer
* Bug fixes
  * Improved error handling for releases and installers. If an installer fails with an error, the installer will be stopped and the remainder of the release will be halted. The device will continue to report it is on the previous release
  * Store binary metadata in the cache with the custom_metadata_hash in its path

## 3.0.0-rc.4

* Bug fixes
  * Prevent release server from applying another release if one is in progress
  * Bump erlexec to latest to fix compilation issues on Apple Silicon

## 3.0.0-rc.3

* Bug fixes
  * Allow `nil` for release version data in device API headers

## 3.0.0-rc.2

* Enhancements
  * Added support for deb and rpm package installers

* Bug fixes
  * Fixed issues in checking for release logic for releases

## 3.0.0-rc.1

* Bug fixes
  * Update systemd peridiod.service to point to /usr/lib/peridiod
  * Allow `release_poll_interval` to be configured from PERIDIO_CONFIG_FILE

## 3.0.0-rc.0

**This is a major update and this release should be thoroughly tested.**

Add support for Peridio Cloud Releases

Peridio Releases allow you greater flexibility in how you manage the content installed on your device.

### Config

New `peridiod` config keys introduced:

* `release_poll_enabled`: true | false
* `release_poll_interval`: the interval in ms to automatically check for updates
* `cache_dir`: a writable path where `peridiod` can store release metadata
* `targets`: A list of string target names for peridiod to install as part of a release update
* `trusted_signing_keys`: A list of base64 encoded ed25519 public signing key strings

### Installers

Peridiod now has a concept of "Installers", initially supported installer types are `file` and `fwup`. When using releases, you will have to use the `custom_metadata` of a binary, artifact version, or artifact to instruct peridiod how to install the binary content. Here is an example of what custom metadata for installers would look like:

fwup

```json
{
  "installer": "fwup",
  "installer_opts": {
    "devpath": "/dev/mmcblk0",
    "extra_args": [],
    "env": {}
  },
  "reboot_required": true
}
```

file

```json
{
  "installer": "file",
  "installer_opts": {
    "name": "my_file.txt",
    "path": "/opt/my_app",
  },
  "reboot_required": false
}
```

The custom metadata will need to configured on a Binary, Artifact Version, or Artifact record. You can add this custom metadata to these records using Peridio CLI v0.22.0 or later.

### U-Boot Environment additions

peridiod releases will track and expose release metadata in the uboot environment under the following new keys

* `peridiod_rel_current`: the PRN of the current installed release
* `peridiod_rel_previous`: the PRN of the previous installed release
* `peridiod_rel_progress`: the PRN of the release in progress
* `peridiod_vsn_current`: the semantic version of the current installed release
* `peridiod_vsn_previous`: the semantic version of the previous installed release
* `peridiod_vsn_progress`: the semantic version of the release in progress
* `peridiod_bin_current`: an concatenated key / value paired encoded string of `<binary_id><custom_metadata_sha256_hash>` internally used to diff installed binaries from release to release

### Preparing a release

Peridiod will track installed binaries from release to release by updating the `peridio_bin_current` value in the u-boot-env. When burning in a device firmware for the first time, you can pre-compute this field value with information about the supplied binaries by constructing a concatenated string according to the field specifications. This will prevent peridiod from installing binaries unnecessarily on first boot.

### Release Install

The release server will check for an update from Peridio Cloud a the designated interval. When an update is available, the release server will immediately cache the release metadata to the cache_dir and begin processing the release. Currently, the release server is configured to install an update once it is available. This behavior will change before public release and instead be routed through the update client module. The release server will apply an update in the following order:

* Validate artifact signatures' public key values have been signed by a public key in `trusted_signing_keys`
* Filter the Binaries by uninstalled with a target listed in the `targets` list
* Install Binaries
  * Initialize a Download with an Installer
  * Begin Download (Download Started Event)
  * Download chunks (Download Progress Events)
  * Finish Download (Download Finished Event)
  * Validate hash (during stream)
  * Installer applied (Binary Applied)
  * Update Binary status to complete
* Update Release status to complete

When peridiod installs a release, it will accumulate `reboot_required` and trigger a reboot once all binaries have finished the installation process if any `reboot_required` is true.

See the [Peridio Docs](https://docs.peridio.com/) for more information on configuring Releases for your organization.
## 2.6.2

* Bug fixes
  * Skip Remote Acess Tunnel sync if disabled
  * Force files writes to be synced to disk as they are written to the cache
  * Handle corrupt cached metadata in wireguard config parsing

## 2.6.1

* Bug fixes
  * Update erlexec to revert docs change which broke backwards compatability with > OTP 27

## 2.6.0

* Enhancements
  * Remote Access Tunnels
    * Tunnels that are unknown will be closed and cleaned up
    * Tunnels that are requested while the device was offline will configure and open
    * Tunnels that are known will be resumed
    * Tunnels that are expected to be open but are missing configurations / interfaces will be closed

    This also adds support for configuring a persistent `data_dir` where you want to write tunnel interface configurations in the peridio config. By specifying a persistent location for configurations, tunnels will resume even after device reboots.

    ```json
    "remote_access_tunnels": {
        "enabled": true,
        "data_dir": "/etc/peridiod"
      },
    ```

## 2.5.4

* Enhancement
  * Add support for extending tunnels
* Bug fixes
  * Account for reserved tunnel IPs to prevent a race condition between
    wireguard and subsequent calls to `Peridio.RAT.Network.available_cidrs`

## 2.5.3

* Bug fixes
  * Add additional safety around app start so errors can be presented
  * Fix remote_shell to support Alpine Linux

## 2.5.2

* Enhancement
  * Update `key_pair_source` modules `env` and `uboot` to try to decode base64 values

## 2.5.1

* Bug fixes
  * Device was unable to call tunnel update api properly.

## 2.5.0

* Enhancements
  * Add support for choosing between IEx and getty remote shell
    * `remote_iex: true | false`: Enable / disable the remote console using IEx shell. Useful for Nerves based applications. Setting this to true will take precedence over `remote_shell`.
    * `remote_shell: true | false`. Enable / disable the remote console using a terminal Getty. Useful for all other embedded linux based systems. Requires `socat` to be available on the target.
  * Add support for Remote Access Tunnels. Using this feature will require a Peridio Cloud account with the feature enabled. Contact support@peridio.com for more information.
  * Added support for configuring `peridiod` as an elixir dependency. This is useful if you are consuming `peridiod` as a dependency in a Nerves based application.
  * Configuration will default to reasonable default values if they are unspecified.
  * Added config key `fwup_env: {"KEY": "value", "KEY2": "value2"}`. These key value pairs will be exported into the environment that `fwup` is applied in. This is useful if you need to pass extra arguments passed through the environment.
  * Added config key `fwup_extra_args: ["--unsafe"]`. Useful if you need to pass extra args to `fwup` such as the `--unsafe` flag.

## 2.4.2

* Bug fixes
  * Filter out characters that are not UTF8 before serializing the console.

## 2.4.1

* Enhancements
  * mix release no longer builds a tar into the release directory.

## 2.4.0

* Enhancements
  * Update remote console to present a full getty terminal instead of IEx.

## 2.3.1

* Bug fixes
  * Fixed remote console connectivity issues

## 2.3.0

* Enhancements
  * Add `uboot-env` node configuration for pulling pem encoded x509 certificate
    and private key pair in the U-Boot Environment.

    Example:

    ```json
    "key_pair_source": "uboot-env",
    "key_pair_config": {
      "private_key": "peridio_identity_private_key",
      "certificate": "peridio_identity_certificate"
    }
    ```

## 2.2.0

* Updated default retry parameters to accommodate slow connections like
  NB-IoT 1
* Enhanced debug logging

## 2.1.0

* Updates
  * `PERIDIOD_INCLUDE_ERTS_DIR` is now `MIX_TARGET_INCLUDE_ERTS`
    Change environment variable to be friendly to yocto buikds.
    If you are building peridiod outside yocto, you will need to
    update your build scripts to use the new variable.

## 2.0.1

* Bug Fixes
  * Fix support for using peridiod with Nerves targets
* Enhancements
  * Default the KVBackend to use UBootEnv.

## 2.0.0

* Enhancements
  * Remove dependency on nerves and nerves_hub
  * Add support for Peridio U-Boot environment key names

## 1.1.0

* Enhancements
  * Updated configurator with key_pair_config to allow using pkcs11 or file

Example node settings for different key pair sources:

File:

```elixir
"key_pair_source": "file",
"key_pair_config": {
  "private_key_path": "/etc/peridiod/device-key.pem",
  "certificate_path": "/etc/peridiod/device-cert.pem"
}
```

PKCS11:

```elixir
"key_pair_source": "pkcs11",
"key_pair_config": {
  "key_id": "pkcs11:token=MCHP;object=device;type=private",
  "cert_id": "pkcs11:token=MCHP;object=device;type=cert"
}
```

## 1.0.0

Initial release
