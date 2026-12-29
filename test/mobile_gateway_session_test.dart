import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:pointycastle/export.dart';
import 'package:fanqie_flutter/services/book_image_fetcher.dart';
import 'package:fanqie_flutter/services/fanqie_mobile_gateway.dart';

const _sharedKeyBytes = [
  172,
  37,
  198,
  125,
  221,
  143,
  56,
  193,
  179,
  122,
  35,
  72,
  130,
  142,
  34,
  46,
];

final _dhPrime = BigInt.parse(
  '24103124269210325885520760221975660748569505485024599426541169419581088316'
  '82612228890093858261341614673227141477904012196503648957050582631942730706'
  '80500922306273474534107340669624601458936165977404102716924945320037872943'
  '41703258437786591981437631937768598695240889401955773461198435453015470437'
  '47207749969763750084308926339295559968882457872412993810129130294592999947'
  '92636526405928464720973038494721168143446471443848852094012745984428885933'
  '6526896320919633919',
);

final _cmPrime = BigInt.parse(
  'ffffffffffffffffc90fdaa22168c234c4c6628b80dc1cd129024e088a67cc74'
  '020bbea63b139b22514a08798e3404ddef9519b3cd3a431b302b0a6df25f1437'
  '4fe1356d6d51c245e485b576625e7ec6f44c42e9a637ed6b0bff5cb6f406b7ed'
  'ee386bfb5a899fa5ae9f24117c4b1fe649286651ece45b3dc2007cb8a163bf05'
  '98da48361c55d39a69163fa8fd24cf5f83655d23dca3ad961c62f356208552bb'
  '9ed529077096966d670c354e4abc9804f1746c08ca237327ffffffffffffffff',
  radix: 16,
);

Uint8List _hexToBytes(String hex) {
  final out = Uint8List(hex.length ~/ 2);
  for (var i = 0; i < out.length; i++) {
    out[i] = int.parse(hex.substring(i * 2, i * 2 + 2), radix: 16);
  }
  return out;
}

Uint8List _bigIntToBytesBE(BigInt value) {
  if (value <= BigInt.zero) return Uint8List(0);
  var hex = value.toRadixString(16);
  if (hex.length.isOdd) hex = '0$hex';
  return _hexToBytes(hex);
}

BigInt _bytesToBigIntBE(List<int> bytes) {
  final sb = StringBuffer();
  for (final b in bytes) {
    sb.write(b.toRadixString(16).padLeft(2, '0'));
  }
  return BigInt.parse(sb.toString(), radix: 16);
}

String _aesEncrypt(List<int> plain, List<int> key) {
  final iv = Uint8List.fromList(List.generate(16, (i) => i + 1));
  final pad = 16 - plain.length % 16;
  final bytes = Uint8List.fromList([...plain, ...List.filled(pad, pad)]);
  final cipher = CBCBlockCipher(AESEngine())
    ..init(true, ParametersWithIV(KeyParameter(Uint8List.fromList(key)), iv));
  final encrypted = Uint8List(bytes.length);
  for (var i = 0; i < bytes.length; i += 16) {
    cipher.processBlock(bytes, i, encrypted, i);
  }
  return base64Encode([...iv, ...encrypted]);
}

Uint8List _aesDecryptRaw(String b64, List<int> key) {
  final raw = base64Decode(b64);
  final iv = Uint8List.sublistView(raw, 0, 16);
  final ct = Uint8List.sublistView(raw, 16);
  final cipher = CBCBlockCipher(AESEngine())
    ..init(false, ParametersWithIV(KeyParameter(Uint8List.fromList(key)), iv));
  final pt = Uint8List(ct.length);
  for (var i = 0; i < ct.length; i += 16) {
    cipher.processBlock(ct, i, pt, i);
  }
  final pad = pt.last;
  return Uint8List.sublistView(pt, 0, pt.length - pad);
}

