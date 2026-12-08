# node_exporter_apt

A Prometheus node exporter add-on that publishes APT patch status (pending updates, security updates, cache age, reboot required) through the textfile collector.

The installer runs as root. The check itself runs every 30 minutes as the node exporter's unprivileged user. It uses `apt-get -s upgrade` (a simulation), so it never changes the system.

- Works with the Debian/Ubuntu `prometheus-node-exporter` package by default
- Supports a custom node_exporter install through environment variables
- Uses a systemd timer and a hardened oneshot service
- Safe to re-run

## Install

Run as root:

```
sudo bash install.sh
```

With the defaults, the installer:

- Creates the `prometheus` user and group if they don't exist (the package normally creates them)
- Creates `/var/lib/prometheus/node-exporter/prom.d` and sets it to `prometheus:prometheus`, mode `750`, on every run
- Installs `/usr/local/bin/node-patch-status.sh` plus `node-patch-status.service` and `node-patch-status.timer`
- Adds the systemd drop-in `/etc/systemd/system/prometheus-node-exporter.service.d/textfile.conf`, which adds `--collector.textfile.directory` to the exporter's command line, then restarts `prometheus-node-exporter`
- Starts the timer and runs the first check

The drop-in keeps any flags set in `ARGS` in `/etc/default/prometheus-node-exporter`.

### Textfile directories

Passing `--collector.textfile.directory` replaces the package's default directory, `/var/lib/prometheus/node-exporter`. The `prometheus-node-exporter-collectors` package writes `apt.prom`, `nvme.prom` and others there. If the installed exporter accepts the flag more than once (it does in 1.10), the installer passes both directories so those metrics keep working. On older exporters that accept the flag only once, the installer prints a warning and only `prom.d` is read.

### Custom node_exporter install

Set `NODE_EXPORTER_BIN` to switch to custom mode, and override whatever else differs:

```
sudo NODE_EXPORTER_SERVICE=node_exporter \
     NODE_EXPORTER_BIN=/opt/node_exporter/node_exporter \
     NODE_EXPORTER_USER=node_exporter NODE_EXPORTER_GROUP=node_exporter \
     EXPORTER_DIR=/var/lib/node_exporter/textfile_collector \
     bash install.sh
```

In custom mode the drop-in replaces the service's start command with:

```
$NODE_EXPORTER_BIN $NODE_EXPORTER_ARGS --collector.textfile.directory=$EXPORTER_DIR
```

Any flags your service already had must be listed in `NODE_EXPORTER_ARGS`.

### Settings

| Variable | Default | Purpose |
|---|---|---|
| `EXPORTER_DIR` | `/var/lib/prometheus/node-exporter/prom.d` | Directory the metrics file is written to |
| `NODE_EXPORTER_SERVICE` | `prometheus-node-exporter` | systemd unit that gets the drop-ins |
| `NODE_EXPORTER_BIN` | *(empty)* | Custom node_exporter binary. Setting it switches to custom mode |
| `NODE_EXPORTER_ARGS` | `--collector.systemd --collector.processes` | Custom mode only: flags for the new start command |
| `NODE_EXPORTER_USER` / `NODE_EXPORTER_GROUP` | `prometheus` | User and group for the check and the exporter. Created if missing |
| `ENABLE_TEXTFILE_COLLECTOR` | `1` | Set to `0` to leave the exporter's start command alone |

The installer also writes a `user.conf` drop-in so the exporter service runs as `NODE_EXPORTER_USER`. It stops before changing anything if `NODE_EXPORTER_SERVICE` doesn't exist, unless `ENABLE_TEXTFILE_COLLECTOR=0`.

To manage the flag yourself, run with `ENABLE_TEXTFILE_COLLECTOR=0` and add this to the exporter's command line:

```
--collector.textfile.directory=/var/lib/prometheus/node-exporter/prom.d
```

## Verify

