import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:html/dom.dart';
import 'package:novvera/foundation/app.dart';
import 'package:novvera/foundation/consts.dart';
import 'package:novvera/foundation/log.dart';
import 'package:novvera/foundation/novel_backend/novel_http.dart';
import 'package:novvera/network/app_dio.dart';
import 'package:novvera/network/cloudflare.dart';
import 'package:novvera/network/wenku8_origin.dart';
import 'package:novvera/utils/io.dart';
import 'package:pointycastle/export.dart' as pc;

const _base = 'https://www.wenku8.net';
/// Official App v2 endpoint — binary envelope, no relay.
const _v2Api = 'https://mewx-android.wenku8.app/v2/api';
/// Official App relay — must stay Dalvik; Chrome UA breaks the API.
const _apiUa =
    'Dalvik/2.1.0 (Linux; U; Android 13; Pixel 6 Build/TQ3A.230805.001)';
/// Website HTML (home / login / register) — desktop Chrome 124, same as CF Verify.
const _htmlUa = webUA;
/// Crawler UA: wenku8 renders dynamic pages to bot UAs without a website
/// session (verified 2026-12-13: index.php / toplist.php / tags.php return
/// the full page, HTTP 200, through the Cloudflare edge as well). Used by
/// home() for the login-free homepage fetch.
const _botUa =
    'Mozilla/5.0 (compatible; Googlebot/2.1; +http://www.google.com/bot.html)';
const _loginRefreshInterval = Duration(hours: 1);
const _searchPageSize = 10;

const _rankTypes = <String, String>{
  'allvisit': '总点击排行',
  'allvote': '总推荐排行',
  'monthvisit': '月点击排行',
  'monthvote': '月推荐排行',
  'weekvisit': '周点击排行',
  'weekvote': '周推荐排行',
  'dayvisit': '日点击排行',
  'dayvote': '日推荐排行',
  'postdate': '最新入库',
  'lastupdate': '最近更新',
  'goodnum': '总收藏量排行',
  'size': '字数排行',
  'done': '完结小说列表',
};

const _watermark = [
  '本文来自',
  '最新最全的日本动漫轻小说',
  '最新最全的日本動漫輕小說',
];

const _imageEntry = '<!--image-->';

/// Markdown-form inline illustration, e.g.
/// `![图片](  https://host/x.png<!--image-->   ?w=580&h=836)`.
///
/// Wenku8 serves two shapes for the same thing. The paired-marker form
/// `<!--image-->url<!--image-->` is handled by the scan below; this one carries
/// a **single** marker, so that scan hits its "no closing marker" branch and
/// pushes the whole line in as body text — the URL is lost and the Markdown
/// syntax leaks into the chapter.
///
/// Captured here first; the match is then removed from the line so the paired
/// scan never sees it.
final _markdownImageRe = RegExp(
  r'!\[[^\]]*\]\(\s*(https?://[^\s)]+?)\s*<!--image-->\s*[^)]*\)',
  caseSensitive: false,
);

/// Port of MewX [OldNovelContentParser.parseNovelContent].
///
/// Official reader (Wenku8 Android 1.29):
/// - splits on `\r\n` only (do not pre-normalize `\r` → `\n`, that invents blanks)
/// - skips lines that are empty or ASCII-spaces only
/// - each remaining line → one TEXT element (`trim`), or IMAGE from
///   `<!--image-->url<!--image-->` (multiple per line allowed)
/// - Markdown-form `![…](  url<!--image-->   ?w=…)` is lifted out first
/// - [WenkuReaderPaginator] later skips elements whose text length is 0
///
/// Returns ordered segments: text paragraphs and image URLs (http…).
List<String> parseWenku8NovelContent(String raw) {
  final result = <String>[];
  void addText(String text) {
    final t = text.trim();
    if (t.isEmpty) return; // paginator would skip length-0 anyway
    if (_watermark.any(t.contains)) return;
    result.add(t);
  }

  for (final rawLine in raw.split('\r\n')) {
    var line = rawLine;
    // Same emptiness check as Java: only ASCII space counts as empty padding.
    var onlySpaces = true;
    for (var i = 0; i < line.length; i++) {
      if (line.codeUnitAt(i) != 0x20) {
        onlySpaces = false;
        break;
      }
    }
    if (onlySpaces) continue;

    // Markdown-form illustrations first: emit the URL where it sits and keep
    // only the leftover prose, so the paired-marker scan below only ever sees
    // well-formed pairs. Emitting in place preserves reading order on lines
    // that mix prose and an illustration.
    if (_markdownImageRe.hasMatch(line)) {
      final kept = StringBuffer();
      var last = 0;
      for (final m in _markdownImageRe.allMatches(line)) {
        addText(line.substring(last, m.start));
        final url = normalizeNovelImageUrl(
          preferHttps((m.group(1) ?? '').trim()),
        );
        if (url.startsWith('http')) result.add(url);
        last = m.end;
      }
      kept.write(line.substring(last));
      line = kept.toString();
      // A line that was nothing but an illustration keeps no prose.
      if (line.trim().isEmpty) continue;
    }

    final imgAt = line.indexOf(_imageEntry);
    if (imgAt < 0) {
      addText(line);
      continue;
    }

    // One line may hold several <!--image-->url<!--image--> pairs.
    var temp = 0;
    while (true) {
      temp = line.indexOf(_imageEntry, temp);
      if (temp < 0) break;
      final innerStart = temp + _imageEntry.length;
      final end = line.indexOf(_imageEntry, innerStart);
      if (end < 0) {
        addText(line);
        break;
      }
      final url = normalizeNovelImageUrl(
        preferHttps(line.substring(innerStart, end).trim()),
      );
      if (url.startsWith('http')) result.add(url);
      temp = end + _imageEntry.length;
    }
  }
  return result;
}

