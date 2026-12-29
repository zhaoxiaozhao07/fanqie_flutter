import 'dart:convert';
import 'dart:io';

import 'package:fanqie_flutter/services/atomic_file.dart';
import 'package:fanqie_flutter/services/desktop_commands.dart';
import 'package:fanqie_flutter/services/file_export_service.dart';
import 'package:fanqie_flutter/services/reader_platform.dart';
import 'package:fanqie_flutter/services/reader_system_service.dart';
import 'package:fanqie_flutter/services/tts_service.dart';
import 'package:fanqie_flutter/widgets/desktop_shortcuts.dart';
import 'package:fanqie_flutter/widgets/quote_share_card_sheet.dart';
import 'package:fanqie_flutter/widgets/tts_player_panel.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'helpers/tts_audio.dart';

class _FakeQuoteExporter extends FileExportService {
  final FileExportResult Function(File source, String name, String mimeType)
  onSave;
  String? lastName;
  String? lastMimeType;
  int? lastByteLength;

  _FakeQuoteExporter(this.onSave);

  @override
  Future<FileExportResult> save(
    File source, {
    required String name,
    required String mimeType,
    String? requestId,
    bool Function()? isCancelled,
  }) async {
    lastName = name;
    lastMimeType = mimeType;
    lastByteLength = await source.exists() ? await source.length() : 0;
    return onSave(source, name, mimeType);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // 合法的 1x1 PNG 测试像素，用于验证离屏字节落盘与导出清理流程
  final syntheticPng = Uint8List.fromList([
    0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D,
    0x49, 0x48, 0x44, 0x52, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
    0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4, 0x89, 0x00, 0x00, 0x00,
    0x0A, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
    0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00, 0x00, 0x00, 0x00, 0x49,
    0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82,
  ]);

  group('Windows 与 macOS 桌面端功能对齐回归', () {
    for (final platform in [TargetPlatform.windows, TargetPlatform.macOS]) {
      final label = platform == TargetPlatform.windows ? 'Windows' : 'macOS';

      group('$label 桌面端', () {
        late Directory tempDir;
        late List<(String, Map<dynamic, dynamic>?)> channelCalls;

        setUp(() async {
          SharedPreferences.setMockInitialValues({});
          await SharedPreferences.getInstance();
          await ReaderSystemService.setMediaButtonBehavior(
            MediaButtonBehavior.segment,
          );
          tempDir = await Directory.systemTemp.createTemp(
            'desktop-parity-test-',
          );
          channelCalls = <(String, Map<dynamic, dynamic>?)>[];
          debugDefaultTargetPlatformOverride = platform;
          ReaderPlatform.resetForTesting();
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(ReaderPlatform.channel, (call) async {
                final args = call.arguments is Map
                    ? Map<dynamic, dynamic>.from(call.arguments as Map)
                    : null;
                channelCalls.add((call.method, args));
                if (call.method == 'getReaderCapabilities') {
                  return {
                    'tts': true,
                    'nativeSpeech': true,
                    'mediaPlayback': true,
                    'secureStorage': true,
                    'fileExport': true,
                    'fileImport': true,
                  };
                }
                if (call.method == 'seekAudio') {
                  return {'ok': true, 'positionMs': 15000, 'durationMs': 45000};
                }
                return true;
              });
          await ReaderPlatform.initialize();
        });

        tearDown(() async {
          ReaderPlatform.resetForTesting();
          debugDefaultTargetPlatformOverride = null;
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(ReaderPlatform.channel, null);
          for (var attempt = 0; attempt < 12; attempt++) {
            if (!await tempDir.exists()) break;
            try {
              await tempDir.delete(recursive: true);
              break;
            } on FileSystemException {
              if (attempt == 11) rethrow;
              await Future<void>.delayed(const Duration(milliseconds: 50));
            }
          }
        });

        void desktopWidgetTest(String name, WidgetTesterCallback body) {
          testWidgets(name, (tester) async {
            try {
              await body(tester);
            } finally {
              await tester.pumpWidget(const SizedBox.shrink());
              await tester.pumpAndSettle();
              tester.view.reset();
              debugDefaultTargetPlatformOverride = null;
            }
          });
        }

        desktopWidgetTest('金句卡片以居中弹窗打开并通过原生另存为导出 PNG', (tester) async {
          File? capturedTempFile;
          final exporter = _FakeQuoteExporter((source, name, mime) {
            capturedTempFile = source;
            return FileExportResult.saved('${tempDir.path}/exported_$name');
          });

          tester.view.physicalSize = const Size(1200, 820);
          tester.view.devicePixelRatio = 1;

          await tester.pumpWidget(
            MaterialApp(
              home: Scaffold(
                body: Builder(
                  builder: (context) => ElevatedButton(
                    onPressed: () => QuoteShareCardSheet.show(
                      context,
                      quote: '人生若只如初见，何事秋风悲画扇。',
                      bookName: '纳兰词:精选',
                      author: '纳兰性德',
                      chapterTitle: '木兰花',
                      noteText: '桌面端高清导出验证',
                      exportService: exporter,
                      temporaryDirectoryProvider: () async => tempDir,
                      pngBytesRenderer: () async => syntheticPng,
                    ),
                    child: const Text('打开金句'),
                  ),
                ),
              ),
            ),
          );

          await tester.tap(find.text('打开金句'));
          await tester.pumpAndSettle();

          // 应使用桌面居中 Dialog 而非 BottomSheet
          expect(
            find.byKey(const ValueKey('desktop-reader-dialog')),
            findsOneWidget,
          );
          expect(find.byType(BottomSheet), findsNothing);
          expect(find.text('保存海报图片'), findsOneWidget);

          await tester.tap(find.byKey(const ValueKey('quote-share-export-btn')));
          await tester.pump();
          for (var i = 0; i < 40 && find.byType(CircularProgressIndicator).evaluate().isNotEmpty; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 20)),
            );
            await tester.pump();
          }
          final tempExistsAfterExport = await tester.runAsync(
            () async => capturedTempFile != null && await capturedTempFile!.exists(),
          );
          await tester.pumpAndSettle();

          expect(exporter.lastMimeType, 'image/png');
          expect(exporter.lastName, startsWith('书摘_纳兰词_精选_'));
          expect(exporter.lastName, endsWith('.png'));
          expect(exporter.lastByteLength, syntheticPng.length);
          expect(capturedTempFile, isNotNull);
          expect(tempExistsAfterExport, isFalse);
          expect(find.textContaining('海报已保存到'), findsOneWidget);
          expect(tester.takeException(), isNull);
        });

        desktopWidgetTest('金句卡片取消另存为时清理临时文件并提示取消', (tester) async {
          File? capturedTempFile;
          final exporter = _FakeQuoteExporter((source, name, mime) {
            capturedTempFile = source;
            return const FileExportResult.cancelled();
          });

          tester.view.physicalSize = const Size(1200, 820);
          tester.view.devicePixelRatio = 1;

          await tester.pumpWidget(
            MaterialApp(
              home: Scaffold(
                body: Builder(
                  builder: (context) => ElevatedButton(
                    onPressed: () => QuoteShareCardSheet.show(
                      context,
                      quote: '醉后不知天在水，满船清梦压星河。',
                      bookName: '题龙阳县青草湖',
                      exportService: exporter,
                      temporaryDirectoryProvider: () async => tempDir,
                      pngBytesRenderer: () async => syntheticPng,
                    ),
                    child: const Text('打开金句'),
                  ),
                ),
              ),
            ),
          );

          await tester.tap(find.text('打开金句'));
          await tester.pumpAndSettle();
          await tester.tap(find.byKey(const ValueKey('quote-share-export-btn')));
          await tester.pump();
          for (var i = 0; i < 40 && find.byType(CircularProgressIndicator).evaluate().isNotEmpty; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 20)),
            );
            await tester.pump();
          }
          final tempExistsAfterExport = await tester.runAsync(
            () async => capturedTempFile != null && await capturedTempFile!.exists(),
          );
          await tester.pumpAndSettle();

          expect(exporter.lastMimeType, 'image/png');
          expect(tempExistsAfterExport, isFalse);
          expect(find.text('已取消保存海报'), findsOneWidget);
          expect(tester.takeException(), isNull);
        });

