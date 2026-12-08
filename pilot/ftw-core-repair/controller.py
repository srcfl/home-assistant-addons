"""Authenticated entry point for the protected FTW Core repair companion."""

from dataclasses import dataclass
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import hashlib
import json
import os
from pathlib import Path
import re
import secrets
import select
import signal
import ssl
import subprocess
import tempfile
import threading
import time

GUEST = Path("/opt/ftw-guest")
STATE = Path("/data/repair-worker")
HEX = {
    32: re.compile(r"[0-9a-f]{32}"),
    40: re.compile(r"[0-9a-f]{40}"),
    64: re.compile(r"[0-9a-f]{64}"),
}
SUITES = {"api", "drivers", "control", "core"}
MAX_PATCH = 48 * 1024
MAX_BODY = 6 * MAX_PATCH + 2048
DEADLINE = 36 * 60
VM_UID = 10002


def hex_value(value, length):
    return isinstance(value, str) and HEX[length].fullmatch(value) is not None


@dataclass(frozen=True)
class Job:
    id: str
    base: str
    suite: str
    sha: str
    patch: bytes

    @classmethod
    def load(cls, data, base):
        value = json.loads(data)
        if not isinstance(value, dict) or set(value) != {"id", "base_commit", "suite", "sha256", "patch"}:
            raise ValueError("invalid_job")
        if not hex_value(value["id"], 32) or not hex_value(value["sha256"], 64):
            raise ValueError("invalid_job")
        if not isinstance(value["suite"], str) or value["suite"] not in SUITES:
            raise ValueError("invalid_suite")
        if value["base_commit"] != base:
            raise ValueError("base_not_prepared")
        if not isinstance(value["patch"], str):
            raise ValueError("invalid_patch")
        patch = value["patch"].encode("utf-8")
        if not 0 < len(patch) <= MAX_PATCH or b"\x00" in patch:
            raise ValueError("invalid_patch")
        if not secrets.compare_digest(hashlib.sha256(patch).hexdigest(), value["sha256"]):
            raise ValueError("patch_hash_mismatch")
        return cls(value["id"], base, value["suite"], value["sha256"], patch)


@dataclass(frozen=True)
class Result:
    status: str
    stage: str
    code: int
    candidate: str | None = None

    @classmethod
    def from_disk(cls, sector):
        # The guest writes exactly one raw sector. The application cannot
        # create a receipt by printing matching text to its console.
        raw = sector.split(b"\0", 1)[0].decode("ascii")
        parts = raw.split(" ")
        if len(parts) != 4 or not parts[3].endswith("\n"):
            raise ValueError("invalid_result")
        status, stage, code_string, candidate = [part.strip() for part in parts]
        if not code_string.isdecimal() or not 0 <= int(code_string) <= 255:
            raise ValueError("invalid_result")
        code = int(code_string)
        if status == "passed" and stage == "complete" and code == 0 and hex_value(candidate, 64):
            return cls(status, stage, code, candidate)
        if status == "failed" and code != 0:
            if stage == "test" and hex_value(candidate, 64):
                return cls(status, stage, code, candidate)
            if stage in {"apply", "build", "startup"} and candidate == "-":
                return cls(status, stage, code)
        if status == "stopped" and stage == "prepare" and code == 2 and candidate == "-":
            return cls(status, stage, code)
        raise ValueError("invalid_result")


def qemu_command(folder):
    return [
        "/usr/bin/qemu-system-aarch64", "-machine", "virt,accel=tcg", "-cpu", "max",
        "-m", "2560", "-smp", "2", "-nodefaults", "-nic", "none", "-display", "none",
        "-monitor", "none", "-serial", "none", "-no-reboot",
        "-sandbox", "on,obsolete=deny,elevateprivileges=deny,spawn=deny,resourcecontrol=deny",
        "-kernel", str(GUEST / "kernel"), "-initrd", str(GUEST / "initrd"),
        "-append", "root=/dev/vda ro init=/usr/local/bin/repair-init noresume panic=1",
        "-drive", f"if=none,id=os,file={GUEST / 'root.ext4'},format=raw,readonly=on",
        "-device", "virtio-blk-pci,drive=os",
        "-drive", f"if=none,id=input,file={folder / 'input.ext4'},format=raw,readonly=on",
        "-device", "virtio-blk-pci,drive=input",
        "-drive", f"if=none,id=receipt,file={folder / 'receipt.raw'},format=raw",
        "-device", "virtio-blk-pci,drive=receipt",
    ]


