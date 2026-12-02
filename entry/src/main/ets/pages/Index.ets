import { display } from '@kit.ArkUI';
import { image } from '@kit.ImageKit';
import { qrRaster } from '../diagnostics/SummaryQr';
import { ADAPTIVE_PROFILE, ESSENTIAL_PROFILE, MINIMAL_PROFILE, RESEARCH_PROFILE, SLEEP_PROFILE,
  profileInterval } from '../common/SamplingProfile';
import { common } from '@kit.AbilityKit';
import { ContinuousSync } from '../background/ContinuousSync';
import { SystemDiagnostics } from '../diagnostics/SystemDiagnostics';

const SENSOR_KEYS: string[] = ['accelerometer', 'gyroscope', 'linear_acceleration', 'magnetometer', 'heart_rate',
  'wear_detection', 'pedometer', 'pedometer_detection', 'ambient_light', 'barometer'];

@Entry
@Component
struct Index {
  @State profile: string = RESEARCH_PROFILE;
  @State floorHz: number = 5;
  @State ceilingHz: number = 25;
  @State status: string = 'Stopped';
  @State details: string = '';
  @State message: string = '';
  @State page: string = 'recording';
  @State qrImage: image.PixelMap | undefined = undefined;
  @State qrSize: number = 0;
  private qrOpening: boolean = false;
  @State taskVariant: string = 'single';
  @State uploadSeconds: number = 30;
  @State hours: number = 14;
  @State disabled: string[] = [];
  private timer: number = -1;
  private session: ContinuousSync = ContinuousSync.get();

  onPageShow(): void {
    this.refresh();
    if (this.timer < 0) this.timer = setInterval(() => this.refresh(), 5000);
  }

  onPageHide(): void {
    if (this.timer >= 0) clearInterval(this.timer);
    this.timer = -1;
  }

  aboutToDisappear(): void {
    this.onPageHide();
    this.clearQr();
  }

  private context(): common.UIAbilityContext {
    return this.getUIContext().getHostContext() as common.UIAbilityContext;
  }

  private refresh(): void {
    if (this.page === 'qr') return;
    this.status = this.session.state;
    this.message = this.session.error;
    if (this.page === 'recording') {
      const battery = this.session.battery;
      this.details = this.session.recordingSummary + '\nRemaining: ' +
        Math.ceil(this.session.remainingMs / 60000) + ' min\nBattery: ' + (battery ?? '—') +
        (this.session.wifi ? '% · Wi-Fi' : '% · Wi-Fi unavailable');
    } else if (this.page === 'diagnostics') {
      this.details = SystemDiagnostics.get().summary + '\n\n' + this.session.performanceSummary +
        '\n\n' + this.session.liveViewSummary + '\n\n' + this.session.storageSummary +
        '\n\n' + this.session.sensorSummary;
    }
  }

  private show(page: string): void {
    this.page = page;
    this.refresh();
  }

  private async showQr(): Promise<void> {
    if (this.qrOpening) return;
    this.qrOpening = true;
    try {
      const screen = display.getDefaultDisplaySync();
      const raster = qrRaster(this.session.diagnosticQr(), Math.min(screen.width, screen.height));
      const qr = await image.createPixelMap(raster.pixels, {
        size: { width: raster.size, height: raster.size },
        pixelFormat: image.PixelMapFormat.RGBA_8888
      });
      if (this.page !== 'diagnostics') {
        qr.release();
        return;
      }
      this.qrImage = qr;
      this.qrSize = this.getUIContext().px2vp(raster.size);
      this.show('qr');
    } catch (_) {
      this.message = 'Could not open Summary QR';
    } finally {
      this.qrOpening = false;
    }
  }

  private clearQr(): void {
    const old = this.qrImage;
    this.qrImage = undefined;
    if (old) old.release();
  }

  onBackPress(): boolean {
    if (this.page !== 'qr') return false;
    this.closeQr();
    return true;
  }

  private closeQr(): void {
    this.show('diagnostics');
    this.clearQr();
  }

  private start(): void {
    this.session.adaptiveFloorHz = this.floorHz;
    this.session.adaptiveCeilingHz = this.ceilingHz;
    this.session.start(this.context(), this.profile, profileInterval(this.profile), false, false,
      this.taskVariant, this.uploadSeconds * 1000, this.hours * 3600000, this.disabled).then(() => this.refresh());
    this.refresh();
  }

