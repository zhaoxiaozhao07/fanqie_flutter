import 'online_chapter.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data' show BytesBuilder;
import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter/foundation.dart';
import 'package:pointycastle/digests/sm3.dart';
import 'package:pointycastle/export.dart' as pc;
import '../models/book.dart';
import '../models/comment.dart';
import 'discussion_post_content.dart';

/// 限制流式解压体积的字节接收器，防止异常压缩载荷耗尽内存
class _CappedByteSink extends ByteConversionSinkBase {
  final BytesBuilder _builder;
  final int _maxBytes;

  _CappedByteSink(this._builder, this._maxBytes);

  @override
  void add(List<int> chunk) {
    if (_builder.length + chunk.length > _maxBytes) {
      throw const FormatException('解压后的章节正文超过体积上限');
    }
    _builder.add(chunk);
  }

  @override
  void close() {}
}

/// 番茄小说移动端接口与解密网关 (Fanqie Mobile Gateway)
/// 协议与安全设计：
/// - 官方移动端正文读取；不把 Web 试读预览当作完整正文
/// - 原生实现字节跳动移动端请求签名体系 (x-argus 551 + x-ladon + x-khronos + x-ss-req-ticket)
/// - 主通道：官方头条阅读 3071-bit Diffie-Hellman 密钥交换 + AES-256-CBC 解密（支持完整正文与插图，无需设备会话池）
/// - 备用通道：官方 NovelFM 3072-bit MODP Group 15 (CM) DH 握手 + AES-256-CBC 解密（主通道异常且已知 bookId 时自动兜底）
class FanqieMobileGateway {
  static final FanqieMobileGateway _instance = FanqieMobileGateway._internal();
  factory FanqieMobileGateway({
    HttpClient? client,
    bool? allowDynamicRegistration,
    int maxRequestsPerSession = defaultMaxRequestsPerSession,
    Duration requestTimeout = const Duration(seconds: 10),
  }) =>
      client == null &&
          allowDynamicRegistration == null &&
          maxRequestsPerSession == defaultMaxRequestsPerSession &&
          requestTimeout == const Duration(seconds: 10)
      ? _instance
      : FanqieMobileGateway._internal(
          client: client,
          allowDynamicRegistration: allowDynamicRegistration,
          maxRequestsPerSession: maxRequestsPerSession,
          requestTimeout: requestTimeout,
        );
  FanqieMobileGateway._internal({
    HttpClient? client,
    bool? allowDynamicRegistration,
    this.maxRequestsPerSession = defaultMaxRequestsPerSession,
    this.requestTimeout = const Duration(seconds: 10),
  }) : _sharedClient = client;

  static const String readingBaseUrl = 'https://reading.snssdk.com';
  static const String userAgent = 'com.dragon.read';
  static const String _toutiaoUserAgent =
      'com.ss.android.article.news/13400 (Linux; U; Android 10; zh_CN; '
      'tb8788p1_64_bsp; Build/QQ3A.200805.001; '
      'Cronet/TTNetVersion:fc4cebd3 2024-12-10 QuicVersion:d9628e3d 2024-10-11)';
  static const int defaultMaxRequestsPerSession = 75;
  static const int defaultSessionPoolSize = 3;
  static const int _maxChapterResponseBytes = 32 * 1024 * 1024;
  static const int _maxInflatedChapterBytes = 32 * 1024 * 1024;

  // 默认种子设备（用于评论及备用 CM 通道公共参数）
  final String _deviceId = '2187355326004404';
  final String _installId = '2187355326270644';
  final int maxRequestsPerSession;
  final Duration requestTimeout;

  Map<String, String> _buildCommonParams({
    Map<String, String>? extra,
    String? deviceId,
    String? installId,
  }) {
    return {
      'iid': installId ?? _installId,
      'device_id': deviceId ?? _deviceId,
      'ac': 'wifi',
      'channel': '43536163a',
      'aid': '1967',
      'app_name': 'novelapp',
      'version_code': '70132',
      'version_name': '7.0.1.32',
      'device_platform': 'android',
      'os': 'android',
      'ssmix': 'a',
      'os_version': '10',
      'device_type': 'P30',
      'device_brand': 'realme',
      'update_version_code': '70132',
      'manifest_version_code': '70132',
      'pv_player': '70132',
      'compliance_status': '0',
      if (extra != null) ...extra,
    };
  }

  // 16 字节 AES 密钥协商初始公共密钥（base64: rCXGfd2POMGzeiNIgo4iLg==）
  static final Uint8List _sharedKey = Uint8List.fromList([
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
  ]);

  // 头条阅读 DH 3071-bit 安全素数及其子群阶 q = (p - 1) / 2
  static final BigInt _dhPrime = BigInt.parse(
    '24103124269210325885520760221975660748569505485024599426541169419581088316'
    '82612228890093858261341614673227141477904012196503648957050582631942730706'
    '80500922306273474534107340669624601458936165977404102716924945320037872943'
    '41703258437786591981437631937768598695240889401955773461198435453015470437'
    '47207749969763750084308926339295559968882457872412993810129130294592999947'
    '92636526405928464720973038494721168143446471443848852094012745984428885933'
    '6526896320919633919',
  );
  static final BigInt _dhPrimeOrder = (_dhPrime - BigInt.one) >> 1;

  // NovelFM CM 3072-bit MODP (RFC 3526 Group 15) 安全素数及其子群阶 q = (p - 1) / 2
  static final BigInt _cmPrime = BigInt.parse(
    'ffffffffffffffffc90fdaa22168c234c4c6628b80dc1cd129024e088a67cc74'
    '020bbea63b139b22514a08798e3404ddef9519b3cd3a431b302b0a6df25f1437'
    '4fe1356d6d51c245e485b576625e7ec6f44c42e9a637ed6b0bff5cb6f406b7ed'
    'ee386bfb5a899fa5ae9f24117c4b1fe649286651ece45b3dc2007cb8a163bf05'
    '98da48361c55d39a69163fa8fd24cf5f83655d23dca3ad961c62f356208552bb'
    '9ed529077096966d670c354e4abc9804f1746c08ca237327ffffffffffffffff',
    radix: 16,
  );
  static final BigInt _cmPrimeOrder = (_cmPrime - BigInt.one) >> 1;

  static final Random _secureRandom = Random.secure();

  HttpClient? _sharedClient;
  final _forumIds = <String, ({String id, DateTime expires})>{};
  final _forumRequests = <String, Future<String?>>{};

  /// 发起受总超时和响应体积上限约束的 HTTP 请求，同时返回关键响应头。
  /// 超时或超限时立即取消流订阅并中止连接，避免慢速流或大包占满连接池。
  Future<({int status, Uint8List bytes, Map<String, String> headers})>
  _requestWithHeaders(
    Uri uri, {
    bool post = false,
    Map<String, String> headers = const {},
    List<int>? body,
    required int maxBytes,
    List<String> captureHeaders = const [],
  }) {
    final done =
        Completer<
          ({int status, Uint8List bytes, Map<String, String> headers})
        >();
    HttpClientRequest? request;
    StreamSubscription<List<int>>? subscription;
    final bytes = BytesBuilder(copy: false);
    void fail(Object error, [StackTrace? stack]) {
      if (done.isCompleted) return;
      request?.abort(error, stack);
      unawaited(subscription?.cancel());
      done.completeError(error, stack);
    }

    final timer = Timer(requestTimeout, () {
      fail(TimeoutException('移动接口响应超时', requestTimeout));
    });
    unawaited(() async {
      try {
        final opened = await (post
            ? _client.postUrl(uri)
            : _client.getUrl(uri));
        request = opened;
        if (done.isCompleted) {
          opened.abort();
          return;
        }
        opened.headers.set('User-Agent', userAgent);
        for (final entry in headers.entries) {
          opened.headers.set(entry.key, entry.value);
        }
        if (body != null) opened.add(body);
        final response = await opened.close();
        if (done.isCompleted) {
          await response.listen((_) {}).cancel();
          return;
        }
        final captured = <String, String>{};
        if (captureHeaders.isNotEmpty) {
          for (final name in captureHeaders) {
            final value = response.headers.value(name);
            if (value != null && value.isNotEmpty) {
              captured[name.toLowerCase()] = value;
            }
          }
        }
        if (response.statusCode != 200 || response.contentLength > maxBytes) {
          await response.listen((_) {}).cancel();
          if (response.contentLength > maxBytes) {
            fail(const FormatException('移动接口响应过大'));
          } else if (!done.isCompleted) {
            done.complete((
              status: response.statusCode,
              bytes: Uint8List(0),
              headers: captured,
            ));
          }
          return;
        }
        subscription = response.listen(
          (chunk) {
            if (done.isCompleted) return;
            if (bytes.length + chunk.length > maxBytes) {
              fail(const FormatException('移动接口响应过大'));
              return;
            }
            bytes.add(chunk);
          },
          onError: (Object error, StackTrace stack) => fail(error, stack),
          onDone: () {
            if (!done.isCompleted) {
              done.complete((
                status: response.statusCode,
                bytes: bytes.takeBytes(),
                headers: captured,
              ));
            }
          },
          cancelOnError: true,
        );
      } catch (error, stack) {
        fail(error, stack);
      }
    }());
    return done.future.whenComplete(timer.cancel);
  }

  HttpClient get _client {
    _sharedClient ??= HttpClient()
      ..maxConnectionsPerHost = 32
      ..idleTimeout = const Duration(seconds: 30)
      ..connectionTimeout = const Duration(seconds: 10);
    return _sharedClient!;
  }

  /// 兼容旧调用方：当前 DH 正文通道按次独立协商，无需预先注册设备会话池
  Future<void> prepareDownloadSessionPool({
    int desiredSize = defaultSessionPoolSize,
  }) async {}

  /// 兼容旧调用方：当前 DH 正文通道无需预先协商全局密钥
  Future<bool> refreshKey() async => true;

  /// 获取单章完整正文（突破 200 字锁章限制）
  Future<String?> fetchChapter(
    String itemId, {
    String? bookId,
    int retryCount = 0,
  }) async => (await fetchChapterDocument(
    itemId,
    bookId: bookId,
    retryCount: retryCount,
  ))?.text;

  /// 获取单章完整文档（含清洗后正文与插图定位信息）
  /// 主通道走官方头条阅读 DH 加密接口（保留插图且高并发稳定）；
  /// 当主通道未返回可用正文且提供了有效 bookId、且允许无图兜底时，自动回退至 NovelFM CM 通道。
  Future<OnlineChapter?> fetchChapterDocument(
    String itemId, {
    String? bookId,
    int retryCount = 0,
    bool useSessionPool = false,
    bool allowCmFallback = true,
  }) async {
    final cleanId = itemId.trim();
    if (cleanId.isEmpty) return null;

    final primary = await _fetchChapterViaToutiaoDh(
      cleanId,
      retryCount: retryCount,
    );
    if (primary != null) return primary;

    final cleanBookId = bookId?.trim() ?? '';
    if (allowCmFallback &&
        cleanBookId.isNotEmpty &&
        !cleanBookId.startsWith('local_') &&
        cleanBookId != '_shared') {
      return _fetchChapterViaCmMget(
        cleanBookId,
        cleanId,
        retryCount: retryCount,
      );
    }
    return null;
  }

