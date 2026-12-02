import { summaryPayload } from '../diagnostics/SummaryQr';
import { PerformanceDiagnostics, PerformanceSnapshot } from '../diagnostics/PerformanceDiagnostics';
import { SystemDiagnostics } from '../diagnostics/SystemDiagnostics';
import { ADAPTIVE_PROFILE, RESEARCH_PROFILE, profileInterval, retryDelay } from '../common/SamplingProfile';
import { LiveViewDiagnostics } from './LiveViewDiagnostics';
import { common, wantAgent, WantAgent } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { notificationManager } from '@kit.NotificationKit';
import { backgroundTaskManager } from '@kit.BackgroundTasksKit';
import { batteryInfo, BusinessError, deviceInfo, systemDateTime } from '@kit.BasicServicesKit';
import { BUNDLE_NAME, CONTINUOUS_INTERVAL_MS } from '../common/Constants';
import { HOME_ASSISTANT_TOKEN } from '../common/LocalConfig';
import { Ack, checkedAck, CollectionWindow, splitWindow, utf8Bytes } from '../common/DiagnosticPacket';
import { DEFAULT_SPOOL_BYTES, PendingChunk, SessionRecord, WindowRef, WindowSpool } from './WindowSpool';
import { SensorCapture } from '../sensors/SensorCapture';
import { bindStandalone, postBoundPacket } from '../network/DirectRequest';
import { describeNet, findStandaloneNet } from '../network/NetworkMonitor';

const STATUS_NOTIFICATION_ID = 1002;
const DURATION_MS = 14 * 60 * 60 * 1000;
const TICK_MS = 3000;
const ADAPT_COOLDOWN_MS = 180000;
const UPLOAD_BURST_MS = 10000;
const SENSOR_FIELD = ',"sensors":';
const FINAL_TIMEOUT_MS = 60000;
const STATUS_INTERVAL_MS = 60000;
const REGISTRY_INTERVAL_MS = 120000;
const TEST_PAYLOAD = '0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz-_'.repeat(16);

function bootMs(): number {
  return systemDateTime.getUptime(systemDateTime.TimeType.STARTUP);
}

class Transition {
  state: string;
  at_ms: number = Date.now();
  constructor(state: string) {
    this.state = state;
  }
}

class PacketMetadata {
  app_version: string = '1.3.0';
  schema_version: number = 1;
  run_id: string = '';
  seq: number = 0;
  cycle: number = 0;
  batch_id: string = '';
  chunk_index: number = 0;
  chunk_count: number = 0;
  watch_time_ms: number = 0;
  uptime_ms: number = 0;
  network: string = 'wifi';
  battery_percent: number | null = null;
  device_model: string = '';
  os_version: string = '';
  profile: string = '';
  lifecycle_state: string = '';
  lifecycle_transitions: Transition[] = [];
  background_state: string = '';
  background_cancellation: number | null = null;
  previous_http_status: number | null = null;
  previous_rtt_ms: number | null = null;
  previous_ack_seq: number | null = null;
  previous_ack_valid: boolean | null = null;
  previous_ack_code: string | null = null;
  previous_request_error: string | null = null;
  consecutive_connection_failures: number = 0;
  total_failed_requests: number = 0;
  total_skipped_cycles: number = 0;
  buffered_windows: number = 0;
  buffered_chunks: number = 0;
  buffered_bytes: number = 0;
  dropped_samples: number = 0;
  dropped_windows: number = 0;
  previous_window_upload_ms: number | null = null;
  previous_window_split_ms: number = 0;
  previous_window_spool_ms: number = 0;
  previous_window_close_ms: number = 0;
  max_tick_gap_ms: number = 0;
  total_network_requests: number = 0;
  adaptive_interval_ns: number = 0;
  completion: string = '';
  sensor_discovery_error: string = '';
  discovered_sensors: string[] = [];
  diagnostic_tail: string[] = [];
  live_view_diagnostics: LiveViewDiagnostics = new LiveViewDiagnostics();
  live_view_last_success_ms: number = 0;
  accepted_transfer_bytes: number = 0;
  spool_bytes: number = 0;
  session_deadline_ms: number = 0;
  current_measurement_ms: number = 0;
  performance: PerformanceSnapshot | null = null;
  system_event_count: number = 0;
  system_event_category: string = '';
  test_payload: string = TEST_PAYLOAD;
}

export class ContinuousSync {
  private static instance: ContinuousSync = new ContinuousSync();
  static get(): ContinuousSync {
    return ContinuousSync.instance;
  }

  state: string = 'Stopped';
  profile: string = RESEARCH_PROFILE;
  sent: number = 0;
  acknowledged: number = 0;
  accepted: number = 0;
  failed: number = 0;
  skipped: number = 0;
  buffered: number = 0;
  dropped: number = 0;
  error: string = '';
  lastSuccess: number = 0;
  private droppedWindows: number = 0;
  private windowUploadMs: number | null = null;
  private windowUploadStart: number = 0;
  private windowUploading: number = 0;
  private lifecycleState: string = 'foreground';
  private transitions: Transition[] = [];
  private background: string = 'stopped';
  private cancellation: number | null = null;
  private consecutiveFailures: number = 0;
  private previousStatus: number | null = null;
  private previousRtt: number | null = null;
  private previousAckValid: boolean | null = null;
  private lastAck: Ack | null = null;
  private previousSeq: number | null = null;
  private queue: PendingChunk[] = [];
  private queuedSensorBytes: number | undefined = undefined;
  private windows: WindowRef[] = [];
  private spool: WindowSpool | undefined = undefined;
  private session: SessionRecord = new SessionRecord();
  private journal: string[] = [];
  private liveViewId: number = -1;
  private taskId: number = -1;
  private live: LiveViewDiagnostics = new LiveViewDiagnostics();
  private diagnosing: boolean = false;
  private statusUpdate: Promise<void> | undefined = undefined;
  private statusRemoval: Promise<void> | undefined = undefined;
  private lastStatusBoot: number = -1;
  private stopUnconfirmed: boolean = false;
  private liveViewBoot: number = 0;
  private transferredBytes: number = 0;
  private lastTick: number = 0;
  private maxTickGap: number = 0;
  private splitMs: number = 0;
  private spoolMs: number = 0;
  private closeMs: number = 0;
  adaptiveFloorHz: number = 5;
  adaptiveCeilingHz: number = 25;
  private adaptiveInterval: number = 80000000;
  private strainedWindows: number = 0;
  private lastAdaptBoot: number = 0;
  private windowTickDelay: number = 0;
  private retryStreak: number = 0;
  private lastRegistryBoot: number = 0;
  private registryMissing: number = 0;
  private registryProbe: Promise<void> | undefined = undefined;
  private lastMeasurement: number = 0;
  private lastWifi: boolean | undefined = undefined;
  private capture: SensorCapture = new SensorCapture();
  private ctx: common.UIAbilityContext | undefined = undefined;
  private timer: number = -1;
  private busy: boolean = false;
  private abortStart: boolean = false;
  private transitionCount: number = 0;
  private startBoot: number = 0;
  private startWindowBoot: number = 0;
  private startWindowUtc: number = 0;
  private finishBy: number = 0;
  private nextTry: number = 0;
  private nextBatch: number = 0;
  private performance: PerformanceDiagnostics = new PerformanceDiagnostics();
  private cycle: number = 0;
  private sequence: number = 0;
  private runId: string = '';
  private lastWindow: CollectionWindow = new CollectionWindow();
  private cancelListener = (info: backgroundTaskManager.ContinuousTaskCancelInfo): void => {
    if ((this.taskId < 0 || info.id === this.taskId) &&
      (this.state === 'Finishing' || this.state === 'Running' || this.state === 'Starting')) {
      this.background = 'cancelled';
      this.cancellation = info.reason;
      this.live.cancellation = info.reason;
      this.live.task = 'cancelled';
      this.live.liveView = 'cancelled';
      this.live.registration = 'cancelled';
      this.lifecycle('background task cancelled: ' + info.reason);
      this.finish('background_cancelled');
    }
  };