// -----------------------------------------------------------------------------
// v2 envelope crypto (official APK 2.3.0 / versionCode 113)
//
//   body = 01 00 c9 <chan> 00 || IV(12) || sboxLayer(AES-256-GCM(IN))
//
//   R3     = SHA256("org.mewx.wenku8" || 00 || SHA256(cert) || D5)
//   master = HMAC(HMAC(R3, D7A||SHA256(lut)||KEYC), "wk8-rne-epoch-"||00||c9 02||01)
//   seed   = HMAC(HMAC(IV, master), "req|" || hdr || IV || UA || 01)
//   GCM: key=seed, nonce=IV, aad = hdr || IV || UA   (no "req|" here)
//   IN   = ts(8 BE) || ver(4 BE) || SHA256("")(32) || len(4 BE) || text || 00 || K || random(K)
//
//   out[17+i] = SBOX[ blk(IV||0000, (i>>4)+1)[i & 15] ^ data[(i + rbx) % n] ]
//   rbx       = u32le(blk(IV||0000, 0)[0..4]) % n
// -----------------------------------------------------------------------------

const _wkM = 0xFFFFFFFF;
const _wkUa = 'wenku8-android:prod:v2|/v2/api';
const _wkPkg = 'org.mewx.wenku8';
const _wkD5 =
    '81b9bf048177fca3ce53cb4fb48ce0f32d5ccb1ffaeddc22dfd9193c514ce125';
const _wkD7a =
    '2bce9e441d282b4699396e417b4ee223f5ecb6e2d3529a6c2e78cbca40a59533';
const _wkKeyC =
    '47c3d1f84d971cb2278886bf407e2f84245fb05aae3b34e1014539aa0f23b2cd';

/// `blk` state / key — hard-coded in libmewx.so.
const _wkSt =
    '26ae292080f238931964e85f95be339d01d087b54ef409384d11fe50c9802f5e';
const _wkKk =
    '4ffbe7cab55fed8a87e5e353b7c52e178ffa6873218421b5f58fd92853301ee9';

/// AES S-box, generated at runtime by the official library and dumped here.
const _wkSboxHex =
    '14e88efb861fed4892a4f69fc5e165767db1335c407e2242844cefd9c747d24d'
    '0b2196cf79d345828957c156dbca4aff5b39b595b2c9d05874d6815fd5da13f2'
    '43bf49a026593e876f9ab77fad7317e0a3bbee61e3241d12a829c8aa0ace7802'
    '7194a25a912b250fae6038a7a990bd1998f5e40e8bd81b9d35ac2388de3d80ec'
    '6bb81a5550b9528c30180df9f41ef009c377b0d71ccc04363bc0832044997ca1'
    'f17032bc636d67e7625dfd72052fcb6931e568542cab15fadc9c8dcdb48afc11'
    'c2972da56e6a1001e22af7062eea083f7bc628f84f4eb3e9d4d18fa6930307fe'
    '6c669be641ebba7a00be37645327df750c4b469e3ac4af5185f33c16dd5eb634';

/// Signing certificate of the official APK (765 bytes).
const _wkCertB64 =
    'MIIC+TCCAeGgAwIBAgIEE9+w+DANBgkqhkiG9w0BAQsFADAtMQ0wCwYDVQQKEwRNZXdY'
    'MQ0wCwYDVQQLEwRNZXdYMQ0wCwYDVQQDEwRNZXdYMB4XDTE0MTAwODE2MTIxM1oXDTQ0'
    'MDkzMDE2MTIxM1owLTENMAsGA1UEChMETWV3WDENMAsGA1UECxMETWV3WDENMAsGA1UE'
    'AxMETWV3WDCCASIwDQYJKoZIhvcNAQEBBQADggEPADCCAQoCggEBALtvYofrEdOXye/H'
    'KX7vK8I20TFwCf8r5DE874YwZGOgwmDPw2vwAxgPMPl3xfj1SAk6r/3EuDEX8rNSxulR'
    '6MpQUpHL8QnwO1m2zay7KeTFeAaEBtSrfA17548tQPh2OhGPpKdsm0fzEG1kDLgw6xpD'
    'YUzYMihwiKJvkocuDa8+aX9Ko571IAoO+1vlyQHiGEM2LqMUhlSeUFHyFhG3DahaPa0r+w'
    'lGRkncxuObEspbahtxYQDGSbrEU8jf/QMKw9WgB1TigtZgAhNVaYvvaDLE47JYE3dm7h'
    '7fklcbR4zR6FBe5QSUH9D4SaFP6LvSFHs33Kw+n5hWVWGQdoGyO4kCAwEAAaMhMB8wHQYD'
    'VR0OBBYEFAJ+u+nwV1vTrMVcEPkLrJ2U3khzMA0GCSqGSIb3DQEBCwUAA4IBAQCaBv+M'
    'DYh37JxvYl+g2OahSPCZ4J/Eeq6j1ZsOi5DtK/BVJbpTsMEpBH2oFSMegsCXrwMPVIbB'
    'qlMlI2cdrED1fMsHUy/LmHKX1zEPISslXJsIszeYVXfP07x5omasmzAhkf6o6l27+4m2'
    'o+awQA5eM1sElXrBXXY3dX2crTEDDSyrx4LIV3RW89y403oxRUvm+l0GTgfoygUbQTfER'
    'aFzkaoJHRi0wm9+u2kWOFeffbl2rmHXTOVviWxvEKDcVynZYWM1ZBm44aON9AVzf3Rsk'
    'Ov5uRqQ7nuDu4wvuoqYEab5KwdwSHZMoXwfGrWu7qJqXGLwCkhnBzsTrA8HZ2n2';

/// `assets/wk8_lut.bin` (2048 bytes) from the official APK.
const _wkLutB64 =
    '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'
    'GShICeDKWY=';

Uint8List _wkHex(String s) {
  final out = Uint8List(s.length ~/ 2);
  for (var i = 0; i < out.length; i++) {
    out[i] = int.parse(s.substring(i * 2, i * 2 + 2), radix: 16);
  }
  return out;
}

final Uint8List _wkStBytes = _wkHex(_wkSt);
final Uint8List _wkKkBytes = _wkHex(_wkKk);
final Uint8List _wkSbox = _wkHex(_wkSboxHex);
final Uint8List _wkCert = base64.decode(_wkCertB64);
final Uint8List _wkLut = base64.decode(_wkLutB64);
final Uint8List _wkD5Bytes = _wkHex(_wkD5);
final Uint8List _wkD7aBytes = _wkHex(_wkD7a);
final Uint8List _wkKeyCBytes = _wkHex(_wkKeyC);