def new_job_disks(folder, job):
    inputs = folder / "inputs"
    inputs.mkdir()
    inputs.chmod(0o755)
    sources = {"patch": job.patch, "base": job.base.encode(), "suite": job.suite.encode(), "base.tar": b""}
    for name, value in sources.items():
        path = inputs / name
        path.write_bytes(value)
        # mke2fs copies the mode. Allow the guest's unprivileged user to
        # read this disk even though the controller uses a private umask.
        path.chmod(0o444)
    disk = folder / "input.ext4"
    with disk.open("wb") as stream:
        stream.truncate(4 * 1024 * 1024)
    subprocess.run(
        ["/usr/sbin/mke2fs", "-q", "-F", "-t", "ext4", "-m", "0", "-O", "^has_journal",
         "-d", str(inputs), str(disk)],
        stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        timeout=15, check=True,
    )
    receipt = folder / "receipt.raw"
    receipt.write_bytes(bytes(1024 * 1024))
    # Root's private app data stays outside the QEMU process's permissions.
    for path in (folder, disk, receipt):
        os.chown(path, VM_UID, VM_UID)
    disk.chmod(0o400)
    receipt.chmod(0o600)
    return receipt


def stop_process(process):
    if process.poll() is None:
        try:
            os.killpg(process.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
    process.wait()


def memory_available():
    memory = Path("/proc/meminfo").read_text()
    match = re.search(r"^MemAvailable:\s+([0-9]+) kB$", memory, re.MULTILINE)
    if not match:
        raise ValueError("available_memory_unknown")
    available = int(match[1]) * 1024
    group = Path("/sys/fs/cgroup")
    limit_file = group / "memory.max"
    if limit_file.exists():
        limit = limit_file.read_text().strip()
        if limit != "max":
            available = min(available, int(limit) - int((group / "memory.current").read_text()))
    return available


def run_vm(job, disconnected):
    if memory_available() < 3 * 1024**3:
        return Result("stopped", "prepare", 2), "not_enough_memory"
    deadline = time.monotonic() + DEADLINE
    with tempfile.TemporaryDirectory(prefix="ftw-core-repair-") as work:
        folder = Path(work)
        receipt = new_job_disks(folder, job)
        with subprocess.Popen(
            qemu_command(folder), cwd=folder, env={"LC_ALL": "C", "PATH": "/usr/bin:/bin"},
            user=VM_UID, group=VM_UID, extra_groups=[], start_new_session=True,
            stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        ) as process:
            try:
                while process.poll() is None:
                    if disconnected():
                        return Result("stopped", "prepare", 2), "job_canceled"
                    if time.monotonic() >= deadline:
                        return Result("stopped", "prepare", 2), "time_limit"
                    if memory_available() < 384 * 1024**2:
                        return Result("stopped", "prepare", 2), "memory_pressure"
                    time.sleep(1)
            finally:
                stop_process(process)
            if process.returncode:
                return Result("stopped", "prepare", 2), "guest_failed"
        try:
            with receipt.open("rb") as stream:
                return Result.from_disk(stream.read(512)), None
        except ValueError:
            return Result("stopped", "prepare", 2), "guest_receipt_missing"


def job_response(job, result, root_sha256, archive_sha256, error):
    return {
        "id": job.id,
        "error": error,
        "receipt": {
            "schema": 1,
            "base_commit": job.base,
            "base_archive_sha256": archive_sha256,
            "patch_sha256": job.sha,
            "suite": job.suite,
            "status": result.status,
            "stage": result.stage,
            "exit_code": result.code,
            "binary_startup_check": ("passed" if result.candidate else
                                     "failed" if result.stage == "startup" else None),
            "candidate_sha256": result.candidate,
            "image_id": "sha256:" + root_sha256,
        },
    }


class Server(ThreadingHTTPServer):
    daemon_threads = True

    def __init__(self, address, tls, token, base, root_sha256, archive_sha256):
        self.tls = tls
        self.token = ("Bearer " + token).encode("ascii")
        self.base = base
        self.root_sha256 = root_sha256
        self.archive_sha256 = archive_sha256
        self.clients = threading.BoundedSemaphore(8)
        self.job = threading.Lock()
        super().__init__(address, Handler)

    def process_request(self, request, client_address):
        if not self.clients.acquire(blocking=False):
            self.shutdown_request(request)
            return
        try:
            super().process_request(request, client_address)
        except Exception:
            self.clients.release()
            raise

    def process_request_thread(self, request, client_address):
        try:
            request.settimeout(10)
            with self.tls.wrap_socket(request, server_side=True) as conn:
                self.finish_request(conn, client_address)
        except (OSError, ssl.SSLError):
            pass
        finally:
            self.shutdown_request(request)
            self.clients.release()


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *_):
        # Neither credentials, proposed patches nor guest logs are published.
        pass

    def send_json(self, status, value):
        body = json.dumps(value, separators=(",", ":")).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Connection", "close")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.close_connection = True
        self.wfile.write(body)

    def authorized(self):
        value = self.headers.get("Authorization", "").encode("latin-1")
        if secrets.compare_digest(value, self.server.token):
            return True
        self.send_json(401, {"error": "authorization_required"})
        return False

    def disconnected(self):
        readable = select.select([self.connection], [], [], 0)[0]
        if not readable:
            return False
        deadline = self.connection.gettimeout()
        try:
            self.connection.setblocking(False)
            # Pipelined bytes are unsupported. Treat them like a disconnect.
            self.connection.recv(1)
            return True
        except (ssl.SSLWantReadError, ssl.SSLWantWriteError, BlockingIOError):
            return False
        except OSError:
            return True
        finally:
            self.connection.settimeout(deadline)

    def do_GET(self):
        if not self.authorized():
            return
        if self.path != "/v1/ready":
            return self.send_json(404, {"error": "unknown_route"})
        self.send_json(200, {"base_commit": self.server.base})

    def do_POST(self):
        if not self.authorized():
            return
        if self.path != "/v1/test":
            return self.send_json(404, {"error": "unknown_route"})
        length = self.headers.get("Content-Length", "")
        if self.headers.get("Transfer-Encoding") or not length.isascii() or not length.isdecimal():
            return self.send_json(400, {"error": "invalid_request_length"})
        if len(length) > 7 or not 0 < int(length) <= MAX_BODY:
            return self.send_json(413, {"error": "request_too_large"})
        try:
            job = Job.load(self.rfile.read(int(length)), self.server.base)
        except (ValueError, RecursionError):
            return self.send_json(400, {"error": "invalid_job"})
        if not self.server.job.acquire(blocking=False):
            return self.send_json(409, {"error": "job_in_progress"})
        try:
            try:
                result, error = run_vm(job, self.disconnected)
            except (OSError, ValueError, subprocess.SubprocessError):
                result, error = Result("stopped", "prepare", 2), "worker_unavailable"
            self.send_json(
                200, job_response(job, result, self.server.root_sha256, self.server.archive_sha256, error)
            )
        finally:
            self.server.job.release()


