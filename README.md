# SomniBridge 1.1.2

SomniBridge collects raw diagnostic sensor data on a HUAWEI WATCH Ultimate 2 and uploads it to Home Assistant over the watch’s own Wi-Fi. A session targets 14 hours. The app builds on Huawei’s [standalone networking and background tasks sample](https://github.com/Explore-In-HMOS/how-to-implement-standalone-network-requests-background-tasks) and [heart-rate subscription example](https://github.com/Explore-In-HMOS/fitness-health-kit). See [LICENSE](LICENSE).

## Build and install on Windows

Leave the current test running until you are ready to stop it and install the update. Keep the signed baseline HAP and its signing setup privately as a rollback copy. Use a separate checkout to preserve local DevEco settings.

```powershell
git clone --branch codex/somnibridge-reliability-v1.1 https://github.com/Noxist/SomniBridge.git SomniBridge-v11
Set-Location SomniBridge-v11
powershell.exe -File .\configure-local.ps1
```

1. Enter the Home Assistant token at the secure prompt. For a compile-only build, use `-Dummy` in a checkout without local credentials.
2. Open the checkout root in DevEco Studio 6.1.1. Sync with HarmonyOS SDK 6.1.1 (API 24). In **Project Structure → Signing Configs**, apply the same certificate and profile as the verified 1.0 build. Keep tracked build-profile changes local. Build the signed HAP with **Build → Build Hap(s)/APP(s) → Build Hap(s)**. Use the same bundle ID and keep the signed build private.
3. Connect the Ultimate 2 using the same DevEco device connection as the baseline. Select the watch and run the `entry` configuration. With the SDK’s `hdc.exe` on PATH, the equivalent installation checks are:

   ```powershell
   hdc list targets
   hdc install -r .\entry\build\default\outputs\default\entry-default-signed.hap
   ```

   Substitute the actual signed HAP output path if the signing/product configuration gives it a different name.
4. Follow the [Recorder setup](homeassistant/README.md), connect the watch to its own Wi-Fi, arm the Home Assistant timer for 16 hours and tap **Check Live View** while the app is open, approve notifications if prompted, and then tap **Start** with **MAX** selected. Grant supported permissions. Confirm accepted packets in Recorder, then disconnect the debugger before judging the background test.

The SDK, Home Assistant Core and physical watch are required for final compatibility testing. The cloud tests use host file and platform doubles and synthetic Recorder data.

## Recording and recovery

- Completed windows are written to the private app files directory under `somnibridge-v11`. One checksummed file contains the immutable sensor JSON and assigned chunk sequences for a whole window. The file is flushed before an atomic same-directory rename. An incomplete temporary file is detected and removed on next process launch. A failed checksum stops replay and preserves the affected committed file for inspection. Exact durability across sudden power loss depends on native filesystem behavior and remains unverified.
- A validated, matching negative ACK stops recording and protects queued data. A validated positive ACK marks a chunk accepted for this process. After the last chunk is accepted, the whole window is renamed as retained. A process exit midway through a window’s upload may replay the whole window with identical sequence numbers and sensor payloads. Telemetry on retries can change. Receipt, script acceptance and durable Recorder storage are distinct. The current API supplies script acceptance only.
- The spool defaults to 2 GiB, keeps at least 64 MiB filesystem headroom and never preallocates. A capacity or write failure stops capture and reports the unsaved window. Accepted windows are eligible for expiry after seven days from acceptance when the spool next opens. Pending files have no automatic expiry. Only the oldest window being sent is loaded into the upload queue. At the measured 800 KB per window, 14 hours of measurements would be about 1.34 GB of sensor JSON before spool overhead. Measure actual capacity on the watch.
- On foreground launch, an interrupted run can resume from its committed data on the same boot, within its original 14-hour monotonic deadline. A detected reboot or inconsistent wall/boot clock stops collection for that run and permits pending upload only. Detection compares the stored clocks and can miss a reboot that closely mimics their prior relationship. Completed windows survive process death. Samples still in the current in-memory window may be lost on abrupt termination.
- Explicit stop ends collection and allows up to one minute for uploads. OS cancellation, rejected sessions and loss of a foreground-only fallback stop immediately. Re-arm the timer and use **Sync saved data** explicitly after cancellation or a server stop. Sync sends pending windows without collecting new samples. Resolve pending data before starting a new run.
- The watch displays and journals lifecycle transitions, task cancellation reasons, Live View results, permission/subscription status, timer gaps, sampling silence, Wi-Fi changes, ACK failures, battery and spool sizes. It includes a bounded tail in packets and writes redacted operational lines under the `SomniBridge` hilog tag. An abrupt kill can leave no final journal entry. The absence of the next heartbeat only indicates interruption.

## Background execution and sensors

The default task uses the single-mode `BackgroundMode.DATA_TRANSFER` overload from the wearable reference samples. **Task API** cycles through single mode, API 12 array mode and the explicit API 21+ Live View request. Stop and verify the old task is gone before comparing variants. Single mode returns no system notification ID. **Check Live View** probes notification authorization, capabilities and the registry. It can prompt only when tapped while stopped and in the foreground. [Wearable networking sample](https://github.com/Explore-In-HMOS/how-to-implement-standalone-network-requests-background-tasks)

SomniBridge also publishes its own `SERVICE_INFORMATION` notification with elapsed recording time, watch Wi-Fi status and bytes accepted since the task started. It updates the same app-owned notification about every 30 seconds with `isAlertOnce` and removes it at recording stop. The watch controls the initial alert according to its settings. The status notification is independent of the system Live View, and its publication does not establish DATA_TRANSFER progress compliance. [Bluetooth connectivity reference](https://github.com/Explore-In-HMOS/how-to-make-bluetooth-connectivity-monitor)

Successful task creation, registry confirmation, notification ID, authorization, initial publication and later publications have separate status fields. If start returns an invalid notification ID, only a valid ID from a registry entry with the exact task and ability identity can replace it. The diagnostic section and `live_view_diagnostics` packet object expose critical results. A separate checksummed record preserves the last interrupted task across journal rotation and restart. The spool, recovery format and Recorder interface carry forward through an in-place upgrade.

For comparison variants that supply a valid system notification ID, Live View updates reuse it. The initial update reports zero bytes. Subsequent updates put exact accepted bytes in the notification text and template, and use a numeric percentage relative to the 2 GiB spool budget. The public template declaration specifies a numeric 0–100 range and does not guarantee fractional rendering on the watch. There is no simulated progress during outages. Work Scheduler remains disabled. [Continuous task API and Live View example](https://github.com/openharmony/docs/blob/master/en/application-dev/reference/apis-backgroundtasks-kit/js-apis-resourceschedule-backgroundTaskManager.md#backgroundtaskmanagerstartbackgroundrunning12) · [Numeric template declaration](https://github.com/openharmony/interface_sdk-js/blob/master/api/notification/notificationTemplate.d.ts) · [Huawei smartwatch guidance](https://developer.huawei.com/consumer/en/doc/best-practices/bpta-smartwatch/)

On the 7.0.0.116 watch, the user’s 1.1 build collected 283 packets, 26 complete windows and 281,265 samples. The run stopped transmitting about ten minutes after it entered the background. All packets reported zero successful Live View timestamps. Reopening showed task 7 with notification ID -1, and collection recovered. No OS cancellation code was captured. Later tests of API 12 and API 21+ both registered successfully but returned notification ID -1 in the start result and task registry, with authorization and template support confirmed. OpenHarmony describes cancellation for stale transfer progress, which is consistent with the timing but does not identify the device’s actual reason.

MAX requests each motion sensor’s runtime minimum sampling period when available, with the baseline fallback intervals and a 36,000-callback cap per stream per window. The two acceleration streams use distinct `ACCELEROMETER` and `LINEAR_ACCELEROMETER` IDs, separate typed callbacks and direct XYZ values. Their range and resolution are taken from SDK sensor metadata. The baseline data shows median norms of 1.6413 and 166.4909 under nominal m/s² labels. Nearest timestamps within 20 ms give axis correlations around 0.997–0.999 and fitted slopes around 101.3–101.5. Static source inspection finds no swap or scale factor. Treat both unit labels as nominal until calibration confirms the mapping. Both raw streams remain unchanged. Conventional accelerometer output includes gravity, while linear acceleration is intended to remove gravity. No public RR, HRV, raw PPG, SpO₂ or skin-temperature stream was verified on this watch. [Sensor API reference](https://developer.huawei.com/consumer/en/doc/harmonyos-references/js-apis-sensor/)

For each stream, `origin_boot_ns` and the relative offsets preserve the timestamps as received from the SDK within its number precision. UTC estimates align to each window’s start clocks. Use boot timestamps for within-boot analysis and annotate UTC discontinuities.

## Verification and rollback

See the [physical-device test plan](VALIDATION.md) and [Home Assistant setup and export](homeassistant/README.md).

To roll back, stop the 1.1 run and sync or preserve pending files before replacing the app. Build commit `9811e0818ffd3dd5711f1e7f6026f71ee3bce012` in a separate checkout with the same signing and ignored config. Prefer an in-place replacement if DevEco supports the downgrade. If an in-place downgrade is rejected, create a local baseline build with a higher version code and the existing signing identity. Verify retention of the app sandbox before any uninstall or clean install. Keep the Recorder fragmentation script and recorded data in place. The baseline can upload to that endpoint but cannot manage the 1.1 spool.
