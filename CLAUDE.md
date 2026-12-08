# node_exporter_apt

Installs a systemd timer + bash script that writes APT update metrics to the Prometheus node exporter textfile collector. Targets the Debian/Ubuntu `prometheus-node-exporter` package by default; custom node_exporter installs are configured with env vars.

## Key paths
- `install.sh` — installer script (run as root); the exporter script, service and timer are heredocs inside it
- `/usr/local/bin/node-patch-status.sh` — installed exporter script
- `/var/lib/prometheus/node-exporter/prom.d/node-patch-status.prom` — output metrics file (`$EXPORTER_DIR`)
- `/etc/systemd/system/node-patch-status.service` — oneshot service
- `/etc/systemd/system/node-patch-status.timer` — 30min timer (OnBootSec=5m)
- `/etc/systemd/system/<NODE_EXPORTER_SERVICE>.service.d/{user,textfile}.conf` — drop-ins on the node exporter service
- `/usr/bin/prometheus-node-exporter` — package binary; `/etc/default/prometheus-node-exporter` holds its `ARGS`
- `/var/lib/prometheus/node-exporter` — package default textfile dir; `prometheus-node-exporter-collectors` writes `apt.prom`, `nvme.prom` there

## Design
- Two modes, chosen by `NODE_EXPORTER_BIN`:
  - empty (default) = package mode: `textfile.conf` sets `ExecStart=/usr/bin/prometheus-node-exporter $ARGS --collector.textfile.directory=...` (keeps `$ARGS` literal for systemd)
  - set = custom mode: `ExecStart=$NODE_EXPORTER_BIN $NODE_EXPORTER_ARGS --collector.textfile.directory=$EXPORTER_DIR`
- Env vars: `EXPORTER_DIR` (default `/var/lib/prometheus/node-exporter/prom.d`), `NODE_EXPORTER_SERVICE` (`prometheus-node-exporter`), `NODE_EXPORTER_BIN` (empty), `NODE_EXPORTER_ARGS` (`--collector.systemd --collector.processes`, custom mode only), `NODE_EXPORTER_USER` / `NODE_EXPORTER_GROUP` (`prometheus`), `ENABLE_TEXTFILE_COLLECTOR` (`1`; `0` skips `textfile.conf` and the restart)
- Fails before changing anything if `NODE_EXPORTER_SERVICE` doesn't exist (unless `ENABLE_TEXTFILE_COLLECTOR=0`)
- User/group are created if missing; the timer service runs as them
- `EXPORTER_DIR` is created and forced to `USER:GROUP` mode 750 on every run
- `--collector.textfile.directory` replaces the package default dir, so in package mode both dirs are passed when the binary's `--help` marks the flag `repeatable` (1.10 does); otherwise warn
- `TEXTFILE_DIRS` (dirs the exporter reads) is passed to the timer service; the exporter script omits `node_reboot_required` if another `.prom` in those dirs already exports it (collectors' `apt.prom` does). Two files exporting one metric make node_exporter log a duplicate-metric error every scrape and set `node_textfile_scrape_error 1`
- The timer service gets `EXPORTER_DIR` via `Environment=`; `ProtectSystem=strict` with `ReadWritePaths=$EXPORTER_DIR`
- apt is run with `-o Dir::Bin::ischroot=/bin/false`: inside the service's mount namespace (`ProtectSystem`/`PrivateTmp`/`ProtectHome`) `ischroot` reports a chroot, and apt then ignores Ubuntu phased updates, so the count would include upgrades `apt upgrade` holds back. Testing the script outside systemd won't show this; use `systemd-run --wait --pipe -p User=prometheus -p ProtectSystem=strict ...`

## Running the installer
```bash
bash /opt/node_exporter_apt/install.sh
```

Custom install example:
```bash
NODE_EXPORTER_SERVICE=node_exporter NODE_EXPORTER_BIN=/opt/node_exporter/node_exporter \
NODE_EXPORTER_USER=node_exporter NODE_EXPORTER_GROUP=node_exporter \
EXPORTER_DIR=/var/lib/node_exporter/textfile_collector bash install.sh
```

## Metrics exported
- `node_updates_pending` — packages `apt-get -s upgrade` would install (`Inst` lines; excludes kept-back/phased)
- `node_security_updates_pending` — `Inst` lines whose origin (the part from `(`) mentions "security" (heuristic). Don't count `Conf` lines: they repeat the origin and double the count
- `node_apt_cache_age_seconds` — age of local APT cache (-1 if unknown)
- `node_patch_check_timestamp` — unix epoch of last successful check
- `node_reboot_required` — 1 if /var/run/reboot-required exists, else 0; omitted when another textfile already exports it

## Verifying
```bash
systemctl status node-patch-status.timer
systemctl status node-patch-status.service
systemctl cat prometheus-node-exporter    # check textfile.conf drop-in
cat /var/lib/prometheus/node-exporter/prom.d/node-patch-status.prom
curl -s http://localhost:9100/metrics | grep -E 'node_updates|node_textfile_scrape_error'
```

Testing without root: copy `install.sh`, sed `/etc/systemd/system` and `/usr/local/bin` to a temp root, stub `systemctl`/`chown`/`groupadd`/`useradd` on `PATH`, set `EXPORTER_DIR` to a temp dir. To check textfile behaviour, run `/usr/bin/prometheus-node-exporter --web.listen-address=127.0.0.1:<port>` with the same `--collector.textfile.directory` flags and curl it.
