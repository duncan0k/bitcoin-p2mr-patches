#!/usr/bin/env python3
"""Run the documented Secret procedures on Linux with local fakes only.

Run: python3 contrib/k3s/ark0/test_rpc_secret_commands.py
Generator output is made for each test and never printed.
"""

import base64
import json
import os
from pathlib import Path
import re
import secrets
import subprocess
import tempfile
import unittest


HERE = Path(__file__).resolve().parent
PROCEDURES = ((HERE / "README.md", "ark0trial", "ark0-trial-rpc", "bitcoin.conf"),
              (HERE.parent / "ARK0-MIGRATION.md", "ark0", "ark0-rpc", "rpccredentials.conf"))


def procedure(path, user):
    blocks = re.findall(r"```(?:sh|bash)\n(.*?)```", path.read_text(encoding="utf-8"), re.DOTALL)
    matches = [block for block in blocks if
               "python3 ~/bitcoin-p2mr/share/rpcauth/rpcauth.py " + user + " >" in block]
    if len(matches) != 1:
        raise AssertionError("expected one credential procedure")
    return matches[0]


class RpcSecretCommandTests(unittest.TestCase):
    def exercise(self, path, user, secret, client, mode):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            private = root / "private"
            private.mkdir()
            binaries = root / "bin"
            binaries.mkdir()
            auth = (user + ":" + secrets.token_hex(16) + "$" + secrets.token_hex(32)).encode()
            password = secrets.token_urlsafe(24).encode()
            entry = b"rpcauth=" + auth + b"\n"
            fixture = b"String to be appended to bitcoin.conf:\n" + entry
            if mode == "duplicate":
                fixture += entry
            elif mode == "missing":
                fixture = b"No auth entry\n"
            elif mode == "wrong-user":
                fixture = fixture.replace(user.encode() + b":", b"other:", 1)
            fixture += b"Your password:\n" + password + b"\n"
            (root / "generator.out").write_bytes(fixture)
            generator = root / "generator.py"
            generator.write_text('''import os
from pathlib import Path
import sys
sys.stdout.buffer.write((Path(os.environ["RPC_TEST_ROOT"]) / "generator.out").read_bytes())
sys.exit(42 if os.environ["RPC_TEST_MODE"] == "generator-failure" else 0)
''', encoding="utf-8")
            admin = binaries / "sudo"
            admin.write_text('''#!/usr/bin/env python3
import base64
import json
import os
from pathlib import Path
import signal
import sys

root = Path(os.environ["RPC_TEST_ROOT"])
args = sys.argv[1:]
mode = os.environ["RPC_TEST_MODE"]
if args[:4] != ["k3s", "kubectl", "-n", "ark0"]:
    sys.exit(96)
args = args[4:]
with (root / "calls.jsonl").open("a") as handle:
    handle.write(json.dumps(args) + "\\n")
if args[:3] == ["create", "secret", "generic"]:
    if args[3] == "ark0-signer":
        sys.exit(0)
    data = {}
    for arg in args[4:]:
        if not arg.startswith("--from-file="):
            sys.exit(95)
        key, filename = arg[len("--from-file="):].split("=", 1)
        data[key] = base64.b64encode(Path(filename).read_bytes()).decode()
    (root / "captured.json").write_text(json.dumps(data))
    (root / "rpcauth.file").write_bytes(base64.b64decode(data["rpcauth"]))
    if mode == "create-failure":
        sys.exit(47)
    if mode == "interrupt":
        os.kill(os.getppid(), signal.SIGTERM)
        sys.exit(0)
    sys.exit(0)
if args == ["get", "secret", os.environ["RPC_TEST_SECRET"], "-o", "jsonpath={.data.rpcauth}"]:
    data = json.loads((root / "captured.json").read_text())
    value = base64.b64decode(data["rpcauth"])
    if mode == "stored-newline":
        value += b"\\n"
    elif mode == "stored-nonhex":
        value += b"!"
    print(base64.b64encode(value).decode(), end="")
    sys.exit(0)
sys.exit(94)
''', encoding="utf-8")
            shred = binaries / "shred"
            shred.write_text('''#!/usr/bin/env python3
import json
import os
from pathlib import Path
import sys

if sys.argv[1:3] != ["-u", "--"]:
    sys.exit(93)
for filename in sys.argv[3:]:
    path = Path(filename)
    with (Path(os.environ["RPC_TEST_ROOT"]) / "shredded.jsonl").open("a") as handle:
        handle.write(json.dumps(path.name) + "\\n")
    path.unlink()
''', encoding="utf-8")
            admin.chmod(0o755)
            shred.chmod(0o755)
            source = procedure(path, user).replace(
                "~/bitcoin-p2mr/share/rpcauth/rpcauth.py", '"' + str(generator) + '"')
            env = dict(os.environ, PATH=str(binaries) + os.pathsep + os.environ["PATH"],
                       TMPDIR=str(private), RPC_TEST_ROOT=str(root), RPC_TEST_MODE=mode,
                       RPC_TEST_SECRET=secret)
            result = subprocess.run(["bash", "-c", source], env=env, cwd=root,
                                    capture_output=True, timeout=10, check=False)
            expected_status = {"success": 0, "generator-failure": 42, "create-failure": 47,
                               "interrupt": 143}.get(mode, 1)
            self.assertEqual(result.returncode, expected_status, "procedure exit status")
            self.assertEqual(list(private.iterdir()), [], "private files must be removed")
            for sensitive in (auth, password, auth.split(b":", 1)[1]):
                self.assertTrue(sensitive not in result.stdout + result.stderr,
                                "procedure must not print credential material")
            shredded = [json.loads(line) for line in (root / "shredded.jsonl").read_text().splitlines()]
            if mode in ("duplicate", "missing", "wrong-user", "generator-failure"):
                self.assertEqual(shredded, ["rpcauth.out"])
                self.assertFalse((root / "calls.jsonl").exists())
                return
            self.assertEqual(shredded, ["rpcauth.out", "rpcauth.txt", client])
            data = json.loads((root / "captured.json").read_text())
            self.assertTrue((root / "rpcauth.file").read_bytes() == auth,
                            "auth file must contain exactly one entry without LF")
            stored = base64.b64decode(data["rpcauth"])
            self.assertTrue(stored == auth, "Secret must carry exact auth bytes without LF")
            config = base64.b64decode(data[client])
            prefix = (b"signet=1\n[signet]\nrpcconnect=ark0-nodea\nrpcport=38432\n"
                      if user == "ark0trial" else b"")
            expected = prefix + b"rpcuser=" + user.encode() + b"\nrpcpassword=" + password + b"\n"
            self.assertTrue(config == expected, "client file must match generator output")
            calls = [json.loads(line) for line in (root / "calls.jsonl").read_text().splitlines()]
            self.assertEqual(calls[0][:4], ["create", "secret", "generic", secret])
            if mode == "success":
                summary = ("rpcauth: %d bytes; last byte: %02x\n" %
                           (len(auth), auth[-1])).encode()
                self.assertTrue(result.stdout == summary, "only the byte summary may be printed")
                self.assertEqual(calls[1], ["get", "secret", secret, "-o", "jsonpath={.data.rpcauth}"])
                self.assertEqual(len(calls), 3 if user == "ark0" else 2)
            elif mode in ("create-failure", "interrupt"):
                self.assertEqual(len(calls), 1)

    def test_documented_procedures(self):
        for path, user, secret, client in PROCEDURES:
            for mode in ("success", "duplicate", "missing", "wrong-user", "generator-failure",
                         "create-failure", "interrupt", "stored-newline", "stored-nonhex"):
                with self.subTest(procedure=path.name, mode=mode):
                    self.exercise(path, user, secret, client, mode)


if __name__ == "__main__":
    unittest.main()
