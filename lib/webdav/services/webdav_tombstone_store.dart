import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

/// 批注（笔记/书签）最后写入胜出（LWW）删除/恢复状态项
class WebDavAnnotationState {
  final DateTime at;
  final bool deleted;

  const WebDavAnnotationState({required this.at, required this.deleted});

  Map<String, dynamic> toJson() => {
    'at': at.toUtc().toIso8601String(),
    'deleted': deleted,
  };

  static WebDavAnnotationState? tryParse(Object? raw) {
    if (raw is! Map) return null;
    final dt = DateTime.tryParse(raw['at']?.toString() ?? '');
    if (dt == null) return null;
    return WebDavAnnotationState(at: dt.toUtc(), deleted: raw['deleted'] == true);
  }
}

/// WebDAV 多端同步删除墓碑快照（防止本地已删除书籍或记录在双向同步时复活）
class WebDavTombstoneSnapshot {
  /// 书架移除墓碑（bookId -> UTC 删除时间，跨设备同步）
  final Map<String, DateTime> bookshelf;

  /// 阅读历史移除墓碑（bookId -> UTC 删除时间，跨设备同步）
  final Map<String, DateTime> readingHistory;

  /// 笔记与书签 LWW 删除/恢复状态（`<targetKey>:<itemId>` -> 状态，跨设备同步）
  final Map<String, WebDavAnnotationState> annotations;

  /// 云端离线书删除墓碑（bookId -> UTC 删除时间，跨设备同步）
  final Map<String, DateTime> remoteOffline;

  /// 本机主动清理离线缓存或移出书架的记录（bookId -> UTC 时间，仅本机保留）
  final Map<String, DateTime> localOfflineEvicted;

  const WebDavTombstoneSnapshot({
    this.bookshelf = const {},
    this.readingHistory = const {},
    this.annotations = const {},
    this.remoteOffline = const {},
    this.localOfflineEvicted = const {},
  });

  bool get isEmpty =>
      bookshelf.isEmpty &&
      readingHistory.isEmpty &&
      annotations.isEmpty &&
      remoteOffline.isEmpty &&
      localOfflineEvicted.isEmpty;

  WebDavTombstoneSnapshot copyWith({
    Map<String, DateTime>? bookshelf,
    Map<String, DateTime>? readingHistory,
    Map<String, WebDavAnnotationState>? annotations,
    Map<String, DateTime>? remoteOffline,
    Map<String, DateTime>? localOfflineEvicted,
  }) {
    return WebDavTombstoneSnapshot(
      bookshelf: bookshelf ?? this.bookshelf,
      readingHistory: readingHistory ?? this.readingHistory,
      annotations: annotations ?? this.annotations,
      remoteOffline: remoteOffline ?? this.remoteOffline,
      localOfflineEvicted: localOfflineEvicted ?? this.localOfflineEvicted,
    );
  }

  /// 导出随 reading_data.json 跨端同步的阅读墓碑结构
  Map<String, dynamic> toReadingSyncJson() => {
    'version': 1,
    'bookshelf': _encodeMap(bookshelf),
    'reading_history': _encodeMap(readingHistory),
    if (annotations.isNotEmpty) 'annotations': _encodeAnnotations(annotations),
  };

  /// 导出本地完整持久化结构
  Map<String, dynamic> toLocalJson() => {
    'version': 1,
    'bookshelf': _encodeMap(bookshelf),
    'reading_history': _encodeMap(readingHistory),
    if (annotations.isNotEmpty) 'annotations': _encodeAnnotations(annotations),
    'remote_offline': _encodeMap(remoteOffline),
    'local_offline_evicted': _encodeMap(localOfflineEvicted),
  };

  factory WebDavTombstoneSnapshot.fromLocalJson(Map<String, dynamic> json) {
    return WebDavTombstoneSnapshot(
      bookshelf: _decodeMap(json['bookshelf']),
      readingHistory: _decodeMap(json['reading_history']),
      annotations: _decodeAnnotations(json['annotations']),
      remoteOffline: _decodeMap(json['remote_offline']),
      localOfflineEvicted: _decodeMap(json['local_offline_evicted']),
    );
  }

  factory WebDavTombstoneSnapshot.fromReadingSyncJson(Object? raw) {
    if (raw is! Map) return const WebDavTombstoneSnapshot();
    return WebDavTombstoneSnapshot(
      bookshelf: _decodeMap(raw['bookshelf']),
      readingHistory: _decodeMap(raw['reading_history']),
      annotations: _decodeAnnotations(raw['annotations']),
    );
  }

