#!/usr/bin/env python3
"""
Mac mini USB-Serial <-> LAN TCP Voice Bridge for ESP32-WROVER HFP Gateway.
Relays framed binary packets (0xAA 0x55) between /dev/cu.usbserial-* (921600 bps)
and LAN TCP clients on port 27189, advertised via Bonjour (_droidcast-voice._tcp).
"""

import glob
import os
import signal
import socket
import subprocess
import sys
import threading
import time
from typing import Optional, Set

import serial

FRAME_MAGIC = b"\xAA\x55"
TYPE_DOWNLINK = 0x01
TYPE_UPLINK = 0x02
TYPE_STATUS = 0x03
TYPE_COMMAND = 0x04
MAX_PAYLOAD = 2048

TCP_PORT = 27189
BAUD_RATE = 921600


def log(msg: str) -> None:
    ts = time.strftime("%Y-%m-%d %H:%M:%S")
    print(f"[{ts}] {msg}", flush=True)


def build_frame(frame_type: int, flags: int, payload: bytes) -> bytes:
    length = len(payload)
    len_lo = length & 0xFF
    len_hi = (length >> 8) & 0xFF
    csum = frame_type ^ flags ^ len_lo ^ len_hi
    for b in payload:
        csum ^= b
    return bytes([0xAA, 0x55, frame_type, flags, len_lo, len_hi]) + payload + bytes([csum])


class FrameParser:
    def __init__(self) -> None:
        self.buf = bytearray()

    def feed(self, data: bytes):
        self.buf.extend(data)
        frames = []
        while len(self.buf) >= 7:
            idx = self.buf.find(FRAME_MAGIC)
            if idx < 0:
                # Keep trailing 0xAA if present
                if self.buf and self.buf[-1] == 0xAA:
                    self.buf = bytearray(b"\xAA")
                else:
                    self.buf.clear()
                break
            if idx > 0:
                del self.buf[:idx]
            if len(self.buf) < 7:
                break

            f_type = self.buf[2]
            f_flags = self.buf[3]
            f_len = self.buf[4] | (self.buf[5] << 8)
            if f_len > MAX_PAYLOAD:
                del self.buf[:2]
                continue
            total_len = 7 + f_len
            if len(self.buf) < total_len:
                break

            payload = bytes(self.buf[6 : 6 + f_len])
            csum = self.buf[6 + f_len]
            expected = f_type ^ f_flags ^ self.buf[4] ^ self.buf[5]
            for b in payload:
                expected ^= b

            raw_frame = bytes(self.buf[:total_len])
            del self.buf[:total_len]

            if csum == expected:
                frames.append((f_type, f_flags, payload, raw_frame))
        return frames


