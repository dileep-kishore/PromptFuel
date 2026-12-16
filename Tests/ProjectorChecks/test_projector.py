"""Regression fixtures for the exact Python runtime used on the SSH peers."""

import hashlib
import json
import re
import os
import runpy
import sqlite3
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest.mock import patch

SCRIPT = (
    Path(__file__).resolve().parents[2]
    / "Sources/PromptFuelCore/History/Resources/history_projector.py"
)
P = runpy.run_path(str(SCRIPT))
START = 1735689600000
DAY = P["DAY"]


class WorkAntigravityProjection(unittest.TestCase):
    def test_exact_work_requests_use_real_times_and_aliases(self):
        start = P["millis"]("2025-01-03T08:00:00Z")
        end = start + 7 * DAY
        with tempfile.TemporaryDirectory() as folder:
            home = Path(folder)
            base = home / ".t3/userdata"
            work = (
                base
                / "providers/antigravity"
                / hashlib.sha256(b"antigravity").hexdigest()
                / "antigravity-acp/conversations"
            )
            work.mkdir(parents=True)
            work_db = work / "secret-session.db"
            work_db.touch()
            config = {
                "driver": "antigravity",
                "enabled": True,
                "usageAccess": "allowed",
                "config": {
                    "authMethod": "oauth-business",
                    "gcpProject": "private-project",
                },
            }
            settings = base / "settings.json"
            settings.write_text(
                json.dumps({"providerInstances": {"antigravity": config}})
            )
            db = sqlite3.connect(base / "statev2.sqlite")
            self.addCleanup(db.close)
            db.execute("PRAGMA journal_mode=WAL")
            db.execute(
                "CREATE TABLE orchestration_v2_projection_provider_threads(driver,provider_instance_id,payload_json)"
            )
            db.commit()
            owned = json.dumps(
                {
                    "nativeThreadRef": {
                        "nativeId": "secret-session",
                        "strength": "strong",
                    }
                }
            )
            db.execute(
                "INSERT INTO orchestration_v2_projection_provider_threads VALUES ('antigravity','antigravity',?)",
                (owned,),
            )
            db.commit()
            cache = base / "usage-antigravity-cache-v1.json"
            a, b, c = [
                "antigravity:" + ref
                for ref in ("7:secret-a", "11:secret-b", "12:secret-c")
            ]

            def row(
                stamp,
                quality,
                aliases,
                *,
                output=40,
                session=1,
                model=0,
                model_quality=2,
            ):
                return [
                    stamp,
                    model,
                    session,
                    70,
                    30,
                    5,
                    output,
                    15,
                    "secret-weak-key",
                    0,
                    model_quality,
                    quality,
                    aliases,
                ]

            def save(records, other_shard=None, version=2):
                unrelated = row(start + 17, 2, ["antigravity:11:foreign"])
                models = {"m": [[1467, 0]]} if version == 2 else {}
                databases = {
                    str(work_db): {"c": records, **models},
                    str(base / "personal" / "other.db"): {"c": [unrelated]},
                }
                if other_shard is not None:
                    databases[str(work / "other.db")] = other_shard
                cache.write_text(
                    json.dumps(
                        {
                            "version": version,
                            "strings": [
                                "secret-model",
                                "secret-session",
                                "other",
                                "gemini-2.5-pro",
                                "gemini-2.5-pro-high",
                                "gemini-2.5-flash",
                                "claude-opus-4-5",
                                "gemini-2.5-secret",
                                "gemini-2.5-secret-thinking-high",
                                "claude-Secret_Test@20250101",
                            ],
                            "databases": databases,
                        }
                    )
                )
                os.utime(cache, ns=((end - 2) * 1_000_000,) * 2)

            def project():
                out = P["project"](home, "antigravity", start, end)
                page = P["envelope"](out, "local", "antigravity", 0, "-")
                serialized = json.dumps(page)
                for sensitive in ["secret", "private-project", str(home), "foreign"]:
                    self.assertNotIn(sensitive, serialized)
                return page

            rows = [
                row(start, 2, [a]),
                row(start - 1, 1, [a, b]),
                row(start + 20, 1, [b, c]),
                row(start + 20.5, 0, [b]),
                row(start, 2, [c]),
                row(start + 1, 2, []),
                row(start + 1, 2, ["antigravity:11:wrong-session"], session=2),
                row(end - 1, 2, ["antigravity:11:after-source-observation"]),
            ]
            save(rows)
            page = project()
            self.assertTrue(page["available"])
            # Peers can still run a T3 build that writes version 1.
            save(rows, version=1)
            self.assertEqual(project()["rows"], page["rows"])
            save(rows, version=3)
            with self.assertRaisesRegex(ValueError, "unknown work request cache"):
                project()
            save(rows)
            self.assertEqual(
                page["accountScope"],
                P["digest"]("antigravity-work-project", "private-project"),
            )
            other = dict(
                config,
                config=dict(config["config"], gcpProject="other-private-project"),
            )
            settings.write_text(
                json.dumps({"providerInstances": {"antigravity": other}})
            )
            switched = project()
            self.assertNotEqual(switched["accountScope"], page["accountScope"])
            self.assertNotEqual(switched["revision"], page["revision"])
            for mode in (
                {"enabled": False},
                {"usageAccess": "denied"},
                {"usageAccess": None},
            ):
                settings.write_text(
                    json.dumps(
                        {"providerInstances": {"antigravity": dict(config, **mode)}}
                    )
                )
                restricted = project()
                self.assertFalse(restricted["available"])
                self.assertEqual(
                    "accessDenied" in restricted["notes"], mode != {"usageAccess": None}
                )
                self.assertEqual(
                    (restricted["rows"], restricted["outsideAliases"]), ([], [])
                )
            settings.write_text(
                json.dumps({"providerInstances": {"antigravity": config}})
            )
            self.assertEqual(
                (page["complete"], page["providerTime"], len(page["rows"])),
                ([], end - 2, 1),
            )
            record = page["rows"][0]
            self.assertEqual(
                (record["stamp"], record["usage"]), (start, [70, 30, 5, 0, 40, 15])
            )
            self.assertEqual(len(record["aliases"]), 3)
            self.assertEqual(record["id"], min(record["aliases"]))
            self.assertEqual(page["outsideAliases"], [])
            primary = row(start, 2, [a], model=3, model_quality=4)
            effort = row(start, 1, [a, b], model=4, model_quality=4)
            weak_model = row(start, 2, [b], model=5, model_quality=1)
            save([primary, effort, weak_model])
            priced = project()["rows"][0]
            self.assertEqual(priced["model"], "gemini-2.5-pro")
            self.assertFalse(priced.get("pricingUnavailable"))
            save([row(start, 2, [b], model=7, model_quality=4)])
            private_row = project()["rows"][0]
            lookup = hashlib.sha256(b"vertex_ai/gemini-2.5-secret").hexdigest()
            self.assertEqual(private_row["model"], "sha256:" + lookup)
            self.assertEqual(private_row["usage"], priced["usage"])
            save([row(start, 2, [a], model=7, model_quality=4),
                  row(start, 1, [a, b], model=8, model_quality=4)])
            self.assertEqual(project()["rows"][0]["model"], "sha256:" + lookup)
            save([row(start, 2, [b], model=9, model_quality=4)])
            dated = hashlib.sha256(b"vertex_ai/claude-Secret_Test@20250101").hexdigest()
            self.assertEqual(project()["rows"][0]["model"], "sha256:" + dated)
            save([effort])
            self.assertEqual(project()["aliasEvidence"][0]["model"], "gemini-2.5-pro")
            for index in (5, 7):
                conflicting = row(start, 1, [b], model=index, model_quality=4)
                save([primary, effort, conflicting])
                price_gap = project()
                self.assertEqual(price_gap["conflicts"], [])
                self.assertEqual(
                    price_gap["rows"],
                    [dict(priced, model=None, pricingUnavailable=True)],
                )
                save([effort, conflicting])
                weak_price_gap = project()["aliasEvidence"][0]
                self.assertTrue(weak_price_gap["pricingUnavailable"])
                self.assertNotIn("model", weak_price_gap)
            save([row(start, 2, [b], model=6, model_quality=4)])
            self.assertEqual(project()["rows"][0]["model"], "claude-opus-4-5")
            db.execute(
                "INSERT INTO orchestration_v2_projection_provider_threads VALUES ('antigravity','antigravity',?)",
                (
                    json.dumps(
                        {"nativeThreadRef": {"nativeId": "other", "strength": "strong"}}
                    ),
                ),
            )
            db.commit()
            updated = row(start + 40, 2, [b], output=41, session=2)
            updated[3] = 60
            save(rows, {"c": [updated]})
            merged = project()
            self.assertEqual(merged["conflicts"], [])
            self.assertEqual(
                merged["rows"], [dict(record, usage=[70, 30, 5, 0, 41, 15])]
            )
            save(rows, {"n": True})
            partial = project()
            self.assertEqual(partial["rows"], [record])
            self.assertIn("incomplete", partial["notes"])
            earlier = [
                row(start - 1, 2, [a, b]),
                row(start - 10, 0, [b, c]),
                row(start - 40 * DAY, 2, ["antigravity:11:expired"]),
                row(start - 1, 1, ["antigravity:11:weak"]),
                row(end + 100, 2, ["antigravity:11:future"]),
            ]
            save(earlier)
            prior = project()
            self.assertEqual(prior["rows"], [])
            prior_group = {"aliases": record["aliases"], "priorStamp": start - 1}
            weak_group = {
                "aliases": [
                    P["digest"]("antigravity-work-request", "antigravity:11:weak")
                ],
                "usage": [70, 30, 5, 0, 40, 15],
            }
            self.assertCountEqual(prior["aliasEvidence"], [prior_group, weak_group])
            save([row(start - 1, 0, [a, b]), row(start + 7, 1, [b, c], output=99)])
            weak = project()
            self.assertEqual(weak["rows"], [])
            self.assertEqual(
                weak["aliasEvidence"],
                [{"aliases": record["aliases"], "usage": [70, 30, 5, 0, 99, 15]}],
            )
            with patch.dict(P["project"].__globals__, MAX_EVENTS=2):
                save([earlier[2]] * 3 + [row(start + 1, 2, [a])])
                self.assertEqual(len(project()["rows"]), 1)
            with patch.dict(P["project"].__globals__, PAGE=1):
                save(earlier + [row(start, 2, ["antigravity:11:unrelated"])])
                projection = P["project"](home, "antigravity", start, end)
                initial = P["envelope"](projection, "local", "antigravity", 0, "-")
                self.assertTrue(initial["rows"] and not initial["aliasEvidence"])
                cursor, chunks = initial["next"], []
                while cursor is not None:
                    part = P["envelope"](
                        projection,
                        "local",
                        "antigravity",
                        cursor,
                        initial["revision"],
                    )
                    self.assertEqual(part["rows"], [])
                    self.assertEqual(len(part["aliasEvidence"]), 1)
                    chunks.extend(part["aliasEvidence"])
                    cursor = part["next"]
                self.assertEqual(chunks, prior["aliasEvidence"])
                save([row(start, 2, ["antigravity:11:unrelated"])])
                with self.assertRaises(ValueError):
                    P["envelope"](
                        P["project"](home, "antigravity", start, end),
                        "local",
                        "antigravity",
                        1,
                        initial["revision"],
                    )
            save(rows)
            original_read = P["read_json"]

            def changing(path, cap):
                value = original_read(path, cap)
                if path.name == cache.name:
                    os.utime(cache, ns=((end - 3) * 1_000_000,) * 2)
                return value

            assert_changed = self.assertRaisesRegex(ValueError, "changed during read")
            with (
                patch.dict(P["project"].__globals__, read_json=changing),
                assert_changed,
            ):
                project()
            save(rows + [row(start - 1, 2, [b], output=50)])
            disputed = project()
            self.assertEqual(
                (disputed["rows"], disputed["conflictGroups"]),
                ([], [record["aliases"]]),
            )
            self.assertEqual(disputed["conflicts"], record["aliases"])
            save(list(reversed(rows)))
            self.assertEqual(project(), page)
            with patch.dict(P["project"].__globals__, PAGE=1):
                save(rows + [row(start + 2, 2, ["antigravity:11:second"])])
                first = project()
                self.assertFalse(first["split"])
                self.assertEqual(first["next"], 1)
                save(rows)
                with self.assertRaises(ValueError):
                    P["envelope"](
                        P["project"](home, "antigravity", start, end),
                        "local",
                        "antigravity",
                        1,
                        first["revision"],
                    )
            save([])
            self.assertEqual((project()["rows"], project()["complete"]), ([], []))
            self.assertEqual(
                db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(), (0, 0, 0)
            )
            db.close()
            # Darwin SQLite can retain empty WAL sidecars when the last writer closes.
            (base / "statev2.sqlite-wal").unlink(missing_ok=True)
            (base / "statev2.sqlite-shm").unlink(missing_ok=True)
            self.assertFalse((base / "statev2.sqlite-shm").exists())
            self.assertTrue(project()["available"])
            self.assertFalse((base / "statev2.sqlite-shm").exists())
            config["config"]["authMethod"] = "oauth-personal"
            settings.write_text(
                json.dumps({"providerInstances": {"antigravity": config}})
            )
            google = project()
            self.assertTrue(google["available"])
            self.assertEqual(google["accountScope"], page["accountScope"])
            config["config"]["gcpProject"] = " "
            settings.write_text(
                json.dumps({"providerInstances": {"antigravity": config}})
            )
            self.assertIn("accessDenied", project()["notes"])
            config["config"]["gcpProject"] = "private-project"
            config["displayName"] = "Antigravity - Personal"
            settings.write_text(
                json.dumps({"providerInstances": {"antigravity": config}})
            )
            self.assertIn("accessDenied", project()["notes"])
            config["config"]["authMethod"] = "oauth-business"
            settings.write_text(
                json.dumps({"providerInstances": {"antigravity": config}})
            )
            self.assertIn("accessDenied", project()["notes"])
            config["config"]["authMethod"] = "oauth-personal"
            config["displayName"] = 42
            settings.write_text(
                json.dumps({"providerInstances": {"antigravity": config}})
            )
            self.assertIn("accessDenied", project()["notes"])
            del config["displayName"]
            config["config"]["authMethod"] = "gemini-api-key"
            settings.write_text(
                json.dumps({"providerInstances": {"antigravity": config}})
            )
            self.assertFalse(project()["available"])
            cache.unlink()
            self.assertIn("accessDenied", project()["notes"])
            config["config"]["authMethod"] = "oauth-business"
            config["usageAccess"] = "denied"
            settings.write_text(
                json.dumps({"providerInstances": {"antigravity": config}})
            )
            denied = project()
            self.assertIn("accessDenied", denied["notes"])
            self.assertIsNone(denied["accountScope"])
            config["usageAccess"] = "allowed"
            settings.write_text(
                json.dumps({"providerInstances": {"antigravity": config}})
            )
            missing = project()
            self.assertIn("absent", missing["notes"])
            self.assertEqual(missing["accountScope"], page["accountScope"])
            settings.write_text(
                json.dumps({"providerInstances": {"antigravity": other}})
            )
            self.assertEqual(project()["accountScope"], switched["accountScope"])

    def test_week_boundaries_follow_the_quota_reset(self):
        swift = (SCRIPT.parents[1] / "WorkAntigravityWeek.swift").read_text()
        anchor = re.search(r"resetAnchor: Int64 = ([0-9_]+)", swift).group(1)
        self.assertEqual(int(anchor.replace("_", "")), P["WORK_WEEK_ANCHOR"])
        for first, last in [
            ("2026-03-05T16:06:48Z", "2026-03-12T16:06:48Z"),
            ("2026-10-29T16:06:48Z", "2026-11-05T16:06:48Z"),
            ("2026-12-10T16:06:48Z", "2026-12-17T16:06:48Z"),
            ("2027-03-11T16:06:48Z", "2027-03-18T16:06:48Z"),
            ("2027-11-04T16:06:48Z", "2027-11-11T16:06:48Z"),
        ]:
            start, end = map(P["millis"], (first, last))
            with patch.object(time, "time_ns", return_value=(end + DAY) * 1_000_000):
                self.assertTrue(P["valid_work_week"](start, end))
                self.assertFalse(P["valid_work_week"](start, end - 1))
                self.assertFalse(P["valid_work_week"](start + DAY, end + DAY))
        friday, next_friday = map(P["millis"], ("2026-12-11T08:00:00Z", "2026-12-18T08:00:00Z"))
        with patch.object(time, "time_ns", return_value=next_friday * 1_000_000):
            self.assertFalse(P["valid_work_week"](friday, next_friday))