/// `master` never changes — derive it once.
final Uint8List _wkMaster = () {
  final r3 = _wkSha(_wkCat([
    utf8.encode(_wkPkg),
    [0],
    _wkSha(_wkCert),
    _wkD5Bytes,
  ]));
  final d7 = _wkCat([_wkD7aBytes, _wkSha(_wkLut), _wkKeyCBytes]);
  final label = _wkCat([
    utf8.encode('wk8-rne-epoch-'),
    [0, 0xc9, 0x02],
  ]);
  return _wkHmac(_wkHmac(r3, d7), _wkCat([label, [1]]));
}();

Uint8List _wkSha(List<int> d) => Uint8List.fromList(sha256.convert(d).bytes);

Uint8List _wkHmac(List<int> k, List<int> d) =>
    Uint8List.fromList(Hmac(sha256, k).convert(d).bytes);

int _wkRol(int x, int n) => ((x << n) | (x >> (32 - n))) & _wkM;

Uint8List _wkCat(List<List<int>> parts) {
  var total = 0;
  for (final p in parts) {
    total += p.length;
  }
  final out = Uint8List(total);
  var o = 0;
  for (final p in parts) {
    out.setRange(o, o + p.length, p);
    o += p.length;
  }
  return out;
}

/// Custom ARX keystream block (see the .so at file offset 0xdd20).
/// Only the first 12 bytes of [input] are consumed.
Uint8List _wkBlk(Uint8List input, int ctr) {
  int w(Uint8List b, int i) =>
      b[i] | (b[i + 1] << 8) | (b[i + 2] << 16) | (b[i + 3] << 24);

  final s0 = w(_wkStBytes, 0), s1 = w(_wkStBytes, 4);
  final s2 = w(_wkStBytes, 8), s3 = w(_wkStBytes, 12);
  final s4 = w(_wkStBytes, 16), s5 = w(_wkStBytes, 20);
  final s6 = w(_wkStBytes, 24), s7 = w(_wkStBytes, 28);
  final k0 = w(_wkKkBytes, 0), k1 = w(_wkKkBytes, 4);
  final k2 = w(_wkKkBytes, 8), k3 = w(_wkKkBytes, 12);
  final k4 = w(_wkKkBytes, 16), k5 = w(_wkKkBytes, 20);
  final k6 = w(_wkKkBytes, 24), k7 = w(_wkKkBytes, 28);
  final i0 = w(input, 0), i1 = w(input, 4), i2 = w(input, 8);

  var a = 0, b = 0, c = 0, e = 0;
  var rbp = 0, r11 = 0, r10 = 0, r13 = 0, r12 = 0, r14 = 0, r15 = 0;
  var r9 = 0, rdi = 0;
  c = ctr;

  a = s0;
  b = s1;
  a ^= i0;
  rbp = k0;
  r11 = k1;
  a ^= rbp;
  b ^= i1;
  r10 = k2;
  e = s3;
  e ^= r10;
  e ^= c;
  c = (c << 16) & _wkM;
  c |= 201;
  c ^= i2;
  b ^= r11;
  c ^= s2;
  a = (a + b) & _wkM;
  a = (a + rbp) & _wkM;
  e ^= a;
  e = _wkRol(e, 26);
  r15 = s4;
  c = (c + r15) & _wkM;
  c = (c + e) & _wkM;
  b ^= c;
  b = _wkRol(b, 8);
  a = (a + c) & _wkM;
  e ^= b;
  e = _wkRol(e, 3);
  r13 = k3;
  b = (b + r13) & _wkM;
  c ^= a;
  c = _wkRol(c, 24);
  b = (b + e) & _wkM;
  a = (a + r11) & _wkM;
  a = (a + b) & _wkM;
  e ^= a;
  e = _wkRol(e, 26);
  r14 = s5;
  c = (c + r14) & _wkM;
  c = (c + e) & _wkM;
  b ^= c;
  b = _wkRol(b, 8);
  e ^= b;
  e = _wkRol(e, 3);
  a = (a + c) & _wkM;
  r12 = k4;
  b = (b + r12) & _wkM;
  b = (b + e) & _wkM;
  c ^= a;
  c = _wkRol(c, 24);
  a = (a + r10) & _wkM;
  a = (a + b) & _wkM;
  e ^= a;
  e = _wkRol(e, 26);
  r9 = s6;
  c = (c + r9) & _wkM;
  c = (c + e) & _wkM;
  b ^= c;
  b = _wkRol(b, 8);
  a = (a + c) & _wkM;
  e ^= b;
  e = _wkRol(e, 3);
  c ^= a;
  a = (a + r13) & _wkM;
  r13 = k5;
  b = (b + r13) & _wkM;
  b = (b + e) & _wkM;
  c = _wkRol(c, 24);
  a = (a + b) & _wkM;
  e ^= a;
  e = _wkRol(e, 26);
  rdi = s7;
  c = (c + rdi) & _wkM;
  c = (c + e) & _wkM;
  b ^= c;
  a = (a + c) & _wkM;
  c ^= a;
  a = (a + r12) & _wkM;
  b = _wkRol(b, 8);
  e ^= b;
  e = _wkRol(e, 3);
  c = _wkRol(c, 24);
  c = (c + r15) & _wkM;
  r15 = k6;
  b = (b + r15) & _wkM;
  b = (b + e) & _wkM;
  a = (a + b) & _wkM;
  e ^= a;
  e = _wkRol(e, 26);
  c = (c + e) & _wkM;
  b ^= c;
  a = (a + c) & _wkM;
  c ^= a;
  a = (a + r13) & _wkM;
  b = _wkRol(b, 8);
  e ^= b;
  e = _wkRol(e, 3);
  c = _wkRol(c, 24);
  c = (c + r14) & _wkM;
  r14 = k7;
  b = (b + r14) & _wkM;
  b = (b + e) & _wkM;
  a = (a + b) & _wkM;
  e ^= a;
  e = _wkRol(e, 26);
  c = (c + e) & _wkM;
  b ^= c;
  b = _wkRol(b, 8);
  e ^= b;
  b = (b + rbp) & _wkM;
  a = (a + c) & _wkM;
  c ^= a;
  a = (a + r15) & _wkM;
  c = _wkRol(c, 24);
  c = (c + r9) & _wkM;
  e = _wkRol(e, 3);
  b = (b + e) & _wkM;
  a = (a + b) & _wkM;
  e ^= a;
  e = _wkRol(e, 26);
  c = (c + e) & _wkM;
  b ^= c;
  b = _wkRol(b, 8);
  e ^= b;
  b = (b + r11) & _wkM;
  a = (a + c) & _wkM;
  c ^= a;
  a = (a + r14) & _wkM;
  e = _wkRol(e, 3);
  b = (b + e) & _wkM;
  c = _wkRol(c, 24);
  a = (a + b) & _wkM;
  e ^= a;
  e = _wkRol(e, 26);
  c = (c + rdi) & _wkM;
  c = (c + e) & _wkM;
  a = (a + c) & _wkM;

  // Bytes are emitted while the state keeps evolving, so order matters.
  final out = Uint8List(16);
  out[0] = a & 0xFF;
  out[1] = (a >> 8) & 0xFF;
  out[2] = (a >> 16) & 0xFF;
  b ^= c;
  c ^= a;
  out[3] = (a >> 24) & 0xFF;
  b = _wkRol(b, 8);
  e ^= b;
  e = _wkRol(e, 3);
  b = (b + r10) & _wkM;
  b = (b + e) & _wkM;
  out[4] = b & 0xFF;
  out[5] = (b >> 8) & 0xFF;
  out[6] = (b >> 16) & 0xFF;
  out[7] = (b >> 24) & 0xFF;
  c = _wkRol(c, 24);
  out[8] = c & 0xFF;
  out[9] = (c >> 8) & 0xFF;
  out[10] = (c >> 16) & 0xFF;
  out[11] = (c >> 24) & 0xFF;
  out[12] = e & 0xFF;
  out[13] = (e >> 8) & 0xFF;
  out[14] = (e >> 16) & 0xFF;
  out[15] = (e >> 24) & 0xFF;
  return out;
}

