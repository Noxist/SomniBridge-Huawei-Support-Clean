import { AbilityConstant } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { hiAppEvent } from '@kit.PerformanceAnalysisKit';
import { sensor } from '@kit.SensorServiceKit';
import { SessionRecord, WindowSpool } from '../background/WindowSpool';

interface EventClock {
  time?: number;
}

export class DiagnosticEvent {
  source: string = '';
  observed_ms: number = 0;
  event_ms: number | null = null;
  run_id: string = '';
  association: string = 'unknown';
  category: string = '';
  raw: string = '';
}

export function exitCategory(message: string): string {
  if (/CPU_EXT Highload/i.test(message)) return 'cpu_ext_highload';
  if (/CPU Highload/i.test(message)) return 'cpu_highload';
  if (/memory pressure|low memory/i.test(message)) return 'memory_pressure';
  if (/temperature control|thermal/i.test(message)) return 'temperature_control';
  if (/kill reason:/i.test(message)) return 'other_system_termination';
  return 'unknown';
}

class WatcherState {
  name: string;
  status: string = 'not checked';
  constructor(name: string) {
    this.name = name;
  }
}

export class SystemDiagnostics {
  private static instance: SystemDiagnostics = new SystemDiagnostics();
  static get(): SystemDiagnostics {
    return SystemDiagnostics.instance;
  }

  private started: boolean = false;
  private store?: WindowSpool;
  private previous: SessionRecord = new SessionRecord();
  private events: DiagnosticEvent[] = [];
  private states: WatcherState[] = [];
  private persistence: string = 'not checked';
  private sensorList: string = 'not checked';
  private performance: boolean = false;
  private background: boolean = false;
  exit: number | null = null;
  exitType: string = 'unknown';

  start(store: WindowSpool, reason: number | null, message: string): void {
    if (this.started) return;
    this.started = true;
    this.store = store;
    this.performance = canIUse('SystemCapability.HiviewDFX.HiProfiler.HiDebug');
    this.background = canIUse('SystemCapability.ResourceSchedule.BackgroundTaskManager.ContinuousTask');
    try {
      this.previous = store.loadSession();
      this.events = JSON.parse(store.loadSystemDiagnostics()) as DiagnosticEvent[];
      this.persistence = 'available';
    } catch (_) {
      this.persistence = 'previous diagnostics or checkpoint unreadable';
    }
    this.exit = reason;
    this.exitType = exitCategory(message);
    if (this.exitType === 'unknown' && reason === AbilityConstant.LastExitReason.RESOURCE_CONTROL) {
      this.exitType = 'other_system_termination';
    }
    if (this.exitType === 'unknown' && reason === AbilityConstant.LastExitReason.NORMAL &&
      ['user_stop', 'duration_elapsed', 'server_stop'].includes(this.previous.reason)) {
      this.exitType = 'regular_recording_end';
    }
    if (reason !== null || message) {
      const row = new DiagnosticEvent();
      row.source = 'LaunchParam';
      row.observed_ms = Date.now();
      row.raw = JSON.stringify([reason, message]);
      row.category = this.exitType;
      row.run_id = this.previous.runId;
      row.association = row.run_id ? 'previous checkpoint; timestamp unavailable' : 'unknown';
      this.save(row);
    }
    this.watch('app_killed', 'SomniBridgeKilled', 'APP_KILLED');
    this.watch('cpu_usage_high', 'SomniBridgeCpu', 'CPU_USAGE_HIGH');
    this.watch('resource_overlimit', 'SomniBridgeResource', 'RESOURCE_OVERLIMIT');
    this.discoverSensors();
  }

  private async discoverSensors(): Promise<void> {
    try {
      const sensors = await sensor.getSensorList();
      this.sensorList = sensors.slice(0, 24).map((item: sensor.Sensor) =>
        item.sensorId + ': ' + item.minSamplePeriod + ' ns').join(', ');
    } catch (_) {
      this.sensorList = 'unavailable';
    }
  }

  private watch(category: string, stableName: string, sdkName: string): void {
    const state = new WatcherState(sdkName);
    this.states.push(state);
    if (!canIUse('SystemCapability.HiviewDFX.HiAppEvent')) {
      state.status = 'device capability unsupported';
      return;
    }
    try {
      const name = sdkName === 'APP_KILLED' ? hiAppEvent.event.APP_KILLED :
        sdkName === 'CPU_USAGE_HIGH' ? hiAppEvent.event.CPU_USAGE_HIGH : hiAppEvent.event.RESOURCE_OVERLIMIT;
      if (!name) {
        state.status = 'event constant unavailable';
        return;
      }
      const holder = hiAppEvent.addWatcher({
        name: stableName,
        appEventFilters: [{ domain: hiAppEvent.domain.OS, names: [name] }],
        onReceive: (domain: string, groups: hiAppEvent.AppEventGroup[]) => {
          for (const group of groups) {
            for (const event of group.appEventInfos) {
              this.record(domain, category, event);
            }
          }
          state.status = 'event received';
        }
      });
      if (state.status !== 'event received') {
        state.status = holder ? 'registered; event not yet observed' : 'registration failed';
      }
    } catch (e) {
      state.status = 'registration failed: ' + (e as BusinessError).code;
    }
  }

  private record(domain: string, category: string, event: hiAppEvent.AppEventInfo): void {
    const row = new DiagnosticEvent();
    row.source = domain + '/' + event.name;
    row.observed_ms = Date.now();
    row.raw = JSON.stringify(event.params);
    row.category = category === 'app_killed' ? exitCategory(row.raw) : category;
    const timestamp = (event.params as EventClock)?.time;
    if (timestamp !== undefined && Number.isSafeInteger(timestamp) && timestamp > 0) {
      row.event_ms = timestamp;
      if (this.previous.runId && timestamp >= this.previous.startUtc && timestamp <= this.previous.lastUtc + 120000) {
        row.run_id = this.previous.runId;
        row.association = 'previous checkpoint time range; inferred';
      }
    }
    this.save(row);
  }

  private save(row: DiagnosticEvent): void {
    if (!this.store || this.persistence !== 'available') return;
    if (row.source !== 'LaunchParam' && this.events.some((old: DiagnosticEvent) =>
      old.source === row.source && old.event_ms === row.event_ms && old.raw === row.raw)) return;
    if (this.events.length >= 128 || row.raw.length > 65536) {
      this.persistence = 'diagnostic capacity reached; existing records retained';
      return;
    }
    try {
      const updated = this.events.concat([row]);
      this.store.saveSystemDiagnostics(JSON.stringify(updated));
      this.events = updated;
    } catch (_) {
      this.persistence = 'diagnostic write failed';
    }
  }

  get eventCount(): number {
    return this.events.length;
  }

  get latestCategory(): string {
    return this.events.length > 0 ? this.events[this.events.length - 1].category : '';
  }

  get summary(): string {
    return this.states.map((state: WatcherState) => state.name + ': ' + state.status).join('\n') +
      '\nLast exit: ' + (this.exit ?? 'unavailable') + ' / ' + this.exitType +
      '\nHiDebug capability: ' + this.performance + '\nContinuous task capability: ' + this.background +
      '\nSensor minima: ' + this.sensorList + '\nLocal diagnostic records: ' + this.events.length +
      ' (' + this.persistence + ')';
  }
}
