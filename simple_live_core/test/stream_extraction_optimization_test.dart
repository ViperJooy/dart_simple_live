import 'dart:convert';

import 'package:simple_live_core/simple_live_core.dart';
import 'package:simple_live_core/src/common/douyin_pace_parser.dart';
import 'package:test/test.dart';

void main() {
  group('Douyu pure-Dart encryption & extraction', () {
    test('buildEncryptionForm matches Rust reference MD5 vectors', () {
      final params = {
        'key': 'key',
        'rand_str': 'seed',
        'enc_time': 1,
        'is_special': 0,
        'enc_data': 'a+b==',
      };
      final form = DouyuSite.buildEncryptionForm(
        params: params,
        roomId: '321',
        did: 'visitor',
        timestamp: 1700000000,
        rate: 0,
        cdn: '',
      );
      expect(form['auth'], 'd0b14fcbf275afaeae30144cf7291334');
      expect(form['ver'], 'Douyu_new');
      expect(form['enc_data'], 'a+b==');

      final specialForm = DouyuSite.buildEncryptionForm(
        params: {...params, 'is_special': 1},
        roomId: '321',
        did: 'visitor',
        timestamp: 1700000000,
        rate: 3,
        cdn: 'edge',
      );
      expect(specialForm['auth'], 'ca28c4f4601e1d239c6568ac571462f6');
      expect(specialForm['cdn'], 'edge');
      expect(specialForm['rate'], '3');
    });

    test('unescapeQuerySeparators decodes only once and preserves %26', () {
      expect(
        DouyuSite.unescapeQuerySeparators('a.flv?x=1%262&amp;y=3&amp;#38;z=4'),
        'a.flv?x=1%262&y=3&#38;z=4',
      );
    });

    test('extractQualities filters ungranted high tiers and restricted tiers', () {
      final data = {
        'rate': 4,
        'multirates': [
          {'rate': 0, 'name': '原画'},
          {'rate': 8, 'name': '8M'},
          {'rate': 4, 'name': '蓝光'},
          {'rate': 4, 'name': '重复蓝光'},
          {'rate': 3, 'name': '高清'},
          {'rate': 2, 'name': '付费', 'diamondFan': 1},
        ],
      };
      final qualities = DouyuSite.extractQualities(data, ['edge']);
      expect(qualities.map((q) => q.quality).toList(), ['蓝光', '高清']);
      expect(
        qualities.map((q) => (q.data as DouyuPlayData).rate).toList(),
        [4, 3],
      );
    });

    test('extractCdns filters invalid/restricted and puts scdn last', () {
      final cdns = DouyuSite.extractCdns({
        'cdnsWithName': [
          {'cdn': 'scdn-2'},
          {'cdn': 'hw-h5'},
          {'cdn': 'bad/path'},
          {'cdn': 'private', 'need_login': true},
          {'cdn': 'hw-h5'},
          {'cdn': 'hs-h5'},
        ],
      });
      expect(cdns, ['hw-h5', 'hs-h5', 'scdn-2']);
    });

    test('sortUrlsDirectFirst places direct douyucdn before edgesrv relays', () {
      final sorted = DouyuSite.sortUrlsDirectFirst([
        'https://stream-hefei.edgesrv.com/live/a.flv',
        'https://hw1a.douyucdn2.cn/live/b.flv',
        'https://stream-beijing.edgesrv.com/live/c.flv',
        'https://hs1a.douyucdn.cn/live/d.flv',
      ]);
      expect(sorted, [
        'https://hw1a.douyucdn2.cn/live/b.flv',
        'https://hs1a.douyucdn.cn/live/d.flv',
        'https://stream-hefei.edgesrv.com/live/a.flv',
        'https://stream-beijing.edgesrv.com/live/c.flv',
      ]);
    });
  });

  group('Huya PC Web extraction & antiCode', () {
    test('expandWebAntiCode matches Rust template.rs vector', () {
      final site = HuyaSite();
      final fm = base64.encode(utf8.encode(r'fixture_$0_$1_$2_$3'));
      final antiCode =
          'wsSecret=dummy&wsTime=f4865700&ctype=web&fs=test&fm=${Uri.encodeQueryComponent(fm)}';
      final expanded = site.expandWebAntiCode(
        antiCode,
        'demo',
        0x101020304,
        nowMillis: 100,
      );
      final fields = Uri.splitQueryString(expanded);
      expect(fields['wsTime'], 'f4865700');
      expect(fields['u'], 0x102030401.toString());
      expect(fields['seqid'], (0x101020304 + 100).toString());
      expect(fields['codec'], '264');
      expect(fields['t'], '0');
      expect(fields['wsSecret'], '2e89d37d7ffdced954b12061b2f61b37');
      // 幂等：已含 seqid 的不再重复计算
      expect(
        site.expandWebAntiCode(expanded, 'demo', 3, nowMillis: 999),
        expanded,
      );
    });

    test('extractBitRatesFromWeb filters HDR before rate dedup and non-AVC', () {
      final rates = HuyaSite.extractBitRatesFromWeb({
        'vMultiStreamInfo': [
          {'iCodecType': 1, 'iBitRate': 8000, 'sDisplayName': 'HEVC'},
          {'iCodecType': 0, 'iBitRate': 4000, 'sDisplayName': '蓝光HDR'},
          {'iCodecType': 0, 'iBitRate': 4000, 'sDisplayName': '蓝光4M'},
          {'iCodecType': 0, 'iBitRate': 0, 'sDisplayName': '原画'},
        ],
      });
      expect(rates.map((r) => '${r.name}:${r.bitRate}').toList(), [
        '蓝光4M:4000',
        '原画:0',
      ]);
    });

    test('extractLinesFromWeb preserves server CDN order and filters non-flv',
        () {
      final lines = HuyaSite.extractLinesFromWeb({
        'data': [
          {
            'gameStreamInfoList': [
              {
                'sCdnType': 'AL',
                'sFlvUrl': 'https://al.huya.com/src',
                'sFlvUrlSuffix': 'flv',
                'sFlvAntiCode': 'a=1',
                'sStreamName': 's',
                'lChannelId': 1,
              },
              {
                'sCdnType': 'HW',
                'sFlvUrl': 'https://hw.huya.com/src',
                'sFlvUrlSuffix': 'm3u8',
                'sFlvAntiCode': 'a=1',
                'sStreamName': 's',
                'lChannelId': 1,
              },
              {
                'sCdnType': 'TX',
                'sFlvUrl': 'https://tx.huya.com/src',
                'sFlvUrlSuffix': 'flv',
                'sFlvAntiCode': 'a=1',
                'sStreamName': 's',
                'lChannelId': 1,
              },
              {
                'sCdnType': 'HS',
                'sFlvUrl': 'https://hs.huya.com/src',
                'sFlvUrlSuffix': 'flv',
                'sFlvAntiCode': 'a=1',
                'sStreamName': 's',
                'lChannelId': 1,
              },
            ],
          },
        ],
      });
      expect(lines.map((l) => l.cdnType).toList(), ['AL', 'TX', 'HS']);
    });

    test('getPlayUrl appends ratio only for PC Web template when bitRate > 0',
        () async {
      final site = HuyaSite();
      final fm = base64.encode(utf8.encode(r'fixture_$0_$1_$2_$3'));
      final webLine = HuyaLineModel(
        line: 'https://hs.flv.huya.com/src',
        lineType: HuyaLineType.flv,
        flvAntiCode:
            'wsSecret=dummy&wsTime=f4865700&ctype=web&fs=test&fm=${Uri.encodeQueryComponent(fm)}',
        hlsAntiCode: '',
        streamName: 'demo',
        cdnType: 'HS',
        presenterUid: 0x101020304,
      );
      final webZero = await site.getPlayUrl(webLine, 0, '1234567890123');
      expect(Uri.parse(webZero).queryParameters.containsKey('ratio'), isFalse);
      final webHd = await site.getPlayUrl(webLine, 2000, '1234567890123');
      expect(Uri.parse(webHd).queryParameters['ratio'], '2000');

      final mobileLine = HuyaLineModel(
        line: 'https://hs.flv.huya.com/src',
        lineType: HuyaLineType.flv,
        flvAntiCode:
            'fm=YWJjX2RlZg%3D%3D&wsTime=67200000&fs=0&ctype=tars_mobile&t=103',
        hlsAntiCode: '',
        streamName: 'demo',
        cdnType: 'HS',
        presenterUid: 10188,
      );
      final mobileHd = await site.getPlayUrl(mobileLine, 2000, '1234567890123');
      expect(Uri.parse(mobileHd).queryParameters.containsKey('ratio'), isFalse);
    });
  });

  group('Douyin Pace parser & stream extraction', () {
    test('resolveTextReference handles split chunks, Chinese & Emoji byte length', () {
      String frame(String s) => 'self.__pace_f.push([1,${json.encode(s)}])';
      const other = '前一条\n1a:T2,[]';
      const expected = '{"text":"中文🌅"}';
      final otherBytes = utf8.encode(other).length;
      final expectedBytes = utf8.encode(expected).length;
      final wire =
          '3:{}\n4:T${otherBytes.toRadixString(16)},$other'
          '1a:T${expectedBytes.toRadixString(16)},$expected'
          '5:[]\n';

      // 按字符逐个切块验证跨分块缓冲与 UTF-8 字节计数
      final docCharSplit = wire.runes
          .map((r) => frame(String.fromCharCode(r)))
          .join();
      expect(DouyinPaceParser.resolveTextReference(docCharSplit, r'$1a'), expected);

      // 非静态脚本表达式打断引用时应拒绝拼接
      const broken =
          r'self.__pace_f.push([1,"a:T2,{"])self.__pace_f.push([1,fn()])self.__pace_f.push([1,"}"])';
      expect(DouyinPaceParser.resolveTextReference(broken, r'$a'), isNull);
    });

    test('extractField skips empty roomStore shell and returns live object', () {
      String frame(String s) => 'self.__pace_f.push([1,${json.encode(s)}])';
      final doc = [
        frame('1:{"roomStore":{"roomInfo":{"room":{}}}}\n'),
        frame('2:{"roomStore":{"roomInfo":{"room":{"status":2,"id_str":"99"}}}}\n'),
      ].join();
      final store = DouyinPaceParser.extractField(
        doc,
        'roomStore',
        accept: (v) =>
            v is Map &&
            v['roomInfo']?['room'] is Map &&
            v['roomInfo']['room']['status'] != null,
      );
      expect(store['roomInfo']['room']['id_str'], '99');
    });

    test('extractPlayQualities reads main+backup and sorts FLV+AVC first', () {
      final streamUrl = {
        'live_core_sdk_data': {
          'pull_data': {
            'options': {
              'qualities': [
                {'sdk_key': 'hd', 'name': '超清', 'level': 2},
                {'sdk_key': 'origin', 'name': '原画', 'level': 4},
                {'sdk_key': 'ld', 'name': '标清', 'level': 1, 'disable': true},
              ],
            },
            'stream_data': json.encode({
              'data': {
                'origin': {
                  'main': {
                    'flv': 'https://a.douyincdn.com/origin-hevc.flv',
                    'hls': 'https://a.douyincdn.com/origin-hevc.m3u8',
                    'sdk_params': json.encode({'VCodec': 'h265'}),
                  },
                  'backup': {
                    'flv': 'https://b.douyincdn.com/origin-avc.flv',
                    'sdk_params': json.encode({'VCodec': 'avc'}),
                  },
                },
                'hd': {
                  'main': {
                    'flv': 'https://a.douyincdn.com/hd.flv',
                  },
                },
              },
            }),
          },
        },
      };
      final qualities = DouyinSite.extractPlayQualities(streamUrl);
      expect(qualities.map((q) => q.quality).toList(), ['原画', '超清']);
      expect(qualities.first.data, [
        'https://b.douyincdn.com/origin-avc.flv',
        'https://a.douyincdn.com/origin-hevc.flv',
        'https://a.douyincdn.com/origin-hevc.m3u8',
      ]);
    });

    test('extractPlayQualities falls back to explicit direct map', () {
      final streamUrl = {
        'flv_pull_url': {
          'HD1': 'https://a.douyincdn.com/hd.flv',
        },
        'hls_pull_url_map': {
          'ORIGIN': 'https://a.douyincdn.com/origin.m3u8',
          'HD1': 'https://a.douyincdn.com/hd.m3u8',
        },
      };
      final qualities = DouyinSite.extractPlayQualities(streamUrl);
      expect(qualities.map((q) => q.quality).toList(), ['原画', '超清']);
      expect(qualities[0].data, ['https://a.douyincdn.com/origin.m3u8']);
      expect(qualities[1].data, [
        'https://a.douyincdn.com/hd.flv',
        'https://a.douyincdn.com/hd.m3u8',
      ]);
    });
  });

  group('Bilibili stream & quality extraction', () {
    test('extractQualities keeps only current_qn and lower, skips DRM', () {
      final data = {
        'playurl_info': {
          'playurl': {
            'g_qn_desc': [
              {'qn': 10000, 'desc': '原画'},
              {'qn': 400, 'desc': '蓝光'},
              {'qn': 250, 'desc': '超清'},
              {'qn': 150, 'desc': '高清'},
            ],
            'stream': [
              {
                'protocol_name': 'http_stream',
                'format': [
                  {
                    'format_name': 'flv',
                    'codec': [
                      {
                        'codec_name': 'avc',
                        'current_qn': 250,
                        'accept_qn': [10000, 400, 250, 150],
                        'url_info': [
                          {'host': 'https://cn.bilivideo.com', 'extra': ''},
                        ],
                      },
                    ],
                  },
                ],
              },
            ],
          },
        },
      };
      final qualities = BiliBiliSite.extractQualities(data);
      expect(qualities.map((q) => q.data).toList(), [250, 150]);
    });

    test('extractPlayUrls sorts non-mcdn -> FLV -> AVC first', () {
      final data = {
        'playurl_info': {
          'playurl': {
            'stream': [
              {
                'protocol_name': 'http_hls',
                'format': [
                  {
                    'format_name': 'fmp4',
                    'codec': [
                      {
                        'codec_name': 'avc',
                        'base_url': '/h.m3u8',
                        'url_info': [
                          {'host': 'https://cdn.bilivideo.com', 'extra': ''},
                        ],
                      },
                    ],
                  },
                ],
              },
              {
                'protocol_name': 'http_stream',
                'format': [
                  {
                    'format_name': 'flv',
                    'codec': [
                      {
                        'codec_name': 'hevc',
                        'base_url': '/hevc.flv',
                        'url_info': [
                          {'host': 'https://cdn.bilivideo.com', 'extra': ''},
                        ],
                      },
                      {
                        'codec_name': 'avc',
                        'base_url': '/avc.flv',
                        'url_info': [
                          {'host': 'https://mcdn.bilivideo.com', 'extra': ''},
                          {'host': 'https://cdn.bilivideo.com', 'extra': ''},
                        ],
                      },
                    ],
                  },
                ],
              },
            ],
          },
        },
      };
      final urls = BiliBiliSite.extractPlayUrls(data);
      expect(urls, [
        'https://cdn.bilivideo.com/avc.flv',
        'https://cdn.bilivideo.com/hevc.flv',
        'https://cdn.bilivideo.com/h.m3u8',
        'https://mcdn.bilivideo.com/avc.flv',
      ]);
    });
  });
}
