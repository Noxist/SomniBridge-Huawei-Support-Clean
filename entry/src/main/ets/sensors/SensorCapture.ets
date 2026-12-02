import { SENSOR_OFF, SLEEP_PROFILE, sensorPeriod } from '../common/SamplingProfile';
import { sensor } from '@kit.SensorServiceKit';
import { abilityAccessCtrl, common, Permissions } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { SensorWindow, samplingPeriods } from '../common/DiagnosticPacket';

type Subscribe = (capture: Capture, interval: number) => void;
const NO_PERMISSION = '';
const MAX_WINDOW_SAMPLES_PER_STREAM = 36000;

class Capture {
  info: SensorWindow = new SensorWindow();
  private rows: number[][] = [];
  private firstNs: number = 0;
  private firstCallbackNs: number = 0;
  private callbackCount: number = 0;
  readonly key: string;
  private lastNs: number = -1;
  lastValue: number | null = null;
  dropped: number = 0;
  id: sensor.SensorId;
  private permission: string;
  private subscribe: Subscribe;
  private unsubscribe: () => void;

  constructor(id: sensor.SensorId, name: string, unit: string, permission: string,
    subscribe: Subscribe, unsubscribe: () => void) {
    this.id = id;
    this.key = name;
    this.info.sensor_id = id;
    this.info.name = name;
    this.info.unit = unit;
    this.permission = permission;
    this.subscribe = subscribe;
    this.unsubscribe = unsubscribe;
  }

  start(list: sensor.Sensor[] | null, grants: Map<string, boolean>, requested: number): void {
    const device = list?.find((item: sensor.Sensor) => item.sensorId === this.id);
    this.info.available = device !== undefined;
    if (device) {
      this.info.name += ': ' + device.sensorName.slice(0, 80);
      this.info.min_sample_period_ns = device.minSamplePeriod > 0 ? device.minSamplePeriod : null;
      this.info.resolution = device.precision;
      this.info.range = device.maxRange;
    }
    if (requested === SENSOR_OFF) {
      this.info.error = 'Disabled for this recording';
      return;
    }
    this.info.permission = this.permission === NO_PERMISSION ? 'not_required' :
      grants.get(this.permission) === true ? 'granted' : 'denied_or_unavailable';
    if (this.info.permission === 'denied_or_unavailable' || (list !== null && !this.info.available)) {
      return;
    }
    let periods = samplingPeriods(this.info.min_sample_period_ns, requested);
    if (requested < 0) {
      periods = [0];
    }
    if (requested === 0 && this.info.min_sample_period_ns === null) {
      this.info.error = 'MAX period unavailable; trying published fallback intervals';
    }
    for (const interval of periods) {
      try {
        this.subscribe(this, interval);
        this.info.subscribed = true;
        this.info.available = true;
        this.info.requested_hz = interval > 0 ? 1e9 / interval : null;
        return;
      } catch (e) {
        const err = e as BusinessError;
        this.info.error = ('Subscription rejected at ' + interval + ' ns: ' + err.code + ' ' + err.message).slice(0, 180);
      }
    }
  }

  record(timestamp: number, values: number[]): void {
    if (!this.info.subscribed) {
      return;
    }
    if (this.callbackCount === 0) this.firstCallbackNs = timestamp;
    this.callbackCount++;
    this.lastNs = timestamp;
    this.lastValue = values[0];
    if (this.rows.length >= MAX_WINDOW_SAMPLES_PER_STREAM) {
      this.dropped++;
      return;
    }
    if (this.rows.length === 0) {
      this.firstNs = timestamp;
    }
    // Each callback supplies a fresh array owned by this capture.
    values.unshift(timestamp - this.firstNs);
    this.rows.push(values);
  }

  // Called only after the current window has been snapshotted.
  changePeriod(requested: number): boolean {
    if (!this.info.subscribed || this.info.requested_hz === null) {
      return false;
    }
    const periods = samplingPeriods(this.info.min_sample_period_ns, requested);
    if (periods.length === 0) {
      return false;
    }
    const previous = Math.round(1e9 / this.info.requested_hz);
    const period = periods[0];
    if (period === previous) {
      return true;
    }
    try {
      this.unsubscribe();
    } catch (e) {
      this.info.error = 'Adaptive unsubscribe failed: ' + (e as BusinessError).code;
      return false;
    }
    this.info.subscribed = false;
    try {
      this.subscribe(this, period);
      this.info.requested_hz = 1e9 / period;
      this.info.subscribed = true;
      this.info.error = '';
      return true;
    } catch (e) {
      this.info.error = 'Adaptive subscribe failed: ' + (e as BusinessError).code;
      try {
        this.subscribe(this, previous);
        this.info.subscribed = true;
      } catch (restoreError) {
        this.info.error += '; previous interval restore failed: ' + (restoreError as BusinessError).code;
      }
      return false;
    }
  }

