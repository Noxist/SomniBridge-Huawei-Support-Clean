export const SLEEP_PROFILE = 'Sleep Optimized';
export const ADAPTIVE_PROFILE = 'Adaptive';
const NS_PER_SECOND = 1000000000;

export function profileInterval(profile: string): number {
  if (profile === 'MAX') {
    return 0;
  }
  if (profile === SLEEP_PROFILE || profile === ADAPTIVE_PROFILE) {
    return 80000000;
  }
  const hz = Number.parseFloat(profile);
  return hz > 0 ? Math.round(NS_PER_SECOND / hz) : 80000000;
}

export function retryDelay(failures: number): number {
  return Math.min(120000, 10000 * Math.pow(2, Math.min(4, Math.max(0, failures - 1))));
}

export const RESEARCH_PROFILE = 'Sleep Research';
export const ESSENTIAL_PROFILE = 'Sleep Essential';
export const MINIMAL_PROFILE = 'Sleep Minimal';
export const SENSOR_OFF = -2;

export function sensorPeriod(profile: string, name: string, reference: number): number {
  const research = profile === RESEARCH_PROFILE;
  const essential = profile === ESSENTIAL_PROFILE;
  if (!research && !essential && profile !== MINIMAL_PROFILE) return reference;
  switch (name) {
    case 'accelerometer': return 200000000;
    case 'gyroscope': return research || essential ? 200000000 : SENSOR_OFF;
    case 'linear_acceleration': return research ? 1000000000 : SENSOR_OFF;
    case 'magnetometer': return research ? 2000000000 : SENSOR_OFF;
    case 'heart_rate': return 1000000000;
    case 'ambient_light':
    case 'barometer': return research ? 5000000000 : SENSOR_OFF;
    case 'pedometer_detection': return research ? -1 : SENSOR_OFF;
    default: return -1;
  }
}
