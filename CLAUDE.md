# node_exporter_apt

Installs a systemd timer + bash script that writes APT update metrics to the Prometheus node exporter textfile collector. Targets the Debian/Ubuntu `prometheus-node-exporter` package by default; custom node_exporter installs are configured with env vars.

## Key paths
- `install.sh` — installer script (run as root); the exporter script, service and timer are heredocs inside it
- `/usr/local/bin/node-patch-status.sh` — installed exporter script
- `/var/lib/prometheus/node-exporter/node-patch-status.prom` — output metrics file (`$EXPORTER_DIR`, package mode)
- `/etc/systemd/system/node-patch-status.service` — oneshot service
- `/etc/systemd/system/node-patch-status.timer` — 30min timer (OnBootSec=5m)
- `/var/lib/prometheus/node-exporter` — package default textfile dir (root:root 755, shipped by the package); `prometheus-node-exporter-collectors` writes `apt.prom`, `nvme.prom` there as root
- `/etc/systemd/system/<NODE_EXPORTER_SERVICE>.service.d/{user,textfile}.conf` — custom mode only: drop-ins on the node exporter service

## Design
- The Debian/Ubuntu package build defaults `--collector.textfile.directory` to `/var/lib/prometheus/node-exporter` (see `prometheus-node-exporter --help` and `/usr/share/doc/prometheus-node-exporter/README.textfile`); upstream's default is empty. So package mode writes there and never touches `prometheus-node-exporter.service`: no drop-ins, no restart
- Two modes, chosen by `NODE_EXPORTER_BIN`:
  - empty (default) = package mode: `NODE_EXPORTER_SERVICE=prometheus-node-exporter`, `EXPORTER_DIR=/var/lib/prometheus/node-exporter`
  - set = custom mode: defaults `NODE_EXPORTER_SERVICE=node_exporter`, `EXPORTER_DIR=/var/lib/node_exporter/textfile_collector`; creates `NODE_EXPORTER_USER`/`GROUP` (`node_exporter`), writes `user.conf`, and (if `ENABLE_TEXTFILE_COLLECTOR=1`, default) `textfile.conf` with `ExecStart=$NODE_EXPORTER_BIN $NODE_EXPORTER_ARGS --collector.textfile.directory=$EXPORTER_DIR`, then restarts the service. `NODE_EXPORTER_ARGS` defaults to `--collector.systemd --collector.processes`
- Fails before changing anything if `NODE_EXPORTER_SERVICE` doesn't exist (package mode always; custom mode unless `ENABLE_TEXTFILE_COLLECTOR=0`). Warns if package mode gets a non-default `EXPORTER_DIR`
- The timer service runs as root (needed to write the root-owned dir) but sandboxed: `ProtectSystem=strict`, `ReadWritePaths=$EXPORTER_DIR`, `CapabilityBoundingSet=` (no caps, so no DAC override: the dir must be root-owned), `PrivateNetwork=true`, `NoNewPrivileges`, `ProtectHome`, `PrivateTmp`. It gets `EXPORTER_DIR` via `Environment=`
- `EXPORTER_DIR` is created and forced to root:root 755 on every run (matches the package dir); the metrics file is 644
- The exporter script omits `node_reboot_required` if another `.prom` in `EXPORTER_DIR` already exports it (collectors' `apt.prom` does). Two files exporting one metric make node_exporter log a duplicate-metric error every scrape and set `node_textfile_scrape_error 1`
- apt is run with `-o Dir::Bin::ischroot=/bin/false`: inside the service's mount namespace (`ProtectSystem`/`PrivateTmp`/`ProtectHome`) `ischroot` reports a chroot, and apt then ignores Ubuntu phased updates, so the count would include upgrades `apt upgrade` holds back. Testing the script outside systemd won't show this; use `systemd-run --wait --pipe -p ProtectSystem=strict ...`

## Running the installer
```bash
bash /opt/node_exporter_apt/install.sh
```

Custom install example:
```bash
NODE_EXPORTER_BIN=/opt/node_exporter/node_exporter bash install.sh
```

## Metrics exported
- `node_updates_pending` — packages `apt-get -s upgrade` would install (`Inst` lines; excludes kept-back/phased)
- `node_security_updates_pending` — `Inst` lines whose origin (the part from `(`) mentions "security" (heuristic). Don't count `Conf` lines: they repeat the origin and double the count
- `node_apt_cache_age_seconds` — age of local APT cache (-1 if unknown)
- `node_patch_check_timestamp` — unix epoch of last successful check
- `node_reboot_required` — 1 if /var/run/reboot-required exists, else 0; omitted when another textfile in the dir already exports it

## Verifying
```bash
systemctl status node-patch-status.timer
systemctl status node-patch-status.service
cat /var/lib/prometheus/node-exporter/node-patch-status.prom
curl -s http://localhost:9100/metrics | grep -E 'node_updates|node_textfile_scrape_error'
```

Testing without root: copy `install.sh`, sed `/etc/systemd/system` and `/usr/local/bin` to a temp root, stub `systemctl`/`chown`/`groupadd`/`useradd` on `PATH`, set `EXPORTER_DIR` to a temp dir. To check textfile behaviour, run `/usr/bin/prometheus-node-exporter --web.listen-address=127.0.0.1:<port>` (add `--collector.textfile.directory=<dir>` for a test dir) and curl it.
