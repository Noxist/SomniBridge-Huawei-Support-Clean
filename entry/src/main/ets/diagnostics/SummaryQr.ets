// QR Model 2, version 3, error correction M, alphanumeric mode, mask 0.
// Version 3-M has 44 data codewords and 26 parity codewords in a single block.
const ALPHABET = '0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ $%*+-./:';
const SIDE = 29;
const BORDER = 4;
const TOTAL = SIDE + BORDER * 2;
const PARITY = 26;
const DATA = 44;

export const SUMMARY_VERSION = '1.3.1';

export function summaryPayload(run: string, cycle: number, sequence: number, reason: string): string {
  const id = /^[a-z0-9-]{1,20}$/i.test(run) ? run.toUpperCase() : '.';
  const exit = ['unknown', 'cpu_highload', 'cpu_ext_highload', 'memory_pressure',
    'temperature_control', 'other_system_termination', 'regular_recording_end'].indexOf(reason);
  return 'SB2 ' + SUMMARY_VERSION + ' ' + id + ' ' + base36(cycle) + ' ' + base36(sequence) + ' ' +
    Math.max(0, exit);
}

function base36(value: number): string {
  return Number.isSafeInteger(value) && value >= 0 ? value.toString(36).toUpperCase() : '.';
}

function appendBits(bits: number[], value: number, width: number): void {
  for (let index = width - 1; index >= 0; index--) {
    bits.push((value >>> index) & 1);
  }
}

function multiply(left: number, right: number): number {
  let result = 0;
  for (let bit = 7; bit >= 0; bit--) {
    result = (result << 1) ^ ((result >>> 7) * 0x11d);
    result ^= ((right >>> bit) & 1) * left;
  }
  return result;
}

function parity(data: number[]): number[] {
  const generator: number[] = new Array<number>(PARITY).fill(0);
  generator[PARITY - 1] = 1;
  let root = 1;
  for (let index = 0; index < PARITY; index++) {
    for (let term = 0; term < PARITY; term++) {
      generator[term] = multiply(generator[term], root) ^ (generator[term + 1] ?? 0);
    }
    root = multiply(root, 2);
  }
  const result: number[] = new Array<number>(PARITY).fill(0);
  for (const byte of data) {
    const factor = byte ^ result[0];
    for (let term = 0; term < PARITY; term++) {
      result[term] = (result[term + 1] ?? 0) ^ multiply(generator[term], factor);
    }
  }
  return result;
}

function codewords(payload: string): number[] {
  if (!payload || payload.length > 61) {
    throw new Error('QR summary length out of range');
  }
  const bits: number[] = [];
  appendBits(bits, 2, 4);
  appendBits(bits, payload.length, 9);
  for (let i = 0; i < payload.length; i += 2) {
    const first = ALPHABET.indexOf(payload.charAt(i));
    const second = i + 1 < payload.length ? ALPHABET.indexOf(payload.charAt(i + 1)) : 0;
    if (first < 0 || second < 0) throw new Error('Unsupported QR summary character');
    appendBits(bits, i + 1 < payload.length ? first * 45 + second : first, i + 1 < payload.length ? 11 : 6);
  }
  appendBits(bits, 0, Math.min(4, DATA * 8 - bits.length));
  appendBits(bits, 0, (8 - bits.length % 8) % 8);
  const bytes: number[] = [];
  for (let i = 0; i < bits.length; i += 8) {
    let value = 0;
    for (let bit = 0; bit < 8; bit++) value = (value << 1) | bits[i + bit];
    bytes.push(value);
  }
  for (let pad = 0; bytes.length < DATA; pad++) bytes.push(pad % 2 === 0 ? 0xec : 0x11);
  return bytes.concat(parity(bytes));
}

function mark(matrix: number[], x: number, y: number, dark: boolean): void {
  if (x >= 0 && x < SIDE && y >= 0 && y < SIDE) matrix[y * SIDE + x] = dark ? 1 : 0;
}

function finder(matrix: number[], x: number, y: number): void {
  for (let dy = -4; dy <= 4; dy++) {
    for (let dx = -4; dx <= 4; dx++) {
      const edge = Math.max(Math.abs(dx), Math.abs(dy));
      mark(matrix, x + dx, y + dy, edge !== 2 && edge !== 4);
    }
  }
}

export function qrModules(payload: string): number[] {
  const data = codewords(payload);
  const matrix: number[] = new Array<number>(SIDE * SIDE).fill(-1);
  for (let i = 0; i < SIDE; i++) {
    mark(matrix, 6, i, i % 2 === 0);
    mark(matrix, i, 6, i % 2 === 0);
  }
  finder(matrix, 3, 3);
  finder(matrix, SIDE - 4, 3);
  finder(matrix, 3, SIDE - 4);
  for (let dy = -2; dy <= 2; dy++) {
    for (let dx = -2; dx <= 2; dx++) {
      mark(matrix, 22 + dx, 22 + dy, Math.max(Math.abs(dx), Math.abs(dy)) !== 1);
    }
  }
  // Masked BCH format word for level M, mask 0, least significant bit first.
  const format = 0x5412;
  for (let i = 0; i < 15; i++) {
    const dark = ((format >>> i) & 1) === 1;
    if (i < 6) mark(matrix, 8, i, dark);
    else if (i < 8) mark(matrix, 8, i + 1, dark);
    else if (i === 8) mark(matrix, 7, 8, dark);
    else mark(matrix, 14 - i, 8, dark);
    if (i < 8) mark(matrix, SIDE - 1 - i, 8, dark);
    else mark(matrix, 8, SIDE - 15 + i, dark);
  }
  mark(matrix, 8, SIDE - 8, true);

  let index = 0;
  let upward = true;
  for (let right = SIDE - 1; right >= 1; right -= 2) {
    if (right === 6) right--;
    for (let row = 0; row < SIDE; row++) {
      const y = upward ? SIDE - 1 - row : row;
      for (let offset = 0; offset < 2; offset++) {
        const x = right - offset;
        if (matrix[y * SIDE + x] !== -1) continue;
        const bit = index < data.length * 8 ? (data[index >>> 3] >>> (7 - (index & 7))) & 1 : 0;
        matrix[y * SIDE + x] = bit ^ ((x + y) % 2 === 0 ? 1 : 0);
        index++;
      }
    }
    upward = !upward;
  }
  return matrix;
}

export class QrRaster {
  size: number = 0;
  pixels: ArrayBuffer = new ArrayBuffer(0);
}

export function qrRaster(payload: string, viewportPx: number): QrRaster {
  // Stay inside the round face even at the corners. Round down to whole modules.
  const scale = Math.floor(viewportPx * 0.69 / TOTAL);
  if (scale < 1) throw new Error('Display too small for QR summary');
  const matrix = qrModules(payload);
  const result = new QrRaster();
  result.size = TOTAL * scale;
  result.pixels = new ArrayBuffer(result.size * result.size * 4);
  const rgba = new Uint8Array(result.pixels);
  rgba.fill(255);
  for (let y = 0; y < SIDE; y++) {
    for (let x = 0; x < SIDE; x++) {
      if (matrix[y * SIDE + x] === 0) continue;
      const left = (x + BORDER) * scale;
      const top = (y + BORDER) * scale;
      for (let dy = 0; dy < scale; dy++) {
        let index = ((top + dy) * result.size + left) * 4;
        for (let dx = 0; dx < scale; dx++, index += 4) {
          rgba[index] = 0;
          rgba[index + 1] = 0;
          rgba[index + 2] = 0;
        }
      }
    }
  }
  return result;
}