        desktopWidgetTest('经典听书设置暴露媒体键行为，且 seekAudio 与封面/进度参数透传原生通道', (
          tester,
        ) async {
          await tester.runAsync(() async {
            await ReaderSystemService.updateMediaPlaybackState(
              title: '雪中悍刀行',
              subtitle: '旁白 · 第一章',
              isPlaying: true,
              isActive: true,
              coverPath: '${tempDir.path}/cover.jpg',
              durationMs: 45000,
              positionMs: 12000,
            );
          });
          final mediaCall = channelCalls.lastWhere(
            (e) => e.$1 == 'updateMediaPlaybackState',
          );
          expect(mediaCall.$2?['coverPath'], '${tempDir.path}/cover.jpg');
          expect(mediaCall.$2?['durationMs'], 45000);
          expect(mediaCall.$2?['positionMs'], 12000);

          final sought = await tester.runAsync(
            () => ReaderSystemService.seekAudio(deltaMs: 15000),
          );
          expect(sought, isTrue);
          final seekCall = channelCalls.lastWhere((e) => e.$1 == 'seekAudio');
          expect(seekCall.$2?['deltaMs'], 15000);

          final tts = TtsService.forTesting(
            invoke: (method, args) async {
              if (method == 'readTtsSecret') return '';
              if (method == 'getNativeTtsVoices') return [];
              return true;
            },
            client: MockClient(
              (_) async => http.Response.bytes(silentTtsWav(), 200),
            ),
            temporary: () async => tempDir,
          );

          try {
            tester.view.physicalSize = const Size(1000, 760);
            tester.view.devicePixelRatio = 1;

            await tester.runAsync(() async {
              await tts.startChapter('第一章', '测试朗读段落。');
              await tts.pause();
            });

            await tester.pumpWidget(
              MaterialApp(
                home: Scaffold(
                  body: TtsPlayerPanel(onClose: () {}, service: tts),
                ),
              ),
            );
            await tester.pumpAndSettle();

            await tester.tap(find.byTooltip('发音与接口设置'));
            await tester.pumpAndSettle();

            expect(find.text('系统媒体键「上/下一曲」行为'), findsOneWidget);
            final seekOption = find.text('快进/快退 15 秒');
            await tester.ensureVisible(seekOption);
            await tester.tap(seekOption);
            await tester.pumpAndSettle();
            expect(
              ReaderSystemService.mediaButtonBehavior,
              MediaButtonBehavior.seek15s,
            );
            expect(tester.takeException(), isNull);
          } finally {
            await tester.runAsync(() async {
              await tts.stop();
              tts.dispose();
            });
          }
        });

