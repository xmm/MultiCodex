"""Drive the menu's Swift limits client against a disposable Codex installation."""

from pathlib import Path
import os
import plistlib
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]

# Use fixed timestamps to exercise countdowns without depending on the local timezone.
MAIN = """
import Foundation
let now = Date(timeIntervalSince1970: 1700000000)
do {
    let limits = try LimitsClient(cli: CommandLine.arguments[1], timeout: 1).read(profile: CommandLine.arguments[2])
    print(limits.summary(at: now))
    print("cache", Int(limits.validUntil(from: now).timeIntervalSince(now)))
} catch let error as LimitsError {
    print(error)
}
"""

SERVER = r"""#!/bin/bash
set -eu
[ "$1" = app-server ]
[ -z "${OPENAI_API_KEY:-}" ]
case "$TEST_ACCOUNT" in
    default) [ "$CODEX_HOME" = "$HOME/.codex" ] && [ -z "${CODEX_ELECTRON_USER_DATA_PATH:-}" ] || exit 1 ;;
    *) [ "$CODEX_HOME" = "$MULTICODEX_ROOT/$TEST_ACCOUNT" ] || exit 1
       [ "$CODEX_ELECTRON_USER_DATA_PATH" = "$HOME/Library/Application Support/MultiCodex/$TEST_ACCOUNT" ] || exit 1 ;;
esac
read -r init
[[ "$init" == *initialize* ]]
echo '{"id":1,"result":{}}'
read -r initialized
[[ "$initialized" == *initialized* ]]
read -r query
[[ "$query" == *account/rateLimits/read* ]]
echo '{"method":"account/updated","params":{}}'
case "$TEST_ACCOUNT" in
    default)
        echo '{"id":2,"result":{"rateLimits":{"primary":{"usedPercent":28,"windowDurationMins":300,"resetsAt":1700006000},"secondary":{"usedPercent":95,"windowDurationMins":10080,"resetsAt":1700216000}}}}' ;;
    work)
        echo '{"id":2,"result":{"rateLimits":{},"rateLimitsByLimitId":{"codex":{"primary":{"usedPercent":100,"windowDurationMins":60,"resetsAt":1700000030}},"other":{"limitName":"Extra","primary":{"usedPercent":0}}}}}' ;;
    slow) exec /bin/sleep 5 ;;
    expired) echo '{"id":2,"result":{"rateLimits":{"primary":{"usedPercent":100,"resetsAt":1699999999}}}}' ;;
    empty) echo '{"id":2,"result":{"rateLimits":{"primary":null,"secondary":null}}}' ;;
    *) echo '{"id":2,"error":{"message":"authentication required"}}' ;;
esac
"""


class ProfileLimits(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        temp = tempfile.TemporaryDirectory(prefix="multicodex-limits-")
        cls.addClassCleanup(temp.cleanup)
        cls.root = Path(temp.name)
        main = cls.root / "main.swift"
        main.write_text(MAIN)
        cls.client = cls.root / "client"
        subprocess.run(["swiftc", ROOT / "tools/limits.swift", main, "-o", cls.client], check=True)

        contents = cls.root / "Test.app/Contents"
        binary = contents / "Resources/codex-cli/bin/codex"
        binary.parent.mkdir(parents=True)
        binary.write_text(SERVER)
        binary.chmod(0o755)
        (contents / "Info.plist").write_bytes(plistlib.dumps({"CFBundleIdentifier": "com.openai.codex"}))
        (cls.root / ".codex").mkdir()

    def query(self, name):
        profiles = self.root / "custom profiles"
        (profiles / name).mkdir(parents=True, exist_ok=True)
        env = dict(os.environ, HOME=str(self.root), MULTICODEX_ROOT=str(profiles),
                   MULTICODEX_APP=str(self.root / "Test.app"), TEST_ACCOUNT=name,
                   CODEX_HOME="/wrong", CODEX_ELECTRON_USER_DATA_PATH="/wrong", OPENAI_API_KEY="test")
        return subprocess.check_output([self.client, ROOT / "bin/multicodex", name],
                                       text=True, env=env, timeout=4)

    def test_default_and_named_accounts(self):
        default = self.query("default")
        self.assertIn("5h  ·  72% left", default)
        self.assertIn("1h 40m", default)
        self.assertIn("Weekly  ·  5% left", default)
        self.assertIn("2d 12h", default)
        self.assertIn("cache 60", default)
        work = self.query("work")
        self.assertIn("1h  ·  0% left", work)
        self.assertIn("Extra", work)
        self.assertIn("100% left", work)
        self.assertIn("Reset time unavailable", work)
        self.assertIn("cache 30", work)

    def test_expired_data_and_failures(self):
        expired = self.query("expired")
        self.assertIn("Refreshing", expired)
        self.assertNotIn("0% left", expired)
        self.assertIn("cache 10", expired)
        self.assertEqual(self.query("anonymous").strip(), "signedOut")
        self.assertEqual(self.query("empty").strip(), "unavailable")
        self.assertEqual(self.query("slow").strip(), "timeout")