  static Map<String, Map<String, dynamic>> _encodeAnnotations(
    Map<String, WebDavAnnotationState> map,
  ) {
    final keys = map.keys.toList()..sort();
    return {for (final k in keys) k: map[k]!.toJson()};
  }

  static Map<String, WebDavAnnotationState> _decodeAnnotations(Object? raw) {
    if (raw is! Map) return {};
    final out = <String, WebDavAnnotationState>{};
    for (final entry in raw.entries) {
      final k = entry.key.toString().trim();
      if (k.isEmpty) continue;
      final parsed = WebDavAnnotationState.tryParse(entry.value);
      if (parsed != null) out[k] = parsed;
    }
    return out;
  }

  static Map<String, String> _encodeMap(Map<String, DateTime> map) {
    final keys = map.keys.toList()..sort();
    return {
      for (final k in keys) k: map[k]!.toUtc().toIso8601String(),
    };
  }

  static Map<String, DateTime> _decodeMap(Object? raw) {
    if (raw is! Map) return {};
    final out = <String, DateTime>{};
    for (final entry in raw.entries) {
      final id = entry.key.toString().trim();
      if (id.isEmpty) continue;
      final dt = DateTime.tryParse(entry.value?.toString() ?? '');
      if (dt != null) {
        out[id] = dt.toUtc();
      }
    }
    return out;
  }

  static Map<String, String> encodeTimeMap(Map<String, DateTime> map) =>
      _encodeMap(map);

  static Map<String, DateTime> decodeTimeMap(Object? raw) => _decodeMap(raw);
}

/// WebDAV 同步墓碑持久化与合并服务
class WebDavTombstoneStore {
  static const String preferencesKey = 'webdav_sync_tombstones_v1';
  static const int _maxEntriesPerBucket = 2000;
  static const Duration _retention = Duration(days: 180);
  static final RegExp _validId = RegExp(r'^[a-zA-Z0-9_-]{1,180}$');

  static Future<void>? _serial;

  static Future<T> _runSerial<T>(Future<T> Function() action) {
    final prev = _serial;
    final operation = prev == null
        ? Future<T>.sync(action)
        : prev.catchError((_) {}).then((_) => action());
    late final Future<void> pending;
    pending = operation
        .then<void>((_) {}, onError: (Object _, StackTrace _) {})
        .whenComplete(() {
          if (identical(_serial, pending)) {
            _serial = null;
          }
        });
    _serial = pending;
    return operation;
  }

  /// 读取当前本机保存的墓碑快照
  static Future<WebDavTombstoneSnapshot> read() async {
    final pending = _serial;
    if (pending != null) {
      await pending.catchError((_) {});
    }
    return _readUnlocked();
  }