  get remainingMs(): number {
    return this.state === 'Running' ? Math.max(0, (this.session.durationMs ?? DURATION_MS) - (bootMs() - this.startBoot)) : 0;
  }

  get wifi(): boolean {
    const net = findStandaloneNet(true);
    return net !== undefined && describeNet(net).hasInternet;
  }

  get heartRate(): string {
    const stream = this.capture.streams.find((item) => item.info.name.startsWith('heart_rate'));
    const value = stream?.lastValue;
    if (value === null || value === undefined) {
      return 'No reading';
    }
    const age = stream?.ageMs(bootMs());
    if (age !== null && age !== undefined && age > 10000) {
      return value + ' bpm (stale)';
    }
    return value + ' bpm';
  }

  get battery(): number | null {
    try {
      const value = batteryInfo.batterySOC;
      return value >= 0 && value <= 100 ? value : null;
    } catch (_) {
      return null;
    }
  }

  get sensorSummary(): string {
    return this.capture.streams.slice(0, 5).map((stream, i) => {
      const name = stream.info.name.split(':')[0];
      const window = this.lastWindow.streams[i];
      const hz = window?.actual_hz;
      return name + ': ' + (window?.sample_count ?? 0) + ' samples' +
        (hz === null || hz === undefined ? '' : ', ' + hz.toFixed(1) + ' Hz') +
        (stream.info.permission === 'denied_or_unavailable' ? ' (permission denied)' :
          stream.info.available ? (stream.info.error ? ' (check subscription)' : '') : ' (unavailable)');
    }).join('\n');
  }

  lifecycle(state: string): void {
    if (!state.startsWith('background task')) {
      this.lifecycleState = state;
    }
    if (this.spool) {
      this.note('Lifecycle: ' + state);
    }
    this.transitionCount++;
    this.transitions.push(new Transition(state));
    if (this.transitions.length > 20) {
      this.transitions.shift();
    }
    if (state === 'background' && this.background === 'foreground_only') {
      this.finish('foreground_only_interrupted');
    }
  }

  get storageSummary(): string {
    return 'Pending windows: ' + this.windows.length + '\n' + 'On watch: ' + Math.ceil((this.spool?.bytes ?? 0) / 1048576) + ' MiB' +
      '\nBackground: ' + this.background + '\nStop reason: ' + (this.session.reason || '—') + '\n' + this.journal.slice(-3).join('\n');
  }

  private note(message: string, persist: boolean = true): void {
    const entry = new Date().toISOString() + ' ' + message.slice(0, 1200);
    if (persist) {
      hilog.info(0x0000, 'SomniBridge', '%{public}s', entry);
    }
    if (this.journal.length >= 64) {
      this.journal.shift();
    }
    this.journal.push(entry);
    if (!persist) {
      return;
    }
    try {
      this.spool?.saveJournal(this.journal);
    } catch (e) {
      this.error = 'Diagnostic write failed (' + (e as BusinessError).code + ')';
    }
  }

  private checkpoint(): void {
    this.session.lastBoot = bootMs();
    this.session.lastUtc = Date.now();
    this.session.cycle = this.cycle;
    this.session.sequence = this.sequence;
    this.session.dropped = this.dropped;
    this.session.droppedWindows = this.droppedWindows;
    if (this.profile === ADAPTIVE_PROFILE) {
      this.session.adaptiveInterval = this.adaptiveInterval;
      this.session.adaptiveFloorHz = this.adaptiveFloorHz;
      this.session.adaptiveCeilingHz = this.adaptiveCeilingHz;
    }
    this.spool?.saveSession(this.session);
  }

  startDiagnostics(ctx: common.UIAbilityContext, reason: number | null, message: string): void {
    try {
      this.openSpool(ctx);
      if (this.spool) {
        SystemDiagnostics.get().start(this.spool, reason, message);
      }
    } catch (e) {
      this.error = 'Early diagnostics unavailable: ' + (e as Error).message;
    }
  }

  private openSpool(ctx: common.UIAbilityContext): void {
    if (this.spool) {
      return;
    }
    const spool = new WindowSpool(ctx.filesDir);
    const session = spool.loadSession();
    let journal: string[] = [];
    try {
      journal = spool.loadJournal();
    } catch (_) {
      journal.push('Previous diagnostic journal failed its integrity check.');
    }
    this.spool = spool;
    this.session = session;
    this.journal = journal;
    try {
      this.live = spool.loadLiveView();
    } catch (e) {
      this.note('Live View diagnostics read failed: ' + this.describeError(e as BusinessError));
    }
    this.note('Launch; incomplete writes: ' + spool.interruptedWrites);
    this.loadPending();
  }

  private loadPending(): void {
    this.queue = [];
    this.queuedSensorBytes = undefined;
    this.windows = this.session.runId ? this.spool?.list(this.session.runId, false) ?? [] : [];
    this.buffered = this.windows.reduce((bytes: number, ref: WindowRef) => bytes + ref.bytes, 0);
  }

  async restore(ctx: common.UIAbilityContext): Promise<void> {
    try {
      this.openSpool(ctx);
      if (this.state === 'Stopped' && !this.busy && this.session.runId &&
        this.session.reason !== 'server_stop' && this.session.reason !== 'background_cancelled' &&
        this.session.reason !== 'spool_integrity' && this.session.reason !== 'foreground_only_interrupted' &&
        this.session.reason !== 'background_registration_lost' &&
        (!this.session.reason || this.windows.length > 0)) {
        await this.start(ctx, this.session.profile, this.session.interval, true);
      } else if (this.state === 'Stopped' && !this.statusRemoval) {
        this.error = this.session.runId ?
          'Previous run is not eligible for resume; check diagnostics and saved data.' : 'No previous session.';

        this.statusRemoval = this.removeStatusNotification();
        await this.statusRemoval;
      }
    } catch (e) {
      this.error = 'Spool recovery failed: ' + (e as Error).message;
    }
  }

