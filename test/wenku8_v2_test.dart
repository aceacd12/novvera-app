import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:novvera/foundation/novel_backend/wenku8_client.dart';

String _hex(List<int> b) =>
    b.map((v) => v.toRadixString(16).padLeft(2, '0')).join();

void main() {
  test('v2 envelope matches the reference vector', () {
    // Vector produced by the Python reference implementation, which was
    // verified end-to-end against the live API (HTTP 200). Pinning the IV and
    // the timestamp and using padLen 0 makes the whole envelope deterministic.
    final iv = Uint8List.fromList(List<int>.generate(12, (i) => i));
    final env = debugSealV2(
      'action=novellist&sort=lastupdate&page=1&t=0',
      iv: iv,
      nowMs: 1700000000000,
    );

    // 5 (header) + 12 (IV) + 109 (GCM output for a 93-byte plaintext block).
    expect(env.length, 126);
    expect(
      _hex(env),
      '0100c90200'
      '000102030405060708090a0b'
      '90add956980c18427dee7cf8ed1bb1177c078280653a833c31eb0d10260cf653'
      'f0e7a75baff7c3e5ea14ee69430498302d0bcba3b5904e313f50d279e58a8ecc'
      '3529ffc0ae4ba01def7bb30562d4ec6899177bf98a892ad206d42c45ac23016e'
      'c90f83f28228508b656e2cf5b8',
    );
  });

  test('envelope is deterministic for a fixed IV and timestamp', () {
    final iv = Uint8List.fromList(List<int>.generate(12, (i) => 0xA0 + i));
    final a = debugSealV2('x', iv: iv, nowMs: 1);
    final b = debugSealV2('x', iv: iv, nowMs: 1);
    expect(_hex(a), _hex(b));
  });

  test('a different IV changes the body', () {
    final a = debugSealV2(
      'x',
      iv: Uint8List.fromList(List<int>.generate(12, (i) => i)),
      nowMs: 1,
    );
    final b = debugSealV2(
      'x',
      iv: Uint8List.fromList(List<int>.generate(12, (i) => i + 1)),
      nowMs: 1,
    );
    expect(_hex(a), isNot(_hex(b)));
  });
}
