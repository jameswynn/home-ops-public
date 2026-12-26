#!/bin/sh
# Writes node_reboot_required for node-exporter's textfile collector.
#
# The off-cluster counterpart of kured's sentinel check: Debian and Ubuntu
# packages (kernels, libc, dbus, ...) create /var/run/reboot-required when the
# running system no longer matches what is installed. kured watches that file on
# the k3s nodes and reboots them; hosts outside the cluster only report it, and
# Prometheus alerts (HostRebootRequired).
#
# Usage: reboot-required-metric.sh [textfile-directory]
set -eu

dir="${1:-/var/lib/node_exporter/textfile}"

required=0
[ -e /var/run/reboot-required ] && required=1

# Written to a temporary file in the same directory and renamed, so the
# exporter never reads a half-written file.
tmp="$(mktemp "$dir/.reboot.prom.XXXXXX")"
trap 'rm -f "$tmp"' EXIT
cat > "$tmp" <<EOF
# HELP node_reboot_required 1 when /var/run/reboot-required exists.
# TYPE node_reboot_required gauge
node_reboot_required $required
EOF
chmod 0644 "$tmp"
mv "$tmp" "$dir/reboot.prom"
trap - EXIT
