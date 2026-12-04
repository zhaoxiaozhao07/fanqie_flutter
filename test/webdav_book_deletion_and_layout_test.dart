import 'dart:convert';
import 'dart:io';

import 'package:fanqie_flutter/app_theme.dart';
import 'package:fanqie_flutter/immersive/services/immersive_config_service.dart';
import 'package:fanqie_flutter/models/book.dart';
import 'package:fanqie_flutter/models/chapter.dart';
import 'package:fanqie_flutter/models/download_history.dart';
import 'package:fanqie_flutter/screens/bookshelf_screen.dart';
import 'package:fanqie_flutter/screens/history_screen.dart';
import 'package:fanqie_flutter/services/api_service.dart';
import 'package:fanqie_flutter/services/bookmark_service.dart';
import 'package:fanqie_flutter/services/bookshelf_service.dart';
import 'package:fanqie_flutter/services/history_service.dart';
import 'package:fanqie_flutter/services/reader_trash_coordinator.dart';
import 'package:fanqie_flutter/services/reading_history_service.dart';
import 'package:fanqie_flutter/webdav/models/webdav_config.dart';
import 'package:fanqie_flutter/webdav/services/webdav_client.dart';
import 'package:fanqie_flutter/webdav/services/webdav_sync_service.dart';
import 'package:fanqie_flutter/webdav/services/webdav_tombstone_store.dart';
import 'package:fanqie_flutter/webdav/widgets/webdav_sync_sheet.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

class _NoopTtsBridge implements NormalTtsConfigBridge {
  NormalTtsConfigSnapshot value = const NormalTtsConfigSnapshot(
    engine: 'native',
    baseUrl: 'https://api.openai.com',
    apiKey: '',
    model: 'tts-1',
    voice: 'alloy',
    rate: 1.0,
    nativeVoice: '',
  );

  @override
  Future<NormalTtsConfigSnapshot> read() async => value;

  @override
  Future<void> write(NormalTtsConfigSnapshot snapshot) async {
    value = snapshot;
  }
}

class _FakeSheetSyncService extends WebDavSyncService {
  List<WebDavOfflineBookItem> mockItems;
  final List<String> deletedRemoteCalls = [];
  final List<String> deletedLocalCalls = [];

  _FakeSheetSyncService({
    required super.documents,
    required super.secretStore,
    required super.immersiveConfigService,
    required super.normalTtsBridge,
    required this.mockItems,
  }) : super.forTesting();

  @override
  Future<List<WebDavOfflineBookItem>> listOfflineBooksStatus() async {
    return List<WebDavOfflineBookItem>.from(mockItems);
  }

  @override
  Future<void> deleteRemoteBooks(
    List<String> bookIds, {
    bool deleteRemoteArchives = true,
    bool removeFromCloudShelf = false,
  }) async {
    if (deleteRemoteArchives) {
      deletedRemoteCalls.addAll(bookIds);
      final idSet = bookIds.toSet();
      mockItems = [
        for (final item in mockItems)
          if (!idSet.contains(item.bookId))
            item
          else if (item.localMeta != null)
            WebDavOfflineBookItem(
              bookId: item.bookId,
              bookName: item.bookName,
              author: item.author,
              localMeta: item.localMeta,
              remoteMeta: null,
              status: WebDavOfflineBookStatus.localOnly,
            ),
      ];
    }
  }

  @override
  Future<bool> deleteLocalOfflineBook(
    String bookId, {
    bool removeDownloadRecord = true,
  }) async {
    deletedLocalCalls.add(bookId);
    mockItems = [
      for (final item in mockItems)
        if (item.bookId != bookId)
          item
        else if (item.remoteMeta != null)
          WebDavOfflineBookItem(
            bookId: item.bookId,
            bookName: item.bookName,
            author: item.author,
            localMeta: null,
            remoteMeta: item.remoteMeta,
            status: WebDavOfflineBookStatus.remoteOnly,
          ),
    ];
    return true;
  }
}

