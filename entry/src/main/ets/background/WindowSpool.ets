import { BusinessError } from '@kit.BasicServicesKit';
import { fileIo, statfs } from '@kit.CoreFileKit';
import { LiveViewDiagnostics } from './LiveViewDiagnostics';
import { utf8Bytes } from '../common/DiagnosticPacket';

const FREE_RESERVE = 64 * 1024 * 1024;
export const DEFAULT_SPOOL_BYTES = 2 * 1024 * 1024 * 1024;
const MAX_WINDOW_BYTES = 8 * 1024 * 1024;

export class PendingChunk {
  cycle: number = 0;
  index: number = 0;
  count: number = 0;
  seq: number = 0;
  samples: number = 0;
  sensorsJson: string = '';
  completed: string = '';
}

export class SessionRecord {
  runId: string = '';
  startUtc: number = 0;
  startBoot: number = 0;
  deadlineUtc: number = 0;
  lastUtc: number = 0;
  lastBoot: number = 0;
  profile: string = 'MAX';
  interval: number = 0;
  adaptiveInterval?: number;
  adaptiveFloorHz?: number;
  adaptiveCeilingHz?: number;
  uploadMs?: number;
  durationMs?: number;
  disabledSensors?: string[];
  reason: string = '';
  cycle: number = 0;
  sequence: number = 0;
  dropped: number = 0;
  droppedWindows: number = 0;
}

export class WindowRef {
  name: string = '';
  cycle: number = 0;
  lastSeq: number = 0;
  count: number = 0;
  bytes: number = 0;
}

function checksum(body: string): string {
  let value = 2166136261;
  for (let i = 0; i < body.length; i++) {
    value = Math.imul(value ^ body.charCodeAt(i), 16777619);
  }
  return (value >>> 0).toString(16);
}

export class WindowSpool {
  private root: string;
  bytes: number = 0;
  interruptedWrites: number = 0;
  private budget: number;
  constructor(filesDir: string, budget: number = DEFAULT_SPOOL_BYTES) {
    this.budget = budget;
    this.root = filesDir + '/somnibridge-v11';
    if (!this.exists(this.root)) {
      fileIo.mkdirSync(this.root, true);
    }
    for (const name of fileIo.listFileSync(this.root)) {
      if (name.endsWith('.tmp')) {
        fileIo.unlinkSync(this.path(name));
        this.interruptedWrites++;
      } else if (name.endsWith('.ready') || name.endsWith('.accepted')) {
        this.bytes += fileIo.statSync(this.path(name)).size;
      }
    }
  }

  private exists(path: string): boolean {
    try {
      return fileIo.accessSync(path);
    } catch (e) {
      const error = e as BusinessError;
      if (error.code === 13900002) {
        return false;
      }
      throw new Error('Spool access failed: ' + error.code + ' - ' + error.message);
    }
  }

  private path(name: string): string {
    return this.root + '/' + name;
  }

  private write(name: string, body: string, bodyBytes: number = utf8Bytes(body)): void {
    const temp = this.path(name + '.tmp');
    const mode = fileIo.OpenMode.CREATE | fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.TRUNC;
    const file = fileIo.openSync(temp, mode);
    try {
      const header = checksum(body) + '\n';
      const text = header + body;
      if (fileIo.writeSync(file.fd, text) !== header.length + bodyBytes) {
        throw new Error('Short spool write');
      }
      fileIo.fsyncSync(file.fd);
    } finally {
      fileIo.closeSync(file);
    }
    fileIo.renameSync(temp, this.path(name));
  }

  private read(name: string): string {
    const path = this.path(name);
    const size = fileIo.statSync(path).size;
    if (size > MAX_WINDOW_BYTES) {
      throw new Error('Oversized spool record: ' + name);
    }
    const text = fileIo.readTextSync(path, { length: size });
    const split = text.indexOf('\n');
    const body = text.slice(split + 1);
    if (split < 0 || checksum(body) !== text.slice(0, split)) {
      throw new Error('Spool checksum mismatch: ' + name);
    }
    return body;
  }

