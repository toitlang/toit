# Copyright (C) 2026 Toit contributors.
import os
import shutil
import socket
import ssl
import subprocess
import sys
import tempfile
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

qemu = os.environ.get("QEMU_SYSTEM_XTENSA") or str(
    next(Path.home().glob(".espressif/tools/qemu-xtensa/*/qemu/bin/qemu-system-xtensa"))
)


def run(name, listener, trial):
    blob = Path("out") / (name + ".bin")
    log = Path("out") / (name + f"-{trial}.log")
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.minimum_version = ctx.maximum_version = (
        ssl.TLSVersion.TLSv1_2 if name.startswith("native") else ssl.TLSVersion.TLSv1_3
    )
    ctx.set_ciphers("ECDHE-ECDSA-AES128-GCM-SHA256")
    ctx.set_ecdh_curve("prime256v1")
    ctx.load_cert_chain("out/chain.pem", "out/key.pem")
    ctx.num_tickets = 0
    ctx.options |= ssl.OP_NO_TICKET
    with tempfile.TemporaryDirectory() as temp, log.open("wb") as stream:
        flash = shutil.copyfile(blob, Path(temp) / "flash.bin")
        p = subprocess.Popen(
            [
                qemu,
                "-M",
                "esp32",
                "-accel",
                "tcg,thread=single",
                "-display",
                "none",
                "-monitor",
                "none",
                "-no-reboot",
                "-serial",
                "stdio",
                "-drive",
                f"file={flash},if=mtd,format=raw",
                "-nic",
                "user,model=open_eth",
            ],
            stdout=stream,
            stderr=subprocess.STDOUT,
            stdin=subprocess.PIPE,
        )
        try:

            def check():
                output = log.read_bytes()
                if (
                    p.poll() is not None
                    or b"jag decode" in output
                    or b"EXCEPTION" in output
                    or b"Guru Meditation" in output
                    or time.monotonic() > deadline
                ):
                    raise RuntimeError((p.poll(), output[-1500:]))
                return output

            for r in range(3):
                deadline = time.monotonic() + 90
                while True:
                    check()
                    try:
                        sock, _ = listener.accept()
                        break
                    except TimeoutError:
                        continue
                sock.settimeout(65)
                with sock, ctx.wrap_socket(sock, server_side=True) as tls:
                    print(name, trial, r, tls.version(), tls.cipher()[0], flush=True)
                    for i in range(2):
                        header = b""
                        while b"\r\n\r\n" not in header:
                            data = tls.recv(4096)
                            if not data or len(header) > 8192:
                                raise ValueError(header)
                            header += data
                        assert header.startswith(f"GET /{r}/{i} ".encode()), header
                        tls.sendall(
                            b"HTTP/1.1 200 OK\r\nContent-Length: 1024\r\n\r\n"
                            + bytes((j + i + r) % 256 for j in range(1024))
                        )
            while b"LAB-DONE" not in check():
                time.sleep(0.05)
            print(
                "\n".join(
                    line
                    for line in log.read_text(errors="replace").splitlines()
                    if "MEM " in line
                ),
                flush=True,
            )
        finally:
            p.terminate()
            try:
                p.wait(timeout=3)
            except subprocess.TimeoutExpired:
                p.kill()
                p.wait()


names = [
    a + "-" + b for a in ("native", "toit") for b in ("local", "remote", "dynamic")
]


def test(name):
    with socket.socket() as listener:
        listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        listener.bind(("127.0.0.1", 36251 + names.index(name)))
        listener.listen(3)
        listener.settimeout(0.2)
        for trial in range(int(os.getenv("REPEATS", "1"))):
            try:
                run(name, listener, trial)
            except Exception as e:
                print("FAIL", name, e, flush=True)
                return name


with ThreadPoolExecutor(max_workers=6) as pool:
    failures = list(filter(None, pool.map(test, sys.argv[1:] or names)))
    if failures:
        raise SystemExit(str(failures))
