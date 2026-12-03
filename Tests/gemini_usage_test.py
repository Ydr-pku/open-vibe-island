"""Regression fixtures for the read-only Antigravity collector (no real credentials)."""
import datetime
import importlib.util
from pathlib import Path
import shutil
import sqlite3
import tempfile
import time
import unittest
from unittest.mock import patch

SCRIPT = Path(__file__).resolve().parents[1] / "Sources/OpenIslandApp/Resources/gemini-usage.py"
spec = importlib.util.spec_from_file_location("gemini_usage", SCRIPT)
collector = importlib.util.module_from_spec(spec)
spec.loader.exec_module(collector)


def varint(value):
    result = bytearray()
    while value >= 128:
        result.append((value & 127) | 128)
        value >>= 7
    result.append(value)
    return bytes(result)


def message(items):
    result = b""
    for key, value in items:
        if isinstance(value, str):
            value = value.encode()
        if isinstance(value, bytes):
            result += varint(key * 8 + 2) + varint(len(value)) + value
        else:
            result += varint(key * 8) + varint(value)
    return result


class GeminiCollectorTests(unittest.TestCase):
    def test_rfc3339_fraction_lengths_and_timezone_offsets(self):
        for fraction in ["", ".2", ".23", ".232", ".2326", ".23265", ".232650", ".232650123"]:
            raw = "2026-11-27T11:23:56" + fraction + "+02:00"
            expected = datetime.datetime(2026, 11, 27, 9, 23, 56, tzinfo=datetime.timezone.utc).timestamp()
            expected += float(fraction[:7] or 0)
            self.assertAlmostEqual(collector.iso_timestamp(raw), expected, places=5)
        self.assertEqual(collector.iso_timestamp("2026-11-27T09:23:56.23265Z"),
                         collector.iso_timestamp("2026-11-27T11:23:56.232650+02:00"))

    def test_five_digit_expiry_reaches_quota_api(self):
        with tempfile.TemporaryDirectory() as directory:
            profile = Path(directory)
            (profile / "antigravity-oauth-token").write_text(
                '{"token":{"access_token":"fixture","expiry":"2099-01-01T00:00:00.23265+02:00"}}')
            response = {"buckets": [{"bucketId": "gemini-test", "window": "weekly", "remainingFraction": .4}]}
            with patch.object(collector, "request", return_value=response) as request:
                windows, error = collector.weekly(profile)
            self.assertIsNone(error)
            self.assertEqual(windows[0]["remaining"], 40)
            request.assert_called_once()

    def test_deduplicates_steps_generations_and_copies_and_filters_other_models(self):
        now = int(time.time()) - 60
        usage = message([(1, 42), (2, 100), (3, 30), (5, 50), (9, 10), (10, 20), (11, "request-one")])
        step = message([(24, message([(1, 42), (12, "gemini-example")])),
                        (8, message([(1, now)])), (9, usage)])
        generation = message([(1, message([(3, 42), (4, usage)]))])
        claude = message([(24, message([(12, "claude-example")])),
                          (8, message([(1, now)])),
                          (9, message([(2, 999), (11, "request-claude")]))])
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            db = sqlite3.connect(root / "conversation.db")
            db.execute("create table steps (idx integer, metadata blob)")
            db.execute("create table gen_metadata (idx integer, data blob)")
            db.executemany("insert into steps values (?, ?)", [(1, step), (2, claude)])
            db.execute("insert into gen_metadata values (?, ?)", (1, generation))
            db.commit()
            db.close()
            shutil.copyfile(root / "conversation.db", root / "copy.db")
            (root / "broken.db").symlink_to(root / "missing.db")
            (root / "conversation_summaries.db").write_bytes(b"not a conversation store")
            records, errors = collector.history([root, root])
            self.assertEqual(errors, [])
            self.assertEqual(records, [{"timestamp": now, "tokens": 180}])

    def test_weekly_filters_short_windows_and_non_gemini_and_uses_only_weekly(self):
        with tempfile.TemporaryDirectory() as directory:
            profile = Path(directory)
            (profile / "antigravity-oauth-token").write_text(
                '{"token":{"access_token":"fixture","expiry":"2099-01-01T00:00:00Z"}}')
            buckets = [
                {"bucketId": "gemini-a", "window": "weekly", "remainingFraction": .25},
                {"bucketId": "gemini-b", "window": "session", "remainingFraction": .01},
                {"bucketId": "3p-a", "window": "weekly", "remainingFraction": .02},
                {"bucketId": "gemini-c", "window": "weekly", "remainingFraction": .03, "disabled": True},
            ]
            with patch.object(collector, "request", return_value={"groups": [{"buckets": buckets}]}):
                windows, error = collector.weekly(profile)
            self.assertIsNone(error)
            self.assertEqual(windows, [{"remaining": 25, "resetsAt": None}])

    def test_synthetic_reset_and_invalid_fraction_are_unknown(self):
        now = time.time()
        reset = datetime.datetime.fromtimestamp(now + 7 * 86400, datetime.timezone.utc).isoformat()
        self.assertEqual(collector.weekly_window({"remainingFraction": 1, "resetTime": reset}, now),
                         {"remaining": 100, "resetsAt": None})
        for invalid in [float("nan"), float("inf"), -1, 2, True, "0.5"]:
            self.assertIsNone(collector.weekly_window({"remainingFraction": invalid}, now))

    def test_wal_database_without_sidecars_falls_back_to_immutable_read(self):
        now = int(time.time()) - 60
        usage = message([(1, 42), (2, 120), (11, "request-wal")])
        step = message([(24, message([(1, 42), (12, "gemini-4-carbon")])),
                        (8, message([(1, now)])), (9, usage)])
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            db_path = root / "closed_wal.db"
            db = sqlite3.connect(db_path)
            db.execute("pragma journal_mode=wal")
            db.execute("create table steps (idx integer, metadata blob)")
            db.execute("insert into steps values (?, ?)", (1, step))
            db.commit()
            db.close()
            for suffix in ("-wal", "-shm"):
                sidecar = Path(str(db_path) + suffix)
                if sidecar.exists():
                    sidecar.unlink()
            real_connect = sqlite3.connect

            def fake_connect(target, *args, **kwargs):
                if isinstance(target, str) and target.endswith("?mode=ro"):
                    raise sqlite3.OperationalError("unable to open database file")
                return real_connect(target, *args, **kwargs)

            with patch.object(sqlite3, "connect", side_effect=fake_connect):
                records, errors = collector.history([root])
            self.assertEqual(errors, [])
            self.assertEqual(records, [{"timestamp": now, "tokens": 120}])

    def test_collect_separates_multiple_providers_in_configured_order(self):
        import hashlib
        import json

        now = int(time.time()) - 60
        with tempfile.TemporaryDirectory() as directory:
            home = Path(directory)
            settings_dir = home / ".t3/userdata"
            settings_dir.mkdir(parents=True)
            (settings_dir / "settings.json").write_text(json.dumps({
                "providerInstances": {
                    "antigravity": {
                        "driver": "antigravity",
                        "displayName": "Antigravity",
                        "enabled": True,
                    },
                    "antigravity_antigravityultra": {
                        "driver": "antigravity",
                        "displayName": "AntigravityUltra",
                        "enabled": True,
                    },
                }
            }))

            for instance_id, email, tokens, req_id in [
                ("antigravity", "first@example.com", 200, "req-1"),
                ("antigravity_antigravityultra", "second@example.com", 500, "req-2"),
            ]:
                digest = hashlib.sha256(instance_id.encode()).hexdigest()
                profile = settings_dir / "providers/antigravity" / digest / "antigravity-acp"
                (profile / "conversations").mkdir(parents=True)
                (profile / "antigravity-oauth-token").write_text(json.dumps({
                    "id_token_email": email,
                    "token": {"access_token": instance_id, "expiry": "2099-01-01T00:00:00Z"},
                }))
                db = sqlite3.connect(profile / "conversations/conv.db")
                db.execute("create table steps (idx integer, metadata blob)")
                step = message([(24, message([(1, 42), (12, "gemini-4-carbon")])),
                                (8, message([(1, now)])),
                                (9, message([(1, 42), (2, tokens), (11, req_id)]))])
                db.execute("insert into steps values (?, ?)", (1, step))
                db.commit()
                db.close()

            def fake_request(url, token, body, env=None):
                fraction = 0.31 if token == "antigravity" else 0.95
                return {"buckets": [{"bucketId": "gemini-weekly", "window": "weekly", "remainingFraction": fraction}]}

            with patch.object(collector, "request", side_effect=fake_request):
                snapshot = collector.collect(home=home, extra_data_dirs="")

            self.assertEqual([p["id"] for p in snapshot["providers"]],
                             ["antigravity", "antigravity_antigravityultra"])
            self.assertEqual([p["name"] for p in snapshot["providers"]],
                             ["Antigravity", "AntigravityUltra"])
            self.assertNotEqual(snapshot["providers"][0]["accountID"], snapshot["providers"][1]["accountID"])
            self.assertEqual(snapshot["providers"][0]["records"], [{"timestamp": now, "tokens": 200}])
            self.assertEqual(snapshot["providers"][1]["records"], [{"timestamp": now, "tokens": 500}])
            self.assertAlmostEqual(snapshot["providers"][0]["weekly"]["remaining"], 31)
            self.assertAlmostEqual(snapshot["providers"][1]["weekly"]["remaining"], 95)


if __name__ == "__main__":
    unittest.main()