  loadSession(): SessionRecord {
    if (this.exists(this.path('session'))) {
      return JSON.parse(this.read('session')) as SessionRecord;
    }
    return new SessionRecord();
  }

  saveSession(session: SessionRecord): void {
    this.write('session', JSON.stringify(session));
  }

  saveLiveView(value: LiveViewDiagnostics): void {
    this.write('live-view', JSON.stringify(value));
  }

  loadLiveView(): LiveViewDiagnostics {
    return this.exists(this.path('live-view')) ?
      JSON.parse(this.read('live-view')) as LiveViewDiagnostics : new LiveViewDiagnostics();
  }

  saveJournal(entries: string[]): void {
    this.write('journal', JSON.stringify(entries));
  }

  savePerformance(value: string): void {
    this.write('performance', value);
  }

  saveSystemDiagnostics(value: string): void {
    if (utf8Bytes(value) > 4 * 1024 * 1024) {
      throw new Error('Diagnostic store at capacity');
    }
    this.write('system-diagnostics', value);
  }

  loadSystemDiagnostics(): string {
    return this.exists(this.path('system-diagnostics')) ? this.read('system-diagnostics') : '[]';
  }

  loadJournal(): string[] {
    return this.exists(this.path('journal')) ? JSON.parse(this.read('journal')) as string[] : [];
  }

  list(runId: string, accepted: boolean): WindowRef[] {
    const suffix = accepted ? '.accepted' : '.ready';
    const windows: WindowRef[] = [];
    for (const name of fileIo.listFileSync(this.root)) {
      if (!name.startsWith(runId + '_') || !name.endsWith(suffix)) {
        continue;
      }
      const fields = name.slice(0, -suffix.length).split('_');
      const ref = new WindowRef();
      ref.name = name;
      ref.cycle = Number(fields[1]);
      ref.lastSeq = Number(fields[2]);
      ref.count = Number(fields[3]);
      ref.bytes = fileIo.statSync(this.path(name)).size;
      windows.push(ref);
    }
    return windows.sort((a: WindowRef, b: WindowRef) => a.cycle - b.cycle);
  }

  put(runId: string, items: PendingChunk[]): WindowRef {
    const item = items[items.length - 1];
    const ref = new WindowRef();
    ref.cycle = item.cycle;
    ref.lastSeq = item.seq;
    ref.count = items.length;
    ref.name = runId + '_' + ref.cycle + '_' + ref.lastSeq + '_' + ref.count + '.ready';
    const body = JSON.stringify(items);
    // Include the integrity header in the conservative size estimate.
    const bodyBytes = utf8Bytes(body);
    const bytes = bodyBytes + 9;
    if (bytes > MAX_WINDOW_BYTES || this.bytes + bytes > this.budget ||
      statfs.getFreeSizeSync(this.root) < FREE_RESERVE + bytes) {
      throw new Error('Spool capacity or free-space reserve reached');
    }
    this.write(ref.name, body, bodyBytes);
    ref.bytes = fileIo.statSync(this.path(ref.name)).size;
    this.bytes += ref.bytes;
    return ref;
  }

  load(ref: WindowRef): PendingChunk[] {
    const items = JSON.parse(this.read(ref.name)) as PendingChunk[];
    if (items.length !== ref.count || items.some((item: PendingChunk, index: number) =>
      item.cycle !== ref.cycle || item.index !== index || item.count !== ref.count ||
      item.seq !== ref.lastSeq - ref.count + 1 + index || typeof item.sensorsJson !== 'string')) {
      throw new Error('Spool window identity mismatch: ' + ref.name);
    }
    return items;
  }

  accept(ref: WindowRef): void {
    const retained = ref.name.slice(0, -6) + '_' + Date.now() + '.accepted';
    fileIo.renameSync(this.path(ref.name), this.path(retained));
  }
}
