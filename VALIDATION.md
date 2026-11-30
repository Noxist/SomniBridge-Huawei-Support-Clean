# SomniBridge 1.1.2 validation

## Cloud tests

Run from the repository root. Install Python’s PyYAML and Jinja2 to exercise the templates and install TypeScript in a temporary tools directory for the watch tests. These are development-time dependencies. Neither app nor HA runtime needs a new package.

```sh
python -m unittest discover -s homeassistant -v
SOMNIBRIDGE_TYPESCRIPT=/path/to/typescript node --test tools/test-watch-storage.cjs
git -c core.whitespace=cr-at-eol diff --check
sh tools/check-staged-signing.sh
```

The watch harness transpiles the actual spool, diagnostic packet and session classes to JavaScript and exercises them against host file and platform doubles. It covers a failed rename, integrity and size limits, a short write, retention, same-boot recovery, reboot, negative ACKs, cancellation, authorization checks, task variants, same-task ID recovery and persisted publication failures. Template tests exercise Jinja/YAML with synthetic data. They do not initialize a Home Assistant instance or compile ArkTS.

## Live View decision procedure

Install as an update with the existing signing identity. On the reported Swiss Huawei Watch Ultimate 2 MCH-AL00 (firmware 7.0.0.116, SP53C432E3R1P3), use DevEco Studio 6.1.1 and API 24. The cloud used public OpenHarmony declarations annotated for API 24 where applicable. The installed Huawei SDK and the firmware are required for final compilation and entitlement checks.

1. With the app stopped and visible, tap **Check Live View**. If asked, grant notifications and let the app recheck. Capture **Notifications**, both kit capabilities, **Template**, and **DATA_TRANSFER** mode output. A denied or errored authorization result is a permission finding. An unsupported kit, template or mode after authorization is an explicit capability finding.
2. Select the default **Task API: Single mode**, then start a run. Check that a single status notification displays the duration, Wi-Fi availability, accepted bytes and recording state. Confirm it refreshes about every 30 seconds and disappears on stop. Check for repeated alerts and wakeups with Sleep Mode enabled and the debugger disconnected.
3. To compare API 12 and API 21+, stop the run, let pending uploads drain, and verify the previous task is gone before switching. Record the returned and registered system notification IDs. A successful ordinary status publication does not establish Live View support.
4. Check sensor timestamps over a 30-minute background run. Record interruptions and any OS cancellation code actually delivered to the app.

## Physical watch acceptance

HUAWEI WATCH Ultimate 2 MCH-AL00, reported device firmware 7.0.0.116. Use the signed API 24 build. Note firmware, build SHA, charge level, permissions, profile, and start/end UTC for each run. Record the Run ID from the first accepted packet. Enable **Sleep Mode** manually and leave TruSleep configured normally. Confirm the watch has its own Wi-Fi. Run the duration checks with the debugger disconnected and use HA for observation.

For brief diagnostic capture, run these commands from Windows PowerShell with the DevEco SDK’s hdc on PATH. Stop the first command with Ctrl+C. Keep logs in the ignored export directory.

```powershell
hdc list targets
New-Item -ItemType Directory -Force .\diagnostic-exports | Out-Null
hdc hilog | Select-String -Pattern 'SomniBridge|BackgroundTask' | Tee-Object -FilePath .\diagnostic-exports\watch.log
```

For each test, run the read-only size and gzip queries in the [Recorder instructions](homeassistant/README.md) after allowing Recorder to commit. Analyze the CSV with `extract.py` and `analyze.py`. Keep raw data and logs private.