class VoiceBridge:
    def __init__(self) -> None:
        self.running = True
        self.ser: Optional[serial.Serial] = None
        self.ser_lock = threading.Lock()
        self.clients: Set[socket.socket] = set()
        self.clients_lock = threading.Lock()
        self.last_status_frame: Optional[bytes] = None
        self.dns_proc: Optional[subprocess.Popen] = None

    @staticmethod
    def find_serial_port() -> Optional[str]:
        preferred = "/dev/cu.usbserial-0001"
        if os.path.exists(preferred):
            return preferred
        candidates = sorted(glob.glob("/dev/cu.usbserial-*") + glob.glob("/dev/cu.SLAB_USBtoUART*"))
        return candidates[0] if candidates else None

    def broadcast(self, raw_frame: bytes) -> None:
        dead = []
        with self.clients_lock:
            for sock in self.clients:
                try:
                    sock.sendall(raw_frame)
                except OSError:
                    dead.append(sock)
            for sock in dead:
                self.clients.discard(sock)
                try:
                    sock.close()
                except OSError:
                    pass

    def write_serial(self, raw_frame: bytes) -> None:
        with self.ser_lock:
            if self.ser and self.ser.is_open:
                try:
                    self.ser.write(raw_frame)
                except OSError:
                    pass

    def serial_loop(self) -> None:
        parser = FrameParser()
        while self.running:
            port = self.find_serial_port()
            if not port:
                time.sleep(2.0)
                continue
            try:
                ser = serial.Serial(port, BAUD_RATE, timeout=0.05, write_timeout=0.2)
                ser.dtr = False
                ser.rts = False
                with self.ser_lock:
                    self.ser = ser
                log(f"Connected to ESP32 serial {port} @ {BAUD_RATE}")
                # Request immediate status
                self.write_serial(build_frame(TYPE_COMMAND, 0, b"\x03"))

                while self.running and ser.is_open:
                    chunk = ser.read(4096)
                    if not chunk:
                        continue
                    for f_type, _flags, payload, raw in parser.feed(chunk):
                        if f_type == TYPE_STATUS:
                            self.last_status_frame = raw
                        self.broadcast(raw)
            except (serial.SerialException, OSError) as exc:
                log(f"Serial disconnected ({exc}), retrying in 2s...")
            finally:
                with self.ser_lock:
                    if self.ser:
                        try:
                            self.ser.close()
                        except OSError:
                            pass
                        self.ser = None
                parser = FrameParser()
                time.sleep(2.0)

    def handle_client(self, conn: socket.socket, addr) -> None:
        log(f"Client connected: {addr[0]}:{addr[1]}")
        try:
            conn.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        except OSError:
            pass

        with self.clients_lock:
            self.clients.add(conn)

        if self.last_status_frame:
            try:
                conn.sendall(self.last_status_frame)
            except OSError:
                pass
        else:
            self.write_serial(build_frame(TYPE_COMMAND, 0, b"\x03"))

        parser = FrameParser()
        try:
            while self.running:
                data = conn.recv(4096)
                if not data:
                    break
                for f_type, _flags, _payload, raw in parser.feed(data):
                    if f_type in (TYPE_UPLINK, TYPE_COMMAND):
                        self.write_serial(raw)
        except OSError:
            pass
        finally:
            with self.clients_lock:
                self.clients.discard(conn)
            try:
                conn.close()
            except OSError:
                pass
            log(f"Client disconnected: {addr[0]}:{addr[1]}")

    def bonjour_loop(self) -> None:
        while self.running:
            try:
                self.dns_proc = subprocess.Popen(
                    ["/usr/bin/dns-sd", "-R", "remote-voice", "_droidcast-voice._tcp", "local", str(TCP_PORT)],
                    stdout=subprocess.DEVNULL,
                    stderr=subprocess.DEVNULL,
                )
                log(f"Advertising Bonjour _droidcast-voice._tcp on port {TCP_PORT}")
                self.dns_proc.wait()
            except Exception as exc:
                log(f"Bonjour error: {exc}")
            if self.running:
                time.sleep(2.0)

    def run(self) -> None:
        threading.Thread(target=self.serial_loop, daemon=True).start()
        threading.Thread(target=self.bonjour_loop, daemon=True).start()

        srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        srv.bind(("0.0.0.0", TCP_PORT))
        srv.listen(4)
        srv.settimeout(1.0)
        log(f"VoiceBridge listening on 0.0.0.0:{TCP_PORT}")

        try:
            while self.running:
                try:
                    conn, addr = srv.accept()
                    threading.Thread(target=self.handle_client, args=(conn, addr), daemon=True).start()
                except socket.timeout:
                    continue
        finally:
            self.running = False
            if self.dns_proc and self.dns_proc.poll() is None:
                self.dns_proc.terminate()
            srv.close()


def main() -> None:
    bridge = VoiceBridge()

    def _stop(_sig, _frame):
        bridge.running = False

    signal.signal(signal.SIGINT, _stop)
    signal.signal(signal.SIGTERM, _stop)
    bridge.run()


if __name__ == "__main__":
    main()
