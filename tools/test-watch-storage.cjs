// Runs the actual spool/queue classes against host file and platform doubles.
// Set SOMNIBRIDGE_TYPESCRIPT to a local TypeScript module path if needed.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const test = require('node:test');
const ts = require(process.env.SOMNIBRIDGE_TYPESCRIPT || 'typescript');

const ets = path.resolve(__dirname, '../entry/src/main/ets');
const duration = 14 * 60 * 60 * 1000;

function platform(t) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'somnibridge-watch-'));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const env = {
    dir, clock: 1795840000000, boot: 60000, wifi: true, accept: true, synced: 0,
    free: 3 * 1024 ** 3, sent: [], progress: [], failRename: false, shortWrite: false,
    starts: 0, cancel: null, unsupported: false, modeSupported: true,
    notifications: true, allowPrompt: true, prompts: 0, kit: true, template: true,
    notificationId: 17, registeredNotificationId: 17, registeredId: 3, registration: true,
    requests: [], stops: [], statusRequests: [], statusRemovals: [], denyCheck: false, publishError: false,
    context: { filesDir: dir }
  };
  const fileIo = {
    accessSync: fs.existsSync,
    mkdirSync: fs.mkdirSync,
    listFileSync: fs.readdirSync,
    statSync: fs.statSync,
    unlinkSync: fs.unlinkSync,
    OpenMode: { CREATE: 1, WRITE_ONLY: 2, TRUNC: 4 },
    openSync: (name) => ({ fd: fs.openSync(name, 'w') }),
    closeSync: (file) => fs.closeSync(file.fd),
    writeSync: (fd, text) => fs.writeSync(fd, env.shortWrite ? text.slice(0, 12) : text),
    fsyncSync: (fd) => { fs.fsyncSync(fd); env.synced++; },
    renameSync: (from, to) => {
      if (env.failRename && to.endsWith('.ready')) throw Error('interrupted before rename');
      fs.renameSync(from, to);
    },
    readTextSync: (file, { length }) => fs.readFileSync(file).subarray(0, length).toString('utf8')
  };
  const doubles = {
    '@kit.AbilityKit': {
      wantAgent: {
        getWantAgent: async () => ({}),
        OperationType: { START_ABILITY: 1 },
        WantAgentFlags: { UPDATE_PRESENT_FLAG: 1 }
      }
    },
    '@kit.BackgroundTasksKit': {
      backgroundTaskManager: {
        ContinuousTaskRequest: class { isModeSupported() { return env.modeSupported; } },
        BackgroundMode: { DATA_TRANSFER: 1 },
        BackgroundTaskMode: { MODE_DATA_TRANSFER: 1 },
        BackgroundTaskSubmode: { SUBMODE_LIVE_VIEW_NOTIFICATION: 3 },
        startBackgroundRunning: async (_, request) => {
          env.starts++;
          env.requests.push(request);
          if (env.unsupported) throw { code: 9800008, message: 'Device unsupported' };
          env.active = true;
          if (typeof request === 'number') return;
          return { notificationId: env.notificationId, continuousTaskId: 3, slotType: 1, contentType: 1 };
        },
        getAllContinuousTasks: async () => env.active && env.registration ? [{
          abilityName: 'EntryAbility', continuousTaskId: env.registeredId,
          notificationId: env.registeredNotificationId, backgroundModes: ['dataTransfer']
        }] : [],
        on: (_, listener) => { env.cancel = listener; },
        off: () => { env.cancel = null; },
        stopBackgroundRunning: async (_, taskId) => { env.active = false; env.stops.push(taskId); }
      }
    },
    '@kit.BasicServicesKit': {
      batteryInfo: { batterySOC: 85 }, deviceInfo: { productModel: 'test', osFullName: 'test' },
      systemDateTime: { getUptime: () => env.boot, TimeType: { STARTUP: 0 } }
    },
    '@kit.PerformanceAnalysisKit': { hilog: { info: () => {} } },
    '@kit.NotificationKit': {
      notificationManager: {
        isNotificationEnabled: async () => {
          if (env.denyCheck) throw { code: 201, message: 'Permission denied' };
          return env.notifications;
        },
        requestEnableNotification: async () => { env.prompts++; env.notifications = env.allowPrompt; },
        isSupportTemplate: async () => env.template,
        publish: async (request) => {
          if (!request.template) {
            env.statusRequests.push(request);
            return;
          }
          if (env.publishError) throw { code: 1600001, message: 'Invalid notification' };
          env.progress.push(request);
        },
        cancel: async (id, label) => { env.statusRemovals.push({ id, label }); },
        SlotType: { LIVE_VIEW: 1, SERVICE_INFORMATION: 2 },
        ContentType: { NOTIFICATION_CONTENT_SYSTEM_LIVE_VIEW: 1, NOTIFICATION_CONTENT_BASIC_TEXT: 0 }
      }
    },
    '@kit.CoreFileKit': { fileIo, statfs: { getFreeSizeSync: () => env.free } },
    '../common/LocalConfig': { HOME_ASSISTANT_TOKEN: 'test-only' },
    '../network/DirectRequest': {
      bindStandalone: async () => env.wifi ? 'wifi' : 'none',
      postBoundPacket: async (wire) => {
        const { packet } = JSON.parse(wire);
        env.sent.push(packet);
        return {
          code: 200, totalMs: 25, error: '',
          body: JSON.stringify({ service_response: {
            run_id: packet.run_id, seq: packet.seq, accepted: env.accept,
            ack_code: `${packet.run_id}-${packet.seq}-${env.clock}`, server_time_ms: env.clock
          } })
        };
      }
    },
    '../network/NetworkMonitor': {
      findStandaloneNet: () => env.wifi ? { netId: 1 } : undefined,
      describeNet: () => ({ hasInternet: true })
    },
    '../sensors/SensorCapture': {
      SensorCapture: class {
        streams = [];
        async start() {
          this.streams = [{
            info: { name: 'synthetic' }, dropped: 0,
            snapshot: (now) => ({
              name: 'synthetic', subscribed: true, sample_count: 1, chunk_sample_count: 1,
              last_sample_age_ms: 0, requested_hz: 1, origin_boot_ns: String(now * 1e6),
              samples: [[0, 9.81]]
            })
          }];
        }
        stop() {}
        discovered = [];
      }
    }
  };
  const clock = class extends Date {
    constructor(value = env.clock) { super(value); }
    static now() { return env.clock; }
  };
  env.advance = (ms) => { env.boot += ms; env.clock += ms; };
  env.loader = () => {
    const cache = new Map();
    function load(file) {
      if (cache.has(file)) return cache.get(file).exports;
      const source = fs.readFileSync(file, 'utf8');
      const result = ts.transpileModule(source, {
        compilerOptions: { target: ts.ScriptTarget.ES2022, module: ts.ModuleKind.CommonJS },
        reportDiagnostics: true, fileName: file.replace(/\.ets$/, '.ts')
      });
      assert.deepEqual(result.diagnostics, []);
      const module = { exports: {} };
      cache.set(file, module);
      new Function('require', 'module', 'exports', 'Date', 'setInterval', 'clearInterval', 'canIUse', result.outputText)(
        (name) => doubles[name] ?? load(path.resolve(path.dirname(file), name + '.ets')),
        module, module.exports, clock, () => 1, () => {}, () => env.kit
      );
      return module.exports;
    }
    return (name) => load(path.join(ets, name + '.ets'));
  };
  return env;
}