```
systemctl status node-patch-status.timer
cat /var/lib/prometheus/node-exporter/prom.d/node-patch-status.prom
curl -s http://localhost:9100/metrics | grep -E 'node_updates_pending|node_textfile_scrape_error'
```

`node_textfile_scrape_error` should be `0`.

## Uninstall

These commands use the default settings. For a custom install, set `SVC` and `DIR` to the `NODE_EXPORTER_SERVICE` and `EXPORTER_DIR` you installed with.

```
SVC=prometheus-node-exporter
DIR=/var/lib/prometheus/node-exporter/prom.d

# Stop the timer and remove the patch check
sudo systemctl disable --now node-patch-status.timer
sudo rm -f /etc/systemd/system/node-patch-status.service \
           /etc/systemd/system/node-patch-status.timer \
           /usr/local/bin/node-patch-status.sh

# Remove this add-on's drop-ins from the node exporter service
sudo rm -f /etc/systemd/system/$SVC.service.d/textfile.conf \
           /etc/systemd/system/$SVC.service.d/user.conf
sudo rmdir --ignore-fail-on-non-empty /etc/systemd/system/$SVC.service.d
sudo systemctl daemon-reload
sudo systemctl restart $SVC

# Remove the metrics file, then the directory if nothing else is in it
sudo find $DIR -maxdepth 1 -name '*node-patch-status*' -delete
sudo rmdir --ignore-fail-on-non-empty $DIR
```

The commands only remove files the installer created. Other drop-ins on the service and other `.prom` files in `DIR` stay. After the restart, the node exporter goes back to the start command and user in its own unit file. The package exporter reads only `/var/lib/prometheus/node-exporter` again, so the prometheus-node-exporter-collectors metrics keep working.

The installer's user and group stay. Don't remove `prometheus`, because the package owns it. If the installer created a user for a custom install and nothing else uses it, remove it with `sudo userdel node_exporter`, then `sudo groupdel node_exporter` if the group is still there.

To check, `systemctl list-timers node-patch-status.timer` should list no timers, and `curl -s localhost:9100/metrics | grep -c node_updates_pending` should print `0`.

## Metrics

| Metric | Type | Description |
|---|---|---|
| `node_updates_pending` | gauge | Packages `apt-get upgrade` would upgrade now |
| `node_security_updates_pending` | gauge | Of those, packages whose origin mentions "security" (heuristic) |
| `node_apt_cache_age_seconds` | gauge | Age of the local APT cache in seconds, `-1` if unknown |
| `node_patch_check_timestamp` | gauge | Unix time of the last successful check |
| `node_reboot_required` | gauge | `1` if `/var/run/reboot-required` exists, else `0` |

`node_reboot_required` is left out when another `.prom` file the exporter reads already exports it. Two files exporting the same metric cause a duplicate-metric error on every scrape. The `prometheus-node-exporter-collectors` package's `apt.prom` exports it, with the same meaning.

## Compared with prometheus-node-exporter-collectors

The `prometheus-node-exporter-collectors` package has its own APT collector (`apt_info.py`, every 15 minutes) that writes `apt.prom`:

| This add-on | apt_info.py |
|---|---|
| `node_updates_pending` | `apt_upgrades_pending{origin,arch}`, which also counts upgrades held back by phasing or new dependencies. Not exported when nothing is pending |
| `node_security_updates_pending` | No direct equivalent. Filter `apt_upgrades_pending` on `origin=~".*-security.*"` |
| `node_apt_cache_age_seconds` | `apt_package_cache_timestamp_seconds` (a timestamp, not an age) |
| `node_patch_check_timestamp` | No direct equivalent. Use `node_textfile_mtime_seconds{file=~".*apt.prom"}` |
| `node_reboot_required` | `node_reboot_required` |
| — | `apt_upgrades_held`, `apt_autoremove_pending` |

This add-on needs nothing but bash and works with a custom node_exporter. apt_info.py needs Python and `python3-apt`, and gives a per-origin breakdown.
