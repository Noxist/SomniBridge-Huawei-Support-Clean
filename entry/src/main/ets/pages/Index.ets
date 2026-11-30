import { common } from '@kit.AbilityKit';
import { ContinuousSync } from '../background/ContinuousSync';

@Entry
@Component
struct Index {
  @State profile: string = 'MAX';
  @State status: string = 'Stopped';
  @State diagnostics: string = '';
  @State liveView: string = '';
  @State taskVariant: string = 'single';
  private timer: number = -1;
  private session: ContinuousSync = ContinuousSync.get();

  aboutToAppear(): void {
    this.profile = this.session.profile;
    this.refresh();
    this.timer = setInterval(() => this.refresh(), 2000);
  }

  aboutToDisappear(): void {
    clearInterval(this.timer);
  }

  private refresh(): void {
    this.status = this.session.state;
    this.liveView = this.session.liveViewSummary;
    const battery = this.session.battery;
    const last = this.session.lastSuccess;
    this.diagnostics = (this.session.wifi ? 'Watch Wi-Fi connected' : 'Watch Wi-Fi unavailable') +
      '\nRemaining: ' + Math.ceil(this.session.remainingMs / 60000) + ' min' +
      '\nHeart rate: ' + this.session.heartRate +
      '\nBattery: ' + (battery === null ? 'Unavailable' : battery + '%') +
      '\nRequests / valid ACKs / accepted / failures: ' + this.session.sent + ' / ' + this.session.acknowledged +
      ' / ' + this.session.accepted + ' / ' + this.session.failed + '\nLast ACK: ' + (last ? new Date(last).toLocaleTimeString() : 'None') +
      '\nBuffered: ' + Math.ceil(this.session.buffered / 1024) + ' KiB' +
      '\nDropped samples: ' + this.session.dropped +
      '\n' + this.session.sensorSummary + '\n' + this.session.storageSummary + '\n' + this.session.error;
  }

  private start(): void {
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    const interval = this.profile === 'MAX' ? 0 : 1e9 / Number.parseInt(this.profile, 10);
    this.session.start(ctx, this.profile, interval, false, false, this.taskVariant);
    this.refresh();
  }

  build() {
    Scroll() {
      Column({ space: 8 }) {
        Text('SomniBridge').fontSize(20)
        Text(this.status).fontSize(16)
        Select([{ value: 'MAX' }, { value: '200 Hz' }, { value: '100 Hz' },
          { value: '50 Hz' }, { value: '25 Hz' }])
          .value(this.profile)
          .enabled(this.status === 'Stopped')
          .onSelect((_: number, value: string) => { this.profile = value; })
        Row({ space: 6 }) {
          Button('Start').enabled(this.status === 'Stopped').onClick(() => this.start())
          Button('Stop').enabled(this.status === 'Running').onClick(() => {
            this.session.finish();
            this.refresh();
          })
        }
        Button('Sync saved data').enabled(this.status === 'Stopped').onClick(() => {
          const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
          this.session.start(ctx, this.profile, 0, true, true);
        })
        Button('Check Live View').enabled(this.status === 'Stopped' || this.status === 'Running').onClick(() => {
          const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
          this.session.diagnoseLiveView(ctx).then(() => this.refresh());
        })
        Button(this.taskVariant === 'single' ? 'Task API: Single mode' :
          this.taskVariant === 'legacy' ? 'Task API: 12 (diagnostic)' : 'Task API: 21+ (diagnostic)')
          .enabled(this.status === 'Stopped')
          .onClick(() => { this.taskVariant = this.taskVariant === 'single' ? 'legacy' :
            this.taskVariant === 'legacy' ? 'request' : 'single'; })
        Text(this.liveView).fontSize(12)
        Text(this.diagnostics).fontSize(12).textAlign(TextAlign.Center)
      }.width('100%').padding({ top: 20, bottom: 30 })
    }.width('100%').height('100%')
  }
}
