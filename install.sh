#!/usr/bin/env bash
set -euo pipefail

### CONFIG ###
SCRIPT_PATH="/usr/local/bin/node-patch-status.sh"
SERVICE_PATH="/etc/systemd/system/node-patch-status.service"
TIMER_PATH="/etc/systemd/system/node-patch-status.timer"

# Default: the Debian/Ubuntu prometheus-node-exporter package. It already reads
# /var/lib/prometheus/node-exporter (where prometheus-node-exporter-collectors
# also writes), so the metrics go there and its service is left unchanged.
#
# Custom node_exporter install: set NODE_EXPORTER_BIN. The installer then adds
# --collector.textfile.directory to that service and runs it as its own user:
#   NODE_EXPORTER_BIN=/opt/node_exporter/node_exporter bash install.sh
NODE_EXPORTER_BIN="${NODE_EXPORTER_BIN:-}"

if [[ -z "$NODE_EXPORTER_BIN" ]]; then
  NODE_EXPORTER_SERVICE="${NODE_EXPORTER_SERVICE:-prometheus-node-exporter}"
  EXPORTER_DIR="${EXPORTER_DIR:-/var/lib/prometheus/node-exporter}"
else
  NODE_EXPORTER_SERVICE="${NODE_EXPORTER_SERVICE:-node_exporter}"
  EXPORTER_DIR="${EXPORTER_DIR:-/var/lib/node_exporter/textfile_collector}"
fi

# Custom mode only
NODE_EXPORTER_USER="${NODE_EXPORTER_USER:-node_exporter}"
NODE_EXPORTER_GROUP="${NODE_EXPORTER_GROUP:-node_exporter}"
# Flags for the custom ExecStart (the textfile flag is appended)
NODE_EXPORTER_ARGS="${NODE_EXPORTER_ARGS:---collector.systemd --collector.processes}"
# 0 = leave the custom service's ExecStart alone and add the flag yourself
ENABLE_TEXTFILE_COLLECTOR="${ENABLE_TEXTFILE_COLLECTOR:-1}"

PKG_TEXTFILE_DIR="/var/lib/prometheus/node-exporter"
DROPIN_DIR="/etc/systemd/system/${NODE_EXPORTER_SERVICE}.service.d"

echo "==> Installing Prometheus APT patch exporter"

# Fail before changing anything if the node exporter service is missing
if ! systemctl cat "$NODE_EXPORTER_SERVICE" &>/dev/null; then
  if [[ -z "$NODE_EXPORTER_BIN" ]]; then
    echo "ERROR: $NODE_EXPORTER_SERVICE.service not found. Install the prometheus-node-exporter" >&2
    echo "       package, or set NODE_EXPORTER_BIN for a custom node_exporter install." >&2
    exit 1
  elif [[ "$ENABLE_TEXTFILE_COLLECTOR" == "1" ]]; then
    echo "ERROR: $NODE_EXPORTER_SERVICE.service not found. Set NODE_EXPORTER_SERVICE to your" >&2
    echo "       node_exporter unit, or ENABLE_TEXTFILE_COLLECTOR=0 to leave it unchanged." >&2
    exit 1
  fi
fi

if [[ -z "$NODE_EXPORTER_BIN" && "$EXPORTER_DIR" != "$PKG_TEXTFILE_DIR" ]]; then
  echo "WARNING: prometheus-node-exporter reads $PKG_TEXTFILE_DIR by default." >&2
  echo "         Make sure it also reads $EXPORTER_DIR (--collector.textfile.directory)." >&2
fi

### 1. Custom mode: node exporter user/group, and run the service as them
if [[ -n "$NODE_EXPORTER_BIN" ]]; then
  if ! getent group "$NODE_EXPORTER_GROUP" >/dev/null; then
    echo "==> Creating group '$NODE_EXPORTER_GROUP'"
    groupadd --system "$NODE_EXPORTER_GROUP"
  fi
  if ! id "$NODE_EXPORTER_USER" &>/dev/null; then
    echo "==> Creating user '$NODE_EXPORTER_USER'"
    useradd --system --no-create-home --shell /usr/sbin/nologin \
      --gid "$NODE_EXPORTER_GROUP" "$NODE_EXPORTER_USER"
  fi

  if systemctl cat "$NODE_EXPORTER_SERVICE" &>/dev/null; then
    echo "==> Configuring $NODE_EXPORTER_SERVICE.service to run as '$NODE_EXPORTER_USER'"
    mkdir -p "$DROPIN_DIR"
    cat >"$DROPIN_DIR/user.conf" <<DROPIN
[Service]
User=$NODE_EXPORTER_USER
Group=$NODE_EXPORTER_GROUP
DROPIN
    systemctl daemon-reload
  fi
fi

### 2. Textfile directory: owned by root (the check runs as root), readable by
#      the node exporter. Matches how the package ships its default directory.
mkdir -p "$EXPORTER_DIR"
chown root:root "$EXPORTER_DIR"
chmod 755 "$EXPORTER_DIR"

### 3. Exporter script
cat >"$SCRIPT_PATH" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

