"""Synthetic Recorder/retry tests. Run from the repository root."""
import copy
import csv
import gzip
import io
import json
import sqlite3
import tempfile
import unittest
from datetime import datetime, timezone
from pathlib import Path

from analyze import summarize
from extract import FRAGMENT, LEGACY, events, reconstruct

ROOT = Path(__file__).parent


def packet():
    return {
        "run_id": "synthetic-run", "seq": 1, "cycle": 1, "batch_id": "synthetic-run-1",
        "chunk_index": 0, "chunk_count": 1,
        "sensors": {
            "window_start_ms": 1000, "window_end_ms": 2000,
            "window_start_boot_ms": 100, "window_end_boot_ms": 1100,
            "streams": [{
                "name": "accelerometer", "sample_count": 2, "chunk_sample_count": 2,
                "origin_boot_ns": "100000000", "available": True,
                "samples": [[0, 1.25, 2, 3], [10000000, 1.5, 2, 3]],
            }],
        },
    }


def reply(p, at):
    return {"run_id": p["run_id"], "seq": p["seq"], "accepted": True,
            "server_time_ms": at, "ack_code": f'{p["run_id"]}-{p["seq"]}-{at}'}


def fragments(p, start=1, size=100, attempt="a", at=3000, ack=None):
    raw = json.dumps({"request": p, "response": reply(p, at) if ack is None else ack}, ensure_ascii=True)
    parts = [raw[i:i + size] for i in range(0, len(raw), size)]
    for index, data in enumerate(parts):
        event = dict(run_id=p["run_id"], seq=p["seq"], cycle=p.get("cycle"), fragment_count=len(parts),
                     total_chars=len(raw), fragment_index=index, fragment="J" + data + "X")
        if attempt:
            event.update(attempt_id=attempt, fragment_size=size)
        yield start + index, at / 1000, FRAGMENT, json.dumps(event)


class RecorderTests(unittest.TestCase):
    def test_identical_retry_with_new_ack_once(self):
        p = packet()
        repeated = dict(p, previous_ack_valid=True)
        records = list(reconstruct([*fragments(p), *fragments(repeated, start=50, attempt="b", at=4000)]))
        output = io.StringIO()
        run = summarize(records, output)[p["run_id"]]
        self.assertEqual(run["duplicate_chunks"], 1)
        self.assertEqual(run["server_ack_valid"], 2)
        self.assertEqual(run["conflicting_batches"], [])
        self.assertEqual(len(output.getvalue().splitlines()), 2)

    def test_conflicting_retry_excluded(self):
        p = packet()
        changed = copy.deepcopy(p)
        changed["sensors"]["streams"][0]["samples"][0][1] = 9
        records = list(reconstruct([*fragments(p), *fragments(changed, start=50, attempt="b")]))
        output = io.StringIO()
        run = summarize(records, output)[p["run_id"]]
        self.assertEqual(run["conflicting_batches"], ["synthetic-run-1"])
        self.assertEqual(output.getvalue(), "")

    def test_incomplete_attempt_orphans_and_retry(self):
        p = packet()
        first = list(fragments(p))
        retry = list(fragments(p, start=50, attempt="b"))
        mixed = list(reconstruct(first[:2] + retry[2:] + list(fragments(p, start=100, attempt="c"))))
        self.assertEqual(mixed[0]["integrity"], "incomplete_fragments")
        self.assertEqual(mixed[1]["integrity"], "orphan_fragment")
        self.assertEqual(mixed[-1]["data"]["packet"], p)
        self.assertEqual(list(reconstruct(first[:-1]))[-1]["integrity"], "incomplete_fragments")

    def test_duplicate_index_wrong_wrapper_and_bad_ack(self):
        rows = list(fragments(packet()))
        duplicate = (2, *rows[0][1:])
        duplicated = list(reconstruct([rows[0], rows[1], (3, *rows[1][1:])]))
        self.assertEqual(duplicated[1]["integrity"], "invalid_event")
        row = (duplicate[0], *duplicate[1:3], duplicate[3].replace('"J', '"Q', 1))
        self.assertEqual(list(reconstruct([row]))[0]["integrity"], "invalid_event")
        self.assertEqual(list(reconstruct(fragments(packet(), ack={})))[0]["integrity"], "invalid_event")

    def test_legacy_events_and_legacy_fragments(self):
        p = dict(packet(), test_payload="A" * 14000)
        source = [(1, 2, LEGACY, None), (2, 2, LEGACY, json.dumps({"packet": p, "service_response": reply(p, 3000)})),
                  *fragments(p, start=3, size=12000, attempt=None)]
        result = list(reconstruct(source))
        self.assertEqual(result[0]["integrity"], "empty_legacy_payload")
        self.assertEqual(result[1]["data"]["packet"], result[2]["data"]["packet"])

    def test_partial_legacy_retry_cannot_borrow_later_ack(self):
        p = dict(packet(), test_payload="A" * 14000)
        first = list(fragments(p, size=12000, attempt=None))
        second = list(fragments(p, size=12000, attempt=None, start=10, at=4000))
        result = list(reconstruct([first[0], second[1]]))
        self.assertEqual(result[0]["integrity"], "invalid_event")
        self.assertIn("ambiguous fragments", result[0]["detail"])

    def test_invalid_chunk_and_window_counts(self):
        p = packet()
        p["sensors"]["streams"][0]["chunk_sample_count"] += 1
        run = summarize(reconstruct(fragments(p)))[p["run_id"]]
        self.assertTrue(run["invalid_chunks"])
        p["sensors"]["streams"][0]["chunk_sample_count"] -= 1
        p["sensors"]["streams"][0]["sample_count"] += 1
        run = summarize(reconstruct(fragments(p)))[p["run_id"]]
        self.assertTrue(run["incomplete_batches"])
        p["chunk_count"] = 2
        run = summarize(reconstruct(fragments(p)))[p["run_id"]]
        self.assertEqual(run["incomplete_batches"]["synthetic-run-1"]["missing_indices"], [1])

    def test_database_and_csv_gzip(self):
        source = list(fragments(packet()))
        with tempfile.TemporaryDirectory() as directory:
            db = Path(directory) / "synthetic.db"
            with sqlite3.connect(db) as connection:
                connection.executescript("""
                  CREATE TABLE events (event_id, time_fired_ts, event_type_id, data_id);
                  CREATE TABLE event_types (event_type_id, event_type);
                  CREATE TABLE event_data (data_id, shared_data);
                """)
                connection.execute("INSERT INTO event_types VALUES (1, ?)", (FRAGMENT,))
                connection.executemany("INSERT INTO events VALUES (?, ?, 1, ?)",
                                       [(i, time, i) for i, time, _, _ in source])
                connection.executemany("INSERT INTO event_data VALUES (?, ?)", [(i, row) for i, _, _, row in source])
            expected = list(events(db))
            for name, opener in (("out.csv", open), ("out.csv.gz", gzip.open)):
                path = Path(directory) / name
                with opener(path, "wt", encoding="utf-8", newline="") as stream:
                    writer = csv.writer(stream)
                    writer.writerow(("event_id", "time_fired_ts", "event_type", "shared_data"))
                    writer.writerows(source)
                self.assertEqual(list(events(path)), expected)


class TemplateTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        try:
            import yaml
            from jinja2.nativetypes import NativeEnvironment
        except ImportError:
            raise unittest.SkipTest("Install PyYAML and Jinja2 to exercise HA templates")
        cls.env = NativeEnvironment()
        cls.env.filters.update(to_json=lambda value, ensure_ascii=False: json.dumps(value, ensure_ascii=ensure_ascii))
        cls.script = yaml.safe_load((ROOT / "scripts.yaml").read_text())["huawei_night_test"]
        cls.watchdog = yaml.safe_load((ROOT / "watchdog.yaml").read_text())["template"][1]

    def render(self, template, **variables):
        return self.env.from_string(template).render(**variables)

    def test_worst_case_fragment_escaping(self):
        p = dict(packet(), run_id="Z" * 80, test_payload='\\"😀\u0000' * 6000)
        steps = self.script["sequence"][2]["then"]
        raw = self.render(steps[0]["variables"]["raw_json"], p=p, reply=reply(p, 3000))
        size = steps[0]["variables"]["fragment_size"]
        template = steps[2]["repeat"]["sequence"][0]["event_data"]["fragment"]
        payloads = []
        for index in range(1, (len(raw) - 2) // size + 2):
            wrapped = self.render(template, raw_json=raw, fragment_size=size, repeat={"index": index})
            event = dict(run_id=p["run_id"], seq=2**53 - 1, cycle=2**53 - 1, fragment_count=20,
                         fragment_index=index - 1, fragment_size=size, total_chars=len(raw) - 1,
                         attempt_id="2026-11-28T08:01:02.123456+01:00", fragment=wrapped)
            self.assertLess(len(json.dumps(event, ensure_ascii=True).encode()), 32768)
            payloads.append(wrapped[1:-1])
        self.assertEqual(json.loads("".join(payloads))["request"], p)

    def test_watchdog_uses_freshness_separately_from_receipt(self):
        state = self.watchdog["sensor"][0]["state"]
        thresholds = self.watchdog["variables"]
        now = datetime.fromtimestamp(1000, timezone.utc)
        timer = {"last_changed": datetime.fromtimestamp(750, timezone.utc)}
        for age, expected in ((30, "healthy"), (45, "healthy"), (60, "delayed"),
                              (100, "degraded"), (181, "interrupted")):
            rendered = self.render(state, **thresholds, now=lambda: now,
                                   as_timestamp=lambda timestamp, fallback=None: timestamp.timestamp(),
                                   states=type("States", (), {"timer": {"huawei_night_test": timer},
                                                              "__call__": lambda self, name: 999000})(),
                                   state_attr=lambda entity, attr: (1000 - age) * 1000 if attr == "fresh_ms" else 0,
                                   is_state=lambda entity, value: True)
            self.assertEqual(rendered.strip(), expected)


if __name__ == "__main__":
    unittest.main()