  /// 主通道：官方头条阅读 DH 加密正文接口 (aid=13, support_image=1)
  Future<OnlineChapter?> _fetchChapterViaToutiaoDh(
    String itemId, {
    int retryCount = 0,
  }) async {
    final uri = Uri.https(
      'novel.snssdk.com',
      '/api/novel/book/reader/content/v1',
      {
        'aid': '13',
        'app_name': 'novelapp',
        'channel': '0',
        'device_platform': 'android',
        'device_type': '25053RT47C',
        'item_id': itemId,
        'os_version': '10',
        'support_image': '1',
        'version_code': '66.9',
      },
    );

    final startAttempt = retryCount.clamp(0, 3);
    for (var attempt = startAttempt; attempt <= 3; attempt++) {
      try {
        final handshake = _createToutiaoDhHandshake();
        final sigHeaders = signRequest(uri.toString());
        final response = await _requestWithHeaders(
          uri,
          headers: {
            'User-Agent': _toutiaoUserAgent,
            'y': handshake.yHeader,
            ...sigHeaders,
          },
          maxBytes: _maxChapterResponseBytes,
          captureHeaders: const ['y', 'c'],
        );

        final retryable =
            response.status == 429 ||
            response.status >= 500 ||
            (response.status == 200 && response.bytes.isEmpty);
        if (retryable) {
          if (attempt >= 3) return null;
          await Future<void>.delayed(
            Duration(milliseconds: 150 * (attempt + 1)),
          );
          continue;
        }
        if (response.status != 200) return null;

        final jsonObj = jsonDecode(utf8.decode(response.bytes));
        if (jsonObj is! Map ||
            jsonObj['code'] != 0 ||
            jsonObj['data'] is! Map) {
          return null;
        }
        final data = jsonObj['data'] as Map;
        final dataContent = data['content']?.toString() ?? '';
        final yResp = response.headers['y'] ?? '';
        final rawCHeader = response.headers['c'] ?? '';
        final encrypted =
            (rawCHeader.isEmpty || rawCHeader == '1') && dataContent.isNotEmpty
            ? dataContent
            : rawCHeader;

        if (encrypted.isEmpty || encrypted == 'Invalid') return null;

        String? html;
        if (yResp.isNotEmpty) {
          html = _decryptDhAes256(
            serverPublicKeyB64: yResp,
            encryptedContentB64: encrypted,
            privateKey: handshake.privateKey,
            prime: _dhPrime,
            primeOrder: _dhPrimeOrder,
          );
        } else if (rawCHeader == '1') {
          // 响应声明正文已加密但缺失服务端公钥，绝不把密文当作明文返回
          return null;
        } else if (dataContent.contains('<')) {
          html = dataContent;
        }

        if (html == null || html.isEmpty) return null;
        final parsed = OnlineChapter.parse(html);
        return parsed.text.trim().isEmpty ? null : parsed;
      } on FormatException catch (e) {
        if (kDebugMode) {
          debugPrint('FanqieMobileGateway toutiao DH invalid response: $e');
        }
        return null;
      } catch (e) {
        if (kDebugMode) {
          debugPrint('FanqieMobileGateway toutiao DH fetchChapter error: $e');
        }
        if (attempt >= 2) return null;
        await Future<void>.delayed(Duration(milliseconds: 200 * (attempt + 1)));
      }
    }
    return null;
  }

  /// 备用兜底通道：官方 NovelFM CM DH 加密正文接口 (aid=3040)
  Future<OnlineChapter?> _fetchChapterViaCmMget(
    String bookId,
    String itemId, {
    int retryCount = 0,
  }) async {
    final uri = Uri.https(
      'novelfm-hl.snssdk.com',
      '/novelfm/playerapi/full/mget/v1/',
      {
        'aid': '3040',
        'app_name': 'novelapp',
        'channel': '0',
        'device_id': _deviceId,
        'device_platform': 'android',
        'device_type': 'UGFFI55',
        'iid': _installId,
        'os_version': '0',
        'version_code': '58932',
        'version_name': '5.8.9.32',
      },
    );

    final startAttempt = retryCount.clamp(0, 2);
    for (var attempt = startAttempt; attempt <= 2; attempt++) {
      try {
        final handshake = _createCmHandshake();
        final reqBody = utf8.encode(
          jsonEncode({
            'book_id': bookId,
            'item_ids': [itemId],
            'key': handshake.clientKey,
          }),
        );
        final sigHeaders = signRequest(uri.toString(), body: reqBody);
        final response = await _requestWithHeaders(
          uri,
          post: true,
          headers: {
            'Content-Type': 'application/json; charset=utf-8',
            ...sigHeaders,
          },
          body: reqBody,
          maxBytes: _maxChapterResponseBytes,
        );

        final retryable =
            response.status == 429 ||
            response.status >= 500 ||
            (response.status == 200 && response.bytes.isEmpty);
        if (retryable) {
          if (attempt >= 2) return null;
          await Future<void>.delayed(
            Duration(milliseconds: 150 * (attempt + 1)),
          );
          continue;
        }
        if (response.status != 200) return null;

        final jsonObj = jsonDecode(utf8.decode(response.bytes));
        if (jsonObj is! Map ||
            jsonObj['code'] != 0 ||
            jsonObj['data'] is! Map) {
          return null;
        }
        final itemInfos = (jsonObj['data'] as Map)['item_infos'];
        Map? itemObj;
        if (itemInfos is Map) {
          final entry = itemInfos[itemId];
          if (entry is Map) itemObj = entry;
        } else if (itemInfos is List) {
          for (final entry in itemInfos) {
            if (entry is Map &&
                (entry['item_id']?.toString() == itemId ||
                    itemInfos.length == 1)) {
              itemObj = entry;
              break;
            }
          }
        }
        if (itemObj == null) return null;

        final serverKey = itemObj['key']?.toString() ?? '';
        final encrypted = itemObj['content']?.toString() ?? '';
        if (serverKey.isEmpty || encrypted.isEmpty || encrypted == 'Invalid') {
          return null;
        }
        final html = _decryptDhAes256(
          serverPublicKeyB64: serverKey,
          encryptedContentB64: encrypted,
          privateKey: handshake.privateKey,
          prime: _cmPrime,
          primeOrder: _cmPrimeOrder,
        );
        if (html == null || html.isEmpty) return null;
        final parsed = OnlineChapter.parse(html);
        return parsed.text.trim().isEmpty ? null : parsed;
      } on FormatException catch (e) {
        if (kDebugMode) {
          debugPrint('FanqieMobileGateway CM invalid response: $e');
        }
        return null;
      } catch (e) {
        if (kDebugMode) {
          debugPrint('FanqieMobileGateway CM fetchChapter error: $e');
        }
        if (attempt >= 1) return null;
        await Future<void>.delayed(Duration(milliseconds: 200 * (attempt + 1)));
      }
    }
    return null;
  }

  /// 生成头条阅读 DH 客户端握手请求头 `y` 与私钥 `a`
  static ({BigInt privateKey, String yHeader}) _createToutiaoDhHandshake() {
    final privBytes = _randomBytes(32);
    final privateKey = _bytesToBigIntBE(privBytes);
    final publicKey = BigInt.two.modPow(privateKey, _dhPrime);
    final pubBytes = _bigIntToJavaBytes(publicKey);
    final iv = _randomBytes(16);
    final ct = _aesCbcEncrypt(_pkcs7Pad(pubBytes, 16), _sharedKey, iv);
    final blob = Uint8List(iv.length + ct.length)
      ..setRange(0, iv.length, iv)
      ..setRange(iv.length, iv.length + ct.length, ct);
    return (privateKey: privateKey, yHeader: base64.encode(blob));
  }

  /// 生成 NovelFM CM 握手载荷 `key` 与私钥 `a`
  static ({BigInt privateKey, String clientKey}) _createCmHandshake() {
    final privBytes = _randomBytes(32);
    final privateKey = _bytesToBigIntBE(privBytes) % (_cmPrime - BigInt.one);
    final publicKey = BigInt.two.modPow(privateKey, _cmPrime);
    final pubBytes = _bigIntToBytesBE(publicKey);
    final iv = _randomBytes(16);
    final ct = _aesCbcEncrypt(_pkcs7Pad(pubBytes, 16), _sharedKey, iv);
    final blob = Uint8List(iv.length + ct.length)
      ..setRange(0, iv.length, iv)
      ..setRange(iv.length, iv.length + ct.length, ct);
    return (privateKey: privateKey, clientKey: base64.encode(blob));
  }

  /// 校验服务端 DH 公钥并派生 32 字节 AES-256-CBC 密钥解密正文
  static String? _decryptDhAes256({
    required String serverPublicKeyB64,
    required String encryptedContentB64,
    required BigInt privateKey,
    required BigInt prime,
    required BigInt primeOrder,
  }) {
    try {
      final peerBytes = base64.decode(serverPublicKeyB64);
      if (peerBytes.isEmpty) return null;
      final peerKey = _bytesToBigIntBE(peerBytes);
      // 拒绝退化或非法子群公钥，避免派生弱共享密钥
      if (peerKey <= BigInt.one ||
          peerKey >= prime - BigInt.one ||
          peerKey.modPow(primeOrder, prime) != BigInt.one) {
        return null;
      }
      final shared = peerKey.modPow(privateKey, prime);
      final sharedBytes = _bigIntToBytesBE(shared);
      if (sharedBytes.length < 32) return null;
      final aesKey = Uint8List.sublistView(sharedBytes, 0, 32);
      return _decryptAesCbc(encryptedContentB64, aesKey);
    } catch (_) {
      return null;
    }
  }

  static Uint8List _randomBytes(int length) {
    final out = Uint8List(length);
    for (var i = 0; i < length; i++) {
      out[i] = _secureRandom.nextInt(256);
    }
    return out;
  }

  static BigInt _bytesToBigIntBE(List<int> bytes) {
    if (bytes.isEmpty) return BigInt.zero;
    final sb = StringBuffer();
    for (final b in bytes) {
      sb.write(b.toRadixString(16).padLeft(2, '0'));
    }
    return BigInt.parse(sb.toString(), radix: 16);
  }

  static Uint8List _bigIntToBytesBE(BigInt value) {
    if (value <= BigInt.zero) return Uint8List(0);
    var hex = value.toRadixString(16);
    if (hex.length.isOdd) hex = '0$hex';
    return _hexToBytes(hex);
  }

  /// Java BigInteger.toByteArray 等价编码：大端表示，最高位为 1 时补前导 0x00 保持正号
  static Uint8List _bigIntToJavaBytes(BigInt value) {
    final bytes = _bigIntToBytesBE(value);
    if (bytes.isNotEmpty && (bytes[0] & 0x80) != 0) {
      final out = Uint8List(bytes.length + 1);
      out[0] = 0;
      out.setRange(1, out.length, bytes);
      return out;
    }
    return bytes;
  }

  /// 带体积上限保护的 Gzip 解压，防止异常压缩载荷造成内存溢出
  static Uint8List _gunzipCapped(Uint8List data, int maxBytes) {
    final builder = BytesBuilder(copy: false);
    final sink = gzip.decoder.startChunkedConversion(
      _CappedByteSink(builder, maxBytes),
    );
    sink.add(data);
    sink.close();
    return builder.takeBytes();
  }

  /// 清洗移动端正文 HTML，还原标准排版与标题
  static String cleanMobileHtml(String html) => OnlineChapter.parse(html).text;

  // ==========================================
  // 官方评论/段评/书评/回复体系
  // ==========================================