  ageMs(nowBootMs: number): number | null {
    return this.lastNs < 0 ? null : Math.max(0, nowBootMs - this.lastNs / 1e6);
  }

  snapshot(nowBootMs: number): SensorWindow {
    const snapshot = new SensorWindow();
    snapshot.sensor_id = this.info.sensor_id;
    snapshot.name = this.info.name;
    snapshot.unit = this.info.unit;
    snapshot.available = this.info.available;
    snapshot.permission = this.info.permission;
    snapshot.subscribed = this.info.subscribed;
    snapshot.min_sample_period_ns = this.info.min_sample_period_ns;
    snapshot.requested_hz = this.info.requested_hz;
    snapshot.resolution = this.info.resolution;
    snapshot.range = this.info.range;
    snapshot.error = this.info.error;
    snapshot.samples = this.rows;
    snapshot.sample_count = this.rows.length;
    snapshot.origin_boot_ns = this.rows.length > 0 ? this.firstNs.toFixed(0) : null;
    snapshot.last_sample_age_ms = this.ageMs(nowBootMs);
    const span = this.rows.length > 1 ? this.rows[this.rows.length - 1][0] : 0;
    snapshot.stored_hz = span > 0 ? (this.rows.length - 1) * 1e9 / span : null;
    const callbackSpan = this.lastNs - this.firstCallbackNs;
    snapshot.actual_hz = this.callbackCount > 1 && callbackSpan > 0 ?
      (this.callbackCount - 1) * 1e9 / callbackSpan : null;
    snapshot.callback_count = this.callbackCount;
    snapshot.dropped_count = this.dropped;
    this.callbackCount = 0;
    this.rows = [];
    return snapshot;
  }

  stop(): void {
    if (this.info.subscribed) {
      this.info.subscribed = false;
      try {
        this.unsubscribe();
      } catch (e) {
        this.info.error = 'Unsubscribe error ' + (e as BusinessError).code;
      }
    }
  }
}

export class SensorCapture {
  streams: Capture[] = [];
  discovered: string[] = [];
  discoveryError: string = '';

