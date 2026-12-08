#!/usr/bin/env bash
set -euo pipefail

### CONFIG ###
EXPORTER_DIR="${EXPORTER_DIR:-/var/lib/prometheus/node-exporter/prom.d}"
SCRIPT_PATH="/usr/local/bin/node-patch-status.sh"
SERVICE_PATH="/etc/systemd/system/node-patch-status.service"
TIMER_PATH="/etc/systemd/system/node-patch-status.timer"

NODE_EXPORTER_USER="${NODE_EXPORTER_USER:-prometheus}"
NODE_EXPORTER_GROUP="${NODE_EXPORTER_GROUP:-prometheus}"

# Defaults target the Debian/Ubuntu prometheus-node-exporter package.
# For a custom node_exporter install, set NODE_EXPORTER_BIN (this switches to
# custom mode) plus whichever of the others differ, e.g.:
#   NODE_EXPORTER_SERVICE=node_exporter \
#   NODE_EXPORTER_BIN=/opt/node_exporter/node_exporter \
#   NODE_EXPORTER_USER=node_exporter NODE_EXPORTER_GROUP=node_exporter \
#   EXPORTER_DIR=/var/lib/node_exporter/textfile_collector \
#   bash install.sh
NODE_EXPORTER_SERVICE="${NODE_EXPORTER_SERVICE:-prometheus-node-exporter}"
NODE_EXPORTER_BIN="${NODE_EXPORTER_BIN:-}"
# Custom mode only: flags for the custom ExecStart (the textfile flag is appended)
NODE_EXPORTER_ARGS="${NODE_EXPORTER_ARGS:---collector.systemd --collector.processes}"

# Add --collector.textfile.directory=$EXPORTER_DIR to the node exporter service
ENABLE_TEXTFILE_COLLECTOR="${ENABLE_TEXTFILE_COLLECTOR:-1}"

PKG_BIN="/usr/bin/prometheus-node-exporter"
PKG_TEXTFILE_DIR="/var/lib/prometheus/node-exporter"
DROPIN_DIR="/etc/systemd/system/${NODE_EXPORTER_SERVICE}.service.d"

echo "==> Installing Prometheus APT patch exporter"

# Fail before changing anything if the service to patch (step 6) is missing
if [[ "$ENABLE_TEXTFILE_COLLECTOR" == "1" ]] && ! systemctl cat "$NODE_EXPORTER_SERVICE" &>/dev/null; then
  echo "ERROR: $NODE_EXPORTER_SERVICE.service not found." >&2
  echo "       Set NODE_EXPORTER_SERVICE (and NODE_EXPORTER_BIN for a custom install)," >&2
  echo "       or ENABLE_TEXTFILE_COLLECTOR=0 to skip patching the node exporter service." >&2
  exit 1
fi

# Textfile directories the node exporter will read (used in steps 4 and 6)
TEXTFILE_DIRS="$EXPORTER_DIR"
if [[ -z "$NODE_EXPORTER_BIN" && "$EXPORTER_DIR" != "$PKG_TEXTFILE_DIR" ]]; then
  # Passing the flag replaces the package default directory, which
  # prometheus-node-exporter-collectors writes to, so keep reading it too
  # when this node exporter version accepts the flag more than once.
  TEXTFILE_HELP="$("$PKG_BIN" --help 2>&1 | grep -A3 -- '--collector.textfile.directory' || true)"
  if [[ "$TEXTFILE_HELP" == *repeatable* ]]; then
    TEXTFILE_DIRS="$PKG_TEXTFILE_DIR $EXPORTER_DIR"
  elif [[ "$ENABLE_TEXTFILE_COLLECTOR" == "1" ]]; then
    echo "WARNING: this node exporter reads one textfile directory only;" >&2
    echo "         $PKG_TEXTFILE_DIR will no longer be collected." >&2
  fi
fi

### 1. Ensure node_exporter user/group exist (create if missing)
if ! getent group "$NODE_EXPORTER_GROUP" >/dev/null; then
  echo "==> Creating group '$NODE_EXPORTER_GROUP'"
  groupadd --system "$NODE_EXPORTER_GROUP"
fi
if ! id "$NODE_EXPORTER_USER" &>/dev/null; then
  echo "==> Creating user '$NODE_EXPORTER_USER'"
  useradd --system --no-create-home --shell /usr/sbin/nologin \
    --gid "$NODE_EXPORTER_GROUP" "$NODE_EXPORTER_USER"
fi

### 1a. Patch the node exporter service to run as this user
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

### 2. Ensure textfile collector directory exists with correct permissions
mkdir -p "$EXPORTER_DIR"
chown "$NODE_EXPORTER_USER:$NODE_EXPORTER_GROUP" "$EXPORTER_DIR"
chmod 750 "$EXPORTER_DIR"

### 3. Exporter script
cat >"$SCRIPT_PATH" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

OUTDIR="${EXPORTER_DIR:-/var/lib/prometheus/node-exporter/prom.d}"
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

# Leave out node_reboot_required if another textfile the node exporter reads
# already has it (prometheus-node-exporter-collectors' apt.prom does): two
# files exporting it cause a duplicate metric error on every scrape.
EXPORT_REBOOT=1
for dir in ${TEXTFILE_DIRS:-$OUTDIR}; do
  for f in "$dir"/*.prom; do
    [[ "$f" -ef "$OUTFILE" ]] && continue
    if grep -qs '^node_reboot_required' "$f"; then
      EXPORT_REBOOT=0
    fi
  done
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

chmod 640 "$TMPFILE"
mv -f "$TMPFILE" "$OUTFILE"
EOF

chmod 755 "$SCRIPT_PATH"

### 4. systemd service
cat >"$SERVICE_PATH" <<EOF
[Unit]
Description=Export APT patch status for Prometheus
After=network-online.target

[Service]
Type=oneshot
User=$NODE_EXPORTER_USER
Group=$NODE_EXPORTER_GROUP
Environment=EXPORTER_DIR=$EXPORTER_DIR
Environment="TEXTFILE_DIRS=$TEXTFILE_DIRS"
ExecStart=$SCRIPT_PATH
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
PrivateTmp=true
ReadWritePaths=$EXPORTER_DIR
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

### 6. Point the node exporter's textfile collector at $EXPORTER_DIR
#    (set ENABLE_TEXTFILE_COLLECTOR=0 to manage the flag yourself)
if [[ "$ENABLE_TEXTFILE_COLLECTOR" == "1" ]]; then
  TEXTFILE_FLAGS=""
  for dir in $TEXTFILE_DIRS; do
    TEXTFILE_FLAGS+=" --collector.textfile.directory=$dir"
  done

  if [[ -z "$NODE_EXPORTER_BIN" ]]; then
    # Package install: keep $ARGS from /etc/default/prometheus-node-exporter
    EXEC_START="$PKG_BIN \$ARGS$TEXTFILE_FLAGS"
  else
    # Custom install: use the custom binary and flags
    EXEC_START="$NODE_EXPORTER_BIN $NODE_EXPORTER_ARGS$TEXTFILE_FLAGS"
  fi

  echo "==> Setting textfile directory on $NODE_EXPORTER_SERVICE.service"
  mkdir -p "$DROPIN_DIR"
  cat >"$DROPIN_DIR/textfile.conf" <<DROPIN
[Service]
ExecStart=
ExecStart=$EXEC_START
DROPIN

  systemctl daemon-reload
  systemctl restart "$NODE_EXPORTER_SERVICE"
fi

### 7. Enable + run
systemctl daemon-reload
systemctl enable --now node-patch-status.timer
systemctl start node-patch-status.service

echo "==> Installation complete"