  /// 重写图片 URL 为公共 WebP 格式（解决 HEIC 格式及特定私有模板在部分设备上无法解码的问题）
  static String cleanCommentImageUrl(String? rawUrl, {int targetWidth = 800}) {
    if (rawUrl == null || rawUrl.isEmpty) return '';
    final url = rawUrl.trim();
    final noQuery = url.split('?').first;
    final uri = Uri.tryParse(noQuery);
    if (uri == null) return url;
    final host = uri.host;
    final path = uri.path;

    if (!host.contains('fqnovelpic.com') && !host.contains('byteimg.com')) {
      return url;
    }

    final tplvIdx = path.indexOf('~tplv');
    if (tplvIdx <= 0) return url;

    final head = path.substring(0, tplvIdx);
    if (!head.startsWith('/tos-cn-i-') &&
        !head.startsWith('/img/novel-static/')) {
      return url;
    }

    final w = targetWidth.clamp(16, 2048);
    return 'https://p3-novel.byteimg.com$head~tplv-1yzifmftcy-expand:$w:0:0.webp';
  }

  /// 从评论数据中提取有效的配图直链（兼容 commentapi 与 reading/ugc 两种结构）
  static List<String> extractCommentImages(dynamic rawImageDataList) {
    final urls = <String>[];
    final seen = <String>{};
    if (rawImageDataList == null) return urls;

    void addRawUrl(String? raw) {
      if (raw == null || raw.trim().isEmpty) return;
      final cleaned = cleanCommentImageUrl(raw);
      if (cleaned.isNotEmpty && seen.add(cleaned)) {
        urls.add(cleaned);
      }
    }

    void processEntry(dynamic item) {
      if (item is String) {
        addRawUrl(item);
        return;
      }
      if (item is Map) {
        final rawUrl =
            item['expand_web_url']?.toString() ??
            item['web_url']?.toString() ??
            item['web_uri']?.toString() ??
            item['dynamic_url']?.toString() ??
            item['url']?.toString();
        addRawUrl(rawUrl);
      }
    }

    if (rawImageDataList is String) {
      addRawUrl(rawImageDataList);
    } else if (rawImageDataList is Map) {
      final imgData = rawImageDataList['image_data'];
      if (imgData is List) {
        for (final item in imgData) {
          processEntry(item);
        }
      } else if (imgData is Map) {
        processEntry(imgData);
      } else {
        processEntry(rawImageDataList);
      }
    } else if (rawImageDataList is List) {
      for (final item in rawImageDataList) {
        processEntry(item);
      }
    }
    return urls;
  }

  /// 提取用户身份标签/称号（同时兼容嵌套 user_tag 与扁平 user_info）
  static List<String> extractUserTitles(dynamic userTag) {
    final titles = <String>[];
    if (userTag is! Map) return titles;

    if (userTag['is_author'] == true) {
      titles.add('作者');
    } else if (userTag['is_official_cert'] == true) {
      titles.add('官方');
    } else if (userTag['is_cp'] == true) {
      titles.add('小编');
    }

    final titleInfoList =
        userTag['user_title_info'] ?? userTag['user_title_infos'];
    if (titleInfoList is List) {
      for (final t in titleInfoList) {
        if (t is Map) {
          if (t['is_vip_title'] == true) continue;
          if (userTag['is_author'] == true && t['is_author_title'] == true) {
            continue;
          }
          final labelInfo = t['label_info'] is Map
              ? t['label_info'] as Map
              : const {};
          final zh =
              (t['zh_title'] ?? t['title_text'] ?? labelInfo['title_text'])
                  ?.toString()
                  .trim() ??
              '';
          if (zh.isNotEmpty && !titles.contains(zh)) {
            titles.add(zh);
            if (titles.length >= 3) break;
          }
        }
      }
    }

    final sticker = userTag['sticker'] ?? userTag['user_sticker'];
    if (sticker is Map && sticker['is_worn'] == true) {
      final name = sticker['sticker']?['name']?.toString().trim() ?? '';
      if (name.isNotEmpty && !titles.contains(name) && titles.length < 3) {
        titles.add(name);
      }
    }
    return titles;
  }

  /// 解析 reading/ugc 扁平结构的单条评论（用于段评、书评、旧章评与帖子评论）
  static CommentItem? parseUgcCommentItem(
    dynamic raw, {
    String bookId = '',
    String chapterId = '',
    int defaultParaIndex = 0,
    String? defaultParaSrcContent,
  }) {
    if (raw is! Map) return null;
    final comment = raw['comment'] is Map ? raw['comment'] as Map : raw;
    final cid = comment['comment_id']?.toString() ?? '';
    if (cid.isEmpty) return null;

    final userInfo = comment['user_info'] is Map
        ? comment['user_info'] as Map
        : const {};
    final baseInfo = userInfo['base_info'] is Map
        ? userInfo['base_info'] as Map
        : userInfo;
    final userTag = userInfo['user_tag'] is Map
        ? userInfo['user_tag'] as Map
        : userInfo;
    final pos = comment['comment_pos'] is Map
        ? comment['comment_pos'] as Map
        : const {};

    final images = <String>[
      ...extractCommentImages(
        comment['image_data_list'] ??
            comment['image_data'] ??
            comment['images'],
      ),
    ];
    if (images.isEmpty) {
      images.addAll(
        extractCommentImages(
          comment['expand_image_url'] ?? comment['image_url'],
        ),
      );
    }

    final titles = extractUserTitles(userTag);
    final rawAvatar =
        (baseInfo['user_avatar'] ?? userInfo['expand_user_avatar'])
            ?.toString() ??
        '';
    final avatar = cleanCommentImageUrl(rawAvatar, targetWidth: 144);

    final paraIdx =
        int.tryParse(
          (comment['para_index'] ?? pos['start_para_index'])?.toString() ?? '',
        ) ??
        defaultParaIndex;
    final rawScore = int.tryParse(comment['score']?.toString() ?? '');
    final score = rawScore != null && rawScore > 0 ? rawScore : null;
    final rawSrc = comment['para_src_content']?.toString().trim();
    final paraSrc = (rawSrc != null && rawSrc.isNotEmpty)
        ? rawSrc
        : (defaultParaSrcContent?.trim().isNotEmpty == true
              ? defaultParaSrcContent!.trim()
              : null);

    return CommentItem(
      id: cid,
      bookId: bookId.isNotEmpty
          ? bookId
          : (comment['book_id']?.toString() ?? ''),
      chapterId: chapterId.isNotEmpty
          ? chapterId
          : (comment['item_id']?.toString() ?? ''),
      paraIndex: paraIdx,
      userName: baseInfo['user_name']?.toString() ?? '书友',
      userId: baseInfo['user_id']?.toString() ?? '',
      avatar: avatar,
      isAuthor: userInfo['is_author'] == true || userTag['is_author'] == true,
      isVip:
          userInfo['is_vip'] == true ||
          userInfo['is_pub_vip'] == true ||
          userInfo['is_story_vip'] == true ||
          userTag['is_vip'] == true ||
          userTag['is_blue_vip'] == true,
      titles: titles,
      text: comment['text']?.toString() ?? '',
      images: images,
      createTime:
          int.tryParse(comment['create_timestamp']?.toString() ?? '') ?? 0,
      diggCount: int.tryParse(comment['digg_count']?.toString() ?? '') ?? 0,
      replyCount:
          int.tryParse(
            (comment['reply_count'] ?? comment['reply_cnt'])?.toString() ?? '',
          ) ??
          0,
      score: score,
      paraSrcContent: paraSrc,
    );
  }

  /// 解析 reading/ugc 扁平结构的单条楼中楼回复（供 reply/topic 兜底使用）
  static CommentReplyItem? parseUgcReplyItem(
    dynamic raw,
    String parentCommentId,
  ) {
    if (raw is! Map) return null;
    final rid = raw['reply_id']?.toString() ?? '';
    if (rid.isEmpty) return null;

    final userInfo = raw['user_info'] is Map
        ? raw['user_info'] as Map
        : const {};
    final baseInfo = userInfo['base_info'] is Map
        ? userInfo['base_info'] as Map
        : userInfo;
    final userTag = userInfo['user_tag'] is Map
        ? userInfo['user_tag'] as Map
        : userInfo;
    final target = raw['reply_to_user_info'] is Map
        ? raw['reply_to_user_info'] as Map
        : const {};
    final targetBase = target['base_info'] is Map
        ? target['base_info'] as Map
        : target;
    final targetName = targetBase['user_name']?.toString() ?? '';
    final rawParentReply = raw['reply_to_reply_id']?.toString();
    final parentReplyId = (rawParentReply != null &&
            rawParentReply.isNotEmpty &&
            rawParentReply != '0')
        ? rawParentReply
        : null;

    final images = <String>[
      ...extractCommentImages(
        raw['image_data_list'] ?? raw['image_data'] ?? raw['images'],
      ),
    ];
    if (images.isEmpty) {
      images.addAll(
        extractCommentImages(raw['expand_image_url'] ?? raw['image_url']),
      );
    }

    final rawAvatar =
        (baseInfo['user_avatar'] ?? userInfo['expand_user_avatar'])
            ?.toString() ??
        '';
    return CommentReplyItem(
      replyId: rid,
      parentCommentId: parentCommentId,
      parentReplyId: parentReplyId,
      replyToUserName: targetName.isNotEmpty ? targetName : null,
      userName: baseInfo['user_name']?.toString() ?? '书友',
      userId: baseInfo['user_id']?.toString() ?? '',
      avatar: cleanCommentImageUrl(rawAvatar, targetWidth: 144),
      isAuthor: userInfo['is_author'] == true || userTag['is_author'] == true,
      titles: extractUserTitles(userTag),
      text: raw['text']?.toString() ?? '',
      images: images,
      createTime: int.tryParse(raw['create_timestamp']?.toString() ?? '') ?? 0,
      diggCount: int.tryParse(raw['digg_count']?.toString() ?? '') ?? 0,
    );
  }

  /// 解析单条评论
  static CommentItem? parseCommentItem(
    dynamic raw, {
    String bookId = '',
    String chapterId = '',
    int defaultParaIndex = 0,
  }) {
    if (raw is! Map) return null;
    final comment = raw['comment'] is Map ? raw['comment'] as Map : raw;
    final cid = comment['comment_id']?.toString() ?? '';
    if (cid.isEmpty) return null;

    final common = comment['common'] is Map
        ? comment['common'] as Map
        : (comment['Common'] is Map ? comment['Common'] as Map : const {});
    final content = common['content'] is Map
        ? common['content'] as Map
        : const {};
    final userInfo = common['user_info'] is Map
        ? common['user_info'] as Map
        : const {};
    final baseInfo = userInfo['base_info'] is Map
        ? userInfo['base_info'] as Map
        : userInfo;
    final userTag = userInfo['user_tag'] is Map
        ? userInfo['user_tag'] as Map
        : const {};
    final stat = comment['stat'] is Map ? comment['stat'] as Map : const {};
    final expand = comment['expand'] is Map
        ? comment['expand'] as Map
        : const {};
    final pos = expand['comment_pos'] is Map
        ? expand['comment_pos'] as Map
        : const {};

    final text =
        content['text']?.toString() ?? common['text']?.toString() ?? '';
    final rawImages = content['image_data_list'] ?? content['image_data'];
    final images = extractCommentImages(rawImages);
    final titles = extractUserTitles(userTag);
    final rawAvatar = baseInfo['user_avatar']?.toString() ?? '';
    final avatar = cleanCommentImageUrl(rawAvatar, targetWidth: 144);

    final paraIdx = pos['start_para_index'] is int
        ? pos['start_para_index'] as int
        : int.tryParse(pos['start_para_index']?.toString() ?? '') ??
              defaultParaIndex;

    return CommentItem(
      id: cid,
      bookId: bookId,
      chapterId: chapterId,
      paraIndex: paraIdx,
      userName: baseInfo['user_name']?.toString() ?? '书友',
      userId: baseInfo['user_id']?.toString() ?? '',
      avatar: avatar,
      isAuthor: userTag['is_author'] == true,
      isVip: userTag['is_vip'] == true || userTag['is_blue_vip'] == true,
      titles: titles,
      text: text,
      images: images,
      createTime:
          int.tryParse(common['create_timestamp']?.toString() ?? '') ?? 0,
      diggCount: int.tryParse(stat['digg_count']?.toString() ?? '') ?? 0,
      replyCount: int.tryParse(stat['reply_count']?.toString() ?? '') ?? 0,
      score: int.tryParse(expand['score']?.toString() ?? ''),
      paraSrcContent: expand['para_src_content']?.toString(),
    );
  }