OUTDIR="${EXPORTER_DIR:-/var/lib/prometheus/node-exporter}"
OUTFILE="${OUTDIR}/node-patch-status.prom"
NOW="$(date +%s)"

export LC_ALL=C

### Sanity check: must be writable
if [[ ! -w "$OUTDIR" ]]; then
  echo "node-patch-status: no write permission on $OUTDIR" >&2
  exit 1
fi

TMPFILE="$(mktemp "${OUTDIR}/.node-patch-status.XXXXXX")"

# The service's sandbox (ProtectSystem etc.) makes ischroot report a chroot,
# and apt ignores phased updates in a chroot, counting upgrades that apt
# upgrade on this host would hold back. Tell apt it is not in a chroot.
APT_OUTPUT=$(apt-get -s -o Dir::Bin::ischroot=/bin/false upgrade 2>/dev/null || true)
UPDATES=$(echo "$APT_OUTPUT" | awk '/^Inst / { c++ } END { print c+0 }')
# Count "Inst" lines whose origin, e.g. "(1.2 Ubuntu:24.04/noble-security [amd64])",
# mentions security. "Conf" lines repeat the origin, so counting every line doubles it.
SECURITY=$(echo "$APT_OUTPUT" | awk '/^Inst / && tolower(substr($0, index($0, "("))) ~ /security/ { c++ } END { print c+0 }')

STAMP_FILE="/var/lib/apt/periodic/update-success-stamp"
if [[ -r "$STAMP_FILE" ]]; then
  STAMP=$(stat -c %Y "$STAMP_FILE")
  CACHE_AGE=$(( NOW - STAMP ))
else
  CACHE_AGE=-1
fi

REBOOT_REQUIRED=0
[[ -f /var/run/reboot-required ]] && REBOOT_REQUIRED=1

# Leave out node_reboot_required if another textfile in this directory already
# has it (prometheus-node-exporter-collectors' apt.prom does): two files
# exporting it cause a duplicate metric error on every scrape.
EXPORT_REBOOT=1
for f in "$OUTDIR"/*.prom; do
  [[ "$f" -ef "$OUTFILE" ]] && continue
  if grep -qs '^node_reboot_required' "$f"; then
    EXPORT_REBOOT=0
  fi
done

cat >"$TMPFILE" <<METRICS
# HELP node_updates_pending Number of pending APT package updates
# TYPE node_updates_pending gauge
node_updates_pending $UPDATES

# HELP node_security_updates_pending Number of pending security updates (heuristic)
# TYPE node_security_updates_pending gauge
node_security_updates_pending $SECURITY

# HELP node_apt_cache_age_seconds Age of the local APT package cache in seconds (-1 if unknown)
# TYPE node_apt_cache_age_seconds gauge
node_apt_cache_age_seconds $CACHE_AGE

# HELP node_patch_check_timestamp Last successful patch check (unix epoch)
# TYPE node_patch_check_timestamp gauge
node_patch_check_timestamp $NOW
METRICS

if [[ "$EXPORT_REBOOT" == 1 ]]; then
  cat >>"$TMPFILE" <<METRICS

# HELP node_reboot_required Whether a system reboot is required (1 = yes, 0 = no)
# TYPE node_reboot_required gauge
node_reboot_required $REBOOT_REQUIRED
METRICS
fi

chmod 644 "$TMPFILE"
mv -f "$TMPFILE" "$OUTFILE"
EOF

chmod 755 "$SCRIPT_PATH"

### 4. systemd service
#      Runs as root to write to the root-owned textfile directory, but can only
#      write there: read-only system, no capabilities, no network.
cat >"$SERVICE_PATH" <<EOF
[Unit]
Description=Export APT patch status for Prometheus

[Service]
Type=oneshot
Environment=EXPORTER_DIR=$EXPORTER_DIR
ExecStart=$SCRIPT_PATH
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
PrivateTmp=true
ReadWritePaths=$EXPORTER_DIR
CapabilityBoundingSet=
PrivateNetwork=true
EOF

### 5. Timer
cat >"$TIMER_PATH" <<'EOF'
[Unit]
Description=Run APT patch status exporter every 30 minutes

[Timer]
OnBootSec=5m
OnUnitActiveSec=30m
Persistent=true

[Install]
WantedBy=timers.target
EOF

### 6. Custom mode: point the node exporter's textfile collector at $EXPORTER_DIR
#      (the package exporter already reads its default directory)
if [[ -n "$NODE_EXPORTER_BIN" && "$ENABLE_TEXTFILE_COLLECTOR" == "1" ]]; then
  echo "==> Setting textfile directory on $NODE_EXPORTER_SERVICE.service"
  mkdir -p "$DROPIN_DIR"
  cat >"$DROPIN_DIR/textfile.conf" <<DROPIN
[Service]
ExecStart=
ExecStart=$NODE_EXPORTER_BIN $NODE_EXPORTER_ARGS --collector.textfile.directory=$EXPORTER_DIR
DROPIN

  systemctl daemon-reload
  systemctl restart "$NODE_EXPORTER_SERVICE"
fi

### 7. Enable + run
systemctl daemon-reload
systemctl enable --now node-patch-status.timer
systemctl start node-patch-status.service

echo "==> Installation complete"
