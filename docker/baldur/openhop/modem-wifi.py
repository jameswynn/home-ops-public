"""Join the openHop modem to Wi-Fi over USB, which closes its open setup access point.

Runs inside the openhop-repeater image, with the stack stopped (see ../README.md).
The TCP token is random and discarded: openHop uses USB, so nothing should log in on 5055.
"""

import getpass
import secrets
import struct
import sys
import time

import serial
from openhop_core.hardware.protocol_constants import PROTO_SYNC, build_frame

SET_WIFI, GET_WIFI, WIFI_STATUS = 0x41, 0x61, 0x62
MODES = {1: "connecting", 2: "connected", 3: "setup access point open"}


def field(text):
    raw = text.encode()
    return bytes([len(raw)]) + raw


def request(frame, timeout=5):
    with serial.Serial("/dev/openhop-modem", 921600, timeout=0.2, dsrdtr=True) as port:
        time.sleep(0.5)
        port.reset_input_buffer()
        port.write(frame)
        buf, end = b"", time.time() + timeout
        while time.time() < end:
            buf += port.read(256)
            start = buf.find(bytes([PROTO_SYNC, WIFI_STATUS]))
            if start >= 0 and len(buf) >= start + 4:
                size = struct.unpack_from("<H", buf, start + 2)[0]
                if len(buf) >= start + 6 + size:
                    return buf[start + 4 : start + 4 + size]
    raise TimeoutError


ssid = input("Wi-Fi name (2.4 GHz): ")
password = getpass.getpass("Wi-Fi password: ")
if not 1 <= len(ssid.encode()) <= 32 or not 8 <= len(password.encode()) <= 63:
    sys.exit("The name must be 1-32 bytes and the password 8-63.")
frame = build_frame(
    SET_WIFI,
    field(ssid) + field(password) + struct.pack("<H", 5055) + field(secrets.token_hex(16)),
)
try:
    request(frame)
except TimeoutError:
    sys.exit("The modem did not answer. Is the openhop stack stopped?")
print("Saved. The modem is restarting; waiting up to 90 s for it to join...")
state = "no answer"
for _ in range(8):
    time.sleep(5)
    try:
        status = request(build_frame(GET_WIFI))
    except (serial.SerialException, TimeoutError):
        continue  # still restarting
    if status[0] == 2:
        print("Connected:", ".".join(map(str, status[1:5])))
        sys.exit(0)
    state = MODES.get(status[0], status[0])
sys.exit(f"Not connected ({state}). Check the details and rerun.")