  /// 解析单条回复
  static CommentReplyItem? parseReplyItem(dynamic raw, String parentCommentId) {
    if (raw is! Map) return null;
    final rid = raw['reply_id']?.toString() ?? '';
    if (rid.isEmpty) return null;

    final common = raw['Common'] is Map
        ? raw['Common'] as Map
        : (raw['common'] is Map ? raw['common'] as Map : const {});
    final content = common['content'] is Map
        ? common['content'] as Map
        : const {};
    final userInfo = common['user_info'] is Map
        ? common['user_info'] as Map
        : const {};
    final baseInfo = userInfo['base_info'] is Map
        ? userInfo['base_info'] as Map
        : userInfo;
    final userTag = userInfo['user_tag'] is Map
        ? userInfo['user_tag'] as Map
        : const {};
    final stat = raw['stat'] is Map ? raw['stat'] as Map : const {};

    final text = content['text']?.toString() ?? '';
    final rawImages = content['image_data_list'] ?? content['image_data'];
    final images = extractCommentImages(rawImages);
    final titles = extractUserTitles(userTag);
    final rawAvatar = baseInfo['user_avatar']?.toString() ?? '';
    final avatar = cleanCommentImageUrl(rawAvatar, targetWidth: 144);

    final target = raw['reply_to_user_info'] is Map
        ? raw['reply_to_user_info'] as Map
        : const {};
    final targetBase = target['base_info'] is Map
        ? target['base_info'] as Map
        : target;
    final targetName = targetBase['user_name']?.toString() ?? '';
    return CommentReplyItem(
      replyId: rid,
      parentCommentId: parentCommentId,
      parentReplyId: raw['reply_to_reply_id']?.toString(),
      replyToUserName: targetName.isNotEmpty ? targetName : null,
      userName: baseInfo['user_name']?.toString() ?? '书友',
      userId: baseInfo['user_id']?.toString() ?? '',
      avatar: avatar,
      isAuthor: userTag['is_author'] == true,
      titles: titles,
      text: text,
      images: images,
      createTime:
          int.tryParse(common['create_timestamp']?.toString() ?? '') ?? 0,
      diggCount: int.tryParse(stat['digg_count']?.toString() ?? '') ?? 0,
    );
  }

  /// 0. 获取官方移动端书籍详情元数据（补齐评分、完整标签、简介及网页详情兜底）
  Future<Book?> fetchBookDetail(String bookId) async {
    final cleanId = bookId.trim();
    if (cleanId.isEmpty || cleanId.startsWith('local_')) return null;

    final uri = Uri.https(
      'reading.snssdk.com',
      '/reading/bookapi/detail/v/',
      _buildCommonParams(extra: {'book_id': cleanId}),
    );
    final sigHeaders = signRequest(uri.toString());

    try {
      final req = await _client.getUrl(uri).timeout(const Duration(seconds: 8));
      req.headers.set('User-Agent', userAgent);
      for (final e in sigHeaders.entries) {
        req.headers.set(e.key, e.value);
      }
      final res = await req.close().timeout(const Duration(seconds: 8));
      if (res.statusCode != 200) return null;
      final respBytes = await res.fold<List<int>>([], (a, b) => a..addAll(b));
      final jsonStr = utf8.decode(respBytes, allowMalformed: true);
      if (jsonStr.isEmpty) return null;
      final j = jsonDecode(jsonStr);
      if (j is! Map || j['code'] != 0 || j['data'] is! Map) return null;
      final d = j['data'] as Map;
      final name = d['book_name']?.toString().trim() ?? '';
      if (name.isEmpty) return null;

      final rawTags = d['tags']?.toString().trim() ?? '';
      final parsedTags = rawTags
          .split(',')
          .map((t) => t.trim())
          .where((t) => t.isNotEmpty)
          .toList();
      final category = d['category']?.toString().trim() ?? '';
      final tags = parsedTags.isNotEmpty
          ? parsedTags
          : (category.isNotEmpty ? [category] : const <String>[]);
      final rawScore = d['score']?.toString().trim() ?? '';
      final score = (rawScore.isNotEmpty && rawScore != '0' && rawScore != '0.0')
          ? rawScore
          : null;
      final statusVal = d['creation_status']?.toString();
      final creationStatus = statusVal == '1' ? '连载中' : '完结';

      return Book(
        bookId: d['book_id']?.toString() ?? cleanId,
        bookName: name,
        author: d['author']?.toString().trim().isNotEmpty == true
            ? d['author'].toString().trim()
            : '未知作者',
        abstract: d['abstract']?.toString(),
        category: category.isNotEmpty ? category : null,
        thumbUrl:
            d['thumb_url']?.toString() ?? d['expand_thumb_url']?.toString(),
        wordNumber: int.tryParse(d['word_number']?.toString() ?? '0') ?? 0,
        serialCount: int.tryParse(d['serial_count']?.toString() ?? '0') ?? 0,
        creationStatus: creationStatus,
        tags: tags,
        score: score,
      );
    } catch (e) {
      if (kDebugMode) {
        debugPrint('FanqieMobileGateway fetchBookDetail error: $e');
      }
      return null;
    }
  }

  /// 1. 获取章节内各段评论数量统计 (idea/list 主通道 + reading/ugc/idea/list 兜底)
  Future<ChapterCommentStats?> fetchChapterCommentStats(
    String itemId, {
    String? bookId,
  }) async {
    final cleanId = itemId.trim();
    if (cleanId.isEmpty) return null;

    final queryParams = _buildCommonParams(
      extra: {'comment_source': '3', 'item_id': cleanId, 'server_channel': '7'},
    );

    final uri = Uri.https(
      'reading.snssdk.com',
      '/novel/commentapi/idea/list/$cleanId/v1/',
      queryParams,
    );
    final sigHeaders = signRequest(uri.toString());

    try {
      final req = await _client.getUrl(uri).timeout(const Duration(seconds: 8));
      req.headers.set('User-Agent', userAgent);
      for (final e in sigHeaders.entries) {
        req.headers.set(e.key, e.value);
      }

      final res = await req.close().timeout(const Duration(seconds: 8));
      if (res.statusCode == 200) {
        final respBytes = await res.fold<List<int>>([], (a, b) => a..addAll(b));
        final jsonStr = utf8.decode(respBytes, allowMalformed: true);
        if (jsonStr.isNotEmpty) {
          final j = jsonDecode(jsonStr);
          if (j is Map && j['code'] == 0 && j['data'] is Map) {
            final data = j['data']['data'];
            if (data is Map) {
              final counts = <int, int>{};
              var total = 0;
              for (final entry in data.entries) {
                final pIdx = int.tryParse(entry.key.toString());
                final c =
                    int.tryParse(entry.value?['count']?.toString() ?? '0') ?? 0;
                if (pIdx != null && c > 0) {
                  counts[pIdx] = c;
                  total += c;
                }
              }
              return ChapterCommentStats(
                chapterId: cleanId,
                counts: counts,
                totalCount: total,
              );
            }
          }
        }
      }
    } catch (e) {
      if (kDebugMode) {
        debugPrint('FanqieMobileGateway fetchChapterCommentStats error: $e');
      }
    }

    return _fetchChapterCommentStatsViaUgc(cleanId, bookId: bookId);
  }

  /// 备用通道：通过 reading/ugc/idea/list/v/ 获取章节段评计数
  Future<ChapterCommentStats?> _fetchChapterCommentStatsViaUgc(
    String itemId, {
    String? bookId,
  }) async {
    final cleanBookId = bookId?.trim() ?? '';
    final uri = Uri.https(
      'reading.snssdk.com',
      '/reading/ugc/idea/list/v/',
      _buildCommonParams(
        extra: {
          'item_id': itemId,
          'item_version': '0',
          if (cleanBookId.isNotEmpty) 'book_id': cleanBookId,
        },
      ),
    );
    final sigHeaders = signRequest(uri.toString());

    try {
      final req = await _client.getUrl(uri).timeout(const Duration(seconds: 8));
      req.headers.set('User-Agent', userAgent);
      for (final e in sigHeaders.entries) {
        req.headers.set(e.key, e.value);
      }
      final res = await req.close().timeout(const Duration(seconds: 8));
      if (res.statusCode != 200) return null;
      final respBytes = await res.fold<List<int>>([], (a, b) => a..addAll(b));
      final jsonStr = utf8.decode(respBytes, allowMalformed: true);
      if (jsonStr.isEmpty) return null;
      final j = jsonDecode(jsonStr);
      if (j is! Map || j['code'] != 0 || j['data'] is! Map) return null;
      final ideaData = (j['data'] as Map)['idea_data'];
      if (ideaData is! Map) return null;

      final counts = <int, int>{};
      var total = 0;
      for (final entry in ideaData.entries) {
        final pIdx = int.tryParse(entry.key.toString());
        final val = entry.value;
        final c = val is Map
            ? int.tryParse(
                    (val['idea_count'] ?? val['count'])?.toString() ?? '0',
                  ) ??
                  0
            : 0;
        if (pIdx != null && c > 0) {
          counts[pIdx] = c;
          total += c;
        }
      }
      return ChapterCommentStats(
        chapterId: itemId,
        counts: counts,
        totalCount: total,
      );
    } catch (e) {
      if (kDebugMode) {
        debugPrint('FanqieMobileGateway _fetchChapterCommentStatsViaUgc error: $e');
      }
      return null;
    }
  }

  /// Official chapter discussions include both chapter comments and forum posts.
  /// The feed already includes legacy comments: never sum/merge both endpoints.
  Future<CommentPageData?> fetchChapterComments(
    String bookId,
    String itemId, {
    int offset = 0,
    int count = 20,
    String cursor = '',
  }) async {
    final cleanBookId = bookId.trim();
    final cleanItemId = itemId.trim();
    if (cleanItemId.isEmpty) return null;
    final legacyOffset = int.tryParse(cursor);
    if (legacyOffset != null || (cursor.isEmpty && offset > 0)) {
      return _fetchLegacyChapterComments(
        cleanBookId,
        cleanItemId,
        offset: legacyOffset ?? offset,
        count: count,
      );
    }

    final forumId = await _resolveForumId(cleanBookId);
    if (forumId != null) {
      final data = await _discussionRequest(
        '/novel/articleapi/feed/v1',
        body: {
          'source': 2,
          'channel': 7,
          'aid': 1967,
          'sort': 0,
          // The mixed feed advances the post scan cursor before filling its
          // comment slots. Tiny pages (notably count=1 stats probes) can lose
          // posts. Use the official normal page size even for count probes.
          'count': count.clamp(20, 50),
          'cursor': cursor,
          'business_param': {
            'book_id': cleanBookId,
            'item_id': cleanItemId,
            'forum_id': forumId,
            'fold_type': 1,
            'need_author_speak': true,
          },
        },
      );
      if (data != null &&
          data['data_list'] is List &&
          data['common_list_info'] is Map) {
        final info = data['common_list_info'] as Map;
        final comments = <CommentItem>[];
        final seen = <String>{};
        var skipped = false;
        for (final raw in data['data_list'] as List) {
          final parsed = parseChapterDiscussion(
            raw,
            bookId: cleanBookId,
            chapterId: cleanItemId,
          );
          if (parsed == null) {
            skipped = true;
          } else if (seen.add(parsed.identityKey)) {
            comments.add(parsed);
          }
        }
        return CommentPageData(
          comments: comments,
          cursor: info['cursor']?.toString() ?? '',
          hasMore: _moreFlag(info['has_more']),
          total:
              int.tryParse(info['total']?.toString() ?? '') ?? comments.length,
          warning: skipped ? '部分讨论类型暂不支持显示' : null,
        );
      }
    }
    // Never switch sources halfway through a feed or reinterpret its cursor.
    if (cursor.isNotEmpty) return null;
    return _fetchLegacyChapterComments(cleanBookId, cleanItemId, count: count);
  }

