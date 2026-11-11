#!/usr/bin/env python3
"""Check trial RPC wiring and a render without applying anything.

Run on Linux: python3 contrib/k3s/ark0/test_trial_rpc.py
Only synthetic public configuration and a fake cluster client are used.
"""

import json
import os
from pathlib import Path
import re
import subprocess
import tempfile
import unittest


HERE = Path(__file__).resolve().parent
WHITELIST = "rpcwhitelist=ark0trial:getblockkeyinfo,getblocktemplate,validateaddress"
DEFAULT = "rpcwhitelistdefault=0"


def block(source, marker):
    """Read an indented manifest block without a YAML package dependency."""
    lines = source.splitlines()
    start = lines.index(marker) + 1
    indent = len(marker) - len(marker.lstrip())
    body = []
    for line in lines[start:]:
        if line.strip() and len(line) - len(line.lstrip()) <= indent:
            break
        body.append(line)
    return "\n".join(body)


def signet_address():
    """Encode a version-0, 20-byte zero witness program; no key is made."""
    charset = "qpzry9x8gf2tvdw0s3jn54khce6mua7l"
    hrp = "tb"
    data = [0] * 33  # Version 0 followed by 160 zero bits in 5-bit groups.
    values = [ord(c) >> 5 for c in hrp] + [0] + [ord(c) & 31 for c in hrp]
    checksum = 1
    for value in values + data + [0] * 6:
        top = checksum >> 25
        checksum = (checksum & 0x1ffffff) << 5 ^ value
        for bit, generator in enumerate((0x3b6a57b2, 0x26508e6d, 0x1ea119fa,
                                         0x3d4233dd, 0x2a1462b3)):
            if (top >> bit) & 1:
                checksum ^= generator
    checksum ^= 1
    return hrp + "1" + "".join(charset[v] for v in data) + "".join(
        charset[(checksum >> (5 * (5 - bit))) & 31] for bit in range(6))


class TrialRpcTests(unittest.TestCase):
    def assert_whitelist(self, source):
        nodea = block(source, "  nodea.conf: |")
        nodeb = block(source, "  nodeb.conf: |")
        self.assertEqual(source.splitlines().count("    " + WHITELIST), 1)
        self.assertEqual(source.splitlines().count("    " + DEFAULT), 1)
        self.assertNotIn("rpcwhitelist", nodeb)
        signet = nodea.split("    [signet]\n", 1)[1].splitlines()
        allow = next(i for i, line in enumerate(signet)
                     if line.startswith("    rpcallowip="))
        self.assertTrue(signet[allow + 1].startswith("    # "))
        self.assertEqual(signet[allow + 2:allow + 4],
                         ["    " + WHITELIST, "    " + DEFAULT])

    def test_template_whitelist_is_only_in_nodea_signet(self):
        self.assert_whitelist((HERE / "10-configmap.yaml").read_text(encoding="utf-8"))

    def test_node_auth_arguments_and_required_trial_secret(self):
        for node, expected in (("a", ["$(ARK0_RPCAUTH)", "$(ARK0_TRIAL_RPCAUTH)"]),
                               ("b", ["$(ARK0_RPCAUTH)"])):
            with self.subTest(node=node):
                path = HERE / ("40-statefulset-nodea.yaml" if node == "a"
                               else "41-statefulset-nodeb.yaml")
                source = path.read_text(encoding="utf-8")
                container = block(source, "        - name: bitcoind")
                args = block(container, "          args:")
                auth = re.findall(r"^            - -rpcauth=(.+)$", args, re.MULTILINE)
                self.assertEqual(auth, expected)
                env = block(container, "          env:")
                if node == "a":
                    self.assertEqual(env.splitlines(), [
                        "            - name: ARK0_RPCAUTH",
                        "              valueFrom:",
                        "                secretKeyRef:",
                        "                  name: ark0-rpc",
                        "                  key: rpcauth",
                        "            - name: ARK0_TRIAL_RPCAUTH",
                        "              valueFrom:",
                        "                secretKeyRef:",
                        "                  name: ark0-trial-rpc",
                        "                  key: rpcauth",
                    ])
                else:
                    self.assertNotIn("ARK0_TRIAL_RPCAUTH", container)
                    self.assertNotIn("ark0-trial-rpc", container)

    def test_render_preserves_template_and_only_diffs(self):
        template = (HERE / "10-configmap.yaml").read_text(encoding="utf-8")
        challenge, reward, allowip = "51" * 12, signet_address(), "192.0.2.0/24"
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            calls = root / "calls.jsonl"
            fake = root / "fake-kubectl"
            fake.write_text('''#!/usr/bin/env python3
import json
import os
from pathlib import Path
import sys

args = sys.argv[1:]
with Path(os.environ["TRIAL_RPC_TEST_CALLS"]).open("a") as handle:
    handle.write(json.dumps(args) + "\\n")
if len(args) == 5 and args[:4] == ["-n", "ark0", "diff", "-f"]:
    sys.exit(1)
sys.exit(97)
''', encoding="utf-8")
            fake.chmod(0o755)
            output = root / "rendered.yaml"
            env = dict(os.environ, KUBECTL=str(fake), ARK0_NS="ark0",
                       ARK0_SIGNET_CHALLENGE=challenge, ARK0_REWARD_ADDRESS=reward,
                       ARK0_RPCALLOWIP=allowip, TRIAL_RPC_TEST_CALLS=str(calls))
            result = subprocess.run(["bash", str(HERE / "render-config.sh"), "-o", str(output)],
                                    env=env, capture_output=True, text=True, check=False,
                                    timeout=10)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual([json.loads(line) for line in calls.read_text().splitlines()],
                             [["-n", "ark0", "diff", "-f", str(output)]])
            self.assertIn("nothing applied", result.stdout)
            rendered = output.read_text(encoding="utf-8")
            original_lines, rendered_lines = template.splitlines(), rendered.splitlines()
            self.assertEqual(len(original_lines), len(rendered_lines))
            changed = {"challenge": 0, "reward": 0, "allowip": 0, "header": 0}
            for original, actual in zip(original_lines, rendered_lines):
                expected = original
                if original.startswith("    signetchallenge="):
                    expected = "    signetchallenge=" + challenge
                    changed["challenge"] += 1
                elif original.startswith("    rpcallowip="):
                    expected = "    rpcallowip=" + allowip
                    changed["allowip"] += 1
                elif original == "    REPLACE_WITH_REWARD_ADDRESS":
                    expected = "    " + reward
                    changed["reward"] += 1
                elif original.startswith("#") and "REPLACE_WITH_" in original:
                    # The existing global substitutions also fill the two
                    # placeholder names in the template's header comments.
                    expected = original.replace("REPLACE_WITH_SIGNET_CHALLENGE", challenge)
                    expected = expected.replace("REPLACE_WITH_REWARD_ADDRESS", reward)
                    changed["header"] += 1
                self.assertEqual(actual, expected)
            self.assertEqual(changed, {"challenge": 2, "reward": 1, "allowip": 2, "header": 2})
            self.assert_whitelist(rendered)


if __name__ == "__main__":
    unittest.main()
