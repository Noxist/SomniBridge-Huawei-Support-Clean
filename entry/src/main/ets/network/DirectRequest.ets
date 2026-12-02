import { connection, http } from '@kit.NetworkKit';
import { BusinessError, systemDateTime } from '@kit.BasicServicesKit';
import { CONNECT_TIMEOUT_MS, READ_TIMEOUT_MS } from '../common/Constants';
import { HOME_ASSISTANT_ENDPOINT, HOME_ASSISTANT_TOKEN } from '../common/LocalConfig';
import { MAX_PACKET_BYTES, utf8Bytes } from '../common/DiagnosticPacket';
import { describeNet, findStandaloneNet, LinkKind } from './NetworkMonitor';

export class RequestResult {
  code: number = 0;
  totalMs: number = 0;
  body: string = '';
  error: string = '';
}

export async function bindStandalone(): Promise<LinkKind> {
  const handle = findStandaloneNet(true);
  if (!handle || describeNet(handle).kind !== 'wifi') {
    return 'none';
  }
  try {
    await connection.setAppNet(handle);
    const bound = describeNet(handle);
    return bound.kind === 'wifi' && bound.hasInternet ? 'wifi' : 'none';
  } catch (_) {
    return 'none';
  }
}

export async function postBoundPacket(body: string, bodyBytes: number = utf8Bytes(body)): Promise<RequestResult> {
  const result = new RequestResult();
  if (bodyBytes > MAX_PACKET_BYTES) {
    result.error = 'Packet exceeds byte limit';
    return result;
  }
  const request = http.createHttp();
  const started = systemDateTime.getUptime(systemDateTime.TimeType.STARTUP);
  try {
    const response = await request.request(HOME_ASSISTANT_ENDPOINT, {
      method: http.RequestMethod.POST,
      header: {
        'Authorization': 'Bearer ' + HOME_ASSISTANT_TOKEN,
        'Content-Type': 'application/json',
        'Accept': 'application/json'
      },
      extraData: body,
      expectDataType: http.HttpDataType.STRING,
      usingCache: false,
      maxRedirects: 0,
      maxLimit: 64 * 1024,
      connectTimeout: CONNECT_TIMEOUT_MS,
      readTimeout: READ_TIMEOUT_MS
    });
    result.code = response.responseCode;
    result.body = response.result as string;
    if (result.code < 200 || result.code >= 300) {
      result.error = 'HTTP ' + result.code;
    }
  } catch (e) {
    result.error = 'Network error ' + (e as BusinessError).code;
  } finally {
    result.totalMs = systemDateTime.getUptime(systemDateTime.TimeType.STARTUP) - started;
    request.destroy();
  }
  return result;
}
