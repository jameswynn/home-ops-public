"""Prometheus exporter for a meshcomod (MeshCore) Wi-Fi repeater.

Speaks the repeater's TCP companion protocol (docs/REPEATER_TCP_COMPANION.md
in ALLFATHER-BV/meshcomod): frames are `<` + uint16 LE length + payload out,
`>` + length + payload back. One short-lived connection per scrape, so the
exporter never holds the socket other clients (meshcomod app) may want.
"""

import os
import socket
import struct
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

HOST = os.environ["MESHCORE_HOST"]
PORT = int(os.environ.get("MESHCORE_PORT", "5000"))
LISTEN_PORT = int(os.environ.get("LISTEN_PORT", "9877"))
TIMEOUT = float(os.environ.get("MESHCORE_TIMEOUT", "8"))

CMD_SEND_TXT_MSG = 2
CMD_DEVICE_QUERY = 22
CMD_GET_STATS = 56
RESP_DEVICE_INFO = 13
RESP_STATS = 24
PUSH_BINARY_RESPONSE = 0x8C
TXT_TYPE_CLI_DATA = 1
MESHCM = b"MESHCM"

# Serialise scrapes: the repeater is a small ESP32, one client at a time is plenty.
LOCK = threading.Lock()


class Conn:
    def __init__(self):
        self.sock = socket.create_connection((HOST, PORT), TIMEOUT)
        self.sock.settimeout(TIMEOUT)
        self.buf = b""

    def close(self):
        self.sock.close()

    def send(self, payload):
        self.sock.sendall(b"<" + struct.pack("<H", len(payload)) + payload)

    def recv_until(self, match):
        """Return the first frame for which match(frame) is true."""
        deadline = time.monotonic() + TIMEOUT
        while True:
            while len(self.buf) >= 3:
                if self.buf[0] != 0x3E:
                    raise ValueError(f"bad frame start 0x{self.buf[0]:02x}")
                (n,) = struct.unpack("<H", self.buf[1:3])
                if len(self.buf) < 3 + n:
                    break
                frame, self.buf = self.buf[3 : 3 + n], self.buf[3 + n :]
                if match(frame):
                    return frame
            if time.monotonic() > deadline:
                raise TimeoutError("no matching frame")
            data = self.sock.recv(4096)
            if not data:
                raise ConnectionError("device closed connection")
            self.buf += data

    def stats(self, subtype):
        self.send(bytes([CMD_GET_STATS, subtype]))
        return self.recv_until(lambda f: f[:2] == bytes([RESP_STATS, subtype]))

    def cli(self, line):
        tag = int(time.time()) & 0xFFFFFFFF
        self.send(
            bytes([CMD_SEND_TXT_MSG, TXT_TYPE_CLI_DATA, 0])
            + struct.pack("<I", tag)
            + MESHCM
            + line.encode()
        )
        tag_bytes = struct.pack("<I", tag)
        frame = self.recv_until(
            lambda f: f[0] == PUSH_BINARY_RESPONSE and f[2:6] == tag_bytes
        )
        return frame[6:].decode(errors="replace")


def esc(value):
    return value.replace("\\", "\\\\").replace('"', '\\"').replace("\n", " ")