Uint8List _wkBe32(int v) => Uint8List.fromList(
      [(v >> 24) & 0xFF, (v >> 16) & 0xFF, (v >> 8) & 0xFF, v & 0xFF],
    );

Uint8List _wkBe64(int v) => Uint8List.fromList([
      (v >> 56) & 0xFF,
      (v >> 48) & 0xFF,
      (v >> 40) & 0xFF,
      (v >> 32) & 0xFF,
      (v >> 24) & 0xFF,
      (v >> 16) & 0xFF,
      (v >> 8) & 0xFF,
      v & 0xFF,
    ]);

Uint8List _wkRand(int n) {
  final r = Random.secure();
  final out = Uint8List(n);
  for (var i = 0; i < n; i++) {
    out[i] = r.nextInt(256);
  }
  return out;
}

/// Builds a v2 request body for [plain].
Uint8List _wkSeal(
  String plain, {
  Uint8List? iv,
  int padLen = 64,
  int ver = 113,
  int chan = 2,
  int? nowMs,
}) {
  final ivb = iv ?? _wkRand(12);
  final hdr = Uint8List.fromList([1, 0, 0xc9, chan, 0]);

  final seed = _wkHmac(
    _wkHmac(ivb, _wkMaster),
    _wkCat([
      utf8.encode('req|'),
      hdr,
      ivb,
      utf8.encode(_wkUa),
      [1],
    ]),
  );

  final body = utf8.encode(plain);
  final ts = nowMs ?? DateTime.now().millisecondsSinceEpoch;
  final inBytes = _wkCat([
    _wkBe64(ts),
    _wkBe32(ver),
    _wkSha(const []),
    _wkBe32(body.length),
    body,
    [0, padLen & 0xFF],
    _wkRand(padLen),
  ]);

  final gcm = pc.GCMBlockCipher(pc.AESEngine())
    ..init(
      true,
      pc.AEADParameters(
        pc.KeyParameter(seed),
        128,
        ivb,
        _wkCat([hdr, ivb, utf8.encode(_wkUa)]),
      ),
    );
  final data = gcm.process(inBytes);

  final ai = _wkCat([ivb, Uint8List(4)]);
  final n = data.length;
  final blk0 = _wkBlk(ai, 0);
  final rbx =
      (blk0[0] | (blk0[1] << 8) | (blk0[2] << 16) | (blk0[3] << 24)) % n;
  final out = Uint8List(n);
  final blocks = <int, Uint8List>{};
  for (var i = 0; i < n; i++) {
    final bi = (i >> 4) + 1;
    final ks = (blocks[bi] ??= _wkBlk(ai, bi))[i & 15];
    out[i] = _wkSbox[ks ^ data[(i + rbx) % n]];
  }

  return _wkCat([hdr, ivb, out]);
}

/// Dart-side wenku8 client.
///
/// Official App relay API for rankings / book meta / catalog / chapter text /
/// title·author·tag search. Homepage discover still uses website HTML
/// (with auto-register). Only fields consumed by the UI are returned.
class Wenku8Client {
  Wenku8Client._();
  static final Wenku8Client instance = Wenku8Client._();

  final _http = NovelHttp(defaultReferer: '$_base/');
  final _dio = AppDio();
  final _bookCache = <String, Map<String, dynamic>>{};
  final _catalogCache = <String, Map<String, dynamic>>{};

  String? username;
  String? password;
  DateTime? _lastLoginAt;
  Timer? _refreshTimer;

  File get _accountFile => File('${App.dataPath}/wenku8_account.json');

  Future<void> init() async {
    await _loadAccount();
    // Warm the origin pin in the background (dynamic discovery + TLS probe;
    // see Wenku8OriginPin). On dirty egress IPs this moves www.wenku8.net
    // off the Cloudflare edge entirely.
    unawaited(Wenku8OriginPin.ensure());
    // Do not hit wenku8.net here. Account/CF only when a wenku8 API path
    // that needs the website session actually runs (e.g. home()).
  }

  void _armRefreshTimer() {
    if (_refreshTimer != null) return;
    _refreshTimer = Timer.periodic(_loginRefreshInterval, (_) {
      ensureAccount(forceLogin: true).catchError((Object e) {
        Log.warning('Wenku8', 'periodic ensureAccount: $e');
        return false;
      });
    });
  }

