import 'dart:async';
import 'dart:io';

/// Dynamic origin discovery + DNS pinning for `www.wenku8.net`.
///
/// Why: the wenku8 origin (a plain nginx PHP site) is reachable without
/// Cloudflare — the sibling domains `wenku8.com` / `api.wenku8.com` /
/// `wap.wenku8.com` carry the origin's A records directly. The Cloudflare
/// edge in front of `www.wenku8.net` challenges by IP reputation, so on a
/// flagged egress IP the edge path is unusable no matter what UA is sent.
/// Pinning `www.wenku8.net` to the origin IP removes Cloudflare from the
/// request path entirely (SNI, Host and certificate validation stay on
/// `www.wenku8.net`, so this is invisible to the HTTP layer).
///
/// Safety: a candidate IP is only pinned after a TLS probe that (a) performs
/// the handshake with SNI/cert validation for `www.wenku8.net`, and (b)
/// receives an origin-shaped 200 (nginx, no Cloudflare markers) — if the
/// sibling domains ever move behind Cloudflare themselves, their A records
/// resolve to edge IPs and the probe fails, leaving the app on the normal
/// DNS path (the pin is simply absent).
///
/// The pin covers every request to `www.wenku8.net` (homepage scraping and
/// the captcha-free WAP register/login) made through [AppDio]; the v2 API
/// host and the image CDN are untouched.
class Wenku8OriginPin {
  Wenku8OriginPin._();

  /// Self-contained logger: never depends on the app's Log pipeline (whose
  /// file sink can throw on some Android storage setups) and never lets a
  /// logging failure kill the ensure() chain.
  static void _log(String title, String content) {
    try {
      // ignore: avoid_print
      print('$title: $content');
    } catch (_) {}
  }

  static const _discoverHosts = <String>[
    'wenku8.com',
    'api.wenku8.com',
    'wap.wenku8.com',
  ];
  static const _pinHost = 'www.wenku8.net';
  static const _refreshInterval = Duration(hours: 6);
  static const _minRetryGap = Duration(seconds: 60);
  static const _connectTimeout = Duration(seconds: 10);
  static const _responseTimeout = Duration(seconds: 15);

  /// Validated origin IP; `null` = no pin, requests use normal DNS.
  static String? _ip;

  static bool _busy = false;
  static DateTime _lastAttempt = DateTime.fromMillisecondsSinceEpoch(0);
  static Timer? _refreshTimer;

  /// Whether requests to [_pinHost] currently bypass Cloudflare.
  static bool get pinned => _ip != null;

  /// DNS override map for the rhttp adapter; empty when unpinned.
  static Map<String, List<String>> overrides() {
    final ip = _ip;
    return ip == null ? const <String, List<String>>{} : <String, List<String>>{
      _pinHost: <String>[ip],
    };
  }

  /// Discover, validate and (on success) pin the origin. Idempotent and
  /// self-throttled: concurrent calls coalesce, repeated calls inside
  /// [_minRetryGap] are dropped unless [force] is set, and a validated pin
  /// is refreshed on a [_refreshInterval] timer.
  static Future<void> ensure({bool force = false}) async {
    _log('Wenku8Origin',
        'ensure enter (busy=$_busy, ip=$_ip, force=$force)');
    if (_busy) return;
    final now = DateTime.now();
    if (!force && _ip != null && now.difference(_lastAttempt) < _refreshInterval) {
      return;
    }
    if (!force && now.difference(_lastAttempt) < _minRetryGap) {
      return;
    }
    _busy = true;
    _lastAttempt = now;
    try {
      final candidate = await _discover();
      _log('Wenku8Origin', 'discovered candidate: $candidate');
      if (candidate == null) {
        if (_ip != null)        _log('Wenku8Origin', 'discovery empty; unpinning');
        _ip = null;
        return;
      }
      if (await _probe(candidate)) {
        if (_ip != candidate) {
          _log('Wenku8Origin', 'pinned $_pinHost -> $candidate (validated)');
        }
        _ip = candidate;
        _refreshTimer ??= Timer.periodic(
            _refreshInterval, (_) => ensure(force: true));
      } else {
        if (_ip != null) {
          _log('Wenku8Origin', 'pin $_ip no longer validates; unpinning');
        }
        _ip = null;
      }
    } catch (e) {
      _log('Wenku8Origin', 'refresh failed: $e');
    } finally {
      _busy = false;
    }
  }

  /// Majority IPv4 across the sibling domains: an address returned by at
  /// least two lookups wins; otherwise the first IPv4 of the primary domain
  /// is tried (the probe is the real authority either way).
  static Future<String?> _discover() async {
    final counts = <String, int>{};
    for (final host in _discoverHosts) {
      try {
        final records = await InternetAddress.lookup(
                host, type: InternetAddressType.IPv4)
            .timeout(const Duration(seconds: 5), onTimeout: () => []);
        _log('Wenku8Origin', 'lookup $host -> '
            '${records.map((r) => r.address).take(2).join(",")}');
        for (final r in records) {
          counts[r.address] = (counts[r.address] ?? 0) + 1;
        }
      } catch (e) {
        _log('Wenku8Origin', 'lookup $host failed: $e');
      }
    }
    if (counts.isEmpty) return null;
    final sorted = counts.entries.toList()
      ..sort((a, b) => b.value.compareTo(a.value));
    return sorted.first.key;
  }

  /// Whole-probe deadline: every internal step is bounded, but the outer
  /// timeout guarantees _probe can never stall ensure() (e.g. a TCP connect
  /// that blackholes on some NAT/TUN combinations).
  static Future<bool> _probe(String ip) {
    return _probeInner(ip).timeout(const Duration(seconds: 20), onTimeout: () {
      _log('Wenku8Origin', 'probe $ip timed out (20s)');
      return false;
    });
  }

  static Future<bool> _probeInner(String ip) async {
    _log('Wenku8Origin', 'probe start -> $ip:443');
    Socket? tls;
    try {
      final task = await Socket.startConnect(ip, 443)
          .timeout(_connectTimeout, onTimeout: () {
        throw TimeoutException('startConnect $ip:443');
      });
      final raw = await task.socket.timeout(_connectTimeout);
      tls = await SecureSocket.secure(raw, host: _pinHost)
          .timeout(_connectTimeout);
      tls.write('GET /robots.txt HTTP/1.1\r\n'
          'Host: $_pinHost\r\n'
          'User-Agent: Mozilla/5.0 (compatible; Googlebot/2.1; '
          '+http://www.google.com/bot.html)\r\n'
          'Connection: close\r\n\r\n');
      final buf = <int>[];
      final done = Completer<void>();
      final sub = tls.listen(buf.addAll, onDone: () {
        if (!done.isCompleted) done.complete();
      }, onError: (Object e) {
        if (!done.isCompleted) done.complete();
      });
      await done.future.timeout(_responseTimeout);
      sub.cancel();
      final head = String.fromCharCodes(buf.take(4096));
      final statusOk = RegExp(r'^HTTP/1\.[01] 200').hasMatch(head);
      final lower = head.toLowerCase();
      final originShaped =
          lower.contains('\r\nserver: nginx') && !lower.contains('cloudflare');
      _log('Wenku8Origin',
          'probe result ip=$ip statusOk=$statusOk originShaped=$originShaped '
          'bytes=${buf.length} head=${head.substring(0, head.length > 80 ? 80 : head.length).replaceAll('\n', ' | ')}');
      return statusOk && originShaped;
    } catch (e) {
      _log('Wenku8Origin', 'probe $ip failed: $e');
      return false;
    } finally {
      try {
        tls?.destroy();
      } catch (_) {}
    }
  }
}