/// 模拟服务端使用客户端 DH 公钥完成共享密钥派生并加密正文
({String serverPubB64, String encryptedContentB64}) _serverDhEncrypt({
  required String clientHandshakeB64,
  required BigInt prime,
  required List<int> plainBytes,
}) {
  final clientPubBytes = _aesDecryptRaw(clientHandshakeB64, _sharedKeyBytes);
  final clientPub = _bytesToBigIntBE(clientPubBytes);
  // 选取偶数指数确保落在二次剩余子群 (B^q mod p == 1)
  final serverPriv = BigInt.parse('1234567890abcdef1234567890abcdef', radix: 16) *
      BigInt.two;
  final serverPub = BigInt.two.modPow(serverPriv, prime);
  final shared = clientPub.modPow(serverPriv, prime);
  final sharedBytes = _bigIntToBytesBE(shared);
  final aesKey = Uint8List.sublistView(sharedBytes, 0, 32);
  return (
    serverPubB64: base64Encode(_bigIntToBytesBE(serverPub)),
    encryptedContentB64: _aesEncrypt(plainBytes, aesKey),
  );
}

class _Headers extends Fake implements HttpHeaders {
  final values = <String, String>{};
  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) =>
      values[name.toLowerCase()] = value.toString();
  @override
  String? value(String name) => values[name.toLowerCase()];
}

class _Response extends Fake implements HttpClientResponse {
  @override
  final int statusCode;
  final List<int> body;
  final Stream<List<int>>? stream;
  @override
  final int contentLength;
  @override
  final _Headers headers = _Headers();

  _Response(
    Object json, {
    this.statusCode = 200,
    Map<String, String> responseHeaders = const {},
  }) : body = utf8.encode(jsonEncode(json)),
       stream = null,
       contentLength = -1 {
    responseHeaders.forEach((k, v) => headers.set(k, v));
  }

  _Response.stream(
    this.stream, {
    this.contentLength = -1,
    Map<String, String> responseHeaders = const {},
  }) : statusCode = 200,
       body = const [] {
    responseHeaders.forEach((k, v) => headers.set(k, v));
  }

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int>)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => (stream ?? Stream.value(body)).listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );

  @override
  Future<T> fold<T>(T initialValue, T Function(T, List<int>) combine) =>
      (stream ?? Stream.value(body)).fold(initialValue, combine);
}

class _Request extends Fake implements HttpClientRequest {
  @override
  final _Headers headers = _Headers();
  final Future<HttpClientResponse> Function(_Request req) respond;
  final body = <int>[];
  bool aborted = false;
  _Request(this.respond);
  @override
  void add(List<int> data) => body.addAll(data);
  @override
  Future<HttpClientResponse> close() => respond(this);
  @override
  void abort([Object? exception, StackTrace? stackTrace]) => aborted = true;
}

class _Client extends Fake implements HttpClient {
  final Future<HttpClientResponse> Function(Uri uri, bool post, _Request req)
  handler;
  final requests = <Uri>[];
  final allRequests = <_Request>[];

  _Client(this.handler);

  Future<HttpClientRequest> _open(Uri uri, bool post) async {
    requests.add(uri);
    final req = _Request((r) => handler(uri, post, r));
    allRequests.add(req);
    return req;
  }

  @override
  Future<HttpClientRequest> getUrl(Uri url) => _open(url, false);
  @override
  Future<HttpClientRequest> postUrl(Uri url) => _open(url, true);
}

