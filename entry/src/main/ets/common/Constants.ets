import { hilog } from '@kit.PerformanceAnalysisKit';

export const DOMAIN = 0x0000;
export const TAG = 'SomniBridge';

export const BUNDLE_NAME = 'com.hmosdemos.wearable.how_to_implement_standalone_network_requests_background_tasks';


export const CONNECT_TIMEOUT_MS = 8000;
export const READ_TIMEOUT_MS = 8000;

// Continuous-task loop period while the app is backgrounded.
export const CONTINUOUS_INTERVAL_MS = 30 * 1000;


export function logI(msg: string): void {
  hilog.info(DOMAIN, TAG, '%{public}s', msg);
}

export function logE(msg: string): void {
  hilog.error(DOMAIN, TAG, '%{public}s', msg);
}
