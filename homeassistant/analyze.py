"""Summarize and reconstruct deduplicated SomniBridge Recorder streams."""
import argparse
import hashlib
import json
import math
import sqlite3
import tempfile
from contextlib import closing
from collections import Counter, defaultdict
from datetime import datetime
from pathlib import Path


def checked_ack(ack, run, seq):
    if not isinstance(ack, dict):
        return False
    timestamp = ack.get("server_time_ms")
    return (
        type(ack.get("accepted")) is bool
        and ack.get("run_id") == run
        and type(seq) is int
        and type(ack.get("seq")) is int
        and ack["seq"] == seq
        and type(timestamp) is int
        and 0 < timestamp <= 2**53 - 1
        and ack.get("ack_code") == f"{run}-{seq}-{timestamp}"
    )


def received_ms(value):
    if isinstance(value, (int, float)):
        return int(value * 1000)
    return int(datetime.fromisoformat(value.replace("Z", "+00:00")).timestamp() * 1000)


def checked_chunk(packet):
    key, index, count = (packet.get(field) for field in ("batch_id", "chunk_index", "chunk_count"))
    if not isinstance(key, str) or type(index) is not int or type(count) is not int or not 0 <= index < count <= 4096:
        raise ValueError("invalid batch bounds")
    cycle = packet.get("cycle")
    if type(cycle) is not int or not 1 <= cycle <= 100000 or key != f'{packet["run_id"]}-{cycle}':
        raise ValueError("invalid batch identity")
    window = packet.get("sensors")
    if not isinstance(window, dict) or not isinstance(window.get("streams"), list):
        raise ValueError("missing stream list")
    for clock in ("ms", "boot_ms"):
        start, end = (window.get(f"window_{bound}_{clock}") for bound in ("start", "end"))
        if (type(start) is not int or type(end) is not int or start < 0 or
            (clock == "boot_ms" and end < start)):
            raise ValueError(f"invalid {clock} window bounds")
    names = set()
    for stream in window["streams"]:
        if not isinstance(stream, dict) or not isinstance(stream.get("name"), str):
            raise ValueError("invalid stream name")
        name = stream["name"].split(":", 1)[0]
        if name in names:
            raise ValueError("duplicate stream name")
        names.add(name)
        samples = stream.get("samples")
        actual, declared = stream.get("chunk_sample_count"), stream.get("sample_count")
        if (not isinstance(samples, list) or type(actual) is not int or type(declared) is not int
            or actual != len(samples) or not 0 <= actual <= declared):
            raise ValueError(f"invalid sample counts for {name}")
        if samples and (not isinstance(stream.get("origin_boot_ns"), str) or
                        not stream["origin_boot_ns"].isascii() or not stream["origin_boot_ns"].isdigit()):
            raise ValueError(f"invalid boot origin for {name}")
        prior = -1
        for row in samples:
            if (not isinstance(row, list) or len(row) < 2 or type(row[0]) is not int or row[0] < prior or
                any(type(value) not in (int, float) or (type(value) is float and not math.isfinite(value))
                    for value in row[1:])):
                raise ValueError(f"invalid sample or nonmonotonic timestamp for {name}")
            prior = row[0]
    return key, index, count


def immutable_chunk(packet):
    return (packet["batch_id"], packet["chunk_index"], packet["chunk_count"], packet["cycle"],
            packet["sensors"], packet.get("completion", ""))


def summarize(events, raw_output=None):
    # Temporary on-disk index keeps large overnight exports out of RAM.
    with tempfile.TemporaryDirectory(prefix="somnibridge-") as directory:
        with closing(sqlite3.connect(Path(directory) / "analysis.sqlite")) as storage:
            storage.execute("CREATE TABLE sensors (id INTEGER PRIMARY KEY, body TEXT)")
            return summarize_indexed(events, raw_output, storage)