  Future<String?> _resolveForumId(String bookId) async {
    if (bookId.isEmpty) return null;
    final cached = _forumIds[bookId];
    if (cached != null && cached.expires.isAfter(DateTime.now())) {
      return cached.id;
    }
    final pending = _forumRequests[bookId];
    if (pending != null) return pending;
    final future = () async {
      final data = await _discussionRequest(
        '/reading/ugc/forum/desc/v1/',
        query: {'relative_id': bookId, 'relative_type': '1'},
      );
      final forum = data?['forum'];
      if (forum is! Map ||
          (forum['relative_id'] != null &&
              forum['relative_id'].toString() != bookId)) {
        return null;
      }
      final id = forum['forum_id']?.toString() ?? '';
      if (id.isEmpty || id == '0') return null;
      _forumIds[bookId] = (
        id: id,
        expires: DateTime.now().add(const Duration(hours: 6)),
      );
      return id;
    }();
    _forumRequests[bookId] = future;
    try {
      return await future;
    } finally {
      _forumRequests.remove(bookId);
    }
  }

  Future<Map?> _discussionRequest(
    String path, {
    Map<String, String> query = const {},
    Map<String, dynamic>? body,
  }) async {
    // Keep the newer community version local to these endpoints; reader/key
    // negotiation and paragraph-comment protocols remain unchanged.
    final uri = Uri.https(
      'reading.snssdk.com',
      path,
      _buildCommonParams(
        extra: {
          'version_code': '74332',
          'version_name': '7.4.3.32',
          'update_version_code': '74332',
          'manifest_version_code': '74332',
          'pv_player': '74332',
          ...query,
        },
      ),
    );
    try {
      final bytes = body == null ? null : utf8.encode(jsonEncode(body));
      final req =
          await (body == null ? _client.getUrl(uri) : _client.postUrl(uri))
              .timeout(const Duration(seconds: 10));
      req.headers.set('User-Agent', userAgent);
      if (bytes != null) {
        req.headers.set('Content-Type', 'application/json; charset=utf-8');
      }
      for (final header in signRequest(uri.toString(), body: bytes).entries) {
        // Like paragraph comments, the article feed rejects x-ss-stub.
        if (header.key != 'x-ss-stub') {
          req.headers.set(header.key, header.value);
        }
      }
      if (bytes != null) req.add(bytes);
      final res = await req.close().timeout(const Duration(seconds: 10));
      if (res.statusCode != 200) return null;
      final responseBytes = await res
          .fold<List<int>>([], (a, b) => a..addAll(b))
          .timeout(const Duration(seconds: 10));
      final value = jsonDecode(utf8.decode(responseBytes));
      if (value is Map && value['code'] == 0 && value['data'] is Map) {
        return value['data'] as Map;
      }
    } catch (e) {
      if (kDebugMode) debugPrint('Chapter discussion request failed: $e');
    }
    return null;
  }

  static bool _moreFlag(dynamic flag) =>
      flag == true || flag == 1 || flag == '1' || flag == 'true';

  static CommentItem? parseChapterDiscussion(
    dynamic raw, {
    required String bookId,
    required String chapterId,
  }) {
    if (raw is! Map) return null;
    final type = raw['data_type']?.toString();
    if (type == '4' && raw['comment'] is Map) {
      return parseCommentItem(raw, bookId: bookId, chapterId: chapterId);
    }
    final isTopic = type == '6';
    final entity = raw[isTopic ? 'topic' : 'post'];
    if ((!isTopic && type != '3') || entity is! Map) return null;
    final post = entity;
    final id = post[isTopic ? 'topic_id' : 'post_id']?.toString() ?? '';
    if (id.isEmpty) return null;
    final common = post['common'] is Map ? post['common'] as Map : const {};
    final user = common['user_info'] is Map
        ? common['user_info'] as Map
        : const {};
    final base = user['base_info'] is Map ? user['base_info'] as Map : user;
    final tag = user['user_tag'] is Map ? user['user_tag'] as Map : const {};
    final stat = post['stat'] is Map ? post['stat'] as Map : const {};
    final content = DiscussionPostContent.parse(
      common['content'] is Map ? common['content'] as Map : const {},
    );
    final title = common['title']?.toString().trim() ?? '';
    return CommentItem(
      id: id,
      discussionPostId: isTopic ? null : id,
      discussionTopicId: isTopic ? id : null,
      bookId: bookId,
      chapterId: chapterId,
      userName: base['user_name']?.toString() ?? '书友',
      userId: base['user_id']?.toString() ?? '',
      avatar: cleanCommentImageUrl(
        base['user_avatar']?.toString() ?? '',
        targetWidth: 144,
      ),
      isAuthor: tag['is_author'] == true,
      isVip: tag['is_vip'] == true || tag['is_blue_vip'] == true,
      titles: extractUserTitles(tag),
      text: title.isEmpty ? content.text : '$title\n${content.text}',
      images: content.images,
      createTime:
          int.tryParse(common['create_timestamp']?.toString() ?? '') ?? 0,
      diggCount: int.tryParse(stat['digg_count']?.toString() ?? '') ?? 0,
      replyCount:
          int.tryParse(
            (isTopic ? stat['comment_count'] : stat['reply_count'])
                    ?.toString() ??
                '',
          ) ??
          0,
    );
  }

  /// Older chapter-only endpoint, used as an explicitly incomplete fallback.
  Future<CommentPageData?> _fetchLegacyChapterComments(
    String bookId,
    String itemId, {
    int offset = 0,
    int count = 20,
  }) async {
    final cleanItemId = itemId.trim();
    final cleanBookId = bookId.trim();
    if (cleanItemId.isEmpty) return null;

    final queryParams = _buildCommonParams(
      extra: {
        'item_id': cleanItemId,
        'book_id': cleanBookId,
        'count': count.clamp(1, 50).toString(),
        'offset': offset.toString(),
      },
    );

    final uri = Uri.https(
      'reading.snssdk.com',
      '/reading/ugc/novel_comment/item/v/',
      queryParams,
    );
    final sigHeaders = signRequest(uri.toString());

    try {
      final req = await _client
          .getUrl(uri)
          .timeout(const Duration(seconds: 10));
      req.headers.set('User-Agent', userAgent);
      for (final e in sigHeaders.entries) {
        req.headers.set(e.key, e.value);
      }

      final res = await req.close().timeout(const Duration(seconds: 10));
      if (res.statusCode == 200) {
        final respBytes = await res.fold<List<int>>([], (a, b) => a..addAll(b));
        final jsonStr = utf8.decode(respBytes, allowMalformed: true);
        if (jsonStr.isNotEmpty) {
          final j = jsonDecode(jsonStr);
          if (j is Map &&
              (j['code'] == 0 || j['status_code'] == 0) &&
              j['data'] is Map) {
            final d = j['data'] as Map;
            final commentList = d['comment'] as List<dynamic>? ?? const [];
            final total =
                int.tryParse(d['comment_cnt']?.toString() ?? '') ??
                int.tryParse(d['show_comment_cnt']?.toString() ?? '') ??
                commentList.length;
            final rawNextOffset = int.tryParse(
              d['next_offset']?.toString() ?? '',
            );
            // Preserve server offsets even if local parsing filters entries.
            final nextOffset = rawNextOffset != null && rawNextOffset > offset
                ? rawNextOffset
                : offset + commentList.length;
            final moreFlag = d['has_more'];
            final hasMore = moreFlag == null
                ? nextOffset > offset &&
                      (total > nextOffset || rawNextOffset != null)
                : moreFlag == true ||
                      moreFlag == 1 ||
                      moreFlag == '1' ||
                      moreFlag == 'true';

            final comments = <CommentItem>[];
            for (final c in commentList) {
              if (c is! Map) continue;
              final cid = c['comment_id']?.toString() ?? '';
              if (cid.isEmpty) continue;

              final userInfo = c['user_info'] is Map
                  ? c['user_info'] as Map
                  : const {};
              final userTag = userInfo['user_tag'] is Map
                  ? userInfo['user_tag'] as Map
                  : const {};
              final rawImages =
                  c['image_data_list'] ?? c['image_data'] ?? c['images'];
              final images = extractCommentImages(rawImages);
              final titles = extractUserTitles(userTag);
              final rawAvatar = userInfo['user_avatar']?.toString() ?? '';
              final avatar = cleanCommentImageUrl(rawAvatar, targetWidth: 144);

              comments.add(
                CommentItem(
                  id: cid,
                  bookId: cleanBookId,
                  chapterId: cleanItemId,
                  paraIndex: 0,
                  userName: userInfo['user_name']?.toString() ?? '书友',
                  userId: userInfo['user_id']?.toString() ?? '',
                  avatar: avatar,
                  isAuthor: userTag['is_author'] == true,
                  isVip:
                      userTag['is_vip'] == true ||
                      userTag['is_blue_vip'] == true,
                  titles: titles,
                  text: c['text']?.toString() ?? '',
                  images: images,
                  createTime:
                      int.tryParse(c['create_timestamp']?.toString() ?? '') ??
                      0,
                  diggCount:
                      int.tryParse(c['digg_count']?.toString() ?? '') ?? 0,
                  replyCount:
                      int.tryParse(c['reply_count']?.toString() ?? '') ?? 0,
                ),
              );
            }

            return CommentPageData(
              comments: comments,
              cursor: nextOffset.toString(),
              hasMore: hasMore,
              total: total,
              warning: '完整章节讨论暂不可用，当前仅显示旧版章评',
              isLegacySource: true,
            );
          }
        }
      }
    } catch (e) {
      if (kDebugMode) {
        debugPrint('FanqieMobileGateway fetchChapterComments error: $e');
      }
    }
    return null;
  }