def collect():
    out = []

    def metric(name, kind, help_, samples):
        out.append(f"# HELP meshcore_{name} {help_}")
        out.append(f"# TYPE meshcore_{name} {kind}")
        for labels, value in samples:
            lbl = ",".join(f'{k}="{esc(v)}"' for k, v in labels.items())
            out.append(f"meshcore_{name}{{{lbl}}} {value}" if lbl else f"meshcore_{name} {value}")

    start = time.monotonic()
    try:
        c = Conn()
    except OSError:
        metric("up", "gauge", "1 if the repeater answered this scrape.", [({}, 0)])
        return "\n".join(out) + "\n"
    try:
        c.send(bytes([CMD_DEVICE_QUERY, 3]))
        info = c.recv_until(lambda f: f[0] == RESP_DEVICE_INFO)
        core = c.stats(0)
        radio = c.stats(1)
        pkts = c.stats(2)
        name = c.cli("get name").removeprefix("> ").strip()
        neighbors_raw = c.cli("neighbors")
    except (OSError, ValueError, TimeoutError, ConnectionError):
        metric("up", "gauge", "1 if the repeater answered this scrape.", [({}, 0)])
        return "\n".join(out) + "\n"
    finally:
        c.close()

    metric("up", "gauge", "1 if the repeater answered this scrape.", [({}, 1)])
    metric("scrape_duration_seconds", "gauge", "Time spent talking to the repeater.",
           [({}, round(time.monotonic() - start, 3))])

    # Device info: model string at offset 20, firmware string at 60 (40 bytes, v27+).
    model = info[20:60].split(b"\0")[0].decode(errors="replace")
    firmware = info[60:100].split(b"\0")[0].decode(errors="replace")
    metric("info", "gauge", "Repeater identity.",
           [({"name": name, "model": model, "firmware": firmware}, 1)])

    battery_mv, uptime, errors, queue = struct.unpack("<HIHB", core[2:11])
    metric("uptime_seconds", "gauge", "Seconds since the repeater booted.", [({}, uptime)])
    metric("battery_volts", "gauge", "Battery voltage (0 on mains-only boards).", [({}, battery_mv / 1000)])
    metric("error_flags", "gauge", "Firmware error flag bitmask.", [({}, errors)])
    metric("tx_queue_length", "gauge", "Packets waiting to transmit.", [({}, queue)])

    noise, rssi, snr4, tx_air, rx_air = struct.unpack("<hbbII", radio[2:14])
    metric("noise_floor_dbm", "gauge", "Radio noise floor.", [({}, noise)])
    metric("last_rssi_dbm", "gauge", "RSSI of the last received packet.", [({}, rssi)])
    metric("last_snr_db", "gauge", "SNR of the last received packet.", [({}, snr4 / 4)])
    metric("tx_airtime_seconds_total", "counter", "Transmit airtime since boot.", [({}, tx_air)])
    metric("rx_airtime_seconds_total", "counter", "Receive airtime since boot.", [({}, rx_air)])

    fields = struct.unpack("<7I", pkts[2:30])
    for (field, help_), value in zip(
        [
            ("packets_received_total", "Packets received since boot."),
            ("packets_sent_total", "Packets sent since boot."),
            ("packets_sent_flood_total", "Flood packets sent since boot."),
            ("packets_sent_direct_total", "Direct packets sent since boot."),
            ("packets_received_flood_total", "Flood packets received since boot."),
            ("packets_received_direct_total", "Direct packets received since boot."),
            ("packets_receive_errors_total", "Packets that failed to decode since boot."),
        ],
        fields,
    ):
        metric(field, "counter", help_, [({}, value)])

    # `neighbors` lines: <pubkey prefix>:<seconds since heard>:<SNR x4>; `-none-` if empty.
    snr_samples, heard_samples = [], []
    for line in neighbors_raw.splitlines():
        parts = line.strip().split(":")
        if len(parts) != 3:
            continue
        try:
            heard, snr = int(parts[1]), int(parts[2]) / 4
        except ValueError:
            continue
        snr_samples.append(({"neighbor": parts[0]}, snr))
        heard_samples.append(({"neighbor": parts[0]}, heard))
    metric("neighbors", "gauge", "Repeaters in the neighbor table.", [({}, len(snr_samples))])
    metric("neighbor_snr_db", "gauge", "SNR of the neighbor's last advert.", snr_samples)
    metric("neighbor_last_heard_seconds", "gauge", "Seconds since the neighbor was last heard.", heard_samples)

    return "\n".join(out) + "\n"


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path == "/metrics":
            with LOCK:
                body = collect().encode()
            ctype = "text/plain; version=0.0.4"
        elif self.path == "/healthz":
            body, ctype = b"ok\n", "text/plain"
        else:
            self.send_error(404)
            return
        self.send_response(200)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


if __name__ == "__main__":
    ThreadingHTTPServer(("", LISTEN_PORT), Handler).serve_forever()
