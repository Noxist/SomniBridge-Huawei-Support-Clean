// Sensor timestamps are relative to the stream's first boot-clock timestamp.
export class SensorWindow {
  sensor_id: number = -1;
  name: string = '';
  unit: string = '';
  available: boolean = false;
  permission: string = 'not_required';
  subscribed: boolean = false;
  min_sample_period_ns: number | null = null;
  requested_hz: number | null = null;
  actual_hz: number | null = null;
  stored_hz: number | null = null;
  callback_count: number = 0;
  dropped_count: number = 0;
  resolution: number | null = null;
  range: number | null = null;
  error: string = '';
  last_sample_age_ms: number | null = null;
  origin_boot_ns: string | null = null;
  sample_count: number = 0;
  chunk_sample_count: number = 0;
  samples: number[][] = [];
}

export class CollectionWindow {
  window_start_ms: number = 0;
  window_end_ms: number = 0;
  window_start_boot_ms: number = 0;
  window_end_boot_ms: number = 0;
  streams: SensorWindow[] = [];
}

export class Chunk {
  sensors: CollectionWindow;
  count: number = 0;
  index: number = 0;
  samples: number = 0;
  constructor(window: CollectionWindow) {
    this.sensors = window;
  }
}

export const MAX_PACKET_BYTES = 96 * 1024;
const SENSOR_BUDGET = 80 * 1024;

export function utf8Bytes(value: string): number {
  let bytes = 0;
  for (let i = 0; i < value.length; i++) {
    const code = value.charCodeAt(i);
    if (code >= 0xd800 && code <= 0xdbff && i + 1 < value.length &&
      value.charCodeAt(i + 1) >= 0xdc00 && value.charCodeAt(i + 1) <= 0xdfff) {
      bytes += 4;
      i++;
    } else {
      bytes += code < 128 ? 1 : code < 2048 ? 2 : 3;
    }
  }
  return bytes;
}

function metadata(source: SensorWindow): SensorWindow {
  const copy = new SensorWindow();
  copy.sensor_id = source.sensor_id;
  copy.name = source.name;
  copy.unit = source.unit;
  copy.available = source.available;
  copy.permission = source.permission;
  copy.subscribed = source.subscribed;
  copy.min_sample_period_ns = source.min_sample_period_ns;
  copy.requested_hz = source.requested_hz;
  copy.actual_hz = source.actual_hz;
  copy.stored_hz = source.stored_hz;
  copy.callback_count = source.callback_count;
  copy.dropped_count = source.dropped_count;
  copy.resolution = source.resolution;
  copy.range = source.range;
  copy.error = source.error;
  copy.last_sample_age_ms = source.last_sample_age_ms;
  copy.origin_boot_ns = source.origin_boot_ns;
  copy.sample_count = source.sample_count;
  return copy;
}

function emptyChunk(window: CollectionWindow): Chunk {
  const part = new CollectionWindow();
  part.window_start_ms = window.window_start_ms;
  part.window_end_ms = window.window_end_ms;
  part.window_start_boot_ms = window.window_start_boot_ms;
  part.window_end_boot_ms = window.window_end_boot_ms;
  part.streams = window.streams.map((stream: SensorWindow) => metadata(stream));
  return new Chunk(part);
}

export function splitWindow(window: CollectionWindow): Chunk[] {
  const parts: Chunk[] = [];
  let part = emptyChunk(window);
  // Reserve space for the sample-count digits and all per-request metadata.
  const baseline = utf8Bytes(JSON.stringify(part.sensors)) + 128;
  let size = baseline;
  for (let i = 0; i < window.streams.length; i++) {
    const rows = window.streams[i].samples;
    // Serialize small groups for exact accounting in one native JSON call.
    // Only groups crossing a packet boundary need individual row accounting.
    for (let offset = 0; offset < rows.length; offset += 32) {
      const block = rows.slice(offset, offset + 32);
      const blockBytes = utf8Bytes(JSON.stringify(block)) - 1;
      if (size + blockBytes <= SENSOR_BUDGET) {
        const stream = part.sensors.streams[i];
        for (const sample of block) {
          stream.samples.push(sample);
        }
        stream.chunk_sample_count += block.length;
        part.samples += block.length;
        size += blockBytes;
        continue;
      }
      for (const sample of block) {
        const bytes = utf8Bytes(JSON.stringify(sample)) + 1;
        if (size + bytes > SENSOR_BUDGET && part.samples > 0) {
          parts.push(part);
          part = emptyChunk(window);
          size = baseline;
        }
        const stream = part.sensors.streams[i];
        stream.samples.push(sample);
        stream.chunk_sample_count++;
        part.samples++;
        size += bytes;
      }
    }
  }
  parts.push(part);
  parts.forEach((chunk: Chunk, index: number) => {
    chunk.count = parts.length;
    chunk.index = index;
  });
  return parts;
}

export function samplingPeriods(minimum: number | null, selected: number): number[] {
  const choices = selected > 0 ? [selected] : [minimum ?? 0, 5000000, 10000000, 20000000, 40000000];
  const periods: number[] = [];
  for (const choice of choices) {
    const period = Math.max(choice, minimum ?? 0);
    if (period > 0 && periods.indexOf(period) < 0) {
      periods.push(period);
    }
  }
  return periods;
}

export interface Ack {
  accepted: boolean;
  run_id: string;
  seq: number;
  server_time_ms: number;
  ack_code: string;
}

interface ServiceReply {
  service_response?: Ack;
}

export function checkedAck(body: string, runId: string, seq: number): Ack | null {
  try {
    const response = JSON.parse(body) as ServiceReply;
    const ack = response?.service_response;
    if (ack && typeof ack.accepted === 'boolean' && ack.run_id === runId && ack.seq === seq &&
      Number.isSafeInteger(ack.server_time_ms) && ack.server_time_ms > 0 &&
      ack.ack_code === `${runId}-${seq}-${ack.server_time_ms}`) {
      return ack;
    }
  } catch (_) {
    return null;
  }
  return null;
}