function item(Spool, number = 1) {
  return Object.assign(new Spool.PendingChunk(), {
    cycle: number, seq: number, count: 1, sensorsJson: '{"stream":"😀","samples":[1,2,3]}', samples: 3
  });
}

async function idle(sync) {
  // All platform doubles settle without wall-clock time or device access.
  for (let n = 0; n < 100 && (sync.busy || sync.state === 'Stopping'); n++) await Promise.resolve();
  assert.equal(sync.busy, false);
  assert.notEqual(sync.state, 'Stopping');
}

test('spool recovery ignores a fsynced but uncommitted temp and keeps accepted data', (t) => {
  const env = platform(t);
  const Spool = env.loader()('background/WindowSpool');
  const first = new Spool.WindowSpool(env.dir);
  const entry = item(Spool);
  const ref = first.put('synthetic-run', [entry]);
  env.failRename = true;
  assert.throws(() => first.put('synthetic-run', [item(Spool, 2)]), /interrupted/);
  assert.equal(env.synced, 2);
  const restart = new Spool.WindowSpool(env.dir);
  assert.equal(restart.interruptedWrites, 1);
  assert.equal(restart.list('synthetic-run', false).length, 1);
  assert.deepEqual(restart.load(ref), [{ ...entry }]);
  restart.accept(ref);
  const next = new Spool.WindowSpool(env.dir);
  assert.equal(next.list('synthetic-run', false).length, 0);
  assert.equal(next.list('synthetic-run', true).length, 1);
  assert.ok(next.bytes > 0);
  env.advance(8 * 24 * 60 * 60 * 1000);
  assert.equal(new Spool.WindowSpool(env.dir).bytes, 0);
});