def summarize_indexed(events, raw_output, storage):
    runs = defaultdict(list)
    for event in events:
        if "integrity" in event:
            continue
        packet = event["data"].get("packet")
        if isinstance(packet, dict) and isinstance(packet.get("run_id"), str):
            packet = packet.copy()
            sensors = packet.pop("sensors", None)
            if sensors is not None:
                body = json.dumps(sensors, sort_keys=True, separators=(",", ":"))
                storage.execute("INSERT INTO sensors VALUES (?, ?)", (event["event_id"], body))
            runs[packet["run_id"]].append(dict(event, data=dict(event["data"], packet=packet)))
    storage.commit()

    def load_sensors(event_id):
        row = storage.execute("SELECT body FROM sensors WHERE id = ?", (event_id,)).fetchone()
        return json.loads(row[0]) if row else None

    reports = {}
    for run, records in runs.items():
        batches = defaultdict(dict)
        expected = defaultdict(set)
        ack_codes = defaultdict(set)
        cycles, battery, transitions, receives = set(), [], set(), []
        dropped, volume, duplicates, invalid, missing, watch_acks, unmatched = (0,) * 7
        stops = set()
        duplicate_batches = set()
        invalid_chunks = {}
        conflicts = set()
        by_seq = {}
        dropped_windows = 0
        for event in records:
            packet = event["data"]["packet"]
            receives.append(received_ms(event["received"]))
            event_id = event["event_id"]
            sensors = load_sensors(event_id)
            wire_packet = dict(packet, sensors=sensors)
            volume += len(json.dumps({"packet": wire_packet}, ensure_ascii=False, separators=(",", ":")).encode())
            seq = packet.get("seq")
            ack = event["data"].get("service_response")
            if ack is None:
                missing += 1
            elif checked_ack(ack, run, seq):
                ack_codes[seq].add(ack["ack_code"])
            else:
                invalid += 1
            if packet.get("batch_id") is not None:
                try:
                    key, index, count = checked_chunk(wire_packet)
                except ValueError as exc:
                    invalid_chunks[event["event_id"]] = str(exc)
                else:
                    cycles.add(packet["cycle"])
                    expected[key].add(count)
                    fingerprint = hashlib.sha256(
                        json.dumps(immutable_chunk(wire_packet), sort_keys=True, separators=(",", ":")).encode()
                    ).digest()
                    prior = by_seq.setdefault(seq, (key, fingerprint))
                    if prior[1] != fingerprint:
                        conflicts.update((key, prior[0]))
                    previous = batches[key].get(index)
                    if previous is not None:
                        duplicates += 1
                        duplicate_batches.add(key)
                        if previous[1] != seq or previous[2] != fingerprint:
                            conflicts.add(key)
                    else:
                        batches[key][index] = (event_id, seq, fingerprint)
            if packet.get("battery_percent") is not None:
                battery.append(packet["battery_percent"])
            if packet.get("completion"):
                stops.add(packet["completion"])
            if type(packet.get("dropped_samples")) is int:
                dropped = max(dropped, packet["dropped_samples"])
            if type(packet.get("dropped_windows")) is int:
                dropped_windows = max(dropped_windows, packet["dropped_windows"])
            for change in packet.get("lifecycle_transitions", []):
                transitions.add((change["at_ms"], change["state"]))

        for event in records:
            packet = event["data"]["packet"]
            if packet.get("previous_ack_valid") is True:
                watch_acks += 1
                unmatched += packet.get("previous_ack_code") not in ack_codes[packet.get("previous_ack_seq")]

        coverage = defaultdict(Counter)
        first, last, frequencies, maximum = {}, {}, defaultdict(list), defaultdict(set)
        incomplete = {}
        timings = defaultdict(lambda: {"equal_timestamps": 0, "repeated_values": 0, "max_delta_ns": 0})
        previous_measurement = {}
        wall_gaps = []
        previous_window = None
        for key, parts in sorted(batches.items(), key=lambda item: int(item[0].rsplit("-", 1)[1])):
            count = max(expected[key])
            absent = sorted(set(range(count)) - set(parts))
            if absent or len(expected[key]) != 1:
                incomplete[key] = {"missing_indices": absent, "reported_counts": sorted(expected[key])}
            if key in incomplete or key in conflicts:
                continue
            samples = defaultdict(list)
            metadata = {}
            consistent = True
            window = load_sensors(parts[0][0])
            if window["window_end_ms"] < window["window_start_ms"]:
                wall_gaps.append([key, "clock moved backwards", window["window_start_ms"], window["window_end_ms"]])
            if previous_window is not None and abs(window["window_start_ms"] - previous_window) > 2000:
                wall_gaps.append([key, "gap or clock change", previous_window, window["window_start_ms"]])
            previous_window = window["window_end_ms"]
            for index, (event_id, _, _) in sorted(parts.items()):
                part = load_sensors(event_id)
                if any(part[field] != window[field] for field in (
                    "window_start_ms", "window_end_ms", "window_start_boot_ms", "window_end_boot_ms"
                )):
                    consistent = False
                if [s["name"] for s in part["streams"]] != [s["name"] for s in window["streams"]]:
                    consistent = False
                for stream in part["streams"]:
                    name = stream["name"].split(":", 1)[0]
                    current = {k: v for k, v in stream.items() if k not in ("samples", "chunk_sample_count")}
                    if metadata.setdefault(name, current) != current:
                        consistent = False
                    samples[name].extend(stream["samples"])
            wrong_counts = [name for name, stream in metadata.items() if len(samples[name]) != stream["sample_count"]
                            or any(a[0] > b[0] for a, b in zip(samples[name], samples[name][1:]))]
            if not consistent or wrong_counts:
                incomplete[key] = {"metadata_consistent": consistent, "sample_count_or_order_errors": wrong_counts}
                continue
            for name, stream in metadata.items():
                rows = samples[name]
                coverage[name]["windows_seen"] += 1
                coverage[name]["windows_available"] += stream.get("available") is True
                coverage[name]["samples"] += len(rows)
                if stream.get("actual_hz") is not None:
                    frequencies[name].append(stream["actual_hz"])
                if stream.get("min_sample_period_ns"):
                    maximum[name].add(1e9 / stream["min_sample_period_ns"])
                if not rows or stream.get("origin_boot_ns") is None:
                    continue
                origin = int(stream["origin_boot_ns"])
                prior = previous_measurement.get(name)
                for row in rows:
                    ns = origin + row[0]
                    if prior is not None and ns >= prior[0]:
                        delta = ns - prior[0]
                        timing = timings[name]
                        timing["equal_timestamps"] += delta == 0
                        timing["repeated_values"] += row[1:] == prior[1]
                        timing["max_delta_ns"] = max(timing["max_delta_ns"], delta)
                    prior = (ns, row[1:])
                previous_measurement[name] = prior
                first[name] = min(first.get(name, origin + rows[0][0]), origin + rows[0][0])
                last_ns = origin + rows[-1][0]
                last[name] = max(last.get(name, last_ns), last_ns)
                if raw_output:
                    wall_start = window["window_start_ms"]
                    boot_start = window["window_start_boot_ms"] * 1_000_000
                    for offset, *values in rows:
                        ns = origin + offset
                        row = {"run_id": run, "batch_id": key, "sensor": name, "boot_ns": str(ns),
                               "estimated_utc_ms": wall_start + (ns - boot_start) / 1e6, "values": values}
                        raw_output.write(json.dumps(row, separators=(",", ":")) + "\n")

        receives.sort()
        reports[run] = {
            "requests": len(records),
            "missing_cycles_through_last_received": sorted(set(range(1, max(cycles, default=0) + 1)) - cycles),
            "communication_gaps_ms_over_60s": [[a, b, b - a] for a, b in zip(receives, receives[1:]) if b - a > 60000],
            "server_ack_valid": len(records) - missing - invalid,
            "server_ack_unavailable": missing,
            "server_ack_invalid": invalid,
            "watch_ack_reports": watch_acks,
            "watch_ack_unmatched": unmatched,
            "incomplete_batches": incomplete,
            "conflicting_batches": sorted(conflicts),
            "invalid_chunks": invalid_chunks,
            "measurement_gaps_or_clock_changes": wall_gaps,
            "sample_timing": dict(timings),
            "duplicate_chunks": duplicates,
            "duplicate_batches": len(duplicate_batches),
            "dropped_samples_reported": dropped,
            "dropped_windows_reported": dropped_windows,
            "lifecycle_transitions": sorted(transitions),
            "battery_first_last_percent": [battery[0], battery[-1]] if battery else None,
            "battery_consumption_percentage_points": battery[0] - battery[-1] if battery else None,
            "approximate_request_bytes": volume,
            "completion_reasons": sorted(stops),
            "sensor_coverage": dict(coverage),
            "actual_hz_min_mean_max": {name: [min(hz), sum(hz) / len(hz), max(hz)]
                                       for name, hz in frequencies.items()},
            "advertised_max_hz": {name: sorted(hz) for name, hz in maximum.items()},
            "recording_span_ms": {name: (last[name] - first_ns) / 1e6 for name, first_ns in first.items()},
        }
    return reports


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("events", type=Path)
    parser.add_argument("--raw", type=Path, help="Write deduplicated sensor samples as JSONL")
    args = parser.parse_args()
    integrity = Counter()

    def read_events():
        with args.events.open(encoding="utf-8-sig") as stream:
            for line in stream:
                if line.strip():
                    event = json.loads(line)
                    if "integrity" in event:
                        integrity[event["integrity"]] += 1
                    else:
                        yield event

    if args.raw:
        with args.raw.open("x", encoding="utf-8") as output:
            result = summarize(read_events(), output)
    else:
        result = summarize(read_events())
    print(json.dumps({"runs": result, "recorder_integrity": dict(integrity)}, indent=2))


if __name__ == "__main__":
    main()
