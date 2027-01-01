"""Check SSTP startup and a TLS 1.2 handshake using a disposable local config."""

import argparse
from pathlib import Path
import socket
import ssl
import subprocess
import tempfile
import time


ROOT = Path(__file__).resolve().parents[1]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("daemon", type=Path, help="path to the patched accel-pppd")
    parser.add_argument("--module-dir", type=Path, help="override the compiled module path")
    args = parser.parse_args()

    with tempfile.TemporaryDirectory(prefix="sstp-smoke-") as tmp:
        work = Path(tmp)
        cert = work / "fullchain.pem"
        key = work / "privkey.key"
        conf = work / "accel-ppp.conf"
        emergency = work / "emerg.log"
        (work / "chap-secrets").write_text("# no test accounts\n")
        (work / "state").mkdir()
        subprocess.run(
            ["openssl", "req", "-x509", "-newkey", "rsa:2048", "-noenc", "-days", "1",
             "-subj", "/CN=sstp.test", "-addext", "subjectAltName=DNS:sstp.test",
             "-keyout", str(key), "-out", str(cert)],
            check=True, capture_output=True, timeout=15,
        )
        config = (ROOT / "accel-ppp.conf").read_text()
        config = config.replace("[common]\n", f"[common]\nseq-file={work}/state/seq\n")
        config = config.replace("bind=0.0.0.0", "bind=127.0.0.1")
        config = config.replace("/var/log/accel-ppp/", f"{work}/")
        config = config.replace("/etc/ssl/sstp/", f"{work}/")
        config = config.replace("/etc/ppp/chap-secrets", str(work / "chap-secrets"))
        if args.module_dir:
            config = config.replace("[modules]\n", f"[modules]\npath={args.module_dir.resolve()}\n")
        command = [str(args.daemon.resolve()), "-c", str(conf)]

        def expect_failure(message):
            emergency.write_text("")
            result = subprocess.run(command, cwd=work, capture_output=True, text=True, timeout=5)
            log = emergency.read_text()
            if result.returncode != 1 or message not in log:
                raise AssertionError(f"Expected {message!r}, got exit {result.returncode}: {log}{result.stderr}")

        with socket.socket() as taken:
            taken.bind(("127.0.0.1", 0))
            taken.listen()
            port = taken.getsockname()[1]
            config = config.replace("port=443", f"port={port}")
            conf.write_text(config)
            expect_failure("sstp: failed to bind socket")
        print("PASS: unavailable listen port causes startup failure")

        conf.write_text(config.replace(str(cert), str(work / "missing.pem")))
        expect_failure("sstp: refusing to start without TLS")
        print("PASS: missing TLS certificate causes startup failure")

        conf.write_text(config)
        context = ssl.create_default_context(cafile=str(cert))
        context.minimum_version = context.maximum_version = ssl.TLSVersion.TLSv1_2
        context.set_ciphers("AES256-GCM-SHA384")
        with subprocess.Popen(command, cwd=work) as server:
            try:
                deadline = time.monotonic() + 5
                while True:
                    try:
                        with socket.create_connection(("127.0.0.1", port), timeout=2) as tcp:
                            with context.wrap_socket(tcp, server_hostname="sstp.test") as tls:
                                if tls.version() != "TLSv1.2":
                                    raise AssertionError(f"Unexpected TLS version: {tls.version()}")
                        break
                    except ConnectionRefusedError:
                        if server.poll() is not None or time.monotonic() >= deadline:
                            raise
                        time.sleep(0.05)
            finally:
                if server.poll() is None:
                    server.terminate()
                    try:
                        server.wait(timeout=5)
                    except subprocess.TimeoutExpired:
                        server.kill()
                        server.wait()
        print("PASS: verified loopback TLS 1.2 handshake")


if __name__ == "__main__":
    main()
