"""Contract checks for the unlisted Core repair companion."""

from dataclasses import asdict
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import re
import sys
import tempfile
import unittest
from unittest import mock

MODULE = Path(__file__).resolve().parents[1] / "pilot" / "ftw-core-repair" / "controller.py"
SPEC = importlib.util.spec_from_file_location("core_repair_controller", MODULE)
worker = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = worker
SPEC.loader.exec_module(worker)

JOB_ID = "1" * 32
BASE = "2" * 40


def payload(patch="diff --git a/source b/source"):
    return {
        "id": JOB_ID, "base_commit": BASE, "suite": "control",
        "sha256": hashlib.sha256(patch.encode()).hexdigest(), "patch": patch,
    }


class CoreRepairWorkerTest(unittest.TestCase):
    def test_patch_size_counts_decoded_bytes_not_json(self):
        value = payload("\u001b" * worker.MAX_PATCH)
        data = json.dumps(value).encode()
        self.assertGreater(len(data), worker.MAX_PATCH * 5)
        self.assertLessEqual(len(data), worker.MAX_BODY)
        self.assertEqual(worker.Job.load(data, BASE).patch, b"\x1b" * worker.MAX_PATCH)
        with self.assertRaisesRegex(ValueError, "invalid_patch"):
            worker.Job.load(json.dumps(payload("å" * (worker.MAX_PATCH // 2 + 1))), BASE)

    def test_requires_exact_base_and_patch_hash(self):
        value = payload()
        with self.assertRaisesRegex(ValueError, "base_not_prepared"):
            worker.Job.load(json.dumps(value), "e" * 40)
        value["patch"] += " changed"
        with self.assertRaisesRegex(ValueError, "patch_hash_mismatch"):
            worker.Job.load(json.dumps(value), BASE)

    def test_request_cannot_supply_a_vm_option_or_path(self):
        for key in ("guest", "disk", "network", "vm_opts"):
            with self.subTest(key=key):
                value = payload()
                value[key] = "unknown"
                with self.assertRaisesRegex(ValueError, "invalid_job"):
                    worker.Job.load(json.dumps(value), BASE)

        args = worker.qemu_command(Path("/tmp/owned-work"))
        self.assertEqual(args[args.index("-nic") + 1], "none")
        self.assertEqual(args[args.index("-monitor") + 1], "none")
        self.assertTrue(all(arg not in args for arg in ("-virtfs", "-netdev", "-device.kvm", "-enable-kvm")))
        self.assertEqual(sum("readonly=on" in arg for arg in args), 2)
        self.assertIn("spawn=deny", args[args.index("-sandbox") + 1])

    def test_disk_inputs_are_readable_in_guest_with_private_host_umask(self):
        job = worker.Job.load(json.dumps(payload()), BASE)
        previous = os.umask(0o077)
        try:
            with tempfile.TemporaryDirectory() as work:
                folder = Path(work)
                with mock.patch.object(worker.subprocess, "run"), mock.patch.object(worker.os, "chown"):
                    worker.new_job_disks(folder, job)
                self.assertEqual((folder / "inputs").stat().st_mode & 0o777, 0o755)
                for source in (folder / "inputs").iterdir():
                    self.assertEqual(source.stat().st_mode & 0o777, 0o444)
        finally:
            os.umask(previous)

    def test_receipt_requires_complete_proof(self):
        sha = "a" * 64
        result = worker.Result.from_disk(f"passed complete 0 {sha}\n".encode() + b"\0" * 200)
        self.assertEqual(asdict(result), {"status": "passed", "stage": "complete", "code": 0, "candidate": sha})
        for rejected in (b"passed complete 0 -\n", b"passed complete 1 -\n",
                         b"failed test 1 -\n", b"passed test 0 -\n", b"passed complete 0 " + b"f" * 64):
            with self.subTest(rejected=rejected):
                with self.assertRaisesRegex(ValueError, "invalid_result"):
                    worker.Result.from_disk(rejected)

        job = worker.Job.load(json.dumps(payload()), BASE)
        receipt = worker.job_response(job, result, sha, "b" * 64, None)["receipt"]
        self.assertEqual(receipt["base_commit"], BASE)
        self.assertEqual(receipt["base_archive_sha256"], "b" * 64)
        self.assertEqual(receipt["patch_sha256"], job.sha)
        self.assertEqual(receipt["binary_startup_check"], "passed")
        self.assertRegex(receipt["image_id"], re.compile(r"sha256:[0-9a-f]{64}$"))


if __name__ == "__main__":
    unittest.main()