        desktopWidgetTest('快捷键支持一键继续上次阅读与继续上次听书', (tester) async {
          final dispatched = <String>[];
          final owner = Object();
          DesktopCommands.register(owner, (cmd) {
            dispatched.add(cmd);
            return true;
          });
          addTearDown(() => DesktopCommands.register(owner, null));

          await tester.pumpWidget(
            const MaterialApp(
              home: DesktopShortcuts(
                child: Scaffold(body: Center(child: Text('桌面主页'))),
              ),
            ),
          );
          await tester.pumpAndSettle();

          final modifier = platform == TargetPlatform.macOS
              ? LogicalKeyboardKey.metaLeft
              : LogicalKeyboardKey.controlLeft;

          // Cmd/Ctrl + R -> continueReading
          await tester.sendKeyDownEvent(modifier);
          await tester.sendKeyDownEvent(LogicalKeyboardKey.keyR);
          await tester.sendKeyUpEvent(LogicalKeyboardKey.keyR);
          await tester.sendKeyUpEvent(modifier);
          await tester.pump();

          // Cmd/Ctrl + Shift + R -> continueListening
          await tester.sendKeyDownEvent(modifier);
          await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
          await tester.sendKeyDownEvent(LogicalKeyboardKey.keyR);
          await tester.sendKeyUpEvent(LogicalKeyboardKey.keyR);
          await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
          await tester.sendKeyUpEvent(modifier);
          await tester.pump();

          expect(dispatched, ['continueReading', 'continueListening']);
        });
      });
    }

    test('AtomicFile 在高频并发读写下保持完整原子落盘不触发共享冲突', () async {
      final dir = await Directory.systemTemp.createTemp('atomic-file-stress-');
      addTearDown(() async {
        for (var attempt = 0; attempt < 12; attempt++) {
          if (!await dir.exists()) return;
          try {
            await dir.delete(recursive: true);
            return;
          } on FileSystemException {
            if (attempt == 11) rethrow;
            await Future<void>.delayed(const Duration(milliseconds: 50));
          }
        }
      });

      final target = File('${dir.path}/queue.json');
      await AtomicFile.writeString(target, jsonEncode({'seq': 0}));

      var stopReading = false;
      var readSuccessCount = 0;
      final reader = Future<void>(() async {
        while (!stopReading) {
          try {
            final text = await target.readAsString();
            final decoded = jsonDecode(text) as Map<String, dynamic>;
            expect(decoded['seq'], isA<int>());
            readSuccessCount++;
          } on FileSystemException {
            // 读取侧若偶遇 Windows 替换瞬间允许重试，但绝不允许读出半截 JSON
          }
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
      });

      try {
        for (var i = 1; i <= 30; i++) {
          await AtomicFile.writeString(target, jsonEncode({'seq': i}));
          await Future<void>.delayed(const Duration(milliseconds: 2));
        }
      } finally {
        stopReading = true;
        await reader;
      }

      expect(readSuccessCount, greaterThan(0));
      final finalJson =
          jsonDecode(await target.readAsString()) as Map<String, dynamic>;
      expect(finalJson['seq'], 30);
    });
  });
}