  /// 2. 获取指定段落的评论列表 (reading/ugc/idea/comment_list/v/)
  /// 当 paraIndex 为 null 时，从章节热门段落汇总拉取段评
  Future<CommentPageData?> fetchParagraphComments(
    String bookId,
    String itemId,
    int? paraIndex, {
    int sort = 1, // 1=最热, 3=最新
    String cursor = '',
    int count = 20,
  }) async {
    final cleanItemId = itemId.trim();
    final cleanBookId = bookId.trim();
    if (cleanItemId.isEmpty) return null;

    if (paraIndex == null) {
      return _fetchAggregatedChapterParagraphComments(
        cleanBookId,
        cleanItemId,
        sort: sort,
        count: count,
      );
    }

    final parsedOffset = cursor.isEmpty ? 0 : int.tryParse(cursor);
    if (parsedOffset == null || parsedOffset < 0) return null;
    final pageSize = count.clamp(1, 50);

    final uri = Uri.https(
      'reading.snssdk.com',
      '/reading/ugc/idea/comment_list/v/',
      _buildCommonParams(
        extra: {
          if (cleanBookId.isNotEmpty) 'book_id': cleanBookId,
          'item_id': cleanItemId,
          'para_index': paraIndex.toString(),
          'item_version': '0',
          'count': pageSize.toString(),
          'offset': parsedOffset.toString(),
          'sort': sort == 3 ? '3' : '1',
        },
      ),
    );
    final sigHeaders = signRequest(uri.toString());

    try {
      final req = await _client
          .getUrl(uri)
          .timeout(const Duration(seconds: 10));
      req.headers.set('User-Agent', userAgent);
      for (final e in sigHeaders.entries) {
        req.headers.set(e.key, e.value);
      }

      final res = await req.close().timeout(const Duration(seconds: 10));
      if (res.statusCode == 200) {
        final respBytes = await res.fold<List<int>>([], (a, b) => a..addAll(b));
        final jsonStr = utf8.decode(respBytes, allowMalformed: true);
        if (jsonStr.isNotEmpty) {
          final j = jsonDecode(jsonStr);
          if (j is Map &&
              (j['code'] == 0 || j['status_code'] == 0) &&
              j['data'] is Map) {
            final d = j['data'] as Map;
            final rawList = d['comments'] as List<dynamic>? ?? const [];
            final paraSrc = d['para_src_content']?.toString();
            final comments = <CommentItem>[];
            final seen = <String>{};
            for (final item in rawList) {
              final parsed = parseUgcCommentItem(
                item,
                bookId: cleanBookId,
                chapterId: cleanItemId,
                defaultParaIndex: paraIndex,
                defaultParaSrcContent: paraSrc,
              );
              if (parsed != null && seen.add(parsed.id)) {
                comments.add(parsed);
              }
            }

            final total =
                int.tryParse(d['count']?.toString() ?? '') ?? comments.length;
            final rawNextOffset = int.tryParse(
              d['next_offset']?.toString() ?? '',
            );
            final nextOffset =
                rawNextOffset != null && rawNextOffset > parsedOffset
                ? rawNextOffset
                : parsedOffset + rawList.length;
            final hasMore = _moreFlag(d['has_more']);

            return CommentPageData(
              comments: comments,
              cursor: nextOffset.toString(),
              hasMore: hasMore,
              total: total,
            );
          }
        }
      }
    } catch (e) {
      if (kDebugMode) {
        debugPrint('FanqieMobileGateway fetchParagraphComments error: $e');
      }
    }
    return null;
  }

  /// 全章聚合段评回退：当调用方未指定具体段落时，汇总本章热门段落评论
  Future<CommentPageData?> _fetchAggregatedChapterParagraphComments(
    String bookId,
    String itemId, {
    int sort = 1,
    int count = 20,
  }) async {
    final pageSize = count.clamp(1, 50);
    final stats = await fetchChapterCommentStats(itemId, bookId: bookId);
    final topParas = <int>[];
    if (stats != null && stats.counts.isNotEmpty) {
      final sorted = stats.counts.entries.toList()
        ..sort((a, b) => b.value.compareTo(a.value));
      topParas.addAll(sorted.take(3).map((e) => e.key));
    } else {
      topParas.add(0);
    }

    final pages = await Future.wait(
      topParas.map(
        (idx) => fetchParagraphComments(
          bookId,
          itemId,
          idx,
          sort: sort,
          count: pageSize,
        ),
      ),
    );

    final validPages = pages.whereType<CommentPageData>().toList();
    if (validPages.isEmpty) return null;

    final merged = <CommentItem>[];
    final seen = <String>{};
    for (final page in validPages) {
      for (final comment in page.comments) {
        if (seen.add(comment.id)) merged.add(comment);
      }
    }
    if (sort == 3) {
      merged.sort((a, b) => b.createTime.compareTo(a.createTime));
    } else {
      merged.sort((a, b) => b.diggCount.compareTo(a.diggCount));
    }
    final limited = merged.take(pageSize).toList();
    return CommentPageData(
      comments: limited,
      cursor: '',
      hasMore: false,
      total: stats?.totalCount ?? limited.length,
    );
  }

  /// 帖子一级回复：通过官方 /reading/ugc/postdata/comment/v1 拉取帖子评论，
  /// 保留每条评论的 replyCount 供二级楼中楼展开。
  Future<CommentReplyPageData?> fetchPostReplies(
    String postId, {
    String bookId = '',
    String cursor = '',
    int count = 20,
  }) async {
    final id = postId.trim();
    if (id.isEmpty) return null;
    final parsedOffset = cursor.isEmpty ? 0 : int.tryParse(cursor);
    if (parsedOffset == null || parsedOffset < 0) return null;

    final cleanBookId = bookId.trim();
    final data = await _discussionRequest(
      '/reading/ugc/postdata/comment/v1',
      query: {
        'post_id': id,
        if (cleanBookId.isNotEmpty) 'book_id': cleanBookId,
        'count': count.clamp(1, 50).toString(),
        'offset': parsedOffset.toString(),
      },
    );
    if (data == null ||
        (!data.containsKey('comment') && !data.containsKey('count'))) {
      return null;
    }

    final rawList = data['comment'];
    if (rawList != null && rawList is! List) return null;
    final items = rawList is List ? rawList : const <dynamic>[];

    final replies = <CommentReplyItem>[];
    final seen = <String>{};
    for (final raw in items) {
      final comment =
          parseUgcCommentItem(raw, bookId: cleanBookId) ??
          parseCommentItem(raw, bookId: cleanBookId);
      if (comment == null) return null;
      if (!seen.add(comment.id)) continue;
      replies.add(
        CommentReplyItem(
          replyId: comment.id,
          parentCommentId: id,
          userName: comment.userName,
          userId: comment.userId,
          avatar: comment.avatar,
          isAuthor: comment.isAuthor,
          titles: comment.titles,
          text: comment.text,
          images: comment.images,
          createTime: comment.createTime,
          diggCount: comment.diggCount,
          replyCount: comment.replyCount,
        ),
      );
    }

    final rawNextOffset = int.tryParse(data['next_offset']?.toString() ?? '');
    final nextOffset = rawNextOffset != null && rawNextOffset > parsedOffset
        ? rawNextOffset
        : parsedOffset + items.length;
    final total =
        int.tryParse(
          (data['count'] ?? data['comment_cnt'])?.toString() ?? '',
        ) ??
        replies.length;

    return CommentReplyPageData(
      replies: replies,
      cursor: nextOffset.toString(),
      hasMore: _moreFlag(data['has_more']),
      total: total,
    );
  }

  Future<CommentReplyPageData?> fetchPostCommentReplies(
    String postId,
    String commentId, {
    String bookId = '',
    String cursor = '',
    int count = 20,
  }) async {
    final parent = postId.trim();
    final id = commentId.trim();
    if (parent.isEmpty || id.isEmpty) return null;
    final data = await _discussionRequest(
      '/novel/commentapi/reply/list/$id/v1/',
      body: {
        'group_id': parent,
        'comment_id': id,
        // This read request keeps the original post-comment context (5).
        // NovelPostReply (505) is a different context, not a replacement here.
        'comment_source': 5,
        'comment_type': 11,
        'group_type': 3,
        'count': count.clamp(1, 50),
        'cursor': cursor,
        'business_param': {
          'need_count': true,
          if (bookId.isNotEmpty) 'book_id': bookId,
        },
      },
    );
    final info = data?['comment_list_info'] ?? data?['common_list_info'];
    if (data?['reply_list'] is! List || info is! Map) return null;
    final seen = <String>{};
    final replies = <CommentReplyItem>[];
    for (final raw in data!['reply_list'] as List) {
      final parsed = parseReplyItem(raw, id);
      if (parsed == null) return null;
      if (seen.add(parsed.replyId)) replies.add(parsed);
    }
    return CommentReplyPageData(
      replies: replies,
      cursor: info['cursor']?.toString() ?? '',
      hasMore: _moreFlag(info['has_more']),
      total: int.tryParse(info['total']?.toString() ?? '') ?? replies.length,
    );
  }

  /// 3. 获取楼中楼二级回复列表 (reply/list 主通道 + reading/ugc/reply/topic 兜底)
  /// 书评二级回复需传 isBookReview=true（comment_type=2, group_type=1）
  Future<CommentReplyPageData?> fetchCommentReplies(
    String commentId, {
    String bookId = '',
    bool isBookReview = false,
    String cursor = '',
    int count = 20,
  }) async {
    final cleanId = commentId.trim();
    if (cleanId.isEmpty) return null;
    final cleanBookId = bookId.trim();
    final pageSize = count.clamp(1, 50);

    final queryParams = _buildCommonParams();
    final uri = Uri.https(
      'reading.snssdk.com',
      '/novel/commentapi/reply/list/$cleanId/v1/',
      queryParams,
    );

    final bodyMap = <String, dynamic>{
      'comment_id': cleanId,
      if (isBookReview && cleanBookId.isNotEmpty) 'group_id': cleanBookId,
      'comment_source': 5,
      'comment_type': isBookReview ? 2 : 1,
      'group_type': isBookReview ? 1 : 15,
      'count': pageSize,
      'cursor': cursor,
      if (isBookReview && cleanBookId.isNotEmpty)
        'business_param': {'book_id': cleanBookId, 'need_count': true},
    };

    final bodyBytes = utf8.encode(jsonEncode(bodyMap));
    final sigHeaders = signRequest(uri.toString(), body: bodyBytes);

    try {
      final req = await _client
          .postUrl(uri)
          .timeout(const Duration(seconds: 10));
      req.headers.set('User-Agent', userAgent);
      req.headers.set('Content-Type', 'application/json; charset=utf-8');
      for (final e in sigHeaders.entries) {
        if (e.key == 'x-ss-stub') continue;
        req.headers.set(e.key, e.value);
      }
      req.add(bodyBytes);

      final res = await req.close().timeout(const Duration(seconds: 10));
      if (res.statusCode == 200) {
        final respBytes = await res.fold<List<int>>([], (a, b) => a..addAll(b));
        final jsonStr = utf8.decode(respBytes, allowMalformed: true);
        if (jsonStr.isNotEmpty) {
          final j = jsonDecode(jsonStr);
          if (j is Map && j['code'] == 0 && j['data'] is Map) {
            final d = j['data'] as Map;
            final replyList = d['reply_list'] as List<dynamic>? ?? const [];
            final info =
                (d['comment_list_info'] ?? d['common_list_info'])
                    as Map<String, dynamic>? ??
                const {};

            final replies = <CommentReplyItem>[];
            final seen = <String>{};
            for (final item in replyList) {
              final parsed = parseReplyItem(item, cleanId);
              if (parsed != null && seen.add(parsed.replyId)) {
                replies.add(parsed);
              }
            }

            return CommentReplyPageData(
              replies: replies,
              cursor: info['cursor']?.toString() ?? '',
              hasMore: _moreFlag(info['has_more']),
              total:
                  int.tryParse(info['total']?.toString() ?? '') ??
                  replies.length,
            );
          }
        }
      }
    } catch (e) {
      if (kDebugMode) {
        debugPrint('FanqieMobileGateway fetchCommentReplies error: $e');
      }
    }

    return _fetchCommentRepliesViaUgc(
      cleanId,
      bookId: cleanBookId,
      isBookReview: isBookReview,
      cursor: cursor,
      count: pageSize,
    );
  }

