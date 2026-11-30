# Home Assistant Recorder setup and export

## Update the script

The HTTPS endpoint, bearer authentication, timer gate and ACK response are unchanged. The checked-in [scripts.yaml](scripts.yaml) writes small `huawei_night_test_fragment` events and a compact logbook summary. It includes the fragment size and an attempt timestamp. Existing 12,000-character Recorder fragments are supported by the extractor. The new script uses 10,000 ASCII characters per fragment. JSON escaping can at most double their size, and the identity and other event fields are bounded. The synthetic escaping test checks the serialized event against the 32 KiB limit.

If the live instance already uses the working 12,000-character script, it can remain in service for 1.1. Update it to add the optional watchdog feed and explicit retry identity. Wait until the current run is over. From the Home Assistant terminal, back up the current file, merge **only** `huawei_night_test` from this repository, then check and reload:

```sh
cp -p /config/scripts.yaml "/config/scripts.yaml.somnibridge-$(date +%Y%m%d-%H%M%S).bak"
ha core check
```

In Developer Tools → Actions run `script.reload`, or use the existing script’s YAML editor and verify the action after saving. Confirm Recorder rules permit `huawei_night_test_fragment`. Retain any existing `huawei_night_test_packet` history. Arm the timer for 16 hours just before the test. If the new script fails, restore the previous **working fragmented** script from the backup, rerun `ha core check`, and reload scripts. Preserve unrelated edits by restoring only the SomniBridge block if the file changed meanwhile.

An event in Developer Tools establishes event firing. A matching `accepted: true` establishes script acceptance. Verify actual Recorder storage by reconstructing complete windows from a read-only export. For durable ACKs in a future deployment, a separate ingest service could commit a sensor hash and bytes under unique key `(run_id, seq)` in one fully synchronized transaction, respond only after commit, return the same receipt for equal hashes and reject conflicting hashes. That would require its own versioned durability field, retention and migration policy. The current watch and script use bounded on-watch retention in the meantime.

## Optional watchdog

Load [watchdog.yaml](watchdog.yaml) as a Home Assistant package using your existing package setup. It exposes `sensor.somnibridge_last_packet` and `sensor.somnibridge_watchdog`, with receipt, freshest measured sample, expected deadline, run, battery and completion as attributes. Change the thresholds in the package if needed. No notification actions are installed. A future automation can trigger on entry into `interrupted`; timer expiry and received completion produce `idle` and `complete`. A deliberate stop with no delivered completion cannot be inferred until the timer stops or the completion arrives. Historical uploads alone do not advance the measured timestamp to receipt time. The package cannot restart the watch. Keep existing Endel Sleep Lab and emergency automations.

## Read-only export

For a consistent offline copy, use a Home Assistant backup containing Recorder or SQLite’s online backup. A direct copy of a live database can omit WAL transactions. Prefer these targeted one-line queries against the live database through SQLite’s read-only connection. Each query is a single read transaction. Replace the `-16 hours` interval as needed before re-running.

```sh
sqlite3 -readonly -header -column /config/home-assistant_v2.db "SELECT t.event_type,count(*) AS events,sum(CASE WHEN d.shared_data IS NULL OR d.shared_data IN ('','{}','null') THEN 1 ELSE 0 END) AS empty,max(length(CAST(d.shared_data AS BLOB))) AS max_bytes FROM events e JOIN event_types t USING(event_type_id) LEFT JOIN event_data d USING(data_id) WHERE t.event_type IN ('huawei_night_test_fragment','huawei_night_test_packet') AND e.time_fired_ts>=strftime('%s','now','-16 hours')+0 GROUP BY t.event_type;"
```

```sh
set -o pipefail; umask 077; sqlite3 -readonly -header -csv /config/home-assistant_v2.db "SELECT e.event_id,e.time_fired_ts,t.event_type,d.shared_data FROM events e JOIN event_types t USING(event_type_id) LEFT JOIN event_data d USING(data_id) WHERE t.event_type IN ('huawei_night_test_fragment','huawei_night_test_packet') AND e.time_fired_ts>=strftime('%s','now','-16 hours')+0 ORDER BY e.event_id;" | gzip -c > /config/somnibridge-events.csv.gz.tmp && mv /config/somnibridge-events.csv.gz.tmp /config/somnibridge-events.csv.gz
```

Copy from the authenticated Samba config share in Windows PowerShell 5.1. Use your HA host name and configured share name.

```powershell
New-Item -ItemType Directory -Force .\diagnostic-exports | Out-Null
Copy-Item -LiteralPath '\\homeassistant.local\config\somnibridge-events.csv.gz' -Destination .\diagnostic-exports\
cmd.exe /d /c "python homeassistant\extract.py diagnostic-exports\somnibridge-events.csv.gz > diagnostic-exports\events.jsonl"
python homeassistant\analyze.py diagnostic-exports\events.jsonl --raw diagnostic-exports\samples.jsonl
```

Use `cmd.exe` for redirection under PowerShell 5.1 to avoid its default UTF-16 encoding. For SQLite use the same extractor with the consistent snapshot path. The analyzer uses local temporary disk for sensor payloads and may need several gigabytes of free disk with a full-night export. Keep database, JSONL and CSV files private, including the exported file in the Samba share.

Extractor output is JSONL with separate integrity records for missing, invalid and empty events. Legacy fragments are accepted only in complete ordered groups with consistent identifiers and ACK timing. The legacy format has no attempt ID, so indistinguishable retries inside the timing resolution cannot be ruled out. Version 1.1 uses an explicit attempt marker. The analyzer compares immutable sensor payload and chunk identity, allowing changed receipt time, ACK and telemetry on retries. Conflicting batches and incomplete windows are excluded from raw output and reported. A zero exit code indicates the tools ran successfully. Inspect report counts, incomplete and conflicting batches, timestamp gaps, and the completion reason before treating the run as complete.