| Stage | Procedure | Pass criteria |
| --- | --- | --- |
| Foreground and Sleep Mode | Collect 2 minutes foreground. Enable Sleep Mode, turn off the screen and leave the watch untouched for 5 minutes. | Fresh sensor timestamps continue. The system may show mandatory UI. There are no intentional screen wakeups, vibration or sounds from the app. Telemetry identifies the task variant and records the status notification publication outcome. |
| 30 minutes, 1 hour, 14 hours | Run progressively longer on MAX, past the prior 17-minute interruption. Check fresh measurement ages and sampled windows as well as upload receipt. Record battery at the start/end and pending/retained MiB. | Stable rates relative to the test’s foreground period, no unexplained gaps, real accepted-byte progress, and a completion reason of `duration_elapsed` on the 14-hour run. Any interruption without a reported OS reason is unresolved. |
| Brief and extended Wi-Fi loss | Disconnect watch Wi-Fi for 2 minutes, reconnect, then repeat across a longer outage. Keep Sleep Mode enabled. | Pending disk bytes grow while capture continues when the OS permits it. Receipt and measurement freshness age independently. After reconnect, older windows keep their original timestamps, identities and sample counts. Reconstruct them once. Record an OS cancellation if the task expires while offline. |
| Process interruption and reboot | With at least two committed windows pending, terminate the app using DevEco’s process control or recreate the process under the device’s normal policy. Reopen it on the same boot. Repeat with a normal reboot. | Same-boot recovery preserves the original ID and deadline. Already committed pending windows replay, and the unobserved interval is visible. Detected reboot permits replay only. A user Stop or a real OS cancellation must never automatically resume capture. |
| Storage and rejection | For a separate signed test build, reduce `DEFAULT_SPOOL_BYTES` below two measured windows and induce Wi-Fi loss. Then test network errors, timer expiry and re-arm before tapping **Sync saved data**. Avoid filling the watch filesystem. | Capture stops with a visible capacity error and reported unsaved samples. Previously committed data survives. Timer rejection produces a matching negative ACK, stops sending and preserves pending windows. Manual sync can upload after re-arm. |
| Live View | Check the on-watch UI and journal across real transfers, including at least 30 minutes of background collection. Inspect system cancellation numbers if present. | The same notification ID receives updates tied to accepted bytes. No update fakes progress during an outage. Report entitlement errors and actual Sleep Mode UI behavior. |
| Recorder | Compare per-stream totals, completed cycles, chunk and fragment integrity, previous ACKs and sample gaps against watch diagnostics for the entire run. | Complete reconstructed batches, no unresolved conflicts, no unexplained drop counters, and coherent measurement/receipt times. Script ACK, recovered Recorder rows and durable-at-ACK evidence are distinct. |

When measuring overhead, record wall and boot delays from the window journal and upload durations from packet metrics. Capture battery start/end and spool growth with the debugger detached. Measure CPU in a separate short profiled test to avoid biasing the overnight run. A result from a short run does not establish overnight behavior.

## Acceleration calibration

On a stable surface with the watch off the wrist, note UTC for each segment. Leave at least 30 seconds settled in each of six orientations, aligning +X, −X, +Y, −Y, +Z and −Z against gravity. Exclude repositioning and the first and last 5 seconds of each segment. Record orientation in a private note. Follow with 60 seconds of gentle, timed translations along each axis while keeping orientation fixed. If one edge needs a nonmagnetic support, use it and note the angle. Avoid impacts and magnets.

Export raw JSONL as shown in the Recorder instructions. For the two acceleration streams, use `estimated_utc_ms` to select the noted segments and `boot_ns` to align streams within a boot. Compute per-axis median and median Euclidean norm in each static segment. For the motion segments, align nearest neighbors within 20 ms, report unmatched pairs, axis correlation, slope and intercept, and compare measured jitter/repetition in the analyzer output. Use 9.80665 m/s² as the reference magnitude. A gravity-containing stream in m/s² should exhibit a predominantly signed gravity vector that reverses in paired orientations. A gravity-removed stream should be near zero when stationary and respond to gentle translations. Record sensor IDs, advertised range/resolution, actual sample rates and firmware with the results.

Accept a unit or scale interpretation only if its axis signs, stationary and motion behavior and documented units agree across repeated runs. Report an unresolved anomaly if the two streams continue to have near-identical motion with the observed ~101× differential. Calibration output does not modify the raw samples.