  /// 备用通道：通过 /reading/ugc/reply/topic/v/ 拉取评论二级回复
  Future<CommentReplyPageData?> _fetchCommentRepliesViaUgc(
    String commentId, {
    String bookId = '',
    bool isBookReview = false,
    String cursor = '',
    int count = 20,
  }) async {
    final parsedOffset = cursor.isEmpty ? 0 : int.tryParse(cursor);
    if (parsedOffset == null || parsedOffset < 0) return null;

    final uri = Uri.https(
      'reading.snssdk.com',
      '/reading/ugc/reply/topic/v/',
      _buildCommonParams(
        extra: {
          'comment_id': commentId,
          if (bookId.isNotEmpty) 'book_id': bookId,
          if (isBookReview && bookId.isNotEmpty) 'group_id': bookId,
          'service_id': isBookReview ? '2' : '1',
          'offset': parsedOffset.toString(),
          'count': count.clamp(1, 50).toString(),
        },
      ),
    );
    final sigHeaders = signRequest(uri.toString());

    try {
      final req = await _client
          .getUrl(uri)
          .timeout(const Duration(seconds: 10));
      req.headers.set('User-Agent', userAgent);
      for (final e in sigHeaders.entries) {
        req.headers.set(e.key, e.value);
      }

      final res = await req.close().timeout(const Duration(seconds: 10));
      if (res.statusCode != 200) return null;
      final respBytes = await res.fold<List<int>>([], (a, b) => a..addAll(b));
      final jsonStr = utf8.decode(respBytes, allowMalformed: true);
      if (jsonStr.isEmpty) return null;
      final j = jsonDecode(jsonStr);
      if (j is! Map || j['code'] != 0 || j['data'] is! Map) return null;
      final d = j['data'] as Map;
      final rawList = d['reply_list'] as List<dynamic>? ?? const [];

      final replies = <CommentReplyItem>[];
      final seen = <String>{};
      for (final item in rawList) {
        final parsed =
            parseUgcReplyItem(item, commentId) ??
            parseReplyItem(item, commentId);
        if (parsed != null && seen.add(parsed.replyId)) {
          replies.add(parsed);
        }
      }

      final rawNextOffset = int.tryParse(d['next_offset']?.toString() ?? '');
      final nextOffset = rawNextOffset != null && rawNextOffset > parsedOffset
          ? rawNextOffset
          : parsedOffset + rawList.length;
      final total =
          int.tryParse(d['count']?.toString() ?? '') ?? replies.length;

      return CommentReplyPageData(
        replies: replies,
        cursor: nextOffset.toString(),
        hasMore: _moreFlag(d['has_more']),
        total: total,
      );
    } catch (e) {
      if (kDebugMode) {
        debugPrint('FanqieMobileGateway _fetchCommentRepliesViaUgc error: $e');
      }
      return null;
    }
  }

  /// 4. 获取全书书评列表 (reading/ugc/novel_comment/book/v/)
  Future<CommentPageData?> fetchBookReviews(
    String bookId, {
    int sort = 1, // 1=最热, 3=最新
    String cursor = '',
    int count = 20,
  }) async {
    final cleanBookId = bookId.trim();
    if (cleanBookId.isEmpty) return null;
    final parsedOffset = cursor.isEmpty ? 0 : int.tryParse(cursor);
    if (parsedOffset == null || parsedOffset < 0) return null;
    final pageSize = count.clamp(1, 50);

    final uri = Uri.https(
      'reading.snssdk.com',
      '/reading/ugc/novel_comment/book/v/',
      _buildCommonParams(
        extra: {
          'book_id': cleanBookId,
          'count': pageSize.toString(),
          'offset': parsedOffset.toString(),
          'sort': sort == 3 ? 'time' : '1',
        },
      ),
    );
    final sigHeaders = signRequest(uri.toString());

    try {
      final req = await _client
          .getUrl(uri)
          .timeout(const Duration(seconds: 10));
      req.headers.set('User-Agent', userAgent);
      for (final e in sigHeaders.entries) {
        req.headers.set(e.key, e.value);
      }

      final res = await req.close().timeout(const Duration(seconds: 10));
      if (res.statusCode == 200) {
        final respBytes = await res.fold<List<int>>([], (a, b) => a..addAll(b));
        final jsonStr = utf8.decode(respBytes, allowMalformed: true);
        if (jsonStr.isNotEmpty) {
          final j = jsonDecode(jsonStr);
          if (j is Map &&
              (j['code'] == 0 || j['status_code'] == 0) &&
              j['data'] is Map) {
            final d = j['data'] as Map;
            final rawList = d['comment'] as List<dynamic>? ?? const [];

            final comments = <CommentItem>[];
            final seen = <String>{};
            for (final item in rawList) {
              final parsed = parseUgcCommentItem(
                item,
                bookId: cleanBookId,
                chapterId: '',
                defaultParaIndex: 0,
              );
              if (parsed != null && seen.add(parsed.id)) {
                comments.add(parsed);
              }
            }

            final total =
                int.tryParse(d['comment_cnt']?.toString() ?? '') ??
                int.tryParse(d['show_comment_cnt']?.toString() ?? '') ??
                comments.length;
            final rawNextOffset = int.tryParse(
              d['next_offset']?.toString() ?? '',
            );
            final nextOffset =
                rawNextOffset != null && rawNextOffset > parsedOffset
                ? rawNextOffset
                : parsedOffset + rawList.length;
            final moreFlag = d['has_more'];
            final hasMore = moreFlag == null
                ? nextOffset > parsedOffset &&
                      (total > nextOffset || rawNextOffset != null)
                : _moreFlag(moreFlag);

            return CommentPageData(
              comments: comments,
              cursor: nextOffset.toString(),
              hasMore: hasMore,
              total: total,
            );
          }
        }
      }
    } catch (e) {
      if (kDebugMode) {
        debugPrint('FanqieMobileGateway fetchBookReviews error: $e');
      }
    }
    return null;
  }

  /// AES-CBC (128/256) 解密正文并处理 Gzip
  static String? _decryptAesCbc(
    String encContent,
    Uint8List key, {
    bool isCompressed = false,
  }) {
    try {
      final rawBytes = base64.decode(encContent);
      if (rawBytes.length < 32 || (rawBytes.length - 16) % 16 != 0) {
        return null;
      }

      final iv = Uint8List.sublistView(rawBytes, 0, 16);
      final ct = Uint8List.sublistView(rawBytes, 16);

      var pt = _aesCbcDecrypt(ct, key, iv);
      final padVal = pt.last;
      if (padVal <= 0 ||
          padVal > 16 ||
          !pt.sublist(pt.length - padVal).every((b) => b == padVal)) {
        return null;
      }
      pt = Uint8List.sublistView(pt, 0, pt.length - padVal);

      if (isCompressed || (pt.length >= 2 && pt[0] == 0x1f && pt[1] == 0x8b)) {
        final decompressed = _gunzipCapped(pt, _maxInflatedChapterBytes);
        return utf8.decode(decompressed);
      }
      return utf8.decode(pt);
    } catch (_) {
      return null;
    }
  }

  // ==========================================
  // 移动端请求签名体系 (Argus + Ladon + Simon + SM3)
  // ==========================================

  static final Uint8List _argusSignKey = _hexToBytes(
    'fc78e0a9657a0c748ce51559903ccf03510e51d3cff232d71343e88a321c5304',
  );
  static final Uint8List _argusAesKey = _hexToBytes(
    'd31e3718288a1027baab59f146a09a9c',
  );
  static final Uint8List _argusAesIv = _hexToBytes(
    'ea180a0336ed352fcd24e4d50018ae54',
  );
  static const List<int> _argus551Prefix = [0xf2, 0x81];
  static const List<int> _argus551Magic8 = [
    0xf2,
    0xf7,
    0xfc,
    0xff,
    0xf2,
    0xf7,
    0xfc,
    0xff,
  ];
  static const List<int> _argus551Tail9 = [
    0xea,
    0xfb,
    0x2c,
    0xfe,
    0x85,
    0x68,
    0x51,
    0x91,
    0x54,
  ];
  static final BigInt _simonZ = BigInt.parse('3dc94c3a046d678b', radix: 16);
  static final BigInt _mask64 = (BigInt.one << 64) - BigInt.one;

  // 预编译 Simon-64/128 72 轮密钥，避免重复大整数幂运算
  static final List<BigInt> _simonPrecomputedRoundKeys = () {
    final out = <BigInt>[];
    for (int i = 0; i < 4; i++) {
      var v = BigInt.zero;
      for (int j = 0; j < 8; j++) {
        v |= BigInt.from(_argusSignKey[i * 8 + j]) << (j * 8);
      }
      out.add(v);
    }
    final key = List<BigInt>.filled(72, BigInt.zero);
    key[0] = out[0];
    key[1] = out[1];
    key[2] = out[2];
    key[3] = out[3];

    for (int i = 4; i < 72; i++) {
      var tmp = _rotr64(key[i - 1], 3);
      tmp ^= key[i - 3];
      tmp ^= _rotr64(tmp, 1);
      final notVal = (~key[i - 4]) & _mask64;
      final bitVal = (_simonZ >> ((i - 4) % 62)) & BigInt.one;
      key[i] = (notVal ^ tmp ^ bitVal ^ BigInt.from(3)) & _mask64;
    }
    return key;
  }();

  static Map<String, String> signRequest(String url, {List<int>? body}) {
    final uri = Uri.parse(url);
    final query = uri.query;
    final now = DateTime.now();
    final ts = now.millisecondsSinceEpoch ~/ 1000;
    final ticket = now.millisecondsSinceEpoch.toString();

    String stubHex = '';
    if (body != null && body.isNotEmpty) {
      stubHex = crypto.md5.convert(body).toString();
    }

    final randomBytes = Uint8List(4);
    final rnd = Random();
    for (int i = 0; i < 4; i++) {
      randomBytes[i] = rnd.nextInt(256);
    }

    final aid = int.tryParse(uri.queryParameters['aid'] ?? '') ?? 1967;
    final versionName = uri.queryParameters['version_name'] ?? '';
    final ladon = _ladonEncrypt(ts, 1611921764, aid, randomBytes);
    final argus = _argusGetSign(
      queryString: query,
      stubHex: stubHex,
      timestamp: ts,
      aid: aid,
      licenseId: 1611921764,
      deviceId: uri.queryParameters['device_id'] ?? '',
      installId: uri.queryParameters['iid'] ?? '',
      versionName: versionName,
    );

    final headers = <String, String>{
      'x-ss-req-ticket': ticket,
      'x-khronos': ts.toString(),
      'x-ladon': ladon,
      'x-argus': argus,
    };
    if (stubHex.isNotEmpty) {
      headers['x-ss-stub'] = stubHex;
    }
    return headers;
  }