test('spool enforces capacity, detects short writes, and refuses corrupted content', (t) => {
  const env = platform(t);
  const Spool = env.loader()('background/WindowSpool');
  assert.throws(() => new Spool.WindowSpool(env.dir, 32).put('test', [item(Spool)]), /capacity/);
  const spool = new Spool.WindowSpool(env.dir);
  env.free = 1;
  assert.throws(() => spool.put('test', [item(Spool)]), /reserve/);
  env.free = 3 * 1024 ** 3;
  env.shortWrite = true;
  assert.throws(() => spool.put('test', [item(Spool)]), /Short spool write/);
  env.shortWrite = false;
  const ref = spool.put('test', [item(Spool)]);
  fs.appendFileSync(path.join(env.dir, 'somnibridge-v11', ref.name), 'corrupt');
  assert.throws(() => spool.load(ref), /checksum/);
});

test('process interruption preserves identity and monotonic deadline on same boot', async (t) => {
  const env = platform(t);
  env.wifi = false;
  const original = env.loader()('background/ContinuousSync').ContinuousSync.get();
  await original.start(env.context, 'MAX', 0);
  env.advance(30000);
  original.tick();
  await idle(original);
  assert.equal(original.windows.length, 1);
  const originalItem = original.queue[0];
  const runId = original.runId;
  env.advance(10000);
  env.wifi = true;
  env.active = false; // Process death releases the simulated OS task.
  const restart = env.loader()('background/ContinuousSync').ContinuousSync.get();
  await restart.restore(env.context);
  await idle(restart);
  assert.equal(restart.state, 'Running');
  assert.equal(restart.remainingMs, duration - 40000);
  assert.equal(env.sent[0].run_id, runId);
  assert.equal(env.sent[0].seq, originalItem.seq);
  assert.deepEqual(env.sent[0].sensors, JSON.parse(originalItem.sensorsJson));
  assert.equal(restart.windows.length, 0);
  assert.equal(env.requests[0], 1);
  assert.equal(env.progress.length, 0);
  assert.equal(env.statusRequests[0].id, env.statusRequests[1].id);
  assert.equal(env.statusRequests[1].isAlertOnce, true);
  env.advance(duration - 40000);
  restart.tick();
  await idle(restart);
  assert.equal(restart.session.reason, 'duration_elapsed');
  assert.equal(env.statusRemovals.at(-1).id, env.statusRequests[0].id);
  assert.equal(env.stops.at(-1), undefined);
});

