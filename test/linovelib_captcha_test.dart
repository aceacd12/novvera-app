import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:novvera/foundation/consts.dart';
import 'package:novvera/foundation/novel_backend/linovelib_search_captcha.dart';

void main() {
  test(
    'linovelib search captcha: live decode + server-verified submit',
    () async {
      final dio = Dio();
      const base = 'https://www.linovelib.com';
      final headers = <String, String>{
        'User-Agent': webUA,
        'Origin': base,
        'Referer': '$base/',
      };

      var solved = 0;
      for (var round = 0; round < 3; round++) {
        final r1 = await dio.post<List<int>>(
          '$base/S6/',
          data: {'searchkey': '魔法'},
          options: Options(
            contentType: Headers.formUrlEncodedContentType,
            responseType: ResponseType.bytes,
            headers: headers,
          ),
        );
        final html = String.fromCharCodes(r1.data ?? const []);
        final ch =
            RegExp(r'name="search_challenge" value="([a-f0-9]{32})"')
                .firstMatch(html)
                ?.group(1);
        if (ch == null) {
          fail('no challenge on round $round');
        }
        final setCookie = r1.headers.value('set-cookie') ?? '';
        final sessionCookie = setCookie.split(';').first;

        final r2 = await dio.get<List<int>>(
          '$base/checkcode.php?scope=search&module=article&id=$ch',
          options: Options(
            responseType: ResponseType.bytes,
            headers: {
              'User-Agent': webUA,
              'Referer': '$base/S6/',
              if (sessionCookie.isNotEmpty) 'Cookie': sessionCookie,
            },
          ),
        );
        final png = Uint8List.fromList(r2.data ?? const []);
        expect(png.length, greaterThan(200),
            reason: 'captcha image should be a real PNG');

        final code = await solveLinovelibSearchCaptcha(png);
        expect(code, isNotNull);
        expect(code, matches(RegExp(r'^\d{4}$')));

        // 服务端判分：提交解码结果，接受则解算正确。
        final r3 = await dio.post<List<int>>(
          '$base/S6/',
          data: {
            'searchkey': '魔法',
            'searchtype': 'all',
            'search_challenge': ch,
            'search_code': code,
          },
          options: Options(
            contentType: Headers.formUrlEncodedContentType,
            responseType: ResponseType.bytes,
            headers: {...headers, 'Cookie': sessionCookie},
          ),
        );
        final html3 = String.fromCharCodes(r3.data ?? const []);
        final accepted = !html3.contains('search_challenge') &&
            !html3.contains('checkcode.php');
        // ignore: avoid_print
        print('round $round: challenge=$ch decoded=$code '
            'accepted=$accepted png=${png.length}B');
        if (accepted) solved++;
        await Future<void>.delayed(const Duration(seconds: 2));
      }
      expect(solved, 3, reason: 'all rounds must be server-accepted');
    },
    timeout: const Timeout(Duration(minutes: 3)),
  );
}