  Future<void> _loadAccount() async {
    try {
      if (!await _accountFile.exists()) return;
      final map = jsonDecode(await _accountFile.readAsString()) as Map;
      username = map['username']?.toString();
      password = map['password']?.toString();
    } catch (e) {
      Log.warning('Wenku8', 'load account: $e');
    }
  }

  Future<void> _saveAccount() async {
    await Directory(App.dataPath).create(recursive: true);
    await _accountFile.writeAsString(jsonEncode({
      'username': username,
      'password': password,
      'saved_at': DateTime.now().toIso8601String(),
    }));
  }

  Future<bool> ensureAccount({bool forceLogin = false}) async {
    if (!forceLogin &&
        _lastLoginAt != null &&
        DateTime.now().difference(_lastLoginAt!) < _loginRefreshInterval) {
      return true;
    }
    try {
      if (username != null &&
          password != null &&
          username!.isNotEmpty &&
          password!.isNotEmpty) {
        if (await _login(username!, password!)) return true;
      }
      for (var i = 0; i < 3; i++) {
        final u = _randUser();
        final p = _randPass();
        if (await _register(u, p) && await _login(u, p)) {
          username = u;
          password = p;
          await _saveAccount();
          return true;
        }
      }
    } on CloudflareException catch (e) {
      Log.warning('Wenku8', 'ensureAccount blocked by Cloudflare (${e.url})');
      rethrow;
    }
    Log.warning('Wenku8', 'ensureAccount failed; continuing without login');
    return _lastLoginAt != null;
  }

  String _randUser() {
    const chars = 'abcdefghijklmnopqrstuvwxyz0123456789';
    final r = Random();
    return 'nv${List.generate(10, (_) => chars[r.nextInt(chars.length)]).join()}';
  }

  String _randPass() {
    const chars =
        'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789';
    final r = Random();
    return List.generate(12, (_) => chars[r.nextInt(chars.length)]).join();
  }

  /// Register via the WAP module: `/wap/register.php` has **no captcha**
  /// (unlike the desktop register.php, which enforces one server-side), so
  /// account bootstrap is fully automatable. Success is gated by [_login].
  Future<bool> _register(String user, String pass) async {
    try {
      final email = '$user${Random().nextInt(90) + 10}@gmail.com';
      final res = await _http.postForm(
        '$_base/wap/register.php',
        {
          'action': 'register',
          'username': user,
          'password': pass,
          'email': email,
        },
        preferGbk: true,
        headers: {
          'User-Agent': _botUa,
          'Referer': '$_base/wap/register.php',
        },
      );
      final ok = !res.html.contains('请先完成人机验证') &&
          !res.html.contains('注册失败');
      Log.info('Wenku8', 'wap register $user -> ${res.status} ok=$ok');
      return ok;
    } on CloudflareException {
      rethrow;
    } catch (e) {
      Log.warning('Wenku8', 'register: $e');
      return false;
    }
  }

  /// Login via the WAP module: `/wap/login.php` has **no captcha** either.
  /// The response mints the jieqi login cookies (`jieqiUserInfo` /
  /// `jieqiVisitInfo`, persisted by the cookie jar) which independently
  /// unlock the main site alongside the PHP session — so the origin-side
  /// login wall no longer depends on any UA exemption.
  Future<bool> _login(String user, String pass) async {
    try {
      final res = await _http.postForm(
        '$_base/wap/login.php',
        {
          'action': 'login',
          'jumpurl': '',
          'username': user,
          'password': pass,
        },
        preferGbk: true,
        headers: {
          'User-Agent': _botUa,
          'Referer': '$_base/wap/login.php',
        },
      );
      // WAP index after a successful login greets the user; guests see
      // 「您好!游客」.
      final ok =
          !res.html.contains('您好!游客') && res.html.contains('bookcase');
      if (ok) {
        username = user;
        password = pass;
        _lastLoginAt = DateTime.now();
        await _saveAccount();
        _armRefreshTimer();
        Log.info('Wenku8', 'wap login ok ($user)');
      } else {
        Log.warning('Wenku8', 'wap login failed ($user)');
      }
      return ok;
    } on CloudflareException {
      rethrow;
    } catch (e) {
      Log.warning('Wenku8', 'login: $e');
      return false;
    }
  }

  // ---------------------------------------------------------------------------
  // Official App v2 API (binary envelope, see _wkSeal above)
  // ---------------------------------------------------------------------------

  Future<String> _appApi(String plain) async {
    final bytes = await _appApiBytes(plain);
    return utf8.decode(bytes, allowMalformed: true);
  }

  /// Raw App API response (covers are JPEG, not text).
  Future<Uint8List> _appApiBytes(String plain) async {
    try {
      final res = await _dio.post<List<int>>(
        _v2Api,
        data: _wkSeal(plain),
        options: Options(
          responseType: ResponseType.bytes,
          contentType: 'application/octet-stream',
          headers: {
            'User-Agent': _apiUa,
            'X-WK8-Proto': '2',
          },
          validateStatus: (s) => s != null && s < 500,
        ),
      );
      if ((res.statusCode ?? 0) != 200) {
        final err = utf8.decode(res.data ?? const [], allowMalformed: true);
        throw Exception('wenku8 API HTTP ${res.statusCode}: $err');
      }
      return Uint8List.fromList(res.data ?? const []);
    } on DioException catch (e) {
      throw Exception('wenku8 API failed: $e');
    }
  }

  /// Cover JPEG.
  ///
  /// The v2 API dropped `action=book&do=cover` (it answers 200 with an empty
  /// body), so covers are pulled straight from the image CDN. The layout is
  /// `image/<aid ~/ 1000>/<aid>/<aid>s.jpg`; `<aid>.jpg` (no suffix) 404s.
  Future<Uint8List> fetchCoverBytes(String aid) async {
    final id = int.tryParse(aid);
    if (id == null || id <= 0) {
      throw Exception('wenku8 cover: bad aid ($aid)');
    }
    final url = 'https://img.wenku8.com/image/${id ~/ 1000}/$id/${id}s.jpg';
    try {
      final res = await _dio.get<List<int>>(
        url,
        options: Options(
          responseType: ResponseType.bytes,
          headers: {'User-Agent': _htmlUa},
          validateStatus: (s) => s != null && s < 500,
        ),
      );
      final bytes = Uint8List.fromList(res.data ?? const []);
      if (bytes.length < 8 || bytes[0] != 0xFF || bytes[1] != 0xD8) {
        throw Exception(
          'wenku8 cover is not JPEG (aid=$aid, HTTP ${res.statusCode}, '
          'len=${bytes.length})',
        );
      }
      return bytes;
    } on DioException catch (e) {
      throw Exception('wenku8 cover failed: $e');
    }
  }

