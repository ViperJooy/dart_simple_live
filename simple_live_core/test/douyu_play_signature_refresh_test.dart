import 'package:dio/dio.dart';
import 'package:simple_live_core/simple_live_core.dart';
import 'package:simple_live_core/src/common/http_client.dart';
import 'package:test/test.dart';

void main() {
  test('同一 detail 跨秒连续三次 getPlayUrls 应重新请求 getEncryption 并刷新 tt/auth',
      () async {
    const roomId = '321';
    const cdns = ['fixture-cdn-a', 'fixture-cdn-b'];
    const rate = 4;
    final client = HttpClient.instance;
    final originalDio = client.dio;
    final originalEnableLog = CoreLog.enableLog;
    final originalRequestLogType = CoreLog.requestLogType;
    final dio = Dio();
    final playRequests = <Map<String, String>>[];
    final unexpectedRequests = <String>[];
    var encCalls = 0;

    addTearDown(() {
      client.dio = originalDio;
      CoreLog.enableLog = originalEnableLog;
      CoreLog.requestLogType = originalRequestLogType;
      dio.close(force: true);
    });
    CoreLog.enableLog = false;
    CoreLog.requestLogType = RequestLogType.none;
    client.dio = dio;

    dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (options, handler) {
          if (options.uri.host == 'www.douyu.com') {
            if (options.method == 'GET' &&
                options.uri.path == '/betard/$roomId') {
              handler.resolve(
                Response<Object>(
                  requestOptions: options,
                  statusCode: 200,
                  data: {
                    'room': {
                      'room_id': int.parse(roomId),
                      'room_name': 'Fixture room',
                      'room_pic': 'https://fixture.invalid/cover.jpg',
                      'owner_name': 'Fixture anchor',
                      'owner_avatar': 'https://fixture.invalid/avatar.jpg',
                      'show_details': 'Offline fixture',
                      'room_biz_all': {'hot': '1'},
                      'show_status': 1,
                      'videoLoop': 0,
                      'show_time': '1700000000',
                    },
                  },
                ),
              );
              return;
            }
            if (options.method == 'GET' &&
                options.uri.path ==
                    '/wgapi/livenc/liveweb/websec/getEncryption') {
              encCalls++;
              // 每次递增 1 秒验证服务器 Date 响应头被正确用于 tt/auth 计算。
              final serverTime = 1700000000 + encCalls;
              final httpDate = _formatHttpDate(serverTime);
              handler.resolve(
                Response<Object>(
                  requestOptions: options,
                  statusCode: 200,
                  headers: Headers.fromMap({
                    'date': [httpDate],
                  }),
                  data: {
                    'error': 0,
                    'data': {
                      'key': 'key',
                      'rand_str': 'seed',
                      'enc_time': 1,
                      'is_special': 0,
                      'enc_data': 'a+b==',
                    },
                  },
                ),
              );
              return;
            }
            if (options.method == 'POST' &&
                options.uri.path == '/lapi/live/getH5PlayV1/$roomId') {
              final rawData = options.data;
              final Map<String, String> form;
              if (rawData is Map) {
                form = rawData.map(
                  (k, v) => MapEntry(k.toString(), v.toString()),
                );
              } else {
                form = Uri.splitQueryString(rawData as String);
              }
              playRequests.add(form);
              final requestedCdn =
                  form['cdn']!.isEmpty ? cdns.first : form['cdn']!;
              handler.resolve(
                Response<Object>(
                  requestOptions: options,
                  statusCode: 200,
                  data: {
                    'error': 0,
                    'data': {
                      'rate': rate,
                      'rtmp_cdn': requestedCdn,
                      'cdnsWithName': [
                        for (final cdn in cdns) {'cdn': cdn, 'name': cdn},
                      ],
                      'multirates': [
                        {'name': '原画', 'rate': 0},
                        {'name': '蓝光', 'rate': rate},
                      ],
                      'rtmp_url': 'https://fixture.douyucdn2.cn/live',
                      'rtmp_live': '$requestedCdn.flv?a=1&amp;b=2',
                      'p2pMeta': {
                        'dyxp2p_bak_edge': 'bak-$requestedCdn.douyucdn2.cn',
                      },
                    },
                  },
                ),
              );
              return;
            }
          }
          unexpectedRequests.add('${options.method} ${options.uri.path}');
          handler.reject(
            DioException(
              requestOptions: options,
              error: 'Unexpected offline fixture request',
            ),
          );
        },
      ),
    );

    final site = DouyuSite();
    final detail = await site.getRoomDetail(roomId: roomId);
    final initialDid = detail.data as String;
    expect(initialDid, isNotEmpty);

    // 清晰度请求 rate=0 但实际获配 rate=4，应只暴露蓝光（rate=4）。
    final quality = (await site.getPlayQualites(detail: detail)).single;
    final selection = quality.data as DouyuPlayData;
    expect(selection.rate, rate);
    expect(selection.cdns, cdns);

    final seenTt = <String>{};
    final seenAuth = <String>{};
    for (var call = 0; call < 3; call++) {
      final offset = playRequests.length;
      final result = await site.getPlayUrls(detail: detail, quality: quality);
      final callForms = playRequests.sublist(offset);
      expect(callForms, hasLength(2));
      expect(callForms.map((f) => f['cdn']).toList(), cdns);
      for (final form in callForms) {
        expect(form['did'], initialDid);
        expect(form['ver'], 'Douyu_new');
        expect(form['rate'], '$rate');
        expect(form['enc_data'], 'a+b==');
        expect(seenTt.add(form['tt']!), isTrue);
        expect(seenAuth.add(form['auth']!), isTrue);
      }
      // 并行按 cdns 顺序返回：主线 + p2pMeta 备份 + 备用 CDN + 备用 CDN 的 p2pMeta 备份
      expect(result.urls, [
        'https://fixture.douyucdn2.cn/live/fixture-cdn-a.flv?a=1&b=2',
        'https://bak-fixture-cdn-a.douyucdn2.cn/live/fixture-cdn-a.flv?a=1&b=2',
        'https://fixture.douyucdn2.cn/live/fixture-cdn-b.flv?a=1&b=2',
        'https://bak-fixture-cdn-b.douyucdn2.cn/live/fixture-cdn-b.flv?a=1&b=2',
      ]);
      expect(result.headers, isNull);
    }

    expect(unexpectedRequests, isEmpty);
    expect(encCalls, 7); // 1 次清晰度 + 3 轮 × (主线 + 备线)
  });
}

String _formatHttpDate(int unixSeconds) {
  final dt = DateTime.fromMillisecondsSinceEpoch(
    unixSeconds * 1000,
    isUtc: true,
  );
  const days = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
  const months = [
    'Jan',
    'Feb',
    'Mar',
    'Apr',
    'May',
    'Jun',
    'Jul',
    'Aug',
    'Sep',
    'Oct',
    'Nov',
    'Dec',
  ];
  final wd = days[dt.weekday - 1];
  final m = months[dt.month - 1];
  String two(int n) => n.toString().padLeft(2, '0');
  return '$wd, ${two(dt.day)} $m ${dt.year} ${two(dt.hour)}:${two(dt.minute)}:${two(dt.second)} GMT';
}
