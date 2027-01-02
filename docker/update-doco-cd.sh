#!/usr/bin/env bash
# update-doco-cd.sh <host> — fast-forward this checkout and (re)start the doco-cd
# controller for docker/<host>.
#
# doco-cd reconciles every stack under docker/<host>/ from its own internal clone,
# but it deliberately never touches itself (.doco-cd/docker-compose.app.yaml has a
# name auto-discovery ignores). This script is the other half: run on the host by
# .forgejo/workflows/deploy-doco-cd-<host>.yaml whenever the controller's compose or
# bootstrap secrets change, so the controller stays at the version in git instead of
# whatever was last started by hand.
#
# Host prerequisites (see docker/<host>/README.md → Bootstrap):
#   - this repo cloned, with a .env already decrypted once (its GIT_ACCESS_TOKEN is
#     what authenticates the pull below)
#   - sops + an age identity that is a recipient of docker/<host>/.doco-cd/secret.sops.env
#     (SOPS_AGE_KEY_FILE, default ~/.config/sops/age/keys.txt)
set -euo pipefail

# Synology DSM installs docker (and our hand-installed sops) in /usr/local/bin, which
# is not on the non-interactive SSH PATH. Harmless elsewhere.
export PATH="$PATH:/usr/local/bin"

host="${1:?usage: update-doco-cd.sh <host>}"
repo_root="$(cd "$(dirname "$0")/.." && pwd)"
ctl_dir="$repo_root/docker/$host/.doco-cd"
[[ -d "$ctl_dir" ]] || { echo "[ERROR] no controller dir: $ctl_dir" >&2; exit 1; }

export SOPS_AGE_KEY_FILE="${SOPS_AGE_KEY_FILE:-$HOME/.config/sops/age/keys.txt}"

# The repo is private; reuse the controller's own read token rather than keeping a
# second credential on the host. Passed as a header so it never lands in .git/config.
token="$(sed -n 's/^GIT_ACCESS_TOKEN=//p' "$ctl_dir/.env")"
[[ -n "$token" ]] || { echo "[ERROR] GIT_ACCESS_TOKEN missing from $ctl_dir/.env" >&2; exit 1; }
auth="$(printf 'git:%s' "$token" | base64 -w0)"

echo "[INFO] Fast-forwarding $repo_root to origin/main..."
# --ff-only: this is a deploy checkout; local commits or edits are an error, not
# something to rebase over.
git -C "$repo_root" -c http.extraHeader="Authorization: Basic $auth" pull --ff-only --quiet origin main
git -C "$repo_root" log --oneline -1

cd "$ctl_dir"

echo "[INFO] Decrypting bootstrap secrets..."
(umask 077 && sops -d --input-type dotenv --output-type dotenv secret.sops.env > .env.tmp)
# Explicit chmod: on Synology, new files inherit the share's ACL (rwxrwxrwx+) and
# umask is ignored; chmod is what strips it.
chmod 600 .env.tmp
mv .env.tmp .env

# Load the controller image from the zot cache that runs on the NAS itself.
# image-prefetch.yaml puts it there before the PR can merge. Pulling from ghcr.io is
# unreliable at home: about 1 in 4 connections to its CDN crawls at ~20 KB/s, and one of
# them stalls the whole pull (0.146.0 took 17 min and outlasted the deploy job). Retrying
# doesn't help: 1 of 14 test pulls finished within 45 s.
#
# curl + docker load, not docker pull: zot answers Docker clients 401 unless they log in
# (its policies mix anonymous and authenticated access), and the NAS has no zot login.
load_from_zot() (
    image="$(docker compose -f docker-compose.app.yaml config --images)" || exit 1
    tag="${image##*:}"
    url="http://127.0.0.1:5050/v2/${image%:*}"
    get=(curl -fsS -m 120 -H "Accept: application/vnd.oci.image.index.v1+json,application/vnd.docker.distribution.manifest.list.v2+json,application/vnd.oci.image.manifest.v1+json,application/vnd.docker.distribution.manifest.v2+json")
    # Asking for a missing image makes zot fetch it over those same connections while we
    # wait. Listing tags doesn't.
    "${get[@]}" "$url/tags/list" | jq -e --arg tag "$tag" '.tags | index($tag) != null' >/dev/null || exit 1

    dir="$(mktemp -d)" || exit 1
    trap 'rm -rf "$dir"' EXIT
    digest="$("${get[@]}" "$url/manifests/$tag" |
        jq -er '.manifests[] | select(.platform.os == "linux" and .platform.architecture == "amd64") | .digest')" || exit 1
    manifest="$("${get[@]}" "$url/manifests/$digest")" || exit 1
    for blob in $(jq -r '.config.digest, .layers[].digest' <<<"$manifest"); do
        "${get[@]}" -o "$dir/${blob#sha256:}" "$url/blobs/$blob" || exit 1
    done
    # The layout docker load reads. It checks every layer against the image config.
    jq --arg image "$image" 'def file: ltrimstr("sha256:");
        [{Config: (.config.digest | file), RepoTags: [$image], Layers: [.layers[].digest | file]}]' \
        <<<"$manifest" >"$dir/manifest.json" || exit 1
    tar -C "$dir" -c . | docker load --quiet
)

echo "[INFO] Pulling the doco-cd image..."
if [[ "$host" == nas ]] && load_from_zot; then
    echo "[INFO] Loaded from the local zot."
else
    [[ "$host" != nas ]] || echo "[WARN] Not available from the local zot; pulling from ghcr.io." >&2
    docker compose -f docker-compose.app.yaml pull --quiet
fi

echo "[INFO] (Re)starting doco-cd..."
# --wait: a controller that crash-loops still shows as "running" right after `up -d`, so
# only its healthcheck tells a working deploy from a broken one.
if ! docker compose -f docker-compose.app.yaml up -d --remove-orphans --wait --wait-timeout 180; then
    echo "[ERROR] doco-cd did not become healthy. Not rolled back; its last log lines:" >&2
    docker logs --tail 20 doco-cd >&2
    exit 1
fi

echo "[INFO] Pruning unused images..."
docker image prune -f >/dev/null

docker inspect doco-cd --format '[INFO] doco-cd running {{.Config.Image}} ({{.State.Health.Status}})'