  String _xmlAttr(String tag, String name) {
    final m = RegExp(
      '$name=[\'"]([^\'"]*)[\'"]',
      caseSensitive: false,
    ).firstMatch(tag);
    return m?.group(1) ?? '';
  }

  String _xmlDataValue(String block, String name) {
    final re = RegExp(
      '<data\\s+name=[\'"]$name[\'"]([^>]*)>(?:<!\\[CDATA\\[([\\s\\S]*?)\\]\\]>|([^<]*))?</data>',
      caseSensitive: false,
    );
    final m = re.firstMatch(block);
    if (m == null) return '';
    final attrs = m.group(1) ?? '';
    final cdata = (m.group(2) ?? '').trim();
    if (cdata.isNotEmpty) return cdata;
    final text = (m.group(3) ?? '').trim();
    if (text.isNotEmpty) return text;
    return _xmlAttr(attrs, 'value');
  }

  String _xmlDataAttr(String block, String name, String attr) {
    final re = RegExp(
      '<data\\s+name=[\'"]$name[\'"]([^>/]*)/?>',
      caseSensitive: false,
    );
    final m = re.firstMatch(block);
    if (m == null) return '';
    return _xmlAttr(m.group(1) ?? '', attr);
  }

  List<Map<String, dynamic>> _parseNovelListItems(String xml) {
    final items = <Map<String, dynamic>>[];
    final re = RegExp(
      r'''<item\s+aid=['"](\d+)['"]>([\s\S]*?)</item>''',
      caseSensitive: false,
    );
    for (final m in re.allMatches(xml)) {
      final aid = m.group(1)!;
      final block = m.group(2)!;
      final name = _xmlDataValue(block, 'Title');
      final author = _xmlDataValue(block, 'Author').isNotEmpty
          ? _xmlDataValue(block, 'Author')
          : _xmlDataAttr(block, 'Author', 'value');
      final status = _xmlDataValue(block, 'BookStatus').isNotEmpty
          ? _xmlDataValue(block, 'BookStatus')
          : _xmlDataAttr(block, 'BookStatus', 'value');
      final tags = _xmlDataAttr(block, 'Tags', 'value');
      final updateTime = _xmlDataAttr(block, 'LastUpdate', 'value');
      if (updateTime.isEmpty) {
        // Fallback: some endpoints use text content instead of attribute
        final tv = _xmlDataValue(block, 'LastUpdate');
        if (tv.isNotEmpty) {
          items.add({
            'aid': aid,
            'name': name,
            'author': author,
            'author_raw': author,
            'status': status,
            'tags': tags.isEmpty ? null : tags,
            'update_time': tv,
            'cover': wenku8CoverUrl(aid),
          });
          continue;
        }
      }
      items.add({
        'aid': aid,
        'name': name,
        'author': author,
        'author_raw': author,
        'status': status,
        'tags': tags.isEmpty ? null : tags,
        'update_time': updateTime.isEmpty ? null : updateTime,
        'cover': wenku8CoverUrl(aid),
      });
    }
    // Fallback: bare <item aid='N'/>
    if (items.isEmpty) {
      for (final m in RegExp(r'''aid=['"](\d+)['"]''').allMatches(xml)) {
        final aid = m.group(1)!;
        items.add({
          'aid': aid,
          'name': '',
          'author': '',
          'author_raw': '',
          'cover': wenku8CoverUrl(aid),
        });
      }
    }
    return items;
  }

  int? _parsePageNum(String xml) {
    final m = RegExp(r'''<page\s+num=['"](\d+)['"]''').firstMatch(xml);
    return m == null ? null : int.tryParse(m.group(1)!);
  }

  /// Map UI rank key → API sort. `done` uses `fullflag`.
  String _apiSort(String type) => type == 'done' ? 'fullflag' : type;

  Future<Map<String, dynamic>> rank(String type, int page) async {
    final xml = await _appApi(
      'action=novellist&sort=${_apiSort(type)}&page=$page&t=0',
    );
    final items = _parseNovelListItems(xml);
    final pagerMax = _parsePageNum(xml);
    final maxPage = inferMaxPage(
      page,
      items.length,
      fullPageSize: 10,
      parsed: pagerMax,
    );
    return {
      'type': type,
      'type_name': _rankTypes[type] ?? type,
      'page': page,
      'pager_max': pagerMax,
      'max_page': maxPage,
      'items': items,
    };
  }