test('negative ACK keeps local data and blocks automatic resend', async (t) => {
  const env = platform(t);
  env.accept = false;
  const first = env.loader()('background/ContinuousSync').ContinuousSync.get();
  await first.start(env.context, 'MAX', 0);
  env.advance(30000);
  first.tick();
  await idle(first);
  assert.equal(first.session.reason, 'server_stop');
  assert.equal(first.accepted, 0);
  assert.equal(first.acknowledged, 1);
  assert.ok(first.windows.length >= 1);
  const second = env.loader()('background/ContinuousSync').ContinuousSync.get();
  await second.restore(env.context);
  assert.equal(env.sent.length, 1);
  assert.equal(env.starts, 1);
});

test('reboot replays pending data without starting collection and OS cancellation requires manual sync', async (t) => {
  const env = platform(t);
  env.wifi = false;
  const first = env.loader()('background/ContinuousSync').ContinuousSync.get();
  await first.start(env.context, 'MAX', 0);
  env.advance(30000);
  first.tick();
  await idle(first);
  env.active = false;
  env.boot = 2000;
  env.clock += 60000;
  env.wifi = true;
  const second = env.loader()('background/ContinuousSync').ContinuousSync.get();
  await second.restore(env.context);
  await idle(second);
  assert.equal(second.session.reason, 'reboot_or_clock_change');
  assert.equal(second.capture.streams.length, 0);
  await second.start(env.context, 'MAX', 0);
  env.active = false;
  env.cancel({ reason: 12, id: 3 });
  await idle(second);
  assert.equal(second.session.reason, 'background_cancelled');
  const third = env.loader()('background/ContinuousSync').ContinuousSync.get();
  await third.restore(env.context);
  assert.equal(env.starts, 3);
});

test('unavailable DATA_TRANSFER stops foreground fallback on background', async (t) => {
  const env = platform(t);
  env.unsupported = true;
  const sync = env.loader()('background/ContinuousSync').ContinuousSync.get();
  await sync.start(env.context, 'MAX', 0);
  assert.equal(sync.state, 'Running');
  assert.equal(sync.background, 'foreground_only');
  sync.lifecycle('background');
  await idle(sync);
  assert.equal(sync.session.reason, 'foreground_only_interrupted');
});

test('chunking preserves 8,000 samples under the 96 KiB request budget', (t) => {
  const env = platform(t);
  const { CollectionWindow, SensorWindow, splitWindow, utf8Bytes, MAX_PACKET_BYTES } =
    env.loader()('common/DiagnosticPacket');
  const window = new CollectionWindow();
  const stream = new SensorWindow();
  stream.samples = Array.from({ length: 8000 }, (_, i) =>
    [i * 10000000, 1.23456789 / (i + 1), -12.3456789, 10.23456789]);
  stream.sample_count = stream.samples.length;
  window.streams.push(stream);
  const chunks = splitWindow(window);
  assert.ok(chunks.length > 1);
  assert.deepEqual(chunks.flatMap((chunk) => chunk.sensors.streams[0].samples), stream.samples);
  for (const chunk of chunks) {
    assert.equal(chunk.samples, chunk.sensors.streams[0].chunk_sample_count);
    assert.ok(utf8Bytes(JSON.stringify(chunk.sensors)) + 16 * 1024 <= MAX_PACKET_BYTES);
  }
});

test('foreground diagnostics request authorization and recheck, while start never prompts', async (t) => {
  const env = platform(t);
  env.notifications = false;
  env.allowPrompt = false;
  const sync = env.loader()('background/ContinuousSync').ContinuousSync.get();
  await sync.diagnoseLiveView(env.context);
  assert.equal(sync.live.permission, 'denied');
  assert.equal(env.prompts, 1);
  await sync.start(env.context, 'MAX', 0);
  assert.equal(sync.background, 'foreground_only');
  assert.equal(env.starts, 0);
  assert.equal(env.prompts, 1);
  sync.finish();
  sync.tick();
  await idle(sync);
  env.allowPrompt = true;
  await sync.diagnoseLiveView(env.context);
  assert.equal(sync.live.permission, 'granted');
  assert.equal(env.prompts, 2);
  await sync.start(env.context, 'MAX', 0, false, false, 'request');
  assert.equal(sync.live.initialPublication, 'published');
  assert.deepEqual(env.requests[0].backgroundTaskModes, [1]);
  assert.deepEqual(env.requests[0].backgroundTaskSubmodes, [3]);
  assert.equal(env.requests[0].combinedTaskNotification, false);
});

