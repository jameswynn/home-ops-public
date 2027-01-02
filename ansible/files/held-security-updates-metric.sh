#!/bin/sh
# Writes node_held_security_update for node-exporter's textfile collector.
#
# prepare.yaml keeps some packages out of unattended-upgrades, so nothing
# installs their security updates. This reports 1 when the security pocket has a
# newer version than the installed one, and Prometheus alerts on it
# (HeldSecurityUpdatePending). Ordinary bugfix updates (<release>-updates) don't
# count: unattended-upgrades only installs security updates anyway.
#
# Usage: held-security-updates-metric.sh <textfile-directory> <package>...
set -eu

dir="$1"
shift

suite="$(. /etc/os-release && echo "$VERSION_CODENAME-security")"

# With a missing or old security index every package looks up to date. Fail
# instead, so the file goes stale and HeldSecurityUpdateCheckStale fires. When
# apt-get update cannot reach the mirror it keeps the old lists and still exits
# 0, so go by the date Ubuntu puts in the index, which it renews about daily.
released="$(sed -n 's/^Date: //p' /var/lib/apt/lists/*_dists_"$suite"_InRelease | head -n 1)"
if [ -z "$released" ]; then
  echo "no $suite index in the apt package lists" >&2
  exit 1
fi
if [ $(($(date +%s) - $(date -d "$released" +%s))) -gt $((7 * 86400)) ]; then
  echo "the $suite index is over 7 days old ($released)" >&2
  exit 1
fi

# Written to a temporary file in the same directory and renamed, so the
# exporter never reads a half-written file.
tmp="$(mktemp "$dir/.held-security-updates.prom.XXXXXX")"
trap 'rm -f "$tmp"' EXIT
cat > "$tmp" <<EOF
# HELP node_held_security_update 1 when a package held back from automatic upgrades has a security update waiting.
# TYPE node_held_security_update gauge
EOF
for package in "$@"; do
  installed="$(dpkg-query -W -f '${Version}' "$package")"
  waiting=0
  for version in $(apt-cache madison "$package" | awk -F' *[|] *' -v suite=" $suite/" 'index($3, suite) && $3 ~ / Packages$/ {print $2}'); do
    if dpkg --compare-versions "$version" gt "$installed"; then waiting=1; fi
  done
  echo "node_held_security_update{package=\"$package\"} $waiting" >> "$tmp"
done
chmod 0644 "$tmp"
mv "$tmp" "$dir/held-security-updates.prom"
trap - EXIT