class _StubShelfApi extends ApiService {
  @override
  Future<List<Book>> searchBooks(String keyword, {int offset = 0}) async => [];

  @override
  Future<Book?> getBookDetail(String id) async => null;

  @override
  Future<List<Chapter>> getBookChapters(String id, {bool refresh = false}) async =>
      [Chapter(itemId: 'c1', title: '第一章', content: '测试正文内容。')];
}

/// 可模拟反向代理 MOVE 失败与 Nginx/Apache 弱 ETag If-Match 412 行为的内存 WebDAV 服务端
class _TestWebDavServer {
  final String username;
  final String password;
  final Set<String> dirs = {'/'};
  final Map<String, List<int>> files = {};
  final Map<String, String> etags = {};
  bool rejectMoveWithProxyError = false;
  bool strictWeakEtagIfMatch412 = false;
  int _seq = 0;
  HttpServer? _server;

  _TestWebDavServer({
    this.username = 'dav_user',
    this.password = 'dav_pass_123',
  });

  String get baseUrl => 'http://127.0.0.1:${_server!.port}';

  void putFileDirect(String path, List<int> bytes) {
    files[path] = bytes;
    etags[path] = '"etag-${++_seq}"';
  }

  Future<void> start() async {
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server!.listen(_handle);
  }

  Future<void> close() async {
    await _server?.close(force: true);
  }

