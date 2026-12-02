import { taskpool } from '@kit.ArkTS';
import { systemDateTime } from '@kit.BasicServicesKit';
import { hidebug } from '@kit.PerformanceAnalysisKit';
import { WindowSpool } from '../background/WindowSpool';

@Concurrent
function sampleProcessCpu(): number {
  return hidebug.getCpuUsage();
}

export class PerformanceSnapshot {
  run_id: string = '';
  at_ms: number = 0;
  cpu_ratio: number | null = null;
  cpu_min: number | null = null;
  cpu_mean: number | null = null;
  cpu_max: number | null = null;
  cpu_count: number = 0;
  pss_kb: number | null = null;
  memory_at_ms: number = 0;
  elapsed_ms: number = 0;
  status: string = 'not sampled';
}

export class PerformanceDiagnostics {
  value: PerformanceSnapshot = new PerformanceSnapshot();
  private lastCpu: number = -60000;
  private lastMemory: number = -300000;
  private busy: boolean = false;

  async tick(now: number, store: WindowSpool, runId: string = ''): Promise<void> {
    if (this.busy) return;
    if (this.value.run_id !== runId) {
      this.value = new PerformanceSnapshot();
      this.value.run_id = runId;
      this.lastCpu = now - 60000;
      this.lastMemory = now - 300000;
    }
    if (now - this.lastCpu < 60000) return;
    this.lastCpu = now;
    if (!canIUse('SystemCapability.HiviewDFX.HiProfiler.HiDebug')) {
      this.value.status = 'HiDebug unavailable';
      return;
    }
    this.busy = true;
    this.value.at_ms = Date.now();
    try {
      const cpu = await taskpool.execute(sampleProcessCpu) as number;
      if (Number.isFinite(cpu) && cpu >= 0) {
        const v = this.value;
        v.cpu_ratio = cpu;
        v.cpu_min = Math.min(v.cpu_min ?? cpu, cpu);
        v.cpu_max = Math.max(v.cpu_max ?? cpu, cpu);
        v.cpu_count++;
        v.cpu_mean = (v.cpu_mean ?? 0) + (cpu - (v.cpu_mean ?? 0)) / v.cpu_count;
        v.status = 'CPU sampled';
      } else {
        this.value.cpu_ratio = null;
        this.value.status = 'CPU unavailable';
      }
    } catch (_) {
      this.value.status = 'CPU unavailable';
      this.value.cpu_ratio = null;
    }
    if (now - this.lastMemory >= 300000) {
      this.lastMemory = now;
      try {
        const memory = await hidebug.getAppNativeMemInfoAsync();
        this.value.pss_kb = Number(memory.pss);
        this.value.memory_at_ms = Date.now();
      } catch (_) {
        this.value.pss_kb = null;
      }
    }
    this.value.elapsed_ms = systemDateTime.getUptime(systemDateTime.TimeType.STARTUP) - now;
    try {
      store.savePerformance(JSON.stringify(this.value));
    } catch (_) {
      this.value.status += '; local write failed';
    } finally {
      this.busy = false;
    }
  }
}