  async start(ctx: common.UIAbilityContext, profile: string, interval: number,
    recovering: boolean = false, replayOnly: boolean = false, variant: string = 'single',
    uploadMs: number = 30000, durationMs: number = DURATION_MS, disabled: string[] = []): Promise<void> {
    if (this.state !== 'Stopped' || this.busy || this.diagnosing) {
      this.error = 'Start unavailable: ' + (this.diagnosing ? 'task check in progress' :
        this.busy ? 'upload in progress' : this.state);
      return;
    }
    if (!HOME_ASSISTANT_TOKEN) {
      this.error = 'Run configure-local.ps1 before installing.';
      return;
    }
    this.state = 'Starting';
    this.abortStart = false;
    this.ctx = ctx;
    this.error = '';
    this.capture = new SensorCapture();
    this.lastWindow = new CollectionWindow();
    this.nextTry = 0;
    this.nextBatch = 0;
    this.liveViewBoot = 0;
    this.lastStatusBoot = -1;
    this.maxTickGap = 0;
    this.splitMs = 0;
    this.spoolMs = 0;
    this.closeMs = 0;
    this.adaptiveInterval = Math.max(profileInterval(this.adaptiveCeilingHz + ' Hz'),
      Math.min(profileInterval(ADAPTIVE_PROFILE), profileInterval(this.adaptiveFloorHz + ' Hz')));
    this.strainedWindows = 0;
    this.lastAdaptBoot = bootMs();
    this.windowTickDelay = 0;
    this.retryStreak = 0;
    this.registryMissing = 0;
    this.lastRegistryBoot = bootMs();

    this.transferredBytes = 0;
    this.lastMeasurement = 0;
    this.lastWifi = undefined;
    this.cancellation = null;
    try {
      this.openSpool(ctx);
      this.loadPending();
      if (!recovering && this.windows.length > 0) {
        this.error = 'Pending data: re-arm the HA timer, then tap Sync.';
        this.state = 'Stopped';
        return;
      }
      const now = bootMs();
      const utc = Date.now();
      if (recovering && !this.session.runId) {
        this.state = 'Stopped';
        return;
      }
      if (!recovering) {
        this.session = new SessionRecord();
        this.session.runId = utc.toString(36) + '-' + Math.floor(Math.random() * 1e14).toString(36);
        this.session.startUtc = utc;
        this.session.startBoot = now;
        this.session.uploadMs = uploadMs;
        this.session.durationMs = durationMs;
        this.session.disabledSensors = disabled.slice();
        this.session.deadlineUtc = utc + durationMs;
        this.session.profile = profile;
        this.session.interval = interval;
        this.sent = 0;
        this.acknowledged = 0;
        this.accepted = 0;
        this.failed = 0;
        this.skipped = 0;
        this.lastSuccess = 0;
        this.windowUploadMs = null;
      }
      this.runId = this.session.runId;
      this.profile = this.session.profile;
      if (recovering && this.profile === ADAPTIVE_PROFILE) {
        this.adaptiveFloorHz = this.session.adaptiveFloorHz ?? 5;
        this.adaptiveCeilingHz = this.session.adaptiveCeilingHz ?? 25;
        this.adaptiveInterval = Math.max(profileInterval(this.adaptiveCeilingHz + ' Hz'),
          Math.min(this.session.adaptiveInterval ?? profileInterval(ADAPTIVE_PROFILE),
            profileInterval(this.adaptiveFloorHz + ' Hz')));
      }
      this.startBoot = this.session.startBoot;
      this.cycle = this.session.cycle;
      this.sequence = this.session.sequence;
      this.dropped = this.session.dropped;
      this.droppedWindows = this.session.droppedWindows;
      const retained = recovering ? this.spool?.list(this.runId, true) ?? [] : [];
      for (const ref of [...this.windows, ...retained]) {
        this.cycle = Math.max(this.cycle, ref.cycle);
        this.sequence = Math.max(this.sequence, ref.lastSeq);
      }
      this.previousSeq = null;
      this.previousAckValid = null;
      this.lastAck = null;
      this.previousStatus = null;
      this.previousRtt = null;
      this.windowUploading = 0;
      this.consecutiveFailures = 0;
      const selected = recovering ? this.live.variant : variant;
      if (recovering && !this.session.reason) {
        const bootGap = now - this.session.lastBoot;
        const wallGap = utc - this.session.lastUtc;
        this.recordInterruption('Unclean exit or suspension; checkpoint gap ' + wallGap + ' ms');
        this.note(this.live.interruption);
        if (bootGap < 0 || Math.abs(wallGap - bootGap) > 120000) {
          this.session.reason = 'reboot_or_clock_change';
        } else if (now - this.startBoot >= (this.session.durationMs ?? DURATION_MS) || utc >= this.session.deadlineUtc) {
          this.session.reason = 'duration_elapsed';
        }
      }
      if (recovering && replayOnly && !this.session.reason) {
        this.session.reason = 'manual_replay';
      }
      this.checkpoint();
      if (this.session.reason && this.windows.length === 0) {
        this.state = 'Stopped';
        return;
      }
      await (this.statusRemoval ?? this.removeStatusNotification());
      this.statusRemoval = undefined;
      this.resetLiveView(selected);
      const agent: WantAgent = await wantAgent.getWantAgent({
        wants: [{ bundleName: BUNDLE_NAME, abilityName: 'EntryAbility' }],
        actionType: wantAgent.OperationType.START_ABILITY,
        requestCode: 0,
        actionFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG]
      });
      if (!this.abortStart) {
        await this.startBackgroundTask(ctx, agent);
      }
      if (!this.abortStart && this.background === 'active' && this.live.variant !== 'single') {
        await this.publishProgress(true);
      }
      if (!this.abortStart && !this.session.reason) {
        await this.capture.start(ctx, this.profile === ADAPTIVE_PROFILE ? this.adaptiveInterval : this.session.interval, this.profile,
          this.session.disabledSensors ?? []);
        this.note('Subscriptions: ' + this.capture.streams.map((item) =>
          item.info.name + '=' + item.info.permission + '/' + item.info.subscribed + '/' + item.info.error).join(', '));
      }
      if (this.abortStart) {
        this.capture.stop();
        await this.stopTask();
        return;
      }
      this.startWindowBoot = bootMs();
      this.startWindowUtc = Date.now();
      this.lastTick = this.startWindowBoot;
      this.nextBatch = this.startWindowBoot + (recovering ? 0 : this.session.uploadMs ?? 30000);
      this.state = this.session.reason ? 'Finishing' : 'Running';
      this.finishBy = this.startWindowBoot + FINAL_TIMEOUT_MS;
      this.timer = setInterval(() => this.tick(), TICK_MS);
      this.tick();
    } catch (e) {
      this.error = 'Start error: ' + this.describeError(e as BusinessError);
      if (this.live.task === 'not_started') {
        this.live.taskError = this.error;
        this.persistLiveView();
      }
      this.note(this.error);
      this.capture.stop();
      await this.stopTask();
    }
  }

  get liveViewSummary(): string {
    const d = this.live;
    const last = d.lastSuccessMs ? new Date(d.lastSuccessMs).toLocaleString() : 'None';
    return 'Notifications: ' + d.permission + ' (' + d.notificationKit + ')' +
      '\nDATA_TRANSFER: ' + d.variant + ', ' + d.mode + ' (' + d.backgroundKit + ')' +
      '\nTask: ' + d.taskId + ' ' + d.task + '/' + d.registration +
      ', notification: ' + d.notificationId + ' (returned ' + d.returnedNotificationId + ')' +
      ', slot/content: ' + d.slotType + '/' + d.contentType + '\nRegistered tasks: ' + (d.registeredTasks || '—') +
      '\nTemplate: ' + d.template + ' · Live View: ' + d.liveView + '\nInitial publish: ' + d.initialPublication + ', successful: ' + d.successfulPublications +
      '\nLast publish: ' + last + '\n' +
      [d.publicationError, d.capabilityError, d.taskError, d.registrationError].filter((value: string) =>
        value.length > 0).join('\n') +
      '\nStatus notification: ' + (d.statusNotification ?? 'not_started') +
      (d.statusNotificationLastMs ? ' · ' + new Date(d.statusNotificationLastMs).toLocaleString() : '') +
      (d.statusNotificationError ? '\n' + d.statusNotificationError : '') +
      '\nCancellation: ' + (d.cancellation ?? '—') + '\nInterruption: ' + (d.interruption || '—');
  }

  private describeError(error: BusinessError): string {
    return (String(error.code ?? 'unknown') + ' - ' + String(error.message ?? 'No message')).slice(0, 240);
  }

  private persistLiveView(): void {
    try {
      this.spool?.saveLiveView(this.live);
    } catch (e) {
      this.note('Live View diagnostics write failed: ' + this.describeError(e as BusinessError));
    }
  }

  private recordInterruption(reason: string): void {
    this.live.interruption = new Date().toISOString() + ' ' + reason;
    const snapshot = JSON.parse(JSON.stringify(this.live)) as LiveViewDiagnostics;
    snapshot.previousInterruptedTask = '';
    this.live.previousInterruptedTask = JSON.stringify(snapshot);
    this.persistLiveView();
  }

  private resetLiveView(variant: string): void {
    const next = new LiveViewDiagnostics();
    next.variant = variant;
    next.interruption = this.live.interruption;
    next.previousInterruptedTask = this.live.previousInterruptedTask;
    this.live = next;
    this.persistLiveView();
  }

  private async checkCapabilities(ctx: common.UIAbilityContext, prompt: boolean): Promise<void> {
    const d = this.live;
    d.capabilityError = '';
    d.backgroundKit = canIUse('SystemCapability.ResourceSchedule.BackgroundTaskManager.ContinuousTask') ?
      'available' : 'unsupported';
    d.notificationKit = canIUse('SystemCapability.Notification.Notification') ? 'available' : 'unsupported';
    d.permission = 'unsupported';
    d.template = 'unchecked';
    if (d.notificationKit === 'available') {
      try {
        let enabled = await notificationManager.isNotificationEnabled();
        if (!enabled && prompt && this.lifecycleState === 'foreground' && this.state === 'Stopped') {
          try {
            await notificationManager.requestEnableNotification(ctx);
          } catch (e) {
            d.capabilityError = 'Authorization request: ' + this.describeError(e as BusinessError);
          }
          enabled = await notificationManager.isNotificationEnabled();
        }
        d.permission = enabled ? 'granted' : 'denied';
      } catch (e) {
        d.permission = 'error';
        d.capabilityError = 'Authorization check: ' + this.describeError(e as BusinessError);
      }
      try {
        d.template = await notificationManager.isSupportTemplate('downloadTemplate') ? 'supported' : 'unsupported';
      } catch (e) {
        d.template = 'error';
        d.capabilityError += ' Template check: ' + this.describeError(e as BusinessError);
      }
    }
    this.persistLiveView();
  }

  private createTaskRequest(agent?: WantAgent): backgroundTaskManager.ContinuousTaskRequest {
    const request = new backgroundTaskManager.ContinuousTaskRequest();
    request.backgroundTaskModes = [backgroundTaskManager.BackgroundTaskMode.MODE_DATA_TRANSFER];
    request.backgroundTaskSubmodes = [backgroundTaskManager.BackgroundTaskSubmode.SUBMODE_LIVE_VIEW_NOTIFICATION];
    request.combinedTaskNotification = false;
    if (agent) {
      request.wantAgent = agent;
    }
    this.live.mode = typeof request.isModeSupported === 'function' ?
      (request.isModeSupported() ? 'supported' : 'unsupported') : 'probe_unavailable';
    return request;
  }

  async diagnoseLiveView(ctx: common.UIAbilityContext, prompt: boolean = true): Promise<void> {
    if (this.diagnosing || this.lifecycleState !== 'foreground' ||
      (this.state !== 'Stopped' && this.state !== 'Running')) {
      return;
    }
    this.diagnosing = true;
    try {
      this.openSpool(ctx);
      await this.checkCapabilities(ctx, prompt && this.state === 'Stopped');
      if (this.background === 'active') {
        await this.checkRegistration(ctx);
      } else if (this.live.backgroundKit === 'available') {
        try {
          this.createTaskRequest();
        } catch (e) {
          this.live.mode = 'probe_unavailable';
          this.live.capabilityError += ' Mode probe: ' + this.describeError(e as BusinessError);
        }
        await this.registeredTasks(ctx);
      }
      this.note('Foreground Live View diagnostics: ' + this.live.permission + ', ' + this.live.template);
    } catch (e) {
      this.error = 'Diagnostics: ' + this.describeError(e as BusinessError);
    } finally {
      this.diagnosing = false;
    }
  }

  private async registeredTasks(ctx: common.UIAbilityContext): Promise<backgroundTaskManager.ContinuousTaskInfo[] | null> {
    try {
      const tasks = await backgroundTaskManager.getAllContinuousTasks(ctx);
      this.live.registeredTasks = tasks.slice(0, 8).map((task: backgroundTaskManager.ContinuousTaskInfo) =>
        task.abilityName + '/' + task.continuousTaskId + '/' + task.notificationId).join(', ');
      this.live.registrationError = '';
      return tasks;
    } catch (e) {
      this.live.registrationError = 'Task query: ' + this.describeError(e as BusinessError);
      return null;
    } finally {
      this.persistLiveView();
    }
  }

  private async checkRegistration(ctx: common.UIAbilityContext): Promise<void> {
    const id = this.taskId;
    const tasks = await this.registeredTasks(ctx);
    if (this.background !== 'active' || id !== this.taskId) {
      return;
    }
    const match = id < 0 ? undefined : tasks?.find((task: backgroundTaskManager.ContinuousTaskInfo) =>
      task.abilityName === 'EntryAbility' && task.continuousTaskId === id);
    if (tasks === null) {
      this.live.registration = 'unavailable';
    } else if (this.live.variant === 'single') {
      const count = tasks.filter((task: backgroundTaskManager.ContinuousTaskInfo) =>
        task.abilityName === 'EntryAbility').length;
      this.live.registration = count === 1 ? 'registered_by_ability' : count === 0 ? 'missing' : 'identity_unverified';
    } else {
      this.live.registration = id < 0 ? 'identity_unverified' : match ? 'registered' : 'missing';
    }
    if (match && this.liveViewId < 0 && Number.isInteger(match.notificationId) && match.notificationId >= 0) {
      this.liveViewId = match.notificationId;
      this.live.notificationId = this.liveViewId;
    }
    this.persistLiveView();
  }

  private async startBackgroundTask(ctx: common.UIAbilityContext, agent: WantAgent): Promise<void> {
    const d = this.live;
    await this.checkCapabilities(ctx, false);
    try {
      if (this.abortStart) {
        return;
      }
      if (d.backgroundKit !== 'available' || d.permission !== 'granted') {
        throw new Error('Background kit ' + d.backgroundKit + ', notification permission ' + d.permission);
      }
      const tasks = await this.registeredTasks(ctx);
      if ((tasks === null && this.stopUnconfirmed) || tasks?.some((task: backgroundTaskManager.ContinuousTaskInfo) =>
        task.abilityName === 'EntryAbility')) {
        throw new Error('Previous DATA_TRANSFER task may still be active');
      }
      if (this.abortStart) {
        return;
      }
      let request: backgroundTaskManager.ContinuousTaskRequest | undefined = undefined;
      try {
        request = this.createTaskRequest(agent);
      } catch (e) {
        request = undefined;
        d.mode = 'probe_unavailable';
        d.capabilityError += ' Mode probe: ' + this.describeError(e as BusinessError);
      }
      if (d.variant === 'request' && !request) {
        throw new Error('Explicit continuous task request unavailable');
      }
      if (d.variant === 'request' && d.mode === 'unsupported') {
        throw new Error('DATA_TRANSFER Live View mode is unsupported');
      }
      try {
        backgroundTaskManager.on('continuousTaskCancel', this.cancelListener);
      } catch (e) {
        d.taskError = 'Cancellation listener: ' + this.describeError(e as BusinessError);
      }
      if (d.variant === 'single') {
        await backgroundTaskManager.startBackgroundRunning(ctx, backgroundTaskManager.BackgroundMode.DATA_TRANSFER, agent);
        d.liveView = 'no_system_id_returned';
      } else {
        const result = d.variant === 'legacy' ?
          await backgroundTaskManager.startBackgroundRunning(ctx, ['dataTransfer'], agent) :
          await backgroundTaskManager.startBackgroundRunning(ctx, request as backgroundTaskManager.ContinuousTaskRequest);
        this.taskId = result.continuousTaskId ?? -1;
        this.liveViewId = Number.isInteger(result.notificationId) ? result.notificationId : -1;
        d.taskId = this.taskId;
        d.returnedNotificationId = result.notificationId ?? -1;
        d.notificationId = this.liveViewId;
        d.slotType = result.slotType ?? -1;
        d.contentType = result.contentType ?? -1;
      }
      if (this.background === 'cancelled') {
        this.persistLiveView();
        return;
      }
      d.task = 'accepted';
      this.background = 'active';
      this.persistLiveView();
      await this.checkRegistration(ctx);
      this.note('DATA_TRANSFER ' + d.variant + ' task ' + d.taskId + ', notification ' + d.notificationId +
        ', registration ' + d.registration + ', slot/content ' + d.slotType + '/' + d.contentType);
    } catch (e) {
      d.task = 'unavailable';
      d.taskError = 'Task start: ' + this.describeError(e as BusinessError);
      d.liveView = 'unavailable';
      this.persistLiveView();
      if (this.background !== 'cancelled') {
        this.background = 'foreground_only';
      }
      this.note(d.taskError + '; foreground only');
      if (this.lifecycleState !== 'foreground') {
        this.finish('foreground_only_interrupted');
      }
    }
  }

  private async publishProgress(initial: boolean): Promise<void> {
    const now = bootMs();
    if (this.live.variant === 'single' || this.background !== 'active' || (!initial && this.liveViewBoot > 0 && now - this.liveViewBoot < 30000)) {
      return;
    }
    this.liveViewBoot = now;
    if (this.ctx && !initial) {
      await this.checkRegistration(this.ctx);
      if (this.background !== 'active') {
        return;
      }
    }
    if (this.live.registration === 'missing' || this.liveViewId < 0 || this.live.permission !== 'granted' ||
      this.live.template === 'unsupported') {
      this.live.liveView = 'initialization_blocked';
      if (initial) {
        this.live.initialPublication = 'blocked';
      }
      this.live.publicationError = this.live.registration === 'missing' ? 'DATA_TRANSFER task missing' :
        this.liveViewId < 0 ? 'No valid system notification ID' : this.live.template === 'unsupported' ?
          'downloadTemplate unsupported' : 'Notification permission ' + this.live.permission;
      this.persistLiveView();
      this.note(this.live.publicationError);
      return;
    }
    // The template uses a percentage. Advance by accepted wire bytes against the spool budget.
    const progress = Math.min(99, this.transferredBytes / DEFAULT_SPOOL_BYTES * 100);
    try {
      await notificationManager.publish({
        id: this.liveViewId,
        notificationSlotType: notificationManager.SlotType.LIVE_VIEW,
        template: { name: 'downloadTemplate', data: {
          title: 'SomniBridge', fileName: this.transferredBytes + ' bytes accepted', progressValue: progress
        } },
        content: {
          notificationContentType: notificationManager.ContentType.NOTIFICATION_CONTENT_SYSTEM_LIVE_VIEW,
          systemLiveView: {
            typeCode: 8, title: 'SomniBridge', text: this.transferredBytes + ' bytes accepted'
          }
        }
      });
      if (this.background !== 'active') {
        return;
      }
      this.live.lastSuccessMs = Date.now();
      this.live.successfulPublications++;
      if (initial) {
        this.live.initialPublication = 'published';
        this.live.initialSuccessMs = this.live.lastSuccessMs;
      }
      this.live.lastProgress = progress;
      this.live.liveView = 'published';
      this.persistLiveView();
      this.note('Live View published, accepted bytes ' + this.transferredBytes);
    } catch (e) {
      if (this.background === 'active') {
        this.live.liveView = 'publication_failed';
        if (initial) {
          this.live.initialPublication = 'failed';
        }
        this.live.publicationError = this.describeError(e as BusinessError);
        this.persistLiveView();
        this.note('Live View publish failed: ' + this.live.publicationError);
      }
    }
  }

  private async publishStatusNotification(now: number): Promise<void> {
    const d = this.live;
    if (d.permission !== 'granted') {
      d.statusNotification = 'permission_unavailable';
      this.persistLiveView();
      return;
    }
    const minutes = Math.floor(Math.max(0, now - this.startBoot) / 60000);
    const elapsed = Math.floor(minutes / 60) + 'h ' + (minutes % 60) + 'm';
    const volume = (this.transferredBytes / 1024).toFixed(1) + ' KiB accepted';
    const status = this.background === 'active' ? 'Recording' : 'Recording in foreground';
    // Persist ownership before the first attempt so a relaunch can remove a stale notification.
    if (!d.statusNotificationLastMs) {
      d.statusNotification = 'publishing';
      this.persistLiveView();
    }
    try {
      const link = this.wifi ? 'Watch Wi-Fi available' : 'Watch Wi-Fi unavailable';
      await notificationManager.publish({
        id: STATUS_NOTIFICATION_ID,
        label: 'somnibridge-recording',
        notificationSlotType: notificationManager.SlotType.SERVICE_INFORMATION,
        isAlertOnce: true,
        content: {
          notificationContentType: notificationManager.ContentType.NOTIFICATION_CONTENT_BASIC_TEXT,
          normal: { title: 'SomniBridge · ' + status, text: elapsed + ' · ' + link + '\n' + volume }
        }
      });
      d.statusNotification = 'published';
      d.statusNotificationLastMs = Date.now();
      d.statusNotificationError = '';
    } catch (e) {
      d.statusNotification = 'publish_failed';
      d.statusNotificationError = 'Status publish: ' + this.describeError(e as BusinessError);
    } finally {
      this.persistLiveView();
    }
  }

  private async removeStatusNotification(): Promise<void> {
    await this.statusUpdate;
    const state = this.live.statusNotification;
    if (state !== 'publishing' && state !== 'published' && state !== 'publish_failed' && state !== 'cancel_failed') {
      return;
    }
    try {
      await notificationManager.cancel(STATUS_NOTIFICATION_ID, 'somnibridge-recording');
      this.live.statusNotification = 'removed';
    } catch (e) {
      const error = e as BusinessError;
      if (error.code === 1600007) {
        this.live.statusNotification = 'removed';
      } else {
        this.live.statusNotification = 'cancel_failed';
        this.live.statusNotificationError = 'Status removal: ' + this.describeError(error);
      }
    }
    this.persistLiveView();
  }

  private tick(): void {
    const now = bootMs();
    this.windowTickDelay = Math.max(this.windowTickDelay, now - this.lastTick - TICK_MS);
    if (now - this.lastTick > TICK_MS + 5000) {
      this.note('Timer gap ' + (now - this.lastTick) + ' ms');
    }
    this.maxTickGap = Math.max(this.maxTickGap, now - this.lastTick);
    this.lastTick = now;
    if (this.state === 'Running') {
      if (now - this.startBoot >= (this.session.durationMs ?? DURATION_MS)) {
        this.finish('duration_elapsed');
      } else if (now - this.startWindowBoot >= CONTINUOUS_INTERVAL_MS) {
        if (!this.closeWindow(now, '')) {
          this.finish('storage_error', false);
        }
      }
    } else if (this.state === 'Finishing' && (this.windows.length === 0 || now >= this.finishBy)) {
      this.stopTask();
      return;
    }
    if (this.state === 'Running' && !this.statusUpdate &&
      (this.lastStatusBoot < 0 || now - this.lastStatusBoot >= STATUS_INTERVAL_MS)) {
      this.lastStatusBoot = now;
      this.statusUpdate = this.publishStatusNotification(now).finally(() => {
        this.statusUpdate = undefined;
      });
    }
    if (this.state === 'Running' && this.background === 'active' && !this.registryProbe &&
      now - this.lastRegistryBoot >= REGISTRY_INTERVAL_MS) {
      this.lastRegistryBoot = now;
      this.registryProbe = this.probeRegistry().finally(() => {
        this.registryProbe = undefined;
      });
    }
    if (this.state === 'Running' && this.spool) this.performance.tick(now, this.spool, this.runId);
    if (!this.busy && this.windows.length > 0 && now >= this.nextTry &&
      (this.state === 'Finishing' || now >= this.nextBatch) &&
      (this.state === 'Running' || this.state === 'Finishing')) {
      this.drain();
    }
  }

  private async probeRegistry(): Promise<void> {
    const run = this.runId;
    if (!this.ctx) {
      return;
    }
    await this.checkRegistration(this.ctx);
    if (run !== this.runId || this.state !== 'Running' || this.background !== 'active') {
      return;
    }
    // Query errors and ambiguous identities are not evidence of cancellation.
    if (this.live.registration === 'missing') {
      this.registryMissing++;
      this.note('Background registry missing: ' + this.registryMissing);
      if (this.registryMissing >= 2) {
        this.finish('background_registration_lost');
      }
    } else {
      this.registryMissing = 0;
    }
  }

  private adaptSampling(): void {
    if (this.profile !== ADAPTIVE_PROFILE || this.state !== 'Running') {
      return;
    }
    const delayed = this.windowTickDelay > 1000;
    this.windowTickDelay = 0;
    const expensiveWindow = this.closeMs > 250 && this.splitMs > 100;
    // Queue growth alone can be caused by Wi-Fi or the receiver.
    const processingPressure = expensiveWindow || (delayed && this.splitMs > 100 &&
      this.windows.length > 2 && this.retryStreak === 0);
    this.strainedWindows = processingPressure ? this.strainedWindows + 1 : 0;
    const now = bootMs();
    if (this.strainedWindows < 3 || now - this.lastAdaptBoot < ADAPT_COOLDOWN_MS) {
      return;
    }
    const next = Math.min(profileInterval(this.adaptiveFloorHz + ' Hz'), this.adaptiveInterval * 2);
    if (next > this.adaptiveInterval) {
      const changed = this.capture.changeMotionPeriod(next);
      this.note('Adaptive ' + this.adaptiveInterval + ' -> ' + next + ' ns; subscriptions ' + changed +
        '; reason: ' + (expensiveWindow ? 'sustained window processing' : 'tick delay and processing backlog'));
      this.adaptiveInterval = next;
      this.lastAdaptBoot = now;
    }
    this.strainedWindows = 0;
  }

  private deferUpload(): void {
    this.retryStreak++;
    this.nextTry = bootMs() + retryDelay(this.retryStreak);
  }

  private closeWindow(now: number, completion: string): boolean {
    const closeStart = bootMs();
    const window = new CollectionWindow();
    window.window_start_ms = this.startWindowUtc;
    window.window_end_ms = Date.now();
    window.window_start_boot_ms = this.startWindowBoot;
    window.window_end_boot_ms = now;
    if (Math.abs((window.window_end_ms - window.window_start_ms) - (now - this.startWindowBoot)) > 5000) {
      this.note('Wall clock changed during collection; session deadline stays monotonic');
    }
    for (const stream of this.capture.streams) {
      window.streams.push(stream.snapshot(now));
      this.dropped += stream.dropped;
      stream.dropped = 0;
    }
    this.lastWindow = window;
    this.startWindowBoot = now;
    this.startWindowUtc = window.window_end_ms;
    const elapsedCycles = Math.floor((now - this.startBoot) / CONTINUOUS_INTERVAL_MS);
    const nextCycle = Math.max(this.cycle + 1, elapsedCycles);
    this.skipped += nextCycle - this.cycle - 1;
    this.cycle = nextCycle;
    const entries: PendingChunk[] = [];
    let samples = 0;
    const splitStart = bootMs();
    for (const part of splitWindow(window)) {
      const pending = new PendingChunk();
      pending.cycle = this.cycle;
      pending.count = part.count;
      pending.index = part.index;
      pending.seq = this.sequence + part.index + 1;
      pending.samples = part.samples;
      pending.completed = completion;
      pending.sensorsJson = JSON.stringify(part.sensors);
      samples += pending.samples;
      entries.push(pending);
    }
    this.splitMs = bootMs() - splitStart;
    const spoolStart = bootMs();
    try {
      const ref = this.spool?.put(this.runId, entries);
      if (!ref) {
        throw new Error('Spool unavailable');
      }
      this.windows.push(ref);
      this.buffered += ref.bytes;
      this.sequence = ref.lastSeq;
    } catch (e) {
      this.dropped += samples;
      this.droppedWindows++;
      this.error = 'Recording stopped: ' + (e as Error).message;
      this.note(this.error + '; unsaved samples ' + samples);
      return false;
    }
    this.spoolMs = bootMs() - spoolStart;
    for (const stream of window.streams) {
      if (stream.sample_count > 0 && stream.last_sample_age_ms !== null) {
        this.lastMeasurement = Math.max(this.lastMeasurement,
          Math.floor(window.window_end_ms - stream.last_sample_age_ms));
      }
    }
    const silent = window.streams.filter((stream) => stream.subscribed && stream.requested_hz !== null &&
      stream.sample_count === 0).map((stream) => stream.name);
    this.note('Window ' + this.cycle + ', samples ' + samples + ', pending bytes ' + this.buffered +
      ', latest measurement ' + this.lastMeasurement + ', skipped cycles ' + this.skipped +
      ', battery ' + this.battery + (silent.length ? ', silent: ' + silent.join(', ') : ''), false);
    try {
      this.checkpoint();
    } catch (e) {
      this.error = 'Session checkpoint failed: ' + (e as Error).message;
      this.note(this.error);
      return false;
    }
    // Only metadata is needed by the UI after the window is committed.
    for (const stream of window.streams) {
      stream.samples = [];
    }
    this.closeMs = bootMs() - closeStart;
    if (this.cycle % 10 === 0) {
      this.note('Performance: split ' + this.splitMs + ' ms; spool ' + this.spoolMs +
        ' ms; close ' + this.closeMs + ' ms; max tick gap ' + this.maxTickGap + ' ms');
    }
    if (!completion) {
      this.adaptSampling();
    }
    return true;
  }

  get recordingSummary(): string {
    return 'Windows: ' + this.cycle + ' · pending: ' + this.windows.length +
      '\nLast ACK: ' + (this.lastSuccess ? new Date(this.lastSuccess).toLocaleTimeString() : '—') +
      '\nCPU ratio: ' + (this.performance.value.cpu_ratio?.toFixed(3) ?? 'unavailable');
  }

  diagnosticQr(): string {
    return summaryPayload(this.session.runId, this.session.cycle, this.session.sequence, SystemDiagnostics.get().exitType);
  }

  get performanceSummary(): string {
    const v = this.performance.value;
    return v.status + '\nCPU count: ' + v.cpu_count + '\nCPU mean: ' + (v.cpu_mean ?? 'unavailable') +
      '\nPSS KiB: ' + (v.pss_kb ?? 'unavailable') + '\nSample elapsed: ' + v.elapsed_ms + ' ms';
  }

  private makePrefix(item: PendingChunk): string {
    const metadata = new PacketMetadata();
    metadata.run_id = this.runId;
    metadata.seq = item.seq;
    metadata.cycle = item.cycle;
    metadata.batch_id = this.runId + '-' + item.cycle;
    metadata.chunk_index = item.index;
    metadata.chunk_count = item.count;
    metadata.watch_time_ms = Date.now();
    metadata.uptime_ms = Math.max(0, bootMs() - this.startBoot);
    metadata.battery_percent = this.battery;
    metadata.device_model = deviceInfo.productModel;
    metadata.os_version = deviceInfo.osFullName;
    metadata.profile = this.profile;
    metadata.lifecycle_state = this.lifecycleState;
    metadata.lifecycle_transitions = this.transitions;
    metadata.background_state = this.background;
    metadata.background_cancellation = this.cancellation;
    metadata.previous_http_status = this.previousStatus;
    metadata.previous_rtt_ms = this.previousRtt;
    metadata.previous_ack_seq = this.previousSeq;
    metadata.previous_ack_valid = this.previousAckValid;
    metadata.previous_ack_code = this.previousAckValid ? this.lastAck?.ack_code ?? null : null;
    metadata.previous_request_error = this.error || null;
    metadata.consecutive_connection_failures = this.consecutiveFailures;
    metadata.total_failed_requests = this.failed;
    metadata.total_skipped_cycles = this.skipped;
    metadata.buffered_windows = this.windows.length;
    metadata.buffered_chunks = this.windows.reduce((count: number, ref: WindowRef) => count + ref.count, 0);
    metadata.diagnostic_tail = this.journal.slice(-3).map((entry: string) => entry.slice(0, 220));
    metadata.live_view_last_success_ms = this.live.lastSuccessMs;
    metadata.live_view_diagnostics = this.live;
    metadata.accepted_transfer_bytes = this.transferredBytes;
    metadata.spool_bytes = this.spool?.bytes ?? 0;
    metadata.session_deadline_ms = this.session.deadlineUtc;
    metadata.current_measurement_ms = this.lastMeasurement;
    metadata.buffered_bytes = this.buffered;
    metadata.dropped_samples = this.dropped;
    metadata.dropped_windows = this.droppedWindows;
    metadata.previous_window_upload_ms = this.windowUploadMs;
    metadata.previous_window_split_ms = this.splitMs;
    metadata.previous_window_spool_ms = this.spoolMs;
    metadata.previous_window_close_ms = this.closeMs;
    metadata.max_tick_gap_ms = this.maxTickGap;
    metadata.total_network_requests = this.sent;
    metadata.adaptive_interval_ns = this.profile === 'Adaptive' ? this.adaptiveInterval : 0;
    if (item.index === 0) {
      metadata.performance = this.performance.value.run_id === this.runId ? this.performance.value : null;
      metadata.system_event_count = SystemDiagnostics.get().eventCount;
      metadata.system_event_category = SystemDiagnostics.get().latestCategory;
    }
    metadata.completion = item.completed;
    metadata.sensor_discovery_error = this.capture.discoveryError;
    metadata.discovered_sensors = this.capture.discovered.slice(0, 32);
    const prefix = JSON.stringify(metadata);
    return '{"packet":' + prefix.slice(0, -1) + SENSOR_FIELD;
  }

  private async drain(): Promise<void> {
    this.busy = true;
    const burstStarted = bootMs();
    try {
      while (this.windows.length > 0 && (this.state === 'Running' || this.state === 'Finishing')) {
        const ref = this.windows[0];
        if (this.queue.length === 0) {
          try {
            this.queue = this.spool?.load(ref) ?? [];
            if (this.queue.length === 0) {
              throw new Error('Missing spool window');
            }
          } catch (e) {
            this.error = 'Cannot read pending window: ' + (e as Error).message;
            this.note(this.error);
            this.finish('spool_integrity', false);
            await this.stopTask();
            return;
          }
        }
        const item = this.queue[0];
        const wifi = await bindStandalone() === 'wifi';
        if (this.lastWifi !== wifi) {
          this.lastWifi = wifi;
          this.note(wifi ? 'Standalone Wi-Fi available' : 'Standalone Wi-Fi unavailable');
        }
        if (!wifi) {
          this.error = 'Standalone Wi-Fi unavailable';
          this.deferUpload();
          return;
        }
        if (this.state !== 'Running' && this.state !== 'Finishing') {
          return;
        }
        if (this.windowUploading !== item.cycle) {
          this.windowUploading = item.cycle;
          this.windowUploadStart = bootMs();
        }
        this.sent++;
        const transitionCount = this.transitionCount;
        const prefix = this.makePrefix(item);
        if (this.queuedSensorBytes === undefined) {
          this.queuedSensorBytes = utf8Bytes(item.sensorsJson);
        }
        const bodyBytes = utf8Bytes(prefix) + this.queuedSensorBytes + 2;
        const body = prefix + item.sensorsJson + '}}';
        const result = await postBoundPacket(body, bodyBytes);
        if (this.state !== 'Running' && this.state !== 'Finishing') {
          return;
        }
        this.previousStatus = result.code || null;
        this.previousRtt = result.totalMs;
        const ack = result.error ? null : checkedAck(result.body, this.runId, item.seq);
        this.previousSeq = item.seq;
        this.previousAckValid = ack !== null;
        if (!ack) {
          this.error = result.error || 'Invalid acknowledgement';
          this.failed++;
          this.consecutiveFailures++;
          this.note(this.error + '; seq ' + item.seq);
          this.deferUpload();
          return;
        }
        this.lastAck = ack;
        this.acknowledged++;
        this.lastSuccess = Date.now();
        this.consecutiveFailures = 0;
        this.retryStreak = 0;
        this.error = '';
        const pendingTransitions = Math.min(this.transitions.length, this.transitionCount - transitionCount);
        this.transitions.splice(0, this.transitions.length - pendingTransitions);
        if (!ack.accepted) {
          this.finish('server_stop');
          return;
        }
        if (item.index + 1 === item.count) {
          this.spool?.accept(ref);
          this.windows.shift();
          this.buffered -= ref.bytes;
          this.windowUploadMs = bootMs() - this.windowUploadStart;
        }
        this.queue.shift();
        this.queuedSensorBytes = undefined;
        this.accepted++;
        this.transferredBytes += bodyBytes;
        await this.publishProgress(false);
        if (this.windows.length > 0 && bootMs() - burstStarted >= UPLOAD_BURST_MS) {
          this.nextTry = bootMs() + TICK_MS;
          return;
        }
      }
      const interval = this.session.uploadMs ?? 30000;
      this.nextBatch = this.startBoot + (Math.floor((bootMs() - this.startBoot) / interval) + 1) * interval;
      if (this.state === 'Finishing') {
        await this.stopTask();
      }
    } catch (e) {
      this.error = 'Transmission error ' + (e as BusinessError).code;
      this.failed++;
      this.note(this.error);
      this.deferUpload();
    } finally {
      this.busy = false;
    }
  }

  finish(reason: string = 'user_stop', saveWindow: boolean = true): void {
    if (this.state === 'Stopped' || this.state === 'Stopping') {
      return;
    }
    const immediate = reason === 'server_stop' || reason === 'ability_destroyed' ||
      reason === 'background_cancelled' || reason === 'foreground_only_interrupted' ||
      reason === 'background_registration_lost';
    // Destruction interrupts the process but leaves an active run eligible for recovery.
    if (reason !== 'ability_destroyed') {
      this.session.reason = reason;
    }
    if (immediate) {
      this.recordInterruption(reason);
    }
    this.note('Stopping: ' + reason);
    try {
      this.checkpoint();
    } catch (e) {
      this.error = 'Stop checkpoint failed: ' + (e as Error).message;
      this.note(this.error);
    }
    if (this.state === 'Starting') {
      this.abortStart = true;
      return;
    }
    if (this.state === 'Running') {
      if (saveWindow) {
        this.closeWindow(bootMs(), reason);
      }
      this.capture.stop();
      this.statusRemoval = this.removeStatusNotification();
    }
    if (immediate) {
      this.stopTask();
      return;
    }
    if (this.state !== 'Finishing') {
      this.state = 'Finishing';
      this.finishBy = bootMs() + FINAL_TIMEOUT_MS;
      this.nextTry = 0;
    }
  }

  private async stopTask(): Promise<void> {
    if (this.state === 'Stopping' || this.state === 'Stopped') {
      return;
    }
    this.state = 'Stopping';
    if (this.timer !== -1) {
      clearInterval(this.timer);
      this.timer = -1;
    }
    await (this.statusRemoval ?? this.removeStatusNotification());
    try {
      backgroundTaskManager.off('continuousTaskCancel', this.cancelListener);
    } catch (_) {
      // Cancellation events may be unavailable.
    }
    try {
      if (this.ctx && this.background === 'active') {
        if (this.live.variant === 'request' && this.taskId >= 0) {
          await backgroundTaskManager.stopBackgroundRunning(this.ctx, this.taskId);
        } else {
          await backgroundTaskManager.stopBackgroundRunning(this.ctx);
        }
        this.stopUnconfirmed = false;
        this.live.task = 'stopped';
        this.live.registration = 'stopped';
      }
    } catch (e) {
      this.stopUnconfirmed = true;
      this.live.taskError = 'Stop: ' + this.describeError(e as BusinessError);
      this.error = this.live.taskError;
    } finally {
      this.background = 'stopped';
      this.liveViewId = -1;
      this.taskId = -1;
      this.persistLiveView();
      this.note('Background stopped; pending windows ' + this.windows.length);
      this.state = 'Stopped';
    }
  }
}