  async start(ctx: common.UIAbilityContext, motionInterval: number, profile: string = '',
    disabled: string[] = []): Promise<void> {
    const sleep = profile === SLEEP_PROFILE;
    const permissions: Permissions[] = ['ohos.permission.ACCELEROMETER', 'ohos.permission.GYROSCOPE',
      'ohos.permission.READ_HEALTH_DATA', 'ohos.permission.ACTIVITY_MOTION'];
    const grants: Map<string, boolean> = new Map<string, boolean>();
    try {
      const result = await abilityAccessCtrl.createAtManager().requestPermissionsFromUser(ctx, permissions);
      result.permissions.forEach((permission: string, index: number) => {
        grants.set(permission, result.authResults[index] === 0);
      });
    } catch (e) {
      this.discoveryError = 'Permission request error ' + (e as BusinessError).code;
    }
    let list: sensor.Sensor[] | null = null;
    try {
      list = await sensor.getSensorList();
      this.discovered = list.map((item: sensor.Sensor) => item.sensorId + ': ' + item.sensorName.slice(0, 48));
    } catch (e) {
      this.discoveryError += ' Sensor discovery error ' + (e as BusinessError).code;
    }
    this.register(new Capture(sensor.SensorId.ACCELEROMETER, 'accelerometer', 'm/s2', 'ohos.permission.ACCELEROMETER',
      (capture: Capture, interval: number) => sensor.on(sensor.SensorId.ACCELEROMETER,
        (d: sensor.AccelerometerResponse) => capture.record(d.timestamp, [d.x, d.y, d.z]), { interval }),
      () => sensor.off(sensor.SensorId.ACCELEROMETER)), list, grants, sleep ? 80000000 : motionInterval, profile, disabled);
    this.register(new Capture(sensor.SensorId.GYROSCOPE, 'gyroscope', 'rad/s', 'ohos.permission.GYROSCOPE',
      (capture: Capture, interval: number) => sensor.on(sensor.SensorId.GYROSCOPE,
        (d: sensor.GyroscopeResponse) => capture.record(d.timestamp, [d.x, d.y, d.z]), { interval }),
      () => sensor.off(sensor.SensorId.GYROSCOPE)), list, grants, sleep ? 200000000 : motionInterval, profile, disabled);
    this.register(new Capture(sensor.SensorId.LINEAR_ACCELEROMETER, 'linear_acceleration', 'm/s2', 'ohos.permission.ACCELEROMETER',
      (capture: Capture, interval: number) => sensor.on(sensor.SensorId.LINEAR_ACCELEROMETER,
        (d: sensor.LinearAccelerometerResponse) => capture.record(d.timestamp, [d.x, d.y, d.z]), { interval }),
      () => sensor.off(sensor.SensorId.LINEAR_ACCELEROMETER)), list, grants, sleep ? 200000000 : motionInterval, profile, disabled);
    this.register(new Capture(sensor.SensorId.MAGNETIC_FIELD, 'magnetometer', 'uT', NO_PERMISSION,
      (capture: Capture, interval: number) => sensor.on(sensor.SensorId.MAGNETIC_FIELD,
        (d: sensor.MagneticFieldResponse) => capture.record(d.timestamp, [d.x, d.y, d.z]), { interval }),
      () => sensor.off(sensor.SensorId.MAGNETIC_FIELD)), list, grants, sleep ? 1000000000 : motionInterval, profile, disabled);
    this.register(new Capture(sensor.SensorId.HEART_RATE, 'heart_rate', 'bpm', 'ohos.permission.READ_HEALTH_DATA',
      (capture: Capture, interval: number) => sensor.on(sensor.SensorId.HEART_RATE,
        (d: sensor.HeartRateResponse) => capture.record(d.timestamp, [d.heartRate]), { interval }),
      () => sensor.off(sensor.SensorId.HEART_RATE)), list, grants, sleep ? 1000000000 : 200000000, profile, disabled);
    this.register(new Capture(sensor.SensorId.WEAR_DETECTION, 'wear_detection', 'state', NO_PERMISSION,
      (capture: Capture, interval: number) => sensor.on(sensor.SensorId.WEAR_DETECTION,
        (d: sensor.WearDetectionResponse) => capture.record(d.timestamp, [d.value])),
      () => sensor.off(sensor.SensorId.WEAR_DETECTION)), list, grants, -1, profile, disabled);
    this.register(new Capture(sensor.SensorId.PEDOMETER, 'pedometer', 'steps', 'ohos.permission.ACTIVITY_MOTION',
      (capture: Capture, interval: number) => sensor.on(sensor.SensorId.PEDOMETER,
        (d: sensor.PedometerResponse) => capture.record(d.timestamp, [d.steps])),
      () => sensor.off(sensor.SensorId.PEDOMETER)), list, grants, -1, profile, disabled);
    this.register(new Capture(sensor.SensorId.PEDOMETER_DETECTION, 'pedometer_detection', 'event', 'ohos.permission.ACTIVITY_MOTION',
      (capture: Capture, interval: number) => sensor.on(sensor.SensorId.PEDOMETER_DETECTION,
        (d: sensor.PedometerDetectionResponse) => capture.record(d.timestamp, [d.scalar])),
      () => sensor.off(sensor.SensorId.PEDOMETER_DETECTION)), list, grants, -1, profile, disabled);
    this.register(new Capture(sensor.SensorId.AMBIENT_LIGHT, 'ambient_light', 'lux', NO_PERMISSION,
      (capture: Capture, interval: number) => sensor.on(sensor.SensorId.AMBIENT_LIGHT,
        (d: sensor.LightResponse) => capture.record(d.timestamp, [d.intensity]), { interval }),
      () => sensor.off(sensor.SensorId.AMBIENT_LIGHT)), list, grants, sleep ? 2000000000 : 1000000000, profile, disabled);
    this.register(new Capture(sensor.SensorId.BAROMETER, 'barometer', 'hPa', NO_PERMISSION,
      (capture: Capture, interval: number) => sensor.on(sensor.SensorId.BAROMETER,
        (d: sensor.BarometerResponse) => capture.record(d.timestamp, [d.pressure]), { interval }),
      () => sensor.off(sensor.SensorId.BAROMETER)), list, grants, sleep ? 2000000000 : 1000000000, profile, disabled);
    for (const name of ['rr_intervals', 'hrv', 'raw_ppg', 'spo2', 'skin_temperature']) {
      const unsupported = new Capture(sensor.SensorId.HEART_RATE, name, '', NO_PERMISSION, () => {}, () => {});
      unsupported.info.sensor_id = -1;
      unsupported.info.error = 'No verified public SensorServiceKit API';
      this.streams.push(unsupported);
    }
  }

  private register(capture: Capture, list: sensor.Sensor[] | null, grants: Map<string, boolean>,
    interval: number, profile: string, disabled: string[]): void {
    this.streams.push(capture);
    capture.start(list, grants, disabled.includes(capture.key) ? SENSOR_OFF :
      sensorPeriod(profile, capture.key, interval));
  }

  changeMotionPeriod(interval: number): number {
    let changed = 0;
    const motion = ['accelerometer', 'gyroscope', 'linear_acceleration', 'magnetometer'];
    for (const capture of this.streams) {
      if (motion.includes(capture.key) && capture.changePeriod(interval)) {
        changed++;
      }
    }
    return changed;
  }

  stop(): void {
    this.streams.forEach((stream: Capture) => stream.stop());
  }
}
