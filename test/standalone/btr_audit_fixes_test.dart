// BTR 深度审计修复回归测试
//
// 覆盖本次审计修复的 6 项核心行为：
// 1. CdnPool.success(url, 0.0) 不稀释已有测速值，也不计入粘性低速熔断；
// 2. CdnRacer.reset() 会递增代际，使旧在途 raceThroughput() 无法覆写新缓存；
// 3. CdnRacer.raceThroughput() 预算到期后不会继续派发幽灵探测请求；
// 4. MultiRangeDownloader.probeHead 在 preferredGroup == CdnGroup.overseas 时不会探测大陆节点；
// 5. BtrProxyServer 在 probeHead 遇到 RangeNotSupportedException（上游返回 200 OK）时降级为透传而非 302，且二次请求直接透传不再重复探测；
// 6. _fetchPrimerByte 在上游忽略 Range 返回 200 OK 大响应体时不缓冲 OOM，安全让路 302。

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import 'btr/cdn_pool.dart';
import 'btr/cdn_racer.dart';
import 'btr/multi_range_downloader.dart';
import 'btr/proxy_server.dart';
import 'btr/range_core.dart';
import 'btr/sidx_parser.dart';

class _GroupRecordingHttpOverrides extends HttpOverrides {
  final Set<String> seenHosts = {};
  final Uint8List payload;

  _GroupRecordingHttpOverrides(this.payload);

  @override
  HttpClient createHttpClient(SecurityContext? context) {
    return _FakeHttpClient(this);
  }
}

class _FakeHttpClient implements HttpClient {
  final _GroupRecordingHttpOverrides parent;
  _FakeHttpClient(this.parent);

  @override
  Future<HttpClientRequest> getUrl(Uri url) async {
    parent.seenHosts.add(url.host.toLowerCase());
    return _FakeHttpClientRequest(url, parent.payload);
  }

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) => getUrl(url);

  @override
  noSuchMethod(Invocation invocation) => null;
}

class _FakeHttpClientRequest implements HttpClientRequest {
  final Uri uri;
  final Uint8List payload;
  final _headers = _FakeHttpHeaders();

  _FakeHttpClientRequest(this.uri, this.payload);

  @override
  HttpHeaders get headers => _headers;

  @override
  bool followRedirects = true;

  @override
  int maxRedirects = 5;

  @override
  void abort([Object? exception, StackTrace? stackTrace]) {}

  @override
  Future<HttpClientResponse> close() async {
    final range = RangeCore.parseRangeHeader(
      _headers.value(HttpHeaders.rangeHeader),
    );
    final start = range?.start ?? 0;
    final end = (range?.end ?? (payload.length - 1)).clamp(0, payload.length - 1);
    final slice = payload.sublist(start, end + 1);
    return _FakeHttpClientResponse(
      statusCode: HttpStatus.partialContent,
      contentRange: 'bytes $start-$end/${payload.length}',
      body: slice,
    );
  }

  @override
  noSuchMethod(Invocation invocation) => null;
}

class _FakeHttpHeaders implements HttpHeaders {
  final Map<String, String> _map = {};

  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {
    _map[name.toLowerCase()] = value.toString();
  }

  @override
  String? value(String name) => _map[name.toLowerCase()];

  @override
  noSuchMethod(Invocation invocation) => null;
}

class _FakeHttpClientResponse extends Stream<List<int>>
    implements HttpClientResponse {
  @override
  final int statusCode;
  @override
  String get reasonPhrase => 'Partial Content';
  final Uint8List body;
  final _headers = _FakeHttpHeaders();

  _FakeHttpClientResponse({
    required this.statusCode,
    required String contentRange,
    required this.body,
  }) {
    _headers.set(HttpHeaders.contentRangeHeader, contentRange);
    _headers.set(HttpHeaders.contentLengthHeader, body.length);
  }

  @override
  HttpHeaders get headers => _headers;

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int> event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) {
    return Stream<List<int>>.value(body).listen(
      onData,
      onError: onError,
      onDone: onDone,
      cancelOnError: cancelOnError,
    );
  }

  @override
  noSuchMethod(Invocation invocation) => null;
}