  static String _argusGetSign({
    required String queryString,
    required String stubHex,
    required int timestamp,
    required int aid,
    required int licenseId,
    required String deviceId,
    required String installId,
    required String versionName,
  }) {
    final randField = Random().nextInt(0x7FFFFFFF);
    final bodyHash = stubHex.isEmpty
        ? _sm3Prefix6(Uint8List(16))
        : _sm3Prefix6(_hexToBytes(stubHex));
    final queryHash = queryString.isEmpty
        ? _sm3Prefix6(Uint8List(16))
        : _sm3Prefix6(Uint8List.fromList(utf8.encode(queryString)));

    final bean = _ProtoBuf();
    bean.putVarint(1, 1077940818);
    bean.putVarint(2, 2);
    bean.putVarint(3, randField);
    bean.putUtf8(4, aid.toString());
    bean.putUtf8(5, deviceId);
    bean.putUtf8(6, licenseId.toString());
    bean.putUtf8(7, versionName);
    bean.putUtf8(8, 'v04.04.05-ov-android');
    bean.putVarint(9, 134744640);
    bean.putBytes(10, Uint8List(8));
    bean.putVarint(11, 0);
    bean.putVarint(12, timestamp << 1);
    bean.putBytes(13, bodyHash);
    bean.putBytes(14, queryHash);

    final sub15 = _ProtoBuf();
    sub15.putVarint(1, 1);
    sub15.putVarint(2, 1);
    sub15.putVarint(3, 1);
    sub15.putVarint(7, 0xC792ECCC);
    bean.putProtoBuf(15, sub15);

    bean.putUtf8(16, installId);
    bean.putUtf8(20, 'none');
    bean.putVarint(21, 738);

    final sub23 = _ProtoBuf();
    sub23.putUtf8(1, 'NX551J');
    sub23.putVarint(2, 8196);
    sub23.putVarint(4, 0x80E0D800);
    bean.putProtoBuf(23, sub23);

    bean.putVarint(25, 2);

    final pb = bean.toBuf();
    final padded = _pkcs7Pad(pb, 16);
    final encPb = _simonEncryptPadded(padded);

    final un = <int>[..._argus551Magic8, ...encPb, ..._argus551Tail9];

    final buf = Uint8List(un.length);
    for (int i = 0; i < 8; i++) {
      buf[i] = _argus551Magic8[i];
    }
    for (int i = 8; i < un.length; i++) {
      buf[i] = un[i] ^ _argus551Magic8[i % 8];
    }

    final reversedList = buf.reversed.toList();
    reversedList.add(utf8.encode('a')[0]);
    reversedList.add(utf8.encode('o')[0]);

    final paddedBuf = _pkcs7Pad(Uint8List.fromList(reversedList), 16);
    final ct = _aesCbcEncrypt(paddedBuf, _argusAesKey, _argusAesIv);

    final raw = <int>[..._argus551Prefix, ...ct];
    return base64.encode(raw);
  }

  static Uint8List _simonEncryptPadded(Uint8List protobuf) {
    final encPb = Uint8List(protobuf.length);
    for (int i = 0; i < protobuf.length ~/ 16; i++) {
      var a = BigInt.zero;
      var b = BigInt.zero;
      for (int j = 0; j < 8; j++) {
        a |= BigInt.from(protobuf[i * 16 + j]) << (j * 8);
        b |= BigInt.from(protobuf[i * 16 + 8 + j]) << (j * 8);
      }
      final ct = _simonEnc([a, b]);
      for (int j = 0; j < 8; j++) {
        encPb[i * 16 + j] = ((ct[0] >> (j * 8)) & BigInt.from(255)).toInt();
        encPb[i * 16 + 8 + j] = ((ct[1] >> (j * 8)) & BigInt.from(255)).toInt();
      }
    }
    return encPb;
  }

  static List<BigInt> _simonEnc(List<BigInt> pt) {
    var xi = pt[0];
    var xi1 = pt[1];

    for (final roundKey in _simonPrecomputedRoundKeys) {
      final tmp = xi1;
      final f = (_rotl64(xi1, 1) & _rotl64(xi1, 8)) & _mask64;
      xi1 = (xi ^ f ^ _rotl64(xi1, 2) ^ roundKey) & _mask64;
      xi = tmp;
    }
    return [xi, xi1];
  }

  static String _ladonEncrypt(
    int khronos,
    int lcId,
    int aid,
    Uint8List randomBytes,
  ) {
    final data = '$khronos-$lcId-$aid';
    final keygen = <int>[...randomBytes, ...utf8.encode(aid.toString())];
    final md5Hex = crypto.md5.convert(keygen).toString();
    final enc = _ladonEncryptRaw(md5Hex, Uint8List.fromList(utf8.encode(data)));
    final combined = Uint8List(randomBytes.length + enc.length);
    combined.setRange(0, randomBytes.length, randomBytes);
    combined.setRange(randomBytes.length, combined.length, enc);
    return base64.encode(combined);
  }

  static Uint8List _ladonEncryptRaw(String md5Hex, Uint8List data) {
    final ht = _ladonExpandHashTable(md5Hex);
    final size = data.length;
    final padLen = 16 - (size % 16);
    final newSize = size + padLen;
    final input = Uint8List(newSize);
    input.setRange(0, size, data);
    for (int i = size; i < newSize; i++) {
      input[i] = padLen;
    }

    final out = Uint8List(newSize);
    for (int i = 0; i < newSize ~/ 16; i++) {
      final blk = _ladonEncryptBlock(
        ht,
        Uint8List.sublistView(input, i * 16, i * 16 + 16),
      );
      out.setRange(i * 16, i * 16 + 16, blk);
    }
    return out;
  }

  static Uint8List _ladonExpandHashTable(String md5Hex) {
    final ht = Uint8List(288);
    final bytes = utf8.encode(md5Hex);
    for (int i = 0; i < 32 && i < bytes.length; i++) {
      ht[i] = bytes[i];
    }

    BigInt load(int off) {
      var v = BigInt.zero;
      for (int j = 0; j < 8; j++) {
        v |= BigInt.from(ht[off + j]) << (j * 8);
      }
      return v;
    }

    final temp = <BigInt>[load(0), load(8), load(16), load(24)];
    var bufB0 = temp[0];
    var bufB8 = temp[1];
    temp.removeRange(0, 2);

    final mask64 = (BigInt.one << 64) - BigInt.one;

    for (int i = 0; i < 34; i++) {
      final x9 = bufB0;
      var x8 = bufB8;

      x8 = _rotr64(x8, 8);
      x8 = (x8 + x9) & mask64;
      x8 ^= BigInt.from(i);
      temp.add(x8);

      final rorX9 = _rotl64(x9, 3);
      x8 ^= rorX9;

      for (int j = 0; j < 8; j++) {
        ht[(i + 1) * 8 + j] = ((x8 >> (j * 8)) & BigInt.from(255)).toInt();
      }

      bufB0 = x8;
      bufB8 = temp[0];
      temp.removeAt(0);
    }
    return ht;
  }

  static Uint8List _ladonEncryptBlock(Uint8List ht, Uint8List block) {
    var data0 = BigInt.zero;
    var data1 = BigInt.zero;
    for (int i = 0; i < 8; i++) {
      data0 |= BigInt.from(block[i]) << (i * 8);
      data1 |= BigInt.from(block[8 + i]) << (i * 8);
    }

    final mask64 = (BigInt.one << 64) - BigInt.one;

    for (int i = 0; i < 34; i++) {
      var hash = BigInt.zero;
      for (int j = 0; j < 8; j++) {
        hash |= BigInt.from(ht[i * 8 + j]) << (j * 8);
      }
      final rotated = _rotr64(data1, 8);
      final sum = (data0 + rotated) & mask64;
      data1 = hash ^ sum;

      final rot0 = _rotl64(data0, 3);
      data0 = data1 ^ rot0;
    }

    final out = Uint8List(16);
    for (int i = 0; i < 8; i++) {
      out[i] = ((data0 >> (i * 8)) & BigInt.from(255)).toInt();
      out[8 + i] = ((data1 >> (i * 8)) & BigInt.from(255)).toInt();
    }
    return out;
  }

  static BigInt _rotr64(BigInt v, int n) {
    final mask = (BigInt.one << 64) - BigInt.one;
    final val = v & mask;
    return ((val >> n) | (val << (64 - n))) & mask;
  }

  static BigInt _rotl64(BigInt v, int n) {
    final mask = (BigInt.one << 64) - BigInt.one;
    final val = v & mask;
    return ((val << n) | (val >> (64 - n))) & mask;
  }

  static Uint8List _sm3Hash(Uint8List data) {
    final sm3 = SM3Digest();
    final out = Uint8List(32);
    sm3.update(data, 0, data.length);
    sm3.doFinal(out, 0);
    return out;
  }

  static Uint8List _sm3Prefix6(Uint8List data) {
    return _sm3Hash(data).sublist(0, 6);
  }

  static Uint8List _pkcs7Pad(Uint8List data, int block) {
    final pad = block - (data.length % block);
    final out = Uint8List(data.length + pad);
    out.setRange(0, data.length, data);
    for (int i = data.length; i < out.length; i++) {
      out[i] = pad;
    }
    return out;
  }

  static Uint8List _aesCbcEncrypt(Uint8List data, Uint8List key, Uint8List iv) {
    final cipher = pc.CBCBlockCipher(pc.AESEngine());
    final params = pc.ParametersWithIV(pc.KeyParameter(key), iv);
    cipher.init(true, params);
    final out = Uint8List(data.length);
    for (int i = 0; i < data.length; i += 16) {
      cipher.processBlock(data, i, out, i);
    }
    return out;
  }

  static Uint8List _aesCbcDecrypt(Uint8List data, Uint8List key, Uint8List iv) {
    final cipher = pc.CBCBlockCipher(pc.AESEngine());
    final params = pc.ParametersWithIV(pc.KeyParameter(key), iv);
    cipher.init(false, params);
    final out = Uint8List(data.length);
    for (int i = 0; i < data.length; i += 16) {
      cipher.processBlock(data, i, out, i);
    }
    return out;
  }

  static Uint8List _hexToBytes(String hex) {
    final result = Uint8List(hex.length ~/ 2);
    for (int i = 0; i < result.length; i++) {
      result[i] = int.parse(hex.substring(i * 2, i * 2 + 2), radix: 16);
    }
    return result;
  }
}

class _ProtoBuf {
  final List<_ProtoField> _fields = [];
  final List<List<int>> _blobs = [];

  void putVarint(int idx, int v) {
    _fields.add(_ProtoField(idx: idx, typ: 0, vUint: v, vBytes: 0));
  }

  void _putBlob(int idx, List<int> data) {
    _blobs.add(data);
    _fields.add(
      _ProtoField(idx: idx, typ: 2, vUint: 0, vBytes: _blobs.length - 1),
    );
  }

  void putUtf8(int idx, String s) {
    _putBlob(idx, utf8.encode(s));
  }

  void putBytes(int idx, List<int> data) {
    _putBlob(idx, data);
  }

  void putProtoBuf(int idx, _ProtoBuf nested) {
    _putBlob(idx, nested.toBuf());
  }

  Uint8List toBuf() {
    final out = <int>[];
    for (final f in _fields) {
      final key = (f.idx << 3) | (f.typ & 7);
      _writeVarint(out, key);
      if (f.typ == 0) {
        _writeVarint(out, f.vUint);
      } else if (f.typ == 2) {
        final blob = _blobs[f.vBytes];
        _writeVarint(out, blob.length);
        out.addAll(blob);
      }
    }
    return Uint8List.fromList(out);
  }

  void _writeVarint(List<int> dst, int v) {
    var val = v & 0xFFFFFFFF;
    while (val >= 128) {
      dst.add((val & 127) | 128);
      val >>= 7;
    }
    dst.add(val & 127);
  }
}

class _ProtoField {
  final int idx;
  final int typ;
  final int vUint;
  final int vBytes;

  _ProtoField({
    required this.idx,
    required this.typ,
    required this.vUint,
    required this.vBytes,
  });
}