  @Builder
  private settings() {
    Text('Settings').fontSize(20)
    Select([{ value: RESEARCH_PROFILE }, { value: ESSENTIAL_PROFILE }, { value: MINIMAL_PROFILE },
      { value: SLEEP_PROFILE }, { value: ADAPTIVE_PROFILE }, { value: 'MAX' }, { value: '200 Hz' },
      { value: '100 Hz' }, { value: '50 Hz' }, { value: '25 Hz' }, { value: '12.5 Hz' }, { value: '10 Hz' },
      { value: '5 Hz' }]).value(this.profile).onSelect((_: number, value: string) => { this.profile = value; })
    Button('Duration: ' + this.hours + ' h').onClick(() => {
      this.hours = this.hours === 14 ? 1 : this.hours === 1 ? 8 : 14;
    })
    Button('Upload: ' + this.uploadSeconds + ' s').onClick(() => {
      this.uploadSeconds = this.uploadSeconds === 30 ? 60 : this.uploadSeconds === 60 ? 120 : 30;
    })
    Button('Sensor exclusions').onClick(() => this.show('sensors'))
    if (this.profile === ADAPTIVE_PROFILE) {
      Button('Adaptive minimum: ' + this.floorHz + ' Hz').onClick(() => { this.floorHz = this.floorHz === 5 ? 10 : 5; })
      Button('Adaptive maximum: ' + this.ceilingHz + ' Hz')
        .onClick(() => { this.ceilingHz = this.ceilingHz === 25 ? 12.5 : 25; })
    }
  }

  build() {
    if (this.page === 'qr') {
      Stack({ alignContent: Alignment.Center }) {
        Image(this.qrImage)
          .width(this.qrSize)
          .height(this.qrSize)
          .autoResize(false)
          .objectFit(ImageFit.Fill)
          .interpolation(ImageInterpolation.None)
          .accessibilityText('Diagnostic QR code. Tap to close.')
      }.width('100%').height('100%').backgroundColor('#FFFFFF')
        .onClick(() => this.closeQr())
    } else {
      this.mainPage()
    }
  }

  @Builder
  private mainPage() {
    Scroll() {
      Column({ space: 8 }) {
        if (this.page === 'recording') {
          Text('SomniBridge').fontSize(20)
          Text(this.status + ' · ' + (this.status === 'Stopped' ? this.profile : this.session.profile)).fontSize(14)
          if (this.status === 'Stopped') {
            Button('Start recording').onClick(() => this.start())
            Button('Settings').onClick(() => this.show('settings'))
          } else if (this.status === 'Running') {
            Button('Stop').onClick(() => { this.session.finish(); this.refresh(); })
          }
          Text(this.details).fontSize(12).textAlign(TextAlign.Center)
          Button('Diagnostics').onClick(() => this.show('diagnostics'))
        } else if (this.page === 'settings') {
          this.settings()
          Button('Back').onClick(() => this.show('recording'))
        } else if (this.page === 'sensors') {
          Text('Sensor exclusions')
          Text('Available sensors depend on the selected profile.').fontSize(12)
          ForEach(SENSOR_KEYS, (key: string) => {
            Button(key + (this.disabled.includes(key) ? ' ×' : ' · profile')).fontSize(12).onClick(() => {
              this.disabled = this.disabled.includes(key) ? this.disabled.filter((item: string) => item !== key) :
                this.disabled.concat([key]);
            })
          }, (key: string) => key)
          Button('Back').onClick(() => this.show('settings'))
        } else {
          Text('Diagnostics').fontSize(20)
          Button('Summary QR').onClick(() => this.showQr())
          if (this.status === 'Stopped') {
            Button('Resume previous run').onClick(() => this.session.restore(this.context()).then(() => this.refresh()))
            Button('Sync saved data').onClick(() =>
              this.session.start(this.context(), this.profile, 0, true, true).then(() => this.refresh()))
            Button(this.taskVariant === 'single' ? 'Task: Single mode' :
              this.taskVariant === 'legacy' ? 'Task: API 12' : 'Task: API 21+').onClick(() => {
              this.taskVariant = this.taskVariant === 'single' ? 'legacy' : this.taskVariant === 'legacy' ? 'request' : 'single';
            })
          }
          Button('Check Live View').onClick(() => this.session.diagnoseLiveView(this.context()).then(() => this.refresh()))
          Text(this.details).fontSize(12).textAlign(TextAlign.Center)
          Button('Back').onClick(() => this.show('recording'))
        }
        if (this.message) {
          Text(this.message).fontSize(12).textAlign(TextAlign.Center)
        }
      }.width('86%').padding({ top: 24, bottom: 28 })
    }.width('100%').height('100%')
  }
}