  /// Homepage recommendation blocks — still website HTML (discover unchanged).
  /// Homepage blocks — scrape book IDs only; name/author/cover from App API.
  /// Sections enrich in parallel and stream out the moment each is done, so
  /// the explore page renders progressively.
  Future<void> homeStream(
    void Function(String title, List<Map<String, dynamic>> items) onSection,
  ) async {
    // Session is the origin-side authority now: ensureAccount() bootstraps a
    // captcha-free WAP register/login (see _register/_login), so any request
    // unlocks the login wall without depending on the origin's crawler-UA
    // exemption. The crawler UA stays only as the Cloudflare-edge transport
    // (through CF, a browser-fingerprint client still gets challenged); an
    // origin-direct deployment (rhttp DnsSettings pin) removes even that.
    await ensureAccount();
    // Origin pin: discover + validate the direct origin (first call does the
    // ~2s TLS probe, later calls are instant). With the pin, this request
    // bypasses the Cloudflare edge entirely — required on flagged egress IPs.
    await Wenku8OriginPin.ensure();
    // Homepage transport: the crawler UA passes the Cloudflare edge without
    // any WebView Verify loop; the origin-side login wall (above) is already
    // satisfied by the WAP-minted session cookies carried in the jar.
    // - `x-novvera-keep-ua` stops CloudflareInterceptor from re-pinning webUA
    //   when a stale cf_clearance sits in the cookie jar.
    // - skipHumanCheck avoids the blunt "验证" false positive from the inline
    //   guest login box on the homepage HTML.
    // - On a flagged egress IP the edge challenges regardless of UA; when
    //   that happens, re-validate the origin pin (dynamic discovery + TLS
    //   probe) and retry once through the pinned path, which takes the
    //   edge out of the loop entirely.
    final reqHeaders = {
      'User-Agent': _botUa,
      'x-novvera-keep-ua': '1',
    };
    Future<({int status, String html, String url})> fetchHome() {
      return _http.getHtml(
        '$_base/index.php',
        preferGbk: true,
        skipHumanCheck: true,
        headers: reqHeaders,
      );
    }

    ({int status, String html, String url}) res;
    try {
      res = await fetchHome();
    } on CloudflareException {
      await Wenku8OriginPin.ensure(force: true);
      if (!Wenku8OriginPin.pinned) rethrow;
      Log.info('Wenku8', 'edge challenged; retrying via pinned origin');
      res = await fetchHome();
    }
    final doc = parseHtml(res.html);
    final sectionAids = <({String title, List<String> aids})>[];
    const skip = [
      '公告',
      '登录',
      '书架',
      '搜索',
      '入口',
      'Telegram',
      '大赏',
      '醒目',
    ];
    for (final titleEl in doc.querySelectorAll('.blocktitle')) {
      var title = cleanText(titleEl.text);
      if (title.isEmpty) continue;
      if (skip.any((s) => title.contains(s))) continue;
      final cut = title.indexOf('(');
      if (cut > 2) title = title.substring(0, cut).trim();
      Element? content = titleEl.nextElementSibling;
      if (content == null ||
          !(content.classes.contains('blockcontent') ||
              (content.className).contains('blockcontent'))) {
        content = titleEl.parent;
      }
      if (content == null) continue;
      final aids = <String>[];
      final seen = <String>{};
      for (final a in content.querySelectorAll('a[href]')) {
        final href = a.attributes['href'] ?? '';
        final aid = _extractAid(href);
        if (aid == null || !seen.add(aid)) continue;
        final label = cleanText(a.attributes['title'] ?? a.text);
        if (RegExp(r'更多|查看|登录|注册|首页').hasMatch(label)) continue;
        aids.add(aid);
      }
      if (aids.length < 3) continue;
      sectionAids.add((title: title, aids: aids));
    }

    await Future.wait(sectionAids.map((s) async {
      final enriched = await _enrichAids(s.aids);
      final byId = {for (final b in enriched) '${b['aid']}': b};
      final items = <Map<String, dynamic>>[
        for (final id in s.aids)
          if (byId[id] != null) Map<String, dynamic>.from(byId[id]!),
      ];
      if (items.length >= 3) onSection(s.title, items);
    }));
  }

  Future<Map<String, dynamic>> home() async {
    final sections = <Map<String, dynamic>>[];
    await homeStream(
        (title, items) => sections.add({'title': title, 'items': items}));
    return {'sections': sections};
  }

  /// Fill name/author/cover from App API [bookDetail] (covers via [wenku8CoverUrl]).
  /// All aids are fetched concurrently (no concurrency cap).
  Future<List<Map<String, dynamic>>> _enrichAids(List<String> aids) async {
    if (aids.isEmpty) return [];
    return Future.wait(aids.map((aid) async {
      try {
        final info = await bookDetail(aid);
        final author = '${info['author_raw'] ?? info['author'] ?? ''}';
        return {
          'aid': aid,
          'name': '${info['name'] ?? ''}',
          'author': author,
          'author_raw': author,
          'cover': '${info['cover'] ?? ''}'.isNotEmpty
              ? '${info['cover']}'
              : wenku8CoverUrl(aid),
          'status': '${info['status'] ?? ''}',
          'intro': '${info['intro'] ?? ''}',
        };
      } catch (e) {
        Log.warning('Wenku8', 'enrich aid=$aid: $e');
        return {
          'aid': aid,
          'name': '小说_$aid',
          'author': '',
          'author_raw': '',
          'cover': wenku8CoverUrl(aid),
        };
      }
    }));
  }

  /// Search via App API.
  ///
  /// - `tag`: `searchtype=tags` (real tag filter; same as website tags.php)
  /// - `mixed` / default: articlename + author merge (MewX homepage)
  /// - `articlename`: title-only
  /// - `author`: author-only (detail author chip)
  ///
  /// Note: `searchtype=tag` (singular) is *not* a tag filter — same as
  /// articlename. Must use plural `tags`.
  Future<Map<String, dynamic>> search(
    String keyword,
    String type,
    int page,
  ) async {
    final key = Uri.encodeQueryComponent(keyword);
    Future<List<Map<String, dynamic>>> one(String apiType) async {
      final xml = await _appApi(
        'action=search&searchtype=$apiType&searchkey=$key&t=0',
      );
      if (xml.trim() == '19' || xml.trim().isEmpty) return [];
      return _parseNovelListItems(xml);
    }

    late final List<Map<String, dynamic>> all;
    if (type == 'tag') {
      all = await one('tags');
    } else if (type == 'author') {
      all = await one('author');
    } else if (type == 'articlename') {
      all = await one('articlename');
    } else {
      // mixed (default): same merge order as MewX SearchResultActivity
      final byTitle = await one('articlename');
      final byAuthor = await one('author');
      final authorAids = {
        for (final e in byAuthor) e['aid']?.toString() ?? '',
      }..remove('');
      all = [
        for (final e in byTitle)
          if (!authorAids.contains(e['aid']?.toString())) e,
        ...byAuthor,
      ];
    }

    for (final item in all) {
      if ((item['name'] as String?)?.isNotEmpty == true) continue;
      final aid = item['aid']?.toString() ?? '';
      if (aid.isEmpty) continue;
      try {
        final infoXml = await _appApi('action=book&do=info&aid=$aid&t=0');
        item['name'] = _xmlDataValue(infoXml, 'Title');
        final author = _xmlDataAttr(infoXml, 'Author', 'value');
        if (author.isNotEmpty) {
          item['author'] = author;
          item['author_raw'] = author;
        }
      } catch (_) {}
    }

    final total = all.length;
    final maxPage =
        total == 0 ? 1 : ((total + _searchPageSize - 1) ~/ _searchPageSize);
    final start = (page - 1) * _searchPageSize;
    final slice = start >= total
        ? <Map<String, dynamic>>[]
        : all.sublist(start, min(start + _searchPageSize, total));
    return {
      'type': type,
      'keyword': keyword,
      'page': page,
      'pager_max': maxPage,
      'max_page': maxPage,
      'items': slice,
    };
  }