def message(identity, stamp, output, reason):
    inner = {
        "id": identity,
        "model": "claude-opus-4-5",
        "content": "private@example.test",
        "usage": {"input_tokens": 100, "output_tokens": output},
    }
    if reason != "absent":
        inner["stop_reason"] = reason
    return {
        "type": "assistant",
        "sessionId": "private-session",
        "requestId": "private-request-" + identity,
        "timestamp": stamp,
        "message": inner,
    }


class ProjectorChecks(unittest.TestCase):
    def test_utc_cutoff_and_precision(self):
        for suffix in (
            "5Z",
            "50Z",
            "500Z",
            "5000z",
            "50000z",
            "500000Z",
            "500000001+00:00",
        ):
            self.assertEqual(P["millis"]("2025-01-01T00:00:00." + suffix), START + 500)
        self.assertEqual(P["millis"]("2025-01-01T23:59:59.999999999z"), START + DAY - 1)
        self.assertEqual(
            P["millis"]("2025-01-02T01:59:59.999999+02:00"), START + DAY - 1
        )
        self.assertEqual(P["millis"]("1969-12-31T23:59:59.999999Z"), -1)

    def test_final_candidates_and_coverage_across_days_and_copies(self):
        with tempfile.TemporaryDirectory() as temp:
            home = Path(temp)
            logs = home / ".claude/projects/test"
            logs.mkdir(parents=True)
            early = "2025-01-01T23:59:59.500Z"
            late = "2025-01-02T00:00:00.500Z"
            first = message("first", early, 0, None)
            second = message("second", early, 14, None)
            completed = [message(i, late, 40, "end_turn") for i in ("first", "second")]
            legacy = message("legacy", early, 12, "absent")
            cases = {
                "a": [first, second, *completed, legacy],
                "b": [first, second],
                "c": completed,
            }
            for filename, records in cases.items():
                (logs / (filename + ".jsonl")).write_text(
                    "".join(json.dumps(x) + "\n" for x in records)
                )

            def project(s, e):
                out = P["project"](home, "claude", s, e)
                self.assertNotIn(
                    "private", json.dumps(P["envelope"](out, "peer1", "claude", 0, "-"))
                )
                return out

            day1 = project(START, START + DAY)
            day2 = project(START + DAY, START + 2 * DAY)
            whole = project(START, START + 2 * DAY)
            self.assertEqual((day1.complete, day2.complete), ({START}, {START + DAY}))
            self.assertEqual((len(day1.rows), len(day2.rows)), (1, 2))
            self.assertEqual(set(day1.rows) | set(day2.rows), set(whole.rows))
            self.assertFalse(whole.conflicts)
            metadata = logs / "metadata.jsonl"
            copy = message("first", late, 40, "end_turn")
            del copy["message"]["model"]
            metadata.write_text(json.dumps(copy) + "\n")
            self.assertEqual(project(START, START + 2 * DAY).rows, whole.rows)
            copy["message"]["speed"] = "fast"
            metadata.write_text(json.dumps(copy) + "\n")
            mixed = project(START, START + 2 * DAY)
            self.assertFalse(mixed.conflicts)
            self.assertEqual(len(mixed.rows), 3)
            self.assertEqual(sum(bool(r.get("pricingUnavailable")) for r in mixed.rows.values()), 1)
            files = P["files"]
            with patch.dict(
                P["scan_native"].__globals__, files=lambda *args: list(reversed(files(*args)))
            ):
                self.assertEqual(project(START, START + 2 * DAY).rows, mixed.rows)
            metadata.unlink()
            (logs / "d.jsonl").write_text(
                json.dumps(message("second", late, 99, "end_turn")) + "\n"
            )
            conflict = project(START, START + 2 * DAY)
            self.assertEqual(
                (len(conflict.conflicts), len(conflict.rows), conflict.complete),
                (1, 2, {START}),
            )
            files = P["files"]
            with patch.dict(
                P["scan_native"].__globals__,
                files=lambda *args: list(reversed(files(*args))),
            ):
                reversed_order = project(START, START + 2 * DAY)
            self.assertEqual(reversed_order.complete, conflict.complete)
            self.assertEqual(reversed_order.rows, conflict.rows)
            self.assertEqual(reversed_order.conflicts, conflict.conflicts)
            (logs / "e.jsonl").write_text(
                json.dumps(message("unfinished", early, 19, None)) + "\n"
            )
            partial = project(START, START + DAY)
            self.assertFalse(partial.complete)
            self.assertEqual(len(partial.rows), 1)
            self.assertIn("incomplete", partial.notes)

    def test_cli_preserves_results_errors_and_overflow(self):
        with tempfile.TemporaryDirectory() as temp:
            home = Path(temp)
            exe = home / "codexbar"
            exe.touch(mode=0o700)
            run = P["run_cli"]
            for connection in ("", "test"):
                with self.subTest(connection=connection), patch.dict(
                    os.environ, SSH_CONNECTION=connection
                ):
                    exe.write_text("#!/bin/sh\nprintf '%s' '{\"records\":[]}'\nexec >&-\n")
                    self.assertEqual(run(exe, home, START, START + DAY), {"records": []})
                    exe.write_text("#!/bin/sh\nexit 64\n")
                    with self.assertRaisesRegex(ValueError, "native ledger unavailable"):
                        run(exe, home, START, START + DAY)
                    exe.write_text("#!/bin/sh\nprintf 123456\n")
                    with (
                        patch.dict(run.__globals__, MAX_LEDGER=4),
                        self.assertRaises(P["TransferLimit"]),
                    ):
                        run(exe, home, START, START + 30 * DAY)

            exe.write_text(
                "#!/usr/bin/python3\nimport os\n"
                "reader, writer = os.pipe()\n"
                "if os.fork() == 0:\n"
                "    os.close(1)\n    os.close(writer)\n    os.read(reader, 1)\n    os._exit(0)\n"
                "os.write(1, b'{}')\nos._exit(0)\n"
            )
            with patch.dict(os.environ, SSH_CONNECTION="test"):
                self.assertEqual(run(exe, home, START, START + DAY), {})
                with (
                    patch.object(os, "killpg", side_effect=PermissionError("signal denied")),
                    self.assertRaisesRegex(PermissionError, "signal denied"),
                    P["cli_process"](["/bin/sleep", "5"], {}) as (child, _),
                ):
                    self.addCleanup(child.wait, timeout=2)
                    self.addCleanup(child.kill)
                    self.assertIsNone(child.poll())

    def test_unknown_tier_is_unpriced(self):
        native = P["native_row"](
            "opaque",
            START,
            "unattributed",
            [70, 30, 0, 0, 40, 15],
            "gpt-5",
            "ultrafast",
        )
        self.assertIsNone(native["tier"])
        self.assertTrue(native["pricingUnavailable"])
        self.assertEqual(native["usage"], [70, 30, 0, 0, 40, 15])

    def test_page_budget_stops_child_and_rejects_expired_request(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            fake = root / "cli"
            fake.write_text(
                '#!/bin/sh\necho $$ > "$HOME/leader"\n/bin/sleep 5 & echo $! > "$HOME/child"\nwait\n'
            )
            fake.chmod(0o700)
            driver = """
import runpy,sys,os,time
from pathlib import Path
module=runpy.run_path(sys.argv.pop(1))
main=module['main']
def project(home, source, start, end):
    (home/'started').touch()
    return module['run_cli'](home/'cli',home/'.codex',start,end)
main.__globals__['project']=project
main()
"""

            def call(budget, absolute):
                cmd = [
                    sys.executable,
                    "-IB",
                    "-c",
                    driver,
                    str(SCRIPT),
                    "peer1",
                    "codex",
                    str(START),
                    str(START + DAY),
                    "0",
                    "-",
                    str(budget),
                    str(absolute),
                ]
                return subprocess.run(
                    cmd,
                    env={
                        "HOME": str(root),
                        "PATH": "/usr/bin:/bin",
                        "SSH_CONNECTION": "test",
                    },
                    timeout=2,
                    capture_output=True,
                    check=False,
                )

            self.assertNotEqual(call(500, int(time.time() * 1000) - 1000).returncode, 0)
            self.assertFalse((root / "started").exists())
            before = time.monotonic()
            self.assertNotEqual(call(350, int(time.time() * 1000) + 5000).returncode, 0)
            self.assertLess(time.monotonic() - before, 1.5)

            def assert_cli_gone():
                for name in ("leader", "child"):
                    pid = int((root / name).read_text())
                    for _ in range(50):
                        try:
                            os.kill(pid, 0)
                        except ProcessLookupError:
                            break
                        time.sleep(0.01)
                    else:
                        self.fail("Owned CLI process outlived the remote page budget.")

            assert_cli_gone()
            fake.write_text(
                '#!/bin/sh\necho $$ > "$HOME/leader"\n/bin/sleep 3 </dev/null >/dev/null 2>&1 & echo $! > "$HOME/child"\nexit 64\n'
            )
            with subprocess.Popen(
                ["/bin/sleep", "5"], start_new_session=True
            ) as sibling:
                try:
                    self.assertNotEqual(
                        call(250, int(time.time() * 1000) + 5000).returncode, 0
                    )
                    assert_cli_gone()
                    self.assertIsNone(sibling.poll())
                finally:
                    sibling.terminate()


if __name__ == "__main__":
    unittest.main()