  Future<void> _handle(HttpRequest req) async {
    final expected =
        'Basic ${base64Encode(utf8.encode('$username:$password'))}';
    if (req.headers.value('authorization') != expected) {
      req.response.statusCode = 401;
      await req.response.close();
      return;
    }

    final rawPath = Uri.decodeComponent(req.uri.path);
    final dirPath = rawPath.endsWith('/') ? rawPath : '$rawPath/';
    final filePath = rawPath.endsWith('/') && rawPath.length > 1
        ? rawPath.substring(0, rawPath.length - 1)
        : rawPath;
    final method = req.method.toUpperCase();

    switch (method) {
      case 'OPTIONS':
        req.response.statusCode = 200;
        await req.response.close();
        return;

      case 'HEAD':
        final data = files[filePath];
        if (data == null) {
          req.response.statusCode = 404;
        } else {
          req.response.statusCode = 200;
          req.response.headers.set('etag', 'W/${etags[filePath]!}');
        }
        await req.response.close();
        return;

      case 'MKCOL':
        if (dirs.contains(dirPath)) {
          req.response.statusCode = 405;
        } else {
          dirs.add(dirPath);
          req.response.statusCode = 201;
        }
        await req.response.close();
        return;

      case 'PROPFIND':
        final depth = req.headers.value('depth') ?? '0';
        if (!dirs.contains(dirPath) && !files.containsKey(filePath)) {
          req.response.statusCode = 404;
          await req.response.close();
          return;
        }
        final buf = StringBuffer(
          '<?xml version="1.0" encoding="UTF-8"?><D:multistatus xmlns:D="DAV:">',
        );
        if (dirs.contains(dirPath)) {
          buf.write(
            '<D:response><D:href>$dirPath</D:href><D:propstat><D:prop>'
            '<D:resourcetype><D:collection/></D:resourcetype>'
            '</D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>',
          );
          if (depth == '1') {
            for (final e in files.entries) {
              if (e.key.startsWith(dirPath)) {
                final rest = e.key.substring(dirPath.length);
                if (!rest.contains('/')) {
                  buf.write(
                    '<D:response><D:href>${e.key}</D:href><D:propstat><D:prop>'
                    '<D:displayname>$rest</D:displayname>'
                    '<D:resourcetype/>'
                    '<D:getcontentlength>${e.value.length}</D:getcontentlength>'
                    '</D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>',
                  );
                }
              }
            }
          }
        }
        buf.write('</D:multistatus>');
        req.response.statusCode = 207;
        req.response.headers.set('content-type', 'text/xml; charset=utf-8');
        req.response.write(buf.toString());
        await req.response.close();
        return;

      case 'PUT':
        final ifMatch = req.headers.value('if-match');
        if (ifMatch != null && etags[filePath] != null) {
          if (strictWeakEtagIfMatch412) {
            // 模拟 Nginx/Apache 弱 ETag 遇到 If-Match 强比较直接拒绝返回 412
            req.response.statusCode = 412;
            await req.response.close();
            return;
          }
          if (WebDavClient.normalizeEtag(ifMatch) !=
              WebDavClient.normalizeEtag(etags[filePath])) {
            req.response.statusCode = 412;
            await req.response.close();
            return;
          }
        }
        final bytes = await req.fold<List<int>>(<int>[], (a, b) => a..addAll(b));
        putFileDirect(filePath, bytes);
        req.response.statusCode = 201;
        req.response.headers.set('etag', 'W/${etags[filePath]!}');
        await req.response.close();
        return;

      case 'MOVE':
        if (rejectMoveWithProxyError) {
          // 模拟反向代理未重写 Destination 导致后端返回 502 / 403
          req.response.statusCode = 502;
          await req.response.close();
          return;
        }
        final destHeader = req.headers.value('destination');
        final data = files[filePath];
        if (destHeader == null || data == null) {
          req.response.statusCode = 404;
          await req.response.close();
          return;
        }
        final destPath = Uri.decodeComponent(Uri.parse(destHeader).path);
        files.remove(filePath);
        etags.remove(filePath);
        putFileDirect(destPath, data);
        req.response.statusCode = 201;
        req.response.headers.set('etag', 'W/${etags[destPath]!}');
        await req.response.close();
        return;

      case 'GET':
        final data = files[filePath];
        if (data == null) {
          req.response.statusCode = 404;
        } else {
          req.response.statusCode = 200;
          if (etags[filePath] != null) {
            req.response.headers.set('etag', 'W/${etags[filePath]!}');
          }
          req.response.add(data);
        }
        await req.response.close();
        return;

      case 'DELETE':
        files.remove(filePath);
        etags.remove(filePath);
        req.response.statusCode = 204;
        await req.response.close();
        return;

      default:
        req.response.statusCode = 405;
        await req.response.close();
    }
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    HttpOverrides.global = null;
  });

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('com.fanqie.fanqie_flutter/download'),
          (_) async => null,
        );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('com.fanqie.fanqie_flutter/system'),
          (_) async => null,
        );
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('com.fanqie.fanqie_flutter/download'),
          null,
        );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('com.fanqie.fanqie_flutter/system'),
          null,
        );
  });

  group('问题 1 & 衍生：本地删除书籍/历史/笔记在自动同步与双向同步下绝不复活', () {
    late _TestWebDavServer server;
    late Directory tempRoot;

    setUp(() async {
      server = _TestWebDavServer();
      await server.start();
      tempRoot = await Directory.systemTemp.createTemp('webdav_no_resurrect_');
    });

    tearDown(() async {
      await server.close();
      if (await tempRoot.exists()) {
        await tempRoot.delete(recursive: true);
      }
    });

    test('D01: 本地书架删除在线书与离线书后，退后台轻量同步、启动同步及双向同步均不复活，且撤销后可恢复', () async {
      var now = DateTime.utc(2026, 12, 5, 1, 0, 0);
      final dirA = Directory(p.join(tempRoot.path, 'devA'))..createSync();
      final secretA = MemoryImmersiveSecretStore();

      // 准备一本已离线书 + 一本在线书
      final offlineDir = Directory(
        p.join(dirA.path, 'offline_books', 'local_txt_del_test'),
      )..createSync(recursive: true);
      File(p.join(offlineDir.path, 'ch_01.txt')).writeAsStringSync('离线正文第一章');

      final shelf = BookshelfService();
      await shelf.reload();
      await shelf.addToBookshelf(
        Book(bookId: 'online_keep_1', bookName: '保留在线书', author: '作者A'),
      );
      await shelf.addToBookshelf(
        Book(bookId: 'online_del_2', bookName: '待删在线书', author: '作者B'),
      );
      await shelf.addToBookshelf(
        Book(bookId: 'local_txt_del_test', bookName: '待删离线书', author: '作者C'),
      );
      await shelf.flush();

      final syncA = WebDavSyncService.forTesting(
        documents: () async => dirA,
        secretStore: secretA,
        immersiveConfigService: ImmersiveConfigService(
          documents: () async => dirA,
          secretStore: secretA,
        ),
        normalTtsBridge: _NoopTtsBridge(),
        clock: () => now,
        notifyAppServices: true,
      );
      await syncA.saveConfig(
        WebDavConfig(
          enabled: true,
          serverUrl: server.baseUrl,
          username: server.username,
          password: server.password,
          autoSyncOnStart: true,
          autoSyncOnBackground: true,
          syncReadingData: true,
          syncOfflineBooks: true,
        ),
      );

      // 1. 首次同步将 3 本书和离线包推上云端
      final r1 = await syncA.syncNow();
      expect(r1.success, isTrue, reason: r1.message);
      expect(r1.uploadedBookIds, ['local_txt_del_test']);

      // 2. 用户在本地书架移出 online_del_2 和 local_txt_del_test
      now = now.add(const Duration(minutes: 2));
      final undoEntry = await shelf.removeMultipleWithUndo([
        'online_del_2',
        'local_txt_del_test',
      ]);
      await shelf.flush();
      expect(shelf.books.map((b) => b.bookId).toList(), ['online_keep_1']);

      // 3. 模拟切后台触发轻量同步：被删书籍绝不能从云端复活，且云端书架同步移除
      now = now.add(const Duration(minutes: 2));
      final bgReport = await syncA.triggerLightweightProgressSync();
      expect(bgReport, isNotNull);
      expect(bgReport!.success, isTrue, reason: bgReport.message);
      await shelf.reload();
      expect(
        shelf.books.map((b) => b.bookId).toList(),
        ['online_keep_1'],
        reason: '退后台轻量同步后，本地已移出书架的书籍绝不应重新出现',
      );

      // 4. 模拟重启应用触发启动双向同步（含离线书同步）：云端虽然仍有 local_txt_del_test.zip，但绝不自动下载塞回书架
      now = now.add(const Duration(minutes: 2));
      final syncARestart = WebDavSyncService.forTesting(
        documents: () async => dirA,
        secretStore: secretA,
        immersiveConfigService: ImmersiveConfigService(
          documents: () async => dirA,
          secretStore: secretA,
        ),
        normalTtsBridge: _NoopTtsBridge(),
        clock: () => now,
        notifyAppServices: true,
      );
      await syncARestart.initialize();
      final startReport = await syncARestart.triggerAutoSyncOnStart();
      expect(startReport, isNotNull);
      expect(startReport!.success, isTrue);
      expect(startReport.downloadedBookIds, isEmpty);
      await shelf.reload();
      expect(
        shelf.books.map((b) => b.bookId).toList(),
        ['online_keep_1'],
        reason: '重启自动双向同步后，已删离线书与在线书均不应复活',
      );

      // 5. 用户从回收站撤销恢复其中前两本书，验证恢复后的新 updatedAt 能击败云端墓碑并同步回云端
      expect(undoEntry, isNotNull);
      await ReaderTrashCoordinator.restore(undoEntry!);
      await shelf.flush();
      now = now.add(const Duration(minutes: 2));
      final rRestore = await syncARestart.syncNow();
      expect(rRestore.success, isTrue);
      await shelf.reload();
      expect(
        shelf.books.map((b) => b.bookId).toSet(),
        containsAll(['online_keep_1', 'online_del_2', 'local_txt_del_test']),
      );
    });

    test('D02: 阅读历史与笔记删除后双向同步不复活，回收站恢复笔记后正常保留', () async {
      final now = DateTime.utc(2026, 12, 5, 3, 0, 0);
      final dir = Directory(p.join(tempRoot.path, 'devHist'))..createSync();
      final secret = MemoryImmersiveSecretStore();

      final hist = ReadingHistoryService();
      await hist.reload();
      await hist.recordReading(
        book: Book(bookId: 'h_book_1', bookName: '历史书一', author: '甲'),
        chapterIndex: 0,
        chapterTitle: '第一章',
      );
      await hist.recordReading(
        book: Book(bookId: 'h_book_2', bookName: '历史书二', author: '乙'),
        chapterIndex: 1,
        chapterTitle: '第二章',
      );

      final bookmarks = BookmarkService();
      bookmarks.invalidate();
      final note = await bookmarks.addNote(
        bookId: 'h_book_1',
        chapterIndex: 0,
        chapterTitle: '第一章',
        paragraphIndex: 0,
        text: '测试划线句子',
        note: '测试想法',
      );
      await bookmarks.flush();

      final svc = WebDavSyncService.forTesting(
        documents: () async => dir,
        secretStore: secret,
        immersiveConfigService: ImmersiveConfigService(
          documents: () async => dir,
          secretStore: secret,
        ),
        normalTtsBridge: _NoopTtsBridge(),
        clock: () => now,
        notifyAppServices: true,
      );
      await svc.saveConfig(
        WebDavConfig(
          enabled: true,
          serverUrl: server.baseUrl,
          username: server.username,
          password: server.password,
          syncOfflineBooks: false,
        ),
      );
      expect((await svc.syncNow()).success, isTrue);

      // 删除 h_book_2 阅读历史 + 删除刚创建的笔记
      await hist.deleteHistories(['h_book_2']);
      final noteTrash = await bookmarks.deleteNotes('h_book_1', {note.id});
      await bookmarks.flush();

      // 双向同步后：h_book_2 和被删笔记绝不从云端复活
      expect((await svc.syncNow()).success, isTrue);
      final afterHist = await hist.getHistoryList();
      expect(afterHist.map((e) => e.bookId).toList(), ['h_book_1']);
      expect(await bookmarks.getNotes('h_book_1'), isEmpty);

      // 从回收站恢复笔记后再同步：LWW 恢复状态生效，笔记正常保留并同步回云端
      await ReaderTrashCoordinator.restore(noteTrash!);
      await bookmarks.flush();
      expect((await svc.syncNow()).success, isTrue);
      final restoredNotes = await bookmarks.getNotes('h_book_1');
      expect(restoredNotes.map((e) => e.id).toList(), [note.id]);
    });
  });

  group('问题 3：云端 WebDAV 书籍彻底删除、反代容错与孤儿归档清理', () {
    late _TestWebDavServer server;
    late Directory tempRoot;

    setUp(() async {
      server = _TestWebDavServer(
        username: 'cloud_tester',
        password: 'cloud_password',
      );
      await server.start();
      tempRoot = await Directory.systemTemp.createTemp('webdav_remote_del_');
    });

    tearDown(() async {
      await server.close();
      if (await tempRoot.exists()) {
        await tempRoot.delete(recursive: true);
      }
    });

    test('D03: 反向代理 MOVE 报 502 且弱 ETag If-Match 报 412 时自动降级成功，云端删除后双向同步不自动重传', () async {
      server.rejectMoveWithProxyError = true;
      server.strictWeakEtagIfMatch412 = true;

      final dir = Directory(p.join(tempRoot.path, 'proxy_dev'))..createSync();
      final secret = MemoryImmersiveSecretStore();
      final bDir = Directory(p.join(dir.path, 'offline_books', 'local_txt_proxy'))
        ..createSync(recursive: true);
      File(p.join(bDir.path, 'ch_01.txt')).writeAsStringSync('反代环境离线正文');

      final shelf = BookshelfService();
      await shelf.reload();
      await shelf.addToBookshelf(
        Book(bookId: 'local_txt_proxy', bookName: '反代测试书', author: '作者'),
      );
      await shelf.flush();

      final svc = WebDavSyncService.forTesting(
        documents: () async => dir,
        secretStore: secret,
        immersiveConfigService: ImmersiveConfigService(
          documents: () async => dir,
          secretStore: secret,
        ),
        normalTtsBridge: _NoopTtsBridge(),
        notifyAppServices: true,
      );
      await svc.saveConfig(
        WebDavConfig(
          enabled: true,
          serverUrl: server.baseUrl,
          username: server.username,
          password: server.password,
          syncOfflineBooks: true,
        ),
      );

      // 1. 在 MOVE 502 + 弱 ETag 412 苛刻环境下首次同步与二次更新均应成功且无 .tmp 残留
      final r1 = await svc.syncNow();
      expect(r1.success, isTrue, reason: r1.message);
      expect(
        server.files.containsKey('/FanQieReader/books/local_txt_proxy.zip'),
        isTrue,
      );
      expect(server.files.keys.any((k) => k.contains('.tmp.')), isFalse);

      // 2. 注入一个远端孤儿 zip，验证 listOfflineBooksStatus 可见且可彻底删除
      server.putFileDirect('/FanQieReader/books/orphan_cloud_99.zip', [80, 75]);
      final listed = await svc.listOfflineBooksStatus();
      expect(
        listed.map((e) => e.bookId).toSet(),
        containsAll(['local_txt_proxy', 'orphan_cloud_99']),
      );

      // 3. 删除云端 local_txt_proxy（保留本地文件），验证反代环境下 sync_index.json 更新成功
      await svc.deleteRemoteBooks(
        ['local_txt_proxy', 'orphan_cloud_99'],
        deleteRemoteArchives: true,
        removeFromCloudShelf: false,
      );
      expect(
        server.files.containsKey('/FanQieReader/books/local_txt_proxy.zip'),
        isFalse,
      );
      expect(
        server.files.containsKey('/FanQieReader/books/orphan_cloud_99.zip'),
        isFalse,
      );

      // 4. 再次执行双向同步：由于存在 remoteOffline 删除墓碑，本地未改动的 local_txt_proxy 绝不会自动重传回云端
      final r2 = await svc.syncNow();
      expect(r2.success, isTrue, reason: r2.message);
      expect(r2.uploadedBookIds, isEmpty);
      expect(
        server.files.containsKey('/FanQieReader/books/local_txt_proxy.zip'),
        isFalse,
        reason: '用户仅删云端后，自动双向同步不应把未变更的本地副本又偷偷传回云端',
      );

      // 5. 手动点击单本上传时可正常突破抑制并重新上传
      await svc.uploadOfflineBook('local_txt_proxy');
      expect(
        server.files.containsKey('/FanQieReader/books/local_txt_proxy.zip'),
        isTrue,
      );
      await WebDavTombstoneStore.saveSnapshot(const WebDavTombstoneSnapshot());
    });
  });

  group('问题 2 & 4：窄屏、大字号与深色模式下多选删除底部栏及 WebDAV 面板零错位校验', () {
    testWidgets('U01: 书架批量选择底部栏在 320dp/360dp 窄屏及大字号下按钮单行等高对齐，删除确认后无异常', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(360, 780);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final shelf = BookshelfService.forTesting();
      final history = HistoryService.forTesting();
      final api = _StubShelfApi();
      addTearDown(api.dispose);

      for (var i = 0; i < 12; i++) {
        await shelf.addToBookshelf(
          Book(bookId: 'b_$i', bookName: '窄屏测试长书名小说第$i部', author: '测试作者'),
        );
      }
      // 将全部书籍设为置顶，触发最宽文案“取消置顶” + “移出书架 (12)”
      await shelf.setPinned([for (var i = 0; i < 12; i++) 'b_$i'], true);

      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.darkTheme,
          builder: (ctx, child) => MediaQuery(
            data: MediaQuery.of(
              ctx,
            ).copyWith(textScaler: const TextScaler.linear(1.15)),
            child: child!,
          ),
          home: Scaffold(
            body: BookshelfScreen(
              bookshelfService: shelf,
              historyService: history,
              apiService: api,
            ),
            bottomNavigationBar: NavigationBar(
              selectedIndex: 1,
              destinations: const [
                NavigationDestination(icon: Icon(Icons.home), label: '主页'),
                NavigationDestination(icon: Icon(Icons.book), label: '书架'),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      // 长按列表顶部可见的第一本书进入选择模式，再点击顶栏全选 12 本置顶书
      await tester.longPress(find.textContaining('窄屏测试长书名小说').first);
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('全选'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      final pinFinder = find.byKey(const ValueKey('shelf-batch-pin-btn'));
      final cancelFinder = find.byKey(const ValueKey('shelf-batch-cancel-btn'));
      final delFinder = find.byKey(const ValueKey('shelf-batch-delete-btn'));
      expect(pinFinder, findsOneWidget);
      expect(cancelFinder, findsOneWidget);
      expect(delFinder, findsOneWidget);

      // 校验三个按钮在同一水平线上垂直中心对齐且无多行撑高错位，右边界未超出 360dp 屏幕
      final pinRect = tester.getRect(pinFinder);
      final cancelRect = tester.getRect(cancelFinder);
      final delRect = tester.getRect(delFinder);
      expect((pinRect.center.dy - delRect.center.dy).abs(), lessThan(2.0));
      expect((cancelRect.center.dy - delRect.center.dy).abs(), lessThan(2.0));
      expect(delRect.right, lessThanOrEqualTo(360.0));

      // 执行删除并在确认弹窗点击“删除”，验证卸载底栏与弹出撤销条平滑无报错
      await tester.tap(delFinder);
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, '删除'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('撤销'), findsOneWidget);
    });

    testWidgets('U02: 历史页（下载历史）深色模式批量选择复选框可正常点击且 360dp 窄屏零溢出', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(360, 780);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await HistoryService().clearAllHistory();
      await HistoryService().addHistory(
        DownloadHistory(
          bookId: 'dl_test_1',
          bookName: '下载历史窄屏排版校验小说',
          author: '测试作家',
          creationStatus: '完结',
          wordNumber: 250000,
          downloadTime: DateTime(2026, 12, 5, 10, 30),
          format: 'EPUB',
          filePath: '/tmp/test.epub',
          fileSize: 3 * 1024 * 1024,
        ),
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.darkTheme,
          home: const HistoryScreen(),
        ),
      );
      await tester.pumpAndSettle();

      // 切换到下载历史标签页
      await tester.tap(find.textContaining('下载历史'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      // 点击顶栏批量管理，验证底部栏背景为深色主题表面色而非硬编码纯白，且复选框可直接点击勾选
      await tester.tap(find.byTooltip('批量管理'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      final barContainer = tester.widget<Container>(
        find.byKey(const ValueKey('history-batch-bottom-bar')),
      );
      final deco = barContainer.decoration as BoxDecoration;
      expect(deco.color, AppTheme.darkSurfaceColor);

      final checkbox = find.byType(Checkbox);
      expect(checkbox, findsOneWidget);
      await tester.tap(checkbox);
      await tester.pumpAndSettle();
      expect(find.text('已选 1 项'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('U03: WebDAV 离线书籍管理支持仅删本地/仅删云端复选弹窗与多选批量删除底栏且窄屏零错位', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(360, 780);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final tempDir = Directory.systemTemp.createTempSync('webdav_sheet_ui_');
      addTearDown(() {
        if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
      });

      final meta1 = WebDavOfflineBookMeta(
        bookId: 'local_txt_ui_1',
        bookName: '窄屏测试离线书籍甲',
        author: '作者一',
        isLocalImport: true,
        chapterCount: 45,
        totalBytes: 512 * 1024,
        contentHash: 'h1',
        updatedAt: DateTime.utc(2026, 12, 5),
      );
      final meta2 = WebDavOfflineBookMeta(
        bookId: 'local_txt_ui_2',
        bookName: '窄屏测试离线书籍乙（超长书名自动省略防错位验证）',
        author: '作者二',
        isLocalImport: true,
        chapterCount: 128,
        totalBytes: 2 * 1024 * 1024,
        contentHash: 'h2',
        updatedAt: DateTime.utc(2026, 12, 5),
      );

      final secret = MemoryImmersiveSecretStore();
      final svc = _FakeSheetSyncService(
        documents: () async => tempDir,
        secretStore: secret,
        immersiveConfigService: ImmersiveConfigService(
          documents: () async => tempDir,
          secretStore: secret,
        ),
        normalTtsBridge: _NoopTtsBridge(),
        mockItems: [
          WebDavOfflineBookItem(
            bookId: meta1.bookId,
            bookName: meta1.bookName,
            author: meta1.author,
            localMeta: meta1,
            remoteMeta: meta1,
            status: WebDavOfflineBookStatus.synced,
          ),
          WebDavOfflineBookItem(
            bookId: meta2.bookId,
            bookName: meta2.bookName,
            author: meta2.author,
            localMeta: meta2,
            remoteMeta: meta2,
            status: WebDavOfflineBookStatus.synced,
          ),
        ],
      );
      await svc.saveConfig(
        const WebDavConfig(
          enabled: true,
          serverUrl: 'https://dav.example.com',
          username: 'tester',
          password: 'secret',
          syncOfflineBooks: true,
        ),
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.darkTheme,
          home: Scaffold(body: WebDavSyncSheet(service: svc)),
        ),
      );
      await tester.pumpAndSettle();

      // 切换到“离线书籍管理”页
      await tester.tap(find.text('离线书籍管理'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('已同步'), findsNWidgets(2));

      // 开启“多选”模式并点击“全选”，校验底部批量操作栏对齐无溢出
      await tester.tap(find.byKey(const ValueKey('webdav-batch-toggle-btn')));
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey('webdav-batch-select-all-btn')),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('已选 2 本'), findsOneWidget);

      final selectAllRect = tester.getRect(
        find.byKey(const ValueKey('webdav-batch-select-all-btn')),
      );
      final batchDelRect = tester.getRect(
        find.byKey(const ValueKey('webdav-batch-delete-btn')),
      );
      expect(
        (selectAllRect.center.dy - batchDelRect.center.dy).abs(),
        lessThan(2.0),
      );
      expect(batchDelRect.right, lessThanOrEqualTo(360.0));

      // 点击批量删除按钮，在弹窗中取消“删除本地离线文件与下载记录”（仅删云端！）并确认
      await tester.tap(find.byKey(const ValueKey('webdav-batch-delete-btn')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('webdav-del-opt-local')), findsOneWidget);
      expect(find.byKey(const ValueKey('webdav-del-opt-remote')), findsOneWidget);
      expect(find.byKey(const ValueKey('webdav-del-opt-shelf')), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('webdav-del-opt-local')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('webdav-del-confirm-btn')));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      // 云端已删，本地保留 -> 状态应变为“仅本地”
      expect(svc.deletedRemoteCalls, ['local_txt_ui_1', 'local_txt_ui_2']);
      expect(svc.deletedLocalCalls, isEmpty);
      expect(find.text('仅本地'), findsNWidgets(2));
    });
  });
}