test('unsupported capability and authorization errors stay visible without requesting a task', async (t) => {
  const env = platform(t);
  const sync = env.loader()('background/ContinuousSync').ContinuousSync.get();
  env.kit = false;
  await sync.diagnoseLiveView(env.context);
  assert.equal(sync.live.permission, 'unsupported');
  assert.equal(sync.live.backgroundKit, 'unsupported');
  env.kit = true;
  env.denyCheck = true;
  env.template = false;
  await sync.diagnoseLiveView(env.context);
  assert.equal(sync.live.permission, 'error');
  assert.match(sync.live.capabilityError, /201 - Permission denied/);
  assert.equal(sync.live.template, 'unsupported');
  assert.equal(env.prompts, 0);
  assert.equal(env.starts, 0);
});

test('negative ID is blocked unless the same registered task supplies a valid ID', async (t) => {
  const env = platform(t);
  env.notificationId = -1;
  env.registeredId = 9;
  const first = env.loader()('background/ContinuousSync').ContinuousSync.get();
  await first.start(env.context, 'MAX', 0, false, false, 'request');
  assert.equal(first.live.initialPublication, 'blocked');
  assert.match(first.live.publicationError, /missing/);
  assert.equal(env.progress.length, 0);

  env.registeredId = 3;
  env.active = false;
  const second = env.loader()('background/ContinuousSync').ContinuousSync.get();
  await second.restore(env.context);
  assert.equal(second.live.returnedNotificationId, -1);
  assert.equal(second.live.notificationId, 17);
  assert.equal(second.live.registration, 'registered');
  assert.equal(env.progress[0].id, 17);
  assert.match(second.live.previousInterruptedTask, /"initialPublication":"blocked"/);
});

test('publication errors survive journal rotation; real accepted transfers move progress', async (t) => {
  const env = platform(t);
  env.publishError = true;
  const sync = env.loader()('background/ContinuousSync').ContinuousSync.get();
  await sync.start(env.context, 'MAX', 0, false, false, 'request');
  assert.equal(sync.live.initialPublication, 'failed');
  assert.match(sync.live.publicationError, /1600001 - Invalid notification/);
  for (let i = 0; i < 70; i++) sync.note('journal rotation');
  assert.match(sync.spool.loadLiveView().publicationError, /1600001/);
  env.publishError = false;
  env.advance(30000);
  sync.tick();
  await idle(sync);
  assert.equal(env.sent[0].live_view_diagnostics.initialPublication, 'failed');
  assert.equal(sync.live.successfulPublications, 1);
  assert.ok(env.progress[0].template.data.progressValue > 0);
  assert.equal(env.progress[0].id, sync.live.notificationId);
  env.advance(30000);
  sync.tick();
  await idle(sync);
  assert.ok(env.progress[1].template.data.progressValue > env.progress[0].template.data.progressValue);
  assert.equal(env.progress[1].id, env.progress[0].id);
});

test('explicit legacy diagnostic does not start alongside an active task', async (t) => {
  const env = platform(t);
  env.modeSupported = false;
  const sync = env.loader()('background/ContinuousSync').ContinuousSync.get();
  env.active = true;
  await sync.start(env.context, 'MAX', 0, false, false, 'legacy');
  assert.equal(env.starts, 0);
  assert.match(sync.live.taskError, /Previous DATA_TRANSFER task/);
  sync.finish();
  sync.tick();
  await idle(sync);
  env.active = false;
  await sync.start(env.context, 'MAX', 0, false, false, 'legacy');
  assert.deepEqual(env.requests[0], ['dataTransfer']);
  sync.finish('ability_destroyed');
  await idle(sync);
  assert.deepEqual(env.stops, [undefined]);
});
