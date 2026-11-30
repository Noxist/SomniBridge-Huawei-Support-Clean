"""Reconstruct SomniBridge Recorder events from a SQLite snapshot, CSV or gzip CSV."""
import argparse
import csv
import gzip
import json
import re
import sqlite3
from contextlib import closing
from pathlib import Path

from analyze import checked_ack

LEGACY = "huawei_night_test_packet"
FRAGMENT = "huawei_night_test_fragment"
RUN = re.compile(r"[A-Za-z0-9_-]{1,80}\Z")
MAX_CHARS = 1024 * 1024


def rows(source):
    if source.suffix.lower() in (".csv", ".gz"):
        opener = gzip.open if source.suffix.lower() == ".gz" else open
        with opener(source, "rt", encoding="utf-8-sig", newline="") as stream:
            csv.field_size_limit(MAX_CHARS * 2)
            reader = csv.DictReader(stream)
            required = ("event_id", "time_fired_ts", "event_type", "shared_data")
            if not set(required) <= set(reader.fieldnames or ()):
                raise ValueError("CSV requires " + ", ".join(required))
            for row in reader:
                if row["event_type"] in (LEGACY, FRAGMENT):
                    yield int(row["event_id"]), float(row["time_fired_ts"]), row["event_type"], row["shared_data"]
        return

    uri = source.resolve().as_uri() + "?mode=ro"
    with closing(sqlite3.connect(uri, uri=True)) as connection:
        columns = {row[1] for row in connection.execute("PRAGMA table_info(events)")}
        if {"event_type_id", "data_id", "time_fired_ts"} <= columns:
            query = """
                SELECT e.event_id, e.time_fired_ts, t.event_type, d.shared_data
                FROM events e JOIN event_types t ON t.event_type_id = e.event_type_id
                LEFT JOIN event_data d ON d.data_id = e.data_id
                WHERE t.event_type IN (?, ?) ORDER BY e.event_id
            """
        elif {"event_type", "event_data", "time_fired"} <= columns:
            query = """
                SELECT event_id, time_fired, event_type, event_data
                FROM events WHERE event_type IN (?, ?) ORDER BY event_id
            """
        else:
            raise ValueError("Unsupported Recorder events schema")
        yield from connection.execute(query, (LEGACY, FRAGMENT))


def object_json(raw):
    value = json.loads(raw)
    if not isinstance(value, dict):
        raise ValueError("expected JSON object")
    return value


def diagnostic(event_id, reason, detail=""):
    return {"event_id": event_id, "integrity": reason, "detail": detail}


def packet_event(data, event_id, received, identity=None, first_received=None):
    packet = data.get("request", data.get("packet"))
    ack = data.get("response", data.get("service_response"))
    if not isinstance(packet, dict) or not RUN.fullmatch(str(packet.get("run_id", ""))) or (
        not isinstance(packet.get("run_id"), str) or type(packet.get("seq")) is not int
    ):
        raise ValueError("invalid packet identity")
    if identity is not None:
        if (packet["run_id"], packet["seq"], packet.get("cycle")) != identity:
            raise ValueError("fragment identity differs from reconstructed request")
        if not checked_ack(ack, packet["run_id"], packet["seq"]) or ack["accepted"] is not True:
            raise ValueError("fragment response has no valid accepted ACK")
        if isinstance(first_received, (int, float)) and ack["server_time_ms"] > int(first_received * 1000) + 1:
            raise ValueError("ambiguous fragments: server ACK timestamp follows the first fragment")
    return {"event_id": event_id, "received": received, "data": {"packet": packet, "service_response": ack}}


def fragment_header(data):
    run, seq, cycle = data["run_id"], data["seq"], data.get("cycle")
    if not isinstance(run, str) or not RUN.fullmatch(run) or type(seq) is not int or (
        cycle is not None and type(cycle) is not int
    ):
        raise ValueError("invalid fragment identity")
    attempt = data.get("attempt_id")
    if attempt is not None and (not isinstance(attempt, str) or not 1 <= len(attempt) <= 80):
        raise ValueError("invalid attempt ID")
    count, size, total, index = (data["fragment_count"], data.get("fragment_size", 12000),
                                 data["total_chars"], data["fragment_index"])
    if any(type(n) is not int for n in (count, size, total, index)) or not (
        1 <= size <= 12000 and 1 <= total <= MAX_CHARS and count == (total + size - 1) // size
        and 0 <= index < count
    ):
        raise ValueError("invalid fragment bounds")
    wrapped = data["fragment"]
    if not isinstance(wrapped, str) or not wrapped.startswith("J") or not wrapped.endswith("X"):
        raise ValueError("missing J/X wrapper")
    part = wrapped[1:-1]
    if not part.isascii() or len(part) != min(size, total - size * index):
        raise ValueError("invalid fragment character length or encoding")
    return ((run, seq, cycle), attempt, count, size, total), index, part


def reconstruct(records):
    header = None
    pieces = []
    first = None
    first_received = None
    previous_id = -1
    # The HA script is queued and emits a contiguous, ordered sequence of fragments.
    # Restart on index zero even when a legacy retry has the same packet identity.
    for event_id, received, kind, raw in records:
        if event_id <= previous_id:
            raise ValueError("Recorder input must be ordered by strictly increasing event_id")
        previous_id = event_id
        try:
            if kind == LEGACY:
                if pieces:
                    yield diagnostic(first, "incomplete_fragments", f"{len(pieces)}/{header[2]}")
                    pieces = []
                if not raw or raw.strip() in ("{}", "null", '""'):
                    yield diagnostic(event_id, "empty_legacy_payload")
                else:
                    yield packet_event(object_json(raw), event_id, received)
                continue
            new_header, index, part = fragment_header(object_json(raw))
            if pieces and (new_header != header or index == 0):
                yield diagnostic(first, "incomplete_fragments", f"{len(pieces)}/{header[2]}")
                pieces = []
            if not pieces and index != 0:
                yield diagnostic(event_id, "orphan_fragment", str(index))
                continue
            if index != len(pieces):
                raise ValueError(f"duplicate, missing or out-of-order fragment index {index}")
            if index == 0:
                header, first, first_received = new_header, event_id, received
            pieces.append(part)
            if len(pieces) == header[2]:
                body = "".join(pieces)
                pieces = []
                yield packet_event(object_json(body), first, received, header[0], first_received)
        except (TypeError, ValueError, KeyError) as exc:
            if pieces:
                yield diagnostic(first, "incomplete_fragments", f"{len(pieces)}/{header[2]}")
                pieces = []
            yield diagnostic(event_id, "invalid_event", str(exc.args[0]) if exc.args else type(exc).__name__)
    if pieces:
        yield diagnostic(first, "incomplete_fragments", f"{len(pieces)}/{header[2]}")


def events(source):
    return reconstruct(rows(Path(source)))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path)
    args = parser.parse_args()
    for event in events(args.source):
        print(json.dumps(event, ensure_ascii=True, separators=(",", ":")))


if __name__ == "__main__":
    main()
