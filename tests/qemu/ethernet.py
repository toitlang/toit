#!/usr/bin/env python3

# Copyright (C) 2026 Toit contributors.
# Use of this source code is governed by a Zero-Clause BSD license that can
# be found in the tests/LICENSE file.

import argparse
import os
from pathlib import Path
import select
import shutil
import socket
import subprocess
import sys
import tempfile
import time


HOST = "127.0.0.1"
TCP_PORT = 36231
UDP_PORT = 36232
GUEST_DONE = b"ETHERNET-DONE"


def remaining(deadline, stage):
    seconds = deadline - time.monotonic()
    if seconds <= 0:
        raise TimeoutError(f"Timed out waiting for {stage}.")
    return seconds


def check_qemu(process):
    status = process.poll()
    if status is not None:
        raise RuntimeError(f"QEMU exited early with status {status}.")


def wait_readable(sock, process, deadline, stage):
    while True:
        readable, _, _ = select.select([sock], [], [], min(0.1, remaining(deadline, stage)))
        if readable:
            return
        check_qemu(process)


def echo_tcp(listener, process, deadline, round_number):
    stage = f"round {round_number + 1} TCP"
    expected = bytes((index + round_number) & 0xff for index in range(4096))
    wait_readable(listener, process, deadline, stage)
    connection, _ = listener.accept()
    with connection:
        received = bytearray()
        while len(received) < len(expected):
            wait_readable(connection, process, deadline, stage)
            chunk = connection.recv(len(expected) - len(received))
            if not chunk:
                raise RuntimeError(f"{stage} closed before sending the expected payload.")
            received.extend(chunk)
        if received != expected:
            raise RuntimeError(f"{stage} sent an unexpected payload.")
        connection.settimeout(remaining(deadline, stage))
        connection.sendall(received)


def echo_udp(peer, process, deadline, round_number):
    stage = f"round {round_number + 1} UDP"
    expected = bytes((255 - index + round_number) & 0xff for index in range(1200))
    wait_readable(peer, process, deadline, stage)
    received, address = peer.recvfrom(65535)
    if received != expected:
        raise RuntimeError(f"{stage} sent an unexpected payload.")
    peer.settimeout(remaining(deadline, stage))
    peer.sendto(received, address)


def wait_for_guest(process, log, deadline):
    while GUEST_DONE not in log.read_bytes():
        check_qemu(process)
        time.sleep(min(0.1, remaining(deadline, GUEST_DONE.decode())))


def stop_qemu(process):
    process.terminate()
    try:
        process.wait(timeout=3)
    except subprocess.TimeoutExpired:
        process.kill()
        process.wait()


def run(image):
    with tempfile.TemporaryDirectory(prefix="toit-qemu-ethernet-") as temp_dir:
        flash = Path(temp_dir) / "flash.bin"
        log = Path(temp_dir) / "qemu.log"
        shutil.copyfile(image, flash)
        with socket.socket() as listener, socket.socket(type=socket.SOCK_DGRAM) as peer:
            listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            listener.bind((HOST, TCP_PORT))
            listener.listen(1)
            peer.bind((HOST, UDP_PORT))
            command = [
                os.environ.get("QEMU_SYSTEM_XTENSA", "qemu-system-xtensa"),
                "-M", "esp32",
                "-accel", "tcg,thread=single",
                "-display", "none",
                "-monitor", "none",
                "-no-reboot",
                "-serial", "stdio",
                "-drive", f"file={flash},if=mtd,format=raw",
                "-nic", "user,model=open_eth",
            ]
            with log.open("wb") as output, subprocess.Popen(
                command, stdin=subprocess.PIPE, stdout=output, stderr=subprocess.STDOUT
            ) as process:
                try:
                    deadline = time.monotonic() + 60
                    for round_number in range(2):
                        echo_tcp(listener, process, deadline, round_number)
                        echo_udp(peer, process, deadline, round_number)
                    wait_for_guest(process, log, deadline)
                except (OSError, RuntimeError):
                    print(log.read_text(errors="replace"), file=sys.stderr, end="")
                    raise
                finally:
                    stop_qemu(process)


def main():
    parser = argparse.ArgumentParser(description="Run the ESP32 OpenETH test under QEMU.")
    parser.add_argument("image", type=Path, help="Flash image containing ethernet.toit")
    args = parser.parse_args()
    try:
        run(args.image)
    except (OSError, RuntimeError) as error:
        parser.exit(1, f"{error}\n")
    print("PASS: ESP32 OpenETH DHCP, TCP, UDP, shared clients, and reopen")


if __name__ == "__main__":
    main()