  String? _extractAid(String href) {
    final book = RegExp(r'/book/(\d+)\.htm').firstMatch(href);
    if (book != null) return book.group(1);
    final novel = RegExp(r'/novel/\d+/(\d+)/').firstMatch(href);
    if (novel != null) return novel.group(1);
    final m = RegExp(r'(\d+)').allMatches(href).toList();
    if (m.isEmpty) return null;
    return m.last.group(1);
  }

  Future<Map<String, dynamic>> bookDetail(String aid) async {
    if (_bookCache.containsKey(aid)) return Map.from(_bookCache[aid]!);

    final metaXml = await _appApi('action=book&do=meta&aid=$aid&t=0');
    final introText = await _appApi('action=book&do=intro&aid=$aid&t=0');

    final name = _xmlDataValue(metaXml, 'Title');
    final author = _xmlDataAttr(metaXml, 'Author', 'value');
    final status = _xmlDataAttr(metaXml, 'BookStatus', 'value');
    final updateTime = _xmlDataAttr(metaXml, 'LastUpdate', 'value');
    final tags = _xmlDataAttr(metaXml, 'Tags', 'value');
    final intro = introText.trim();

    // Only fields consumed by _loadBookInfo / cards. No PressId/分类.
    final data = <String, dynamic>{
      'aid': aid,
      'name': name.isEmpty ? '未知书名' : name,
      'author_raw': author,
      'status': status,
      'update_time': updateTime.isEmpty ? null : updateTime,
      'cover': wenku8CoverUrl(aid),
      'intro': intro,
      'tags': tags.isEmpty ? null : tags,
    };

    _bookCache[aid] = Map.from(data);
    return data;
  }

  Future<Map<String, dynamic>> catalog(String aid) async {
    if (_catalogCache.containsKey(aid)) {
      return _catalogSummary(_catalogCache[aid]!);
    }
    final xml = await _appApi('action=book&do=list&aid=$aid&t=0');
    final catalog = <String, dynamic>{
      'aid': aid,
      'title': '小说_$aid',
      'volumes': <Map<String, dynamic>>[],
    };

    // Prefer meta title if cached.
    final cached = _bookCache[aid];
    if (cached != null && (cached['name'] as String?)?.isNotEmpty == true) {
      catalog['title'] = cached['name'];
    }

    final volRe = RegExp(
      r'''<volume\s+vid=["'](\d+)["']>([\s\S]*?)</volume>''',
      caseSensitive: false,
    );
    for (final vm in volRe.allMatches(xml)) {
      final block = vm.group(2)!;
      final volNameM =
          RegExp(r'<!\[CDATA\[([\s\S]*?)\]\]>').firstMatch(block);
      // Volume CDATA is before first <chapter>; take text before <chapter.
      var volName = '';
      final beforeChap =
          block.split(RegExp(r'<chapter', caseSensitive: false)).first;
      final cdata =
          RegExp(r'<!\[CDATA\[([\s\S]*?)\]\]>').firstMatch(beforeChap);
      volName = cleanText(cdata?.group(1) ?? volNameM?.group(1) ?? '');
      if (volName.isEmpty) {
        volName = '卷${(catalog['volumes'] as List).length + 1}';
      }

      final chapters = <Map<String, dynamic>>[];
      final chapRe = RegExp(
        r'''<chapter\s+cid=["'](\d+)["']><!\[CDATA\[([\s\S]*?)\]\]></chapter>''',
        caseSensitive: false,
      );
      var seq = 0;
      for (final cm in chapRe.allMatches(block)) {
        seq++;
        chapters.add({
          'seq': seq,
          'title': cleanText(cm.group(2) ?? ''),
          'cid': cm.group(1)!,
        });
      }
      if (chapters.isEmpty) continue;
      (catalog['volumes'] as List).add({
        'vol_num': (catalog['volumes'] as List).length + 1,
        'name': volName,
        'chapters': chapters,
      });
    }

    if ((catalog['volumes'] as List).isEmpty) {
      throw Exception('目录为空');
    }
    _catalogCache[aid] = catalog;
    return _catalogSummary(catalog);
  }

  Map<String, dynamic> _catalogSummary(Map<String, dynamic> catalog) {
    final volumes = <Map<String, dynamic>>[];
    for (final vol in catalog['volumes'] as List) {
      final v = Map<String, dynamic>.from(vol as Map);
      volumes.add({
        'vol_num': v['vol_num'],
        'name': v['name'],
        'chapters': [
          for (final c in (v['chapters'] as List))
            {'seq': c['seq'], 'title': c['title']},
        ],
      });
    }
    return {
      'aid': catalog['aid'],
      'title': catalog['title'],
      'volume_count': volumes.length,
      'chapter_count':
          volumes.fold<int>(0, (n, v) => n + (v['chapters'] as List).length),
      'volumes': volumes,
    };
  }

  Future<Map<String, dynamic>> chapter(
    String aid,
    int volNum,
    int chapNum,
  ) async {
    var catalog = _catalogCache[aid];
    if (catalog == null) {
      await this.catalog(aid);
      catalog = _catalogCache[aid];
    }
    if (catalog == null) throw Exception('目录不可用');
    Map? chap;
    Map? vol;
    for (final v in catalog['volumes'] as List) {
      if (v['vol_num'] == volNum) {
        vol = v as Map;
        for (final c in v['chapters'] as List) {
          if (c['seq'] == chapNum) {
            chap = c as Map;
            break;
          }
        }
        break;
      }
    }
    if (chap == null || vol == null) throw Exception('章节不存在');
    final cid = chap['cid'].toString();
    final raw = await _appApi('action=book&do=text&aid=$aid&cid=$cid&t=0');
    // Match MewX OldNovelContentParser — not a homemade blank/page-number filter.
    final segments = parseWenku8NovelContent(raw);
    final images = <String>[
      for (final s in segments)
        if (s.startsWith('http://') || s.startsWith('https://')) s,
    ];

    return {
      'images': images,
      'content': segments.join('\n'),
    };
  }
}