def load_certificate():
    STATE.mkdir(mode=0o700, exist_ok=True)
    bundle = STATE / "identity.pem"
    if not bundle.exists():
        with tempfile.TemporaryDirectory(dir=STATE) as folder:
            temp = Path(folder)
            subprocess.run(
                ["/usr/bin/openssl", "req", "-x509", "-newkey", "rsa:2048",
                 "-nodes", "-sha256", "-days", "3650",
                 "-subj", "/CN=FTW Core repair lab", "-keyout", str(temp / "key"),
                 "-out", str(temp / "cert")],
                stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                timeout=15, check=True,
            )
            identity = temp / "identity"
            identity.write_bytes((temp / "cert").read_bytes() + (temp / "key").read_bytes())
            identity.rename(bundle)
    pem = bundle.read_text().split("-----END CERTIFICATE-----", 1)[0] + "-----END CERTIFICATE-----"
    fingerprint = hashlib.sha256(ssl.PEM_cert_to_DER_cert(pem)).hexdigest()
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.minimum_version = ssl.TLSVersion.TLSv1_3
    context.load_cert_chain(bundle)
    return context, fingerprint


def main():
    os.umask(0o077)
    token = json.loads(Path("/data/options.json").read_text())["token"]
    base = (GUEST / "base-commit").read_text().strip()
    root_sha256 = (GUEST / "root-sha256").read_text().strip()
    archive_sha256 = (GUEST / "archive-sha256").read_text().strip()
    if not hex_value(token, 64):
        raise SystemExit("Set the app token to 64 lowercase hex characters before starting.")
    if not (hex_value(base, 40) and hex_value(root_sha256, 64) and hex_value(archive_sha256, 64)):
        raise SystemExit("This worker image has no prepared Core source.")
    if not all((GUEST / name).is_file() for name in ("kernel", "initrd", "root.ext4")):
        raise SystemExit("This worker image has no prepared guest.")
    tls, fingerprint = load_certificate()
    print(f"FTW Core repair certificate SHA-256 {fingerprint}", flush=True)
    with Server(("0.0.0.0", 18444), tls, token, base, root_sha256, archive_sha256) as server:
        server.serve_forever()


if __name__ == "__main__":
    main()
