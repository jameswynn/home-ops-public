# docker/baldur

Docker Compose stacks on **baldur**, a LAN desktop (Bazzite-DX / Fedora Kinoite, Docker CE).
Unlike [`docker/vps`](../vps/README.md) and [`docker/nas`](../nas/README.md) there is no
doco-cd here: stacks are started and updated by hand.

## The host

| | |
| --- | --- |
| LAN address | `10.10.2.244` (`br0`, MTU 1500) |
| Docker | Docker CE from the Bazzite-DX image; `docker.service` enabled so stacks return after a reboot |
| Other load | Also runs the LLM server LiteLLM reaches as `baldur/*`; keep CI memory bounded |

`forge.wynning.tech` and other `*.wynning.tech` names resolve to `envoy-internal`
(`10.11.0.223`) over `br0`, so the VPS hairpin and MTU workarounds do not apply.

## Stacks

| Path | What |
| --- | --- |
| `runner/` | Forgejo Actions runner (`baldur`), capacity 2, dind capped at 6 GB. Labels `ubuntu-latest`, `default`, `docker`, `baldur`. |
| `openhop/` | openHop MeshCore node `W01`, listen-only, with a USB radio. Web UI on port 8000, and at `openhop.` on the internal domain through `apps/home/openhop`. |

## Prerequisites

1. Docker access for your user: `ujust dx-group`, then log out and back in
   (`id -nG` must list `docker`).
2. `sudo systemctl enable --now docker.service`. With only `docker.socket` enabled, no
   container starts after a reboot until something runs a `docker` command.

## Runner: first start

1. In Forgejo, create a runner (Site administration → Actions → Runners → Create new runner,
   or the user/repo equivalent). Copy the **UUID** and **token**; they are shown once.
2. Write them next to the compose file (gitignored):

   ```sh
   cd docker/baldur/runner
   (umask 077 && cat > .env <<'EOF'
   FORGEJO_RUNNER_UUID=<uuid>
   FORGEJO_RUNNER_TOKEN=<token>
   EOF
   )
   docker compose up -d
   docker logs -f forgejo-runner   # expect "declared successfully" with the labels above
   ```

## Runner: updates

Renovate bumps the images in `runner/docker-compose.yaml`. Job containers run *inside*
`forgejo-runner-dind`, so recreating it kills whatever is running there. Drain first:

```sh
git pull --ff-only
cd docker/baldur/runner
# 1. Stop the runner. It takes no new jobs and waits for the running one, but only up to
#    shutdown_timeout (30m); a job still running after that is cancelled.
docker compose stop forgejo-runner
# 2. Confirm no job containers are left in dind (must print nothing). dockerd there only
#    listens on tcp, hence -H.
docker exec forgejo-runner-dind docker -H tcp://127.0.0.1:2375 ps -q --filter name=FORGEJO-ACTIONS-TASK
# 3. Update and start everything.
docker compose pull && docker compose up -d
```

If a long job matters, wait for it to finish in Forgejo before step 1.

## openHop: the modem

The radio is a XIAO ESP32-S3 + Wio-SX1262 (USB serial `D8:3B:DA:74:12:B0`) running
[openHop Modem](https://github.com/openhop-dev/openhop_modem), build `xiao_wio_sx1262`.
Never power it without an antenna. To flash it, stop the stack, then write the release's
`firmware.factory.bin`, which erases the modem's Wi-Fi settings:

```sh
uvx esptool --chip esp32s3 \
  --port /dev/serial/by-id/usb-Espressif_USB_JTAG_serial_debug_unit_D8:3B:DA:74:12:B0-if00 \
  write-flash --erase-all 0x0 firmware.factory.bin
```

A modem with no saved Wi-Fi runs an **open** setup access point, `openHop-Modem-XXXX`, and
the firmware has no switch to turn it off. Joining it to Wi-Fi closes it:

```sh
cd docker/baldur/openhop
docker compose stop
docker compose run --rm --no-deps -v ./modem-wifi.py:/modem-wifi.py:ro,z \
  --entrypoint python3 openhop-repeater /modem-wifi.py
docker compose start
```

Then open the address it prints, log in as `admin` / `openhop`, and change that password.
The access point comes back if the modem boots and can't join the Wi-Fi.

## openHop: first start

Seed the config before starting: until an admin password is set, anyone on the LAN can
complete the setup wizard. Save the password it prints.

```sh
cd docker/baldur/openhop
admin=$(openssl rand -hex 16)
sed -e "s/@ADMIN_PASSWORD@/$admin/" -e "s/@GUEST_PASSWORD@/$(openssl rand -hex 16)/" \
  config.seed.yaml |
  docker compose run --rm -T --no-deps --entrypoint sh openhop-repeater \
    -c 'umask 077; cat > /etc/openhop_repeater/config.yaml'
echo "admin password: $admin"
docker compose up -d
```

The `config` volume holds the node's private key as well as its settings. Deleting it gives
the node a new identity on the mesh.

## openHop: updates and faults

Renovate bumps the image: `git pull --ff-only`, then `docker compose pull && docker compose
up -d` in `docker/baldur/openhop`. Modem firmware is updated by hand.

The container starts only if the modem is plugged in. After unplugging and replugging it, run
`docker compose up -d --force-recreate` if openHop does not reconnect by itself.