  static Future<WebDavTombstoneSnapshot> _readUnlocked() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(preferencesKey);
    if (raw == null || raw.isEmpty) {
      return const WebDavTombstoneSnapshot();
    }
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        return WebDavTombstoneSnapshot.fromLocalJson(
          Map<String, dynamic>.from(decoded),
        );
      }
    } catch (_) {}
    return const WebDavTombstoneSnapshot();
  }

  static Future<void> _writeUnlocked(
    WebDavTombstoneSnapshot snapshot, {
    DateTime? now,
  }) async {
    final refNow = (now ?? DateTime.now()).toUtc();
    final pruned = WebDavTombstoneSnapshot(
      bookshelf: _pruneBucket(snapshot.bookshelf, refNow),
      readingHistory: _pruneBucket(snapshot.readingHistory, refNow),
      annotations: _pruneAnnotationBucket(snapshot.annotations, refNow),
      remoteOffline: _pruneBucket(snapshot.remoteOffline, refNow),
      localOfflineEvicted: _pruneBucket(snapshot.localOfflineEvicted, refNow),
    );
    final prefs = await SharedPreferences.getInstance();
    if (pruned.isEmpty) {
      await prefs.remove(preferencesKey);
    } else {
      await prefs.setString(preferencesKey, jsonEncode(pruned.toLocalJson()));
    }
  }

  static Map<String, WebDavAnnotationState> _pruneAnnotationBucket(
    Map<String, WebDavAnnotationState> input,
    DateTime nowUtc,
  ) {
    final valid = <MapEntry<String, WebDavAnnotationState>>[];
    for (final entry in input.entries) {
      if (entry.key.isEmpty || entry.key.length > 400) continue;
      final utc = entry.value.at.toUtc();
      if (nowUtc.difference(utc) <= _retention) {
        valid.add(
          MapEntry(
            entry.key,
            WebDavAnnotationState(at: utc, deleted: entry.value.deleted),
          ),
        );
      }
    }
    if (valid.length > _maxEntriesPerBucket) {
      valid.sort((a, b) => b.value.at.compareTo(a.value.at));
      valid.removeRange(_maxEntriesPerBucket, valid.length);
    }
    return {for (final e in valid) e.key: e.value};
  }

  static Map<String, DateTime> _pruneBucket(
    Map<String, DateTime> input,
    DateTime nowUtc,
  ) {
    final valid = <MapEntry<String, DateTime>>[];
    for (final entry in input.entries) {
      if (!_validId.hasMatch(entry.key)) continue;
      final utc = entry.value.toUtc();
      if (nowUtc.difference(utc) <= _retention) {
        valid.add(MapEntry(entry.key, utc));
      }
    }
    if (valid.length > _maxEntriesPerBucket) {
      valid.sort((a, b) => b.value.compareTo(a.value));
      valid.removeRange(_maxEntriesPerBucket, valid.length);
    }
    return {for (final e in valid) e.key: e.value};
  }

  /// 记录书架书籍被用户主动移出（同时标记本机离线缓存不再自动拉回该书）
  static Future<void> recordBookshelfRemoved(
    Iterable<String> bookIds, {
    DateTime? at,
  }) => _runSerial(() async {
    final ids = bookIds.where(_validId.hasMatch).toList();
    if (ids.isEmpty) return;
    final stamp = (at ?? DateTime.now()).toUtc();
    final cur = await _readUnlocked();
    final nextShelf = Map<String, DateTime>.from(cur.bookshelf);
    final nextEvicted = Map<String, DateTime>.from(cur.localOfflineEvicted);
    for (final id in ids) {
      nextShelf[id] = stamp;
      nextEvicted[id] = stamp;
    }
    await _writeUnlocked(
      cur.copyWith(bookshelf: nextShelf, localOfflineEvicted: nextEvicted),
      now: stamp,
    );
  });

  /// 当书籍被重新加入书架或从回收站恢复时，清除书架删除墓碑与本地离线抑制标记
  static Future<void> clearBookshelfRemoved(Iterable<String> bookIds) =>
      _runSerial(() async {
        final ids = bookIds.where(_validId.hasMatch).toSet();
        if (ids.isEmpty) return;
        final cur = await _readUnlocked();
        if (!ids.any(cur.bookshelf.containsKey) &&
            !ids.any(cur.localOfflineEvicted.containsKey)) {
          return;
        }
        final nextShelf = Map<String, DateTime>.from(cur.bookshelf)
          ..removeWhere((k, _) => ids.contains(k));
        final nextEvicted = Map<String, DateTime>.from(cur.localOfflineEvicted)
          ..removeWhere((k, _) => ids.contains(k));
        await _writeUnlocked(
          cur.copyWith(bookshelf: nextShelf, localOfflineEvicted: nextEvicted),
        );
      });

  /// 记录阅读历史被删除
  static Future<void> recordReadingHistoryRemoved(
    Iterable<String> bookIds, {
    DateTime? at,
  }) => _runSerial(() async {
    final ids = bookIds.where(_validId.hasMatch).toList();
    if (ids.isEmpty) return;
    final stamp = (at ?? DateTime.now()).toUtc();
    final cur = await _readUnlocked();
    final nextHist = Map<String, DateTime>.from(cur.readingHistory);
    for (final id in ids) {
      nextHist[id] = stamp;
    }
    await _writeUnlocked(cur.copyWith(readingHistory: nextHist), now: stamp);
  });

  /// 当书籍产生新阅读记录时，清除阅读历史墓碑
  static Future<void> clearReadingHistoryRemoved(String bookId) =>
      _runSerial(() async {
        if (!_validId.hasMatch(bookId)) return;
        final cur = await _readUnlocked();
        if (!cur.readingHistory.containsKey(bookId)) return;
        final nextHist = Map<String, DateTime>.from(cur.readingHistory)
          ..remove(bookId);
        await _writeUnlocked(cur.copyWith(readingHistory: nextHist));
      });

  /// 记录本机离线缓存被主动清理（双向同步不自动重下，但保留云端备份供手动下载）
  static Future<void> recordLocalOfflineEvicted(
    Iterable<String> bookIds, {
    DateTime? at,
  }) => _runSerial(() async {
    final ids = bookIds.where(_validId.hasMatch).toList();
    if (ids.isEmpty) return;
    final stamp = (at ?? DateTime.now()).toUtc();
    final cur = await _readUnlocked();
    final nextEvicted = Map<String, DateTime>.from(cur.localOfflineEvicted);
    for (final id in ids) {
      nextEvicted[id] = stamp;
    }
    await _writeUnlocked(
      cur.copyWith(localOfflineEvicted: nextEvicted),
      now: stamp,
    );
  });

  /// 手动下载或重新导入本地离线书后，清除本机离线抑制标记
  static Future<void> clearLocalOfflineEvicted(Iterable<String> bookIds) =>
      _runSerial(() async {
        final ids = bookIds.where(_validId.hasMatch).toSet();
        if (ids.isEmpty) return;
        final cur = await _readUnlocked();
        if (!ids.any(cur.localOfflineEvicted.containsKey)) return;
        final nextEvicted = Map<String, DateTime>.from(cur.localOfflineEvicted)
          ..removeWhere((k, _) => ids.contains(k));
        await _writeUnlocked(cur.copyWith(localOfflineEvicted: nextEvicted));
      });

  /// 记录云端离线书籍被主动删除（防止双向同步把未变更的本地副本又自动传回云端）
  static Future<void> recordRemoteOfflineDeleted(
    Iterable<String> bookIds, {
    DateTime? at,
  }) => _runSerial(() async {
    final ids = bookIds.where(_validId.hasMatch).toList();
    if (ids.isEmpty) return;
    final stamp = (at ?? DateTime.now()).toUtc();
    final cur = await _readUnlocked();
    final nextRemote = Map<String, DateTime>.from(cur.remoteOffline);
    for (final id in ids) {
      nextRemote[id] = stamp;
    }
    await _writeUnlocked(cur.copyWith(remoteOffline: nextRemote), now: stamp);
  });

  /// 手动上传或强制覆盖上传某本离线书后，清除其云端删除墓碑
  static Future<void> clearRemoteOfflineDeleted(Iterable<String> bookIds) =>
      _runSerial(() async {
        final ids = bookIds.where(_validId.hasMatch).toSet();
        if (ids.isEmpty) return;
        final cur = await _readUnlocked();
        if (!ids.any(cur.remoteOffline.containsKey)) return;
        final nextRemote = Map<String, DateTime>.from(cur.remoteOffline)
          ..removeWhere((k, _) => ids.contains(k));
        await _writeUnlocked(cur.copyWith(remoteOffline: nextRemote));
      });

  /// 记录笔记或书签的删除与恢复状态（targetKey 如 `notes_<bookId>` 或 `bookmarks_<bookId>`）
  static Future<void> recordAnnotationsState(
    String targetKey,
    Iterable<String> itemIds, {
    required bool deleted,
    DateTime? at,
  }) => _runSerial(() async {
    final ids = itemIds.map((e) => e.trim()).where((e) => e.isNotEmpty).toList();
    if (ids.isEmpty) return;
    final stamp = (at ?? DateTime.now()).toUtc();
    final cur = await _readUnlocked();
    final nextAnn = Map<String, WebDavAnnotationState>.from(cur.annotations);
    for (final id in ids) {
      nextAnn['$targetKey:$id'] = WebDavAnnotationState(
        at: stamp,
        deleted: deleted,
      );
    }
    await _writeUnlocked(cur.copyWith(annotations: nextAnn), now: stamp);
  });

  /// 保存完整快照（供同步完成后持久化合并结果）
  static Future<void> saveSnapshot(
    WebDavTombstoneSnapshot snapshot, {
    DateTime? now,
  }) => _runSerial(() => _writeUnlocked(snapshot, now: now));

  /// 合并两份时间戳映射，同一键保留较新的 UTC 时间
  static Map<String, DateTime> mergeTimeMaps(
    Map<String, DateTime> a,
    Map<String, DateTime> b,
  ) {
    final out = <String, DateTime>{...a};
    for (final entry in b.entries) {
      final prev = out[entry.key];
      if (prev == null || entry.value.isAfter(prev)) {
        out[entry.key] = entry.value.toUtc();
      }
    }
    return out;
  }

  static DateTime _latestItemActivityUtc(
    Map<String, dynamic> item,
    List<String> timeKeys,
  ) {
    var latest = DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);
    for (final key in timeKeys) {
      final raw = item[key];
      if (raw == null) continue;
      final parsed = DateTime.tryParse(raw.toString());
      if (parsed != null) {
        final utc = parsed.toUtc();
        if (utc.isAfter(latest)) {
          latest = utc;
        }
      }
    }
    return latest;
  }

  /// 将合并后的书架、阅读历史、笔记与书签应用删除墓碑过滤
  static ({
    Map<String, Object> preferences,
    Map<String, DateTime> bookshelfTombstones,
    Map<String, DateTime> historyTombstones,
    Map<String, WebDavAnnotationState> annotationTombstones,
  }) applyReadingTombstones({
    required Map<String, Object> mergedPreferences,
    required Map<String, DateTime> localBookshelfTombstones,
    required Map<String, DateTime> remoteBookshelfTombstones,
    required Map<String, DateTime> localHistoryTombstones,
    required Map<String, DateTime> remoteHistoryTombstones,
    Map<String, WebDavAnnotationState> localAnnotations = const {},
    Map<String, WebDavAnnotationState> remoteAnnotations = const {},
  }) {
    final prefs = Map<String, Object>.from(mergedPreferences);
    final shelfTomb = mergeTimeMaps(
      localBookshelfTombstones,
      remoteBookshelfTombstones,
    );
    final histTomb = mergeTimeMaps(
      localHistoryTombstones,
      remoteHistoryTombstones,
    );
    final annTomb = <String, WebDavAnnotationState>{...localAnnotations};
    for (final entry in remoteAnnotations.entries) {
      final prev = annTomb[entry.key];
      if (prev == null || entry.value.at.isAfter(prev.at)) {
        annTomb[entry.key] = entry.value;
      }
    }

    // 1. 过滤书架列表 bookshelf_books_v1
    final rawShelf = prefs['bookshelf_books_v1'];
    if (rawShelf is String && rawShelf.isNotEmpty && shelfTomb.isNotEmpty) {
      try {
        final decoded = jsonDecode(rawShelf) as List;
        final kept = <Map<String, dynamic>>[];
        for (final raw in decoded.whereType<Map>()) {
          final item = Map<String, dynamic>.from(raw);
          final id = item['book_id']?.toString() ?? '';
          final deletedAt = shelfTomb[id];
          if (deletedAt == null) {
            kept.add(item);
            continue;
          }
          final activityAt = _latestItemActivityUtc(item, const [
            'updated_at',
            'last_read_time',
            'pinned_time',
            'added_time',
          ]);
          if (activityAt.isAfter(deletedAt)) {
            // 在删除时间之后重新加入书架或产生了更新进度，保留书籍并清除旧墓碑
            kept.add(item);
            shelfTomb.remove(id);
          }
        }
        prefs['bookshelf_books_v1'] = jsonEncode(kept);
      } catch (_) {}
    }

    // 2. 过滤阅读历史列表 reading_history_v1
    final rawHist = prefs['reading_history_v1'];
    if (rawHist is String && rawHist.isNotEmpty && histTomb.isNotEmpty) {
      try {
        final decoded = jsonDecode(rawHist) as List;
        final kept = <Map<String, dynamic>>[];
        for (final raw in decoded.whereType<Map>()) {
          final item = Map<String, dynamic>.from(raw);
          final id = item['book_id']?.toString() ?? '';
          final deletedAt = histTomb[id];
          if (deletedAt == null) {
            kept.add(item);
            continue;
          }
          final activityAt = _latestItemActivityUtc(item, const [
            'updated_at',
            'last_read_time',
          ]);
          if (activityAt.isAfter(deletedAt)) {
            kept.add(item);
            histTomb.remove(id);
          }
        }
        prefs['reading_history_v1'] = jsonEncode(kept);
      } catch (_) {}
    }

    // 3. 过滤笔记与书签列表 notes_* / bookmarks_*
    if (annTomb.isNotEmpty) {
      for (final key in prefs.keys.toList()) {
        if (!key.startsWith('notes_') && !key.startsWith('bookmarks_')) {
          continue;
        }
        final rawList = prefs[key];
        if (rawList is! String || rawList.isEmpty) continue;
        try {
          final decoded = jsonDecode(rawList) as List;
          final kept = <Map<String, dynamic>>[];
          for (final raw in decoded.whereType<Map>()) {
            final item = Map<String, dynamic>.from(raw);
            final id = item['id']?.toString() ?? '';
            final state = annTomb['$key:$id'];
            if (state == null || !state.deleted) {
              kept.add(item);
              continue;
            }
            final activityAt = _latestItemActivityUtc(item, const [
              'updated_at',
              'created_at',
            ]);
            if (activityAt.isAfter(state.at)) {
              kept.add(item);
              annTomb['$key:$id'] = WebDavAnnotationState(
                at: activityAt,
                deleted: false,
              );
            }
          }
          prefs[key] = jsonEncode(kept);
        } catch (_) {}
      }
    }

    return (
      preferences: prefs,
      bookshelfTombstones: shelfTomb,
      historyTombstones: histTomb,
      annotationTombstones: annTomb,
    );
  }
}