void main() {
  group('BTR 审计修复回归测试', () {
    test('1. CdnPool.success(url, 0.0) 保留历史速率且不触发粘性低速计数', () {
      const url = 'https://upos-sz-mirroraliov.bilivideo.com/upgcxcode/1.m4s?bw=4000000';
      final pool = CdnPool(
        originalUrls: const [url],
        preferredGroup: CdnGroup.overseas,
      );

      const initialBps = 2.5 * 1024 * 1024;
      pool.success(url, initialBps);
      pool.setStickyUrl(url);
      expect(pool.getSpeed(url), closeTo(initialBps, 1.0));
      expect(pool.stickyLowSpeedStrikes, 0);

      // 连续 3 次元数据探测成功（bps == 0）
      pool
        ..success(url, 0.0)
        ..success(url, 0.0)
        ..success(url, 0.0);

      expect(pool.getSpeed(url), closeTo(initialBps, 1.0));
      expect(pool.stickyLowSpeedStrikes, 0);
      expect(pool.stickyUrl, url);
    });

    test('2. CdnRacer.reset() 递增代际后，旧在途竞速结果不得覆写新缓存', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      final chunk = Uint8List.fromList(List.filled(16 * 1024, 0x41));
      server.listen((req) async {
        req.response.statusCode = HttpStatus.partialContent;
        req.response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes 0-65535/65536',
        );
        for (var i = 0; i < 4; i++) {
          req.response.add(chunk);
          await req.response.flush();
          await Future.delayed(const Duration(milliseconds: 50));
        }
        await req.response.close();
      });

      final racer = CdnRacer(
        maxCandidates: 1,
        probeBudgetMs: 1000,
        maxParallel: 1,
      );
      addTearDown(racer.reset);

      final host = '127.0.0.1:${server.port}';
      final raceFuture = racer.raceThroughput(
        candidates: [host],
        sampleUrl: 'http://$host/video.m4s',
        group: 'overseas',
      );

      // 竞速过程中切视频 reset 并写入新视频缓存
      await Future.delayed(const Duration(milliseconds: 30));
      racer.reset();
      final newWinner = CdnRaceResult(
        host: 'new-video.bilivideo.com',
        bytesPerSec: 9.0 * 1024 * 1024,
        measuredAtMs: DateTime.now().millisecondsSinceEpoch,
        candidateCount: 1,
        group: 'overseas',
      );
      racer.cached = newWinner;

      final staleResult = await raceFuture;
      expect(staleResult, isNull);
      expect(racer.cached?.host, 'new-video.bilivideo.com');
    });

    test('3. CdnRacer 预算到期后不再派发幽灵探测请求', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      var requestCount = 0;
      server.listen((req) async {
        requestCount++;
        // 故意挂起超过 probeBudgetMs
        await Future.delayed(const Duration(milliseconds: 450));
        try {
          req.response.statusCode = HttpStatus.partialContent;
          req.response.headers.set(
            HttpHeaders.contentRangeHeader,
            'bytes 0-65535/65536',
          );
          req.response.add(Uint8List(64 * 1024));
          await req.response.close();
        } catch (_) {}
      });

      final racer = CdnRacer(
        maxCandidates: 4,
        probeBudgetMs: 180,
        maxParallel: 1,
      );
      addTearDown(racer.reset);

      final host = '127.0.0.1:${server.port}';
      final res = await racer.raceThroughput(
        candidates: [host, host, host, host],
        sampleUrl: 'http://$host/video.m4s',
        group: 'overseas',
      );
      expect(res, isNull);
      final countAtBudgetEnd = requestCount;
      expect(countAtBudgetEnd, 1);

      // 等挂起请求返回后确认没有继续调度第 2/3/4 个候选
      await Future.delayed(const Duration(milliseconds: 400));
      expect(requestCount, countAtBudgetEnd);
    });

    test('4. probeHead 在手选海外组时不会探测大陆节点', () async {
      final payload = Uint8List.fromList(List.filled(64 * 1024, 0x55));
      final fakeOverrides = _GroupRecordingHttpOverrides(payload);
      final downloader = MultiRangeDownloader(
        concurrency: 4,
        httpClient: _FakeHttpClient(fakeOverrides),
      );
      final pool = CdnPool(
        originalUrls: const [
          'https://upos-sz-mirroraliov.bilivideo.com/upgcxcode/test.m4s?bw=4000000',
        ],
        preferredGroup: CdnGroup.overseas,
      );

      final res = await downloader.probeHead(
        start: 0,
        end: payload.length - 1,
        pool: pool,
        token: CancellationToken(),
      );
      expect(res.headBytes.length, payload.length);
      expect(fakeOverrides.seenHosts, isNotEmpty);
      for (final h in fakeOverrides.seenHosts) {
        expect(
          RangeCore.mainlandHosts.contains(h),
          isFalse,
          reason: '手选海外组时不应探测大陆节点: $h',
        );
      }
    });

    test('5. probeHead 遇到上游 200 OK（忽略 Range）时降级透传而非 302', () async {
      final payload = Uint8List.fromList(
        List.generate(8 * 1024, (i) => (i * 7 + 3) & 0xFF),
      );
      final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => upstream.close(force: true));

      var upstreamHits = 0;
      upstream.listen((req) async {
        upstreamHits++;
        req.response.statusCode = HttpStatus.ok;
        req.response.headers.set(HttpHeaders.contentLengthHeader, payload.length);
        req.response.add(payload);
        await req.response.close();
      });

      final server = BtrProxyServer.instance;
      server.resetForNewVideo();
      server.cdnRaceEnabled = false;
      await server.ensureStarted();
      addTearDown(() => server.stop(force: true));

      final targetUrl = 'http://127.0.0.1:${upstream.port}/no_range.m4s';
      final proxyUrl = server.buildProxyUrl(targetUrl, threads: 4, kind: 'video');

      final client = HttpClient();
      addTearDown(() => client.close(force: true));

      // 第 1 次请求：probeHead 抛出 RangeNotSupportedException 后必须降级透传返回 200
      final req1 = await client.getUrl(Uri.parse(proxyUrl));
      req1.followRedirects = false;
      req1.headers.set(HttpHeaders.rangeHeader, 'bytes=0-${payload.length - 1}');
      final resp1 = await req1.close();
      final body1 = await resp1.fold<BytesBuilder>(
        BytesBuilder(),
        (b, d) => b..add(d),
      );
      expect(resp1.statusCode, HttpStatus.ok);
      expect(body1.toBytes(), payload);

      // 第 2 次请求：应直接命中 _rangeUnsupportedUrls 走单连接透传（仅新增 1 次上游请求）
      final hitsBeforeSecond = upstreamHits;
      final req2 = await client.getUrl(Uri.parse(proxyUrl));
      req2.followRedirects = false;
      req2.headers.set(HttpHeaders.rangeHeader, 'bytes=0-${payload.length - 1}');
      final resp2 = await req2.close();
      final body2 = await resp2.fold<BytesBuilder>(
        BytesBuilder(),
        (b, d) => b..add(d),
      );
      expect(resp2.statusCode, HttpStatus.ok);
      expect(body2.toBytes(), payload);
      expect(upstreamHits - hitsBeforeSecond, 1);
    });

    test('6. 首响应超时后 _fetchPrimerByte 遇 200 OK 大响应体不缓冲 OOM 并安全 302 让路', () async {
      final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => upstream.close(force: true));

      upstream.listen((req) async {
        final range = req.headers.value(HttpHeaders.rangeHeader);
        if (range == 'bytes=0-0') {
          // 顶头探测：故意忽略 Range 返回 200 OK + 超大伪造体
          req.response.statusCode = HttpStatus.ok;
          req.response.headers.set(
            HttpHeaders.contentLengthHeader,
            512 * 1024 * 1024,
          );
          req.response.add(Uint8List(64 * 1024));
          await req.response.flush();
          await Future.delayed(const Duration(seconds: 2));
          try {
            await req.response.close();
          } catch (_) {}
          return;
        }
        // probeHead 探测：挂起触发 firstResponseDeadline 超时
        await Future.delayed(const Duration(seconds: 3));
        try {
          req.response.statusCode = HttpStatus.gatewayTimeout;
          await req.response.close();
        } catch (_) {}
      });

      final server = BtrProxyServer.instance;
      server.resetForNewVideo();
      server.cdnRaceEnabled = false;
      await server.ensureStarted();
      addTearDown(() => server.stop(force: true));

      final targetUrl = 'http://127.0.0.1:${upstream.port}/slow_200.m4s';
      final proxyUrl = server.buildProxyUrl(targetUrl, threads: 4, kind: 'video');

      final client = HttpClient();
      addTearDown(() => client.close(force: true));

      final req = await client.getUrl(Uri.parse(proxyUrl));
      req.followRedirects = false;
      req.headers.set(HttpHeaders.rangeHeader, 'bytes=0-');
      final resp = await req.close().timeout(const Duration(seconds: 6));
      await resp.drain<void>();

      expect(resp.statusCode, HttpStatus.found);
      expect(resp.headers.value(HttpHeaders.locationHeader), targetUrl);
    });

    test('7. attempt() 拒绝超出 piece.end 的超长 206 Content-Range 响应', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      server.listen((req) async {
        req.response.statusCode = HttpStatus.partialContent;
        // 故意返回超出请求 0-1023 的区间（0-4095）
        req.response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes 0-4095/8192',
        );
        req.response.headers.set(HttpHeaders.contentLengthHeader, 4096);
        req.response.add(Uint8List(4096));
        await req.response.close();
      });

      final url = 'http://127.0.0.1:${server.port}/overlong.m4s';
      final pool = CdnPool(originalUrls: [url]);
      final downloader = MultiRangeDownloader(concurrency: 2);
      const piece = RangePiece(index: 0, start: 0, end: 1023, length: 1024);

      await expectLater(
        () => downloader.attempt(
          piece: piece,
          url: url,
          token: CancellationToken(),
          pool: pool,
        ),
        throwsA(isA<HttpException>()),
      );
    });

    test('8. BtrProxyServer.rerace() 手动重竞速解除自动退避并实际发包探测', () async {
      final cdn = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => cdn.close(force: true));

      var hits = 0;
      final payload = Uint8List.fromList(List.filled(64 * 1024, 0x33));
      cdn.listen((req) async {
        hits++;
        req.response.statusCode = HttpStatus.partialContent;
        req.response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes 0-${payload.length - 1}/${payload.length}',
        );
        req.response.headers.set(HttpHeaders.contentLengthHeader, payload.length);
        req.response.add(payload);
        await req.response.close();
      });

      final server = BtrProxyServer.instance;
      server.resetForNewVideo();
      final host = '127.0.0.1:${cdn.port}';
      server.cdnCandidates = [host];
      server.lastSampleUrl = 'http://$host/sample.m4s';
      server.lastGroup = 'overseas';

      // 先连续失败触发 60s 退避期
      await server.racer.raceThroughput(
        candidates: const [],
        sampleUrl: server.lastSampleUrl!,
        group: 'overseas',
      );
      await server.racer.raceThroughput(
        candidates: const [],
        sampleUrl: server.lastSampleUrl!,
        group: 'overseas',
      );
      expect(server.racer.isBackoffActive, isTrue);

      final res = await server.rerace();
      expect(res.outcome, CdnRaceOutcome.ok);
      expect(res.result?.host, host);
      expect(hits, greaterThan(0));
      expect(server.racer.isBackoffActive, isFalse);
    });

    test('9. CdnRacer.raceThroughput() 途中调用 reset() 立即退出而非干等预算超时', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      server.listen((req) async {
        req.response.statusCode = HttpStatus.partialContent;
        req.response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes 0-65535/65536',
        );
        req.response.add(Uint8List(16 * 1024));
        await req.response.flush();
        await Future.delayed(const Duration(milliseconds: 120));
        try {
          req.response.add(Uint8List(48 * 1024));
          await req.response.close();
        } catch (_) {}
      });

      final racer = CdnRacer(
        maxCandidates: 1,
        probeBudgetMs: 2000,
        maxParallel: 1,
      );
      addTearDown(racer.reset);

      final host = '127.0.0.1:${server.port}';
      final sw = Stopwatch()..start();
      final raceFuture = racer.raceThroughput(
        candidates: [host],
        sampleUrl: 'http://$host/video.m4s',
        group: 'overseas',
      );

      await Future.delayed(const Duration(milliseconds: 40));
      racer.reset();
      final res = await raceFuture;
      sw.stop();

      expect(res, isNull);
      expect(
        sw.elapsedMilliseconds,
        lessThan(1000),
        reason: 'reset() 后应在首个完成回调立即退出，不应等到 2000ms 预算耗尽',
      );
    });

    test('10. SidxParser.parseSidx 拦截 version 1 的 64 位整数溢出并返回 null', () {
      // 构造 44 字节 sidx v1 box，earliest_presentation_time 高 32 位设为 0x80000000
      final bytes = Uint8List(44);
      final view = ByteData.sublistView(bytes);
      view.setUint32(0, 44); // boxSize
      bytes[4] = 0x73; // 's'
      bytes[5] = 0x69; // 'i'
      bytes[6] = 0x64; // 'd'
      bytes[7] = 0x78; // 'x'
      view.setUint8(8, 1); // version = 1
      view.setUint32(12, 1); // reference_ID
      view.setUint32(16, 1000); // timescale
      view.setUint32(20, 0x80000000); // earliest_presentation_time high (overflow)
      view.setUint32(24, 0); // earliest_presentation_time low
      view.setUint32(28, 0); // first_offset high
      view.setUint32(32, 0); // first_offset low
      view.setUint16(36, 0); // reserved
      view.setUint16(38, 1); // reference_count
      view.setUint32(40, 1024); // partial entry

      expect(SidxParser.parseSidx(bytes, 0), isNull);
    });

    test('11. isRelayUrl / isSwappableUposUrl 拦截 mcdn 与 /v1/resource/ 并不污染 applyRacerHint', () {
      const mcdnUrl =
          'https://xy123x.mcdn.bilivideo.cn:4483/v1/resource/12345.m4s?os=mcdn&deadline=9999999999';
      const akamaiUrl =
          'https://upos-hz-mirrorakam.akamaized.net/upgcxcode/01/video.m4s?hdnts=abc';
      const normalUrl =
          'https://upos-sz-mirrorcos.bilivideo.com:4483/upgcxcode/01/video.m4s?deadline=9999999999';

      expect(CdnPool.isRelayUrl(mcdnUrl), isTrue);
      expect(CdnPool.isSwappableUposUrl(mcdnUrl), isFalse);
      expect(CdnPool.isSwappableUposUrl(akamaiUrl), isFalse);
      expect(CdnPool.isSwappableUposUrl(normalUrl), isTrue);

      final akamaiPool = CdnPool(originalUrls: [akamaiUrl]);
      akamaiPool.applyRacerHint('upos-sz-mirrorali.bilivideo.com', 5 * 1024 * 1024);
      expect(akamaiPool.hasRacerHint, isFalse);

      final mcdnPool = CdnPool(originalUrls: [mcdnUrl]);
      mcdnPool.applyRacerHint('upos-sz-mirrorali.bilivideo.com', 5 * 1024 * 1024);
      expect(mcdnPool.hasRacerHint, isFalse);
    });

    test('12. CdnRacer 跨分组竞速不受旧分组迟滞阻挡', () async {
      final serverFast = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final serverSlow = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() async {
        await serverFast.close(force: true);
        await serverSlow.close(force: true);
      });

      final payload = Uint8List(64 * 1024);
      serverFast.listen((req) async {
        req.response.statusCode = HttpStatus.partialContent;
        req.response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes 0-${payload.length - 1}/${payload.length}',
        );
        req.response.headers.contentLength = payload.length;
        req.response.add(payload);
        await req.response.close();
      });
      serverSlow.listen((req) async {
        req.response.statusCode = HttpStatus.partialContent;
        req.response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes 0-${payload.length - 1}/${payload.length}',
        );
        req.response.headers.contentLength = payload.length;
        await Future<void>.delayed(const Duration(milliseconds: 50));
        req.response.add(payload);
        await req.response.close();
      });

      final racer = CdnRacer(
        ttlMs: 300000,
        hysteresisFactor: 1.2,
      );
      final res1 = await racer.raceThroughput(
        candidates: ['127.0.0.1:${serverFast.port}'],
        sampleUrl: 'http://127.0.0.1:${serverFast.port}/video.m4s',
        group: 'overseas',
      );
      expect(res1?.group, equals('overseas'));

      // 切换分组为 mainland，即使新节点更慢也必须更新缓存而不是被旧分组迟滞拦截
      final res2 = await racer.raceThroughput(
        candidates: ['127.0.0.1:${serverSlow.port}'],
        sampleUrl: 'http://127.0.0.1:${serverSlow.port}/video.m4s',
        group: 'mainland',
      );
      expect(res2?.group, equals('mainland'));
      expect(res2?.host, equals('127.0.0.1:${serverSlow.port}'));
    });

    test('13. probeHead 单次瞬时失败不会重复计分永久封禁节点', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((req) async {
        req.response.statusCode = HttpStatus.internalServerError;
        await req.response.close();
      });

      final url = 'http://127.0.0.1:${server.port}/video.m4s';
      final pool = CdnPool(originalUrls: [url]);
      final downloader = MultiRangeDownloader();
      final token = CancellationToken();

      try {
        await downloader.probeHead(
          start: 0,
          end: 1023,
          pool: pool,
          token: token,
        );
      } catch (_) {}

      // strikeLimit == 2；仅一次失败不得直接触发永久封禁
      expect(pool.banList.allows(url), isTrue);
    });

    test('14. 起播异常（非取消）仍能触发 302 直链让路而非 502', () async {
      final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => upstream.close(force: true));
      upstream.listen((req) async {
        req.response.statusCode = HttpStatus.forbidden;
        await req.response.close();
      });

      final server = BtrProxyServer.instance;
      await server.ensureStarted();
      addTearDown(() => server.stop(force: true));

      final targetUrl = 'http://127.0.0.1:${upstream.port}/video.m4s';
      final proxyUrl = server.buildProxyUrl(
        targetUrl,
        threads: 2,
        kind: 'video',
        group: 'auto',
      );

      final client = HttpClient();
      addTearDown(() => client.close(force: true));
      final req = await client.getUrl(Uri.parse(proxyUrl))
        ..followRedirects = false;
      req.headers.set(HttpHeaders.rangeHeader, 'bytes=0-1023');
      final resp = await req.close();
      await resp.drain<void>();

      expect(resp.statusCode, equals(HttpStatus.found));
      expect(resp.headers.value(HttpHeaders.locationHeader), equals(targetUrl));
    });

    test('15. 顶头 1 字节兜底遇到单字节请求时不发送反向 Range (bytes=(end+1)-end)', () async {
      var sawInvalidRange = false;
      final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => upstream.close(force: true));
      upstream.listen((req) async {
        final range = req.headers.value(HttpHeaders.rangeHeader) ?? '';
        final m = RegExp(r'bytes=(\d+)-(\d+)').firstMatch(range);
        if (m != null) {
          final s = int.parse(m.group(1)!);
          final e = int.parse(m.group(2)!);
          if (s > e) {
            sawInvalidRange = true;
            req.response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
            await req.response.close();
            return;
          }
        }
        if (range == 'bytes=0-0') {
          req.response.statusCode = HttpStatus.partialContent;
          req.response.headers.set(HttpHeaders.contentRangeHeader, 'bytes 0-0/100');
          req.response.headers.contentLength = 1;
          req.response.add([0x42]);
          await req.response.close();
          return;
        }
        await Future<void>.delayed(const Duration(milliseconds: 2200));
        req.response.statusCode = HttpStatus.partialContent;
        req.response.headers.set(HttpHeaders.contentRangeHeader, 'bytes 0-0/100');
        req.response.headers.contentLength = 1;
        req.response.add([0x42]);
        await req.response.close();
      });

      final server = BtrProxyServer.instance;
      await server.ensureStarted();
      addTearDown(() => server.stop(force: true));

      final targetUrl = 'http://127.0.0.1:${upstream.port}/single_byte.m4s';
      final proxyUrl = server.buildProxyUrl(
        targetUrl,
        threads: 2,
        kind: 'video',
        group: 'auto',
      );

      final client = HttpClient();
      addTearDown(() => client.close(force: true));
      final req = await client.getUrl(Uri.parse(proxyUrl));
      req.headers.set(HttpHeaders.rangeHeader, 'bytes=0-0');
      final resp = await req.close();
      final body = await resp.fold<List<int>>([], (a, b) => a..addAll(b));

      expect(sawInvalidRange, isFalse);
      expect(resp.statusCode, equals(HttpStatus.partialContent));
      expect(body, equals([0x42]));
    });
  });
}
