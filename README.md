# node_exporter_apt

A Prometheus node exporter add-on that publishes APT patch status (pending updates, security updates, cache age, reboot required) through the textfile collector.

A systemd timer runs the check every 30 minutes. It uses `apt-get -s upgrade` (a simulation), so it never changes the system. Like the collectors in `prometheus-node-exporter-collectors`, it runs as root so it can write to the root-owned textfile directory, but it's sandboxed: the system is read-only apart from that directory, and it has no capabilities and no network.

- Works with the Debian/Ubuntu `prometheus-node-exporter` package with no changes to its service
- Supports a custom node_exporter install through environment variables
- Safe to re-run

## Install

Run as root:

```
sudo bash install.sh
```

With the defaults, the installer:

- Installs `/usr/local/bin/node-patch-status.sh` plus `node-patch-status.service` and `node-patch-status.timer`
- Writes the metrics to `/var/lib/prometheus/node-exporter/node-patch-status.prom`
- Starts the timer and runs the first check

The package exporter reads `/var/lib/prometheus/node-exporter` without any flags, so its service isn't changed or restarted. It's the same directory `prometheus-node-exporter-collectors` writes `apt.prom` and `nvme.prom` to. The installer stops before changing anything if `prometheus-node-exporter` isn't installed.

### Custom node_exporter install

Upstream node_exporter has no default textfile directory, so a custom install needs `--collector.textfile.directory`. Set `NODE_EXPORTER_BIN` to switch to custom mode:

```
sudo NODE_EXPORTER_BIN=/opt/node_exporter/node_exporter bash install.sh
```

In custom mode the installer:

- Creates the `node_exporter` user and group if they don't exist
- Adds a `user.conf` drop-in so `node_exporter.service` runs as that user
- Adds a `textfile.conf` drop-in that replaces the service's start command, then restarts the service:

  ```
  $NODE_EXPORTER_BIN $NODE_EXPORTER_ARGS --collector.textfile.directory=$EXPORTER_DIR
  ```

- Creates `/var/lib/node_exporter/textfile_collector`, owned by root with mode `755`, and writes the metrics there

Any flags your service already had must be listed in `NODE_EXPORTER_ARGS`. To manage the flag yourself, run with `ENABLE_TEXTFILE_COLLECTOR=0`.

### Settings

| Variable | Default | Purpose |
|---|---|---|
| `NODE_EXPORTER_BIN` | *(empty)* | Custom node_exporter binary. Setting it switches to custom mode |
| `NODE_EXPORTER_SERVICE` | `prometheus-node-exporter`, or `node_exporter` in custom mode | The node exporter's systemd unit |
| `EXPORTER_DIR` | `/var/lib/prometheus/node-exporter`, or `/var/lib/node_exporter/textfile_collector` in custom mode | Directory the metrics file is written to. Set to root ownership and mode `755` on every run |
| `NODE_EXPORTER_USER` / `NODE_EXPORTER_GROUP` | `node_exporter` | Custom mode only: user and group the exporter runs as. Created if missing |
| `NODE_EXPORTER_ARGS` | `--collector.systemd --collector.processes` | Custom mode only: flags for the new start command |
| `ENABLE_TEXTFILE_COLLECTOR` | `1` | Custom mode only: set to `0` to leave the service's start command alone |

If you change `EXPORTER_DIR` with the package exporter, the installer warns you, because the exporter won't read the new directory until you add `--collector.textfile.directory` to `ARGS` in `/etc/default/prometheus-node-exporter`.

## Verify

```
systemctl status node-patch-status.timer
cat /var/lib/prometheus/node-exporter/node-patch-status.prom
curl -s http://localhost:9100/metrics | grep -E 'node_updates_pending|node_textfile_scrape_error'
```

`node_textfile_scrape_error` should be `0`.

## Uninstall

Remove the timer, the service and the metrics file. With the package exporter, that's all, because the installer didn't change its service:

```
sudo systemctl disable --now node-patch-status.timer
sudo rm -f /etc/systemd/system/node-patch-status.service \
           /etc/systemd/system/node-patch-status.timer \
           /usr/local/bin/node-patch-status.sh \
           /var/lib/prometheus/node-exporter/node-patch-status.prom
sudo systemctl daemon-reload
```

For a custom install, set `DIR` to the `EXPORTER_DIR` you used. Then also remove the drop-ins and restart the exporter, which goes back to the start command and user in its own unit file. Remove the directory if nothing else is in it:

```
SVC=node_exporter
DIR=/var/lib/node_exporter/textfile_collector

sudo systemctl disable --now node-patch-status.timer
sudo rm -f /etc/systemd/system/node-patch-status.service \
           /etc/systemd/system/node-patch-status.timer \
           /usr/local/bin/node-patch-status.sh
sudo rm -f /etc/systemd/system/$SVC.service.d/textfile.conf \
           /etc/systemd/system/$SVC.service.d/user.conf
sudo rmdir --ignore-fail-on-non-empty /etc/systemd/system/$SVC.service.d
sudo systemctl daemon-reload
sudo systemctl restart $SVC
sudo find $DIR -maxdepth 1 -name '*node-patch-status*' -delete
sudo rmdir --ignore-fail-on-non-empty $DIR
```

The commands only remove files the installer created. Other drop-ins on the service and other `.prom` files in the directory stay. If nothing else uses the `node_exporter` user, remove it with `sudo userdel node_exporter`, then `sudo groupdel node_exporter` if the group is still there.

To check, `systemctl list-timers node-patch-status.timer` should list no timers, and `curl -s localhost:9100/metrics | grep -c node_updates_pending` should print `0`.

## Metrics

| Metric | Type | Description |
|---|---|---|
| `node_updates_pending` | gauge | Packages `apt-get upgrade` would upgrade now |
| `node_security_updates_pending` | gauge | Of those, packages whose origin mentions "security" (heuristic) |
| `node_apt_cache_age_seconds` | gauge | Age of the local APT cache in seconds, `-1` if unknown |
| `node_patch_check_timestamp` | gauge | Unix time of the last successful check |
| `node_reboot_required` | gauge | `1` if `/var/run/reboot-required` exists, else `0` |

`node_reboot_required` is left out when another `.prom` file in the same directory already exports it. Two files exporting the same metric cause a duplicate-metric error on every scrape. The `prometheus-node-exporter-collectors` package's `apt.prom` exports it, with the same meaning.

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