void main() {
  test('主通道 DH 握手解密完整正文并携带正确请求头与插图开关', () async {
    final html =
        '<header><div class="tt-title">第一章</div></header>'
        '<article><p idx="0">${'完整正文，不是网页预览。' * 20}</p></article>';
    final client = _Client((uri, post, req) async {
      expect(post, isFalse);
      expect(uri.host, 'novel.snssdk.com');
      expect(uri.path, '/api/novel/book/reader/content/v1');
      expect(uri.queryParameters['aid'], '13');
      expect(uri.queryParameters['support_image'], '1');
      expect(req.headers.value('x-argus'), isNotEmpty);
      expect(req.headers.value('x-ladon'), isNotEmpty);
      final enc = _serverDhEncrypt(
        clientHandshakeB64: req.headers.value('y')!,
        prime: _dhPrime,
        plainBytes: utf8.encode(html),
      );
      return _Response(
        {
          'code': 0,
          'data': {'content': enc.encryptedContentB64},
        },
        responseHeaders: {'y': enc.serverPubB64, 'c': '1'},
      );
    });

    final gateway = FanqieMobileGateway(client: client);
    final content = await gateway.fetchChapter('chapter-1');
    expect(content, '完整正文，不是网页预览。' * 20);
    expect(client.requests.length, 1);
  });

  test('主通道 DH 加密正文支持 Gzip 负载与插图锚点保留', () async {
    final html =
        '<header><div class="tt-title">序言</div></header>'
        '<article><p>图前<img src="https://p3-novel.byteimg.com/a.png"/>图后</p></article>';
    final client = _Client((uri, post, req) async {
      final enc = _serverDhEncrypt(
        clientHandshakeB64: req.headers.value('y')!,
        prime: _dhPrime,
        plainBytes: gzip.encode(utf8.encode(html)),
      );
      return _Response(
        {
          'code': 0,
          'data': {'content': enc.encryptedContentB64},
        },
        responseHeaders: {'y': enc.serverPubB64, 'c': '1'},
      );
    });

    final document = await FanqieMobileGateway(
      client: client,
    ).fetchChapterDocument('illustrated');
    expect(document, isNotNull);
    expect(document!.text, '图前图后');
    expect(document.images.single.offset, 2);
    expect(
      document.images.single.source,
      'https://p3-novel.byteimg.com/a.png',
    );
  });

  test('响应声明加密但缺少服务端公钥时绝不将密文作为正文返回', () async {
    final client = _Client(
      (uri, post, req) async => _Response(
        {
          'code': 0,
          'data': {'content': base64Encode(List.filled(48, 7))},
        },
        responseHeaders: {'c': '1'},
      ),
    );
    expect(
      await FanqieMobileGateway(client: client).fetchChapter('missing-y'),
      isNull,
    );
  });

  test('退化 DH 服务端公钥被严格拒绝', () async {
    final client = _Client(
      (uri, post, req) async => _Response(
        {
          'code': 0,
          'data': {'content': _aesEncrypt(utf8.encode('<p>test</p>'), List.filled(32, 1))},
        },
        responseHeaders: {
          // 退化公钥 B = 1
          'y': base64Encode([1]),
          'c': '1',
        },
      ),
    );
    expect(
      await FanqieMobileGateway(client: client).fetchChapter('weak-peer'),
      isNull,
    );
  });

  test('非法 UTF-8 解密字节绝不以替换字符正文返回', () async {
    final client = _Client((uri, post, req) async {
      final enc = _serverDhEncrypt(
        clientHandshakeB64: req.headers.value('y')!,
        prime: _dhPrime,
        plainBytes: gzip.encode(List.filled(300, 255)),
      );
      return _Response(
        {
          'code': 0,
          'data': {'content': enc.encryptedContentB64},
        },
        responseHeaders: {'y': enc.serverPubB64, 'c': '1'},
      );
    });

    expect(
      await FanqieMobileGateway(client: client).fetchChapter('invalid-utf8'),
      isNull,
    );
    expect(client.requests.length, 1);
  });

  test('主通道失败且传入 bookId 时自动切换 CM 备用通道并解密成功', () async {
    final html = '<article><p>备用 CM 通道完整正文</p></article>';
    final client = _Client((uri, post, req) async {
      if (uri.host == 'novel.snssdk.com') {
        return _Response({'code': 10001, 'data': {}});
      }
      expect(post, isTrue);
      expect(uri.host, 'novelfm-hl.snssdk.com');
      expect(uri.path, '/novelfm/playerapi/full/mget/v1/');
      expect(uri.queryParameters['aid'], '3040');
      expect(req.headers.value('x-ss-stub'), isNotEmpty);
      final reqJson = jsonDecode(utf8.decode(req.body)) as Map;
      expect(reqJson['book_id'], '7069948840148732967');
      final enc = _serverDhEncrypt(
        clientHandshakeB64: reqJson['key'] as String,
        prime: _cmPrime,
        plainBytes: utf8.encode(html),
      );
      return _Response({
        'code': 0,
        'data': {
          'item_infos': {
            'ch-fallback': {
              'key': enc.serverPubB64,
              'content': enc.encryptedContentB64,
            },
          },
        },
      });
    });

    final gateway = FanqieMobileGateway(client: client);
    final doc = await gateway.fetchChapterDocument(
      'ch-fallback',
      bookId: '7069948840148732967',
    );
    expect(doc, isNotNull);
    expect(doc!.text, '备用 CM 通道完整正文');
    expect(client.requests.map((u) => u.host), [
      'novel.snssdk.com',
      'novelfm-hl.snssdk.com',
    ]);
  });

  test('禁用 CM 回退时（如插图修复场景）主通道失败不会触发无图备用通道', () async {
    final client = _Client((uri, post, req) async {
      return _Response({'code': 10001, 'data': {}});
    });

    final doc = await FanqieMobileGateway(client: client).fetchChapterDocument(
      'ch-no-fallback',
      bookId: '7069948840148732967',
      allowCmFallback: false,
    );
    expect(doc, isNull);
    expect(client.requests.map((u) => u.host), ['novel.snssdk.com']);
  });

  test('空响应体与 429 触发有界重试并在最多 4 次后停止', () async {
    var calls = 0;
    final client = _Client((uri, post, req) async {
      calls++;
      if (calls == 1) {
        return _Response({}, statusCode: 429);
      }
      return _Response.stream(Stream.value(const []));
    });
    final gateway = FanqieMobileGateway(client: client);
    expect(await gateway.fetchChapter('throttled'), isNull);
    expect(client.requests.length, 4);
  });

  test('响应头到达但流式正文卡死时在总超时后取消订阅并中止请求', () async {
    final streams = <StreamController<List<int>>>[];
    var cancelled = 0;
    final client = _Client((uri, post, req) async {
      final body = StreamController<List<int>>(onCancel: () => cancelled++);
      streams.add(body);
      body.add([32]);
      return _Response.stream(body.stream);
    });
    addTearDown(() async {
      for (final stream in streams) {
        await stream.close();
      }
    });

    final gateway = FanqieMobileGateway(
      client: client,
      requestTimeout: const Duration(milliseconds: 60),
    );
    expect(
      await gateway
          .fetchChapter('stall')
          .timeout(
            const Duration(seconds: 3),
            onTimeout: () => 'body deadline missing',
          ),
      isNull,
    );
    expect(cancelled, streams.length);
    expect(
      client.allRequests.where((request) => request.aborted).length,
      streams.length,
    );
  });

  test('声明体积超过上限的响应在接收正文前即被拒绝并取消流', () async {
    var cancelled = false;
    final body = StreamController<List<int>>(onCancel: () => cancelled = true);
    addTearDown(body.close);
    final client = _Client((uri, post, req) async {
      scheduleMicrotask(() {
        body.add(utf8.encode('{}'));
        body.close();
      });
      return _Response.stream(
        body.stream,
        contentLength: 32 * 1024 * 1024 + 1,
      );
    });

    expect(
      await FanqieMobileGateway(client: client).fetchChapter('oversized'),
      isNull,
    );
    expect(cancelled, isTrue);
  });

  test('超大流式分块正文超过上限时立即中止接收', () async {
    var cancelled = false;
    final body = StreamController<List<int>>(onCancel: () => cancelled = true);
    addTearDown(body.close);
    final chunk = Uint8List(1024 * 1024);
    final client = _Client((uri, post, req) async {
      scheduleMicrotask(() {
        for (var i = 0; i < 33; i++) {
          if (body.isClosed) break;
          body.add(chunk);
        }
        if (!body.isClosed) body.close();
      });
      return _Response.stream(body.stream);
    });

    expect(
      await FanqieMobileGateway(client: client).fetchChapter('chunked-large'),
      isNull,
    );
    expect(cancelled, isTrue);
  });

  test('官方插图域名白名单放行 fanqiesdkpic.com 并拒绝未知域名', () {
    expect(
      BookImageFetcher.allowed(
        Uri.parse(
          'https://p6-fanqiesdk-sign.fanqiesdkpic.com/novel-pic/abc~tplv-noop.webp?x-signature=1',
        ),
      ),
      isTrue,
    );
    expect(
      BookImageFetcher.allowed(
        Uri.parse('https://evil-fanqiesdkpic.com/a.webp'),
      ),
      isFalse,
    );
    expect(
      BookImageFetcher.allowed(Uri.parse('https://example.com/a.webp')),
      isFalse,
    );
  });
}
