import '../widgets/book_page_route.dart';
import 'dart:io';
import 'dart:convert';
import 'dart:async';
import 'dart:math' as math;
import '../services/reader_route_observer.dart';
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../app_theme.dart';
import '../models/book.dart';
import '../models/bookshelf_book.dart';
import '../models/chapter.dart';
import '../models/download_history.dart';
import '../services/api_service.dart';
import '../services/bookshelf_service.dart';
import '../services/bookshelf_update_cache_service.dart';
import '../services/app_theme_service.dart';
import '../services/history_service.dart';
import '../services/local_book_service.dart';
import '../widgets/local_book_import_dialog.dart';
import '../widgets/reader_backup_dialog.dart';
import '../widgets/reading_activity_dialog.dart';
import '../widgets/book_cover_widget.dart';
import '../widgets/download_action_button.dart';
import 'book_detail_screen.dart';
import 'reader_screen.dart';
import '../services/reader_settings_repository.dart';
import '../services/reader_platform.dart';
import '../services/reader_library_service.dart';
import '../services/reader_trash_service.dart';
import '../widgets/reader_library_dialog.dart';
import '../widgets/offline_library_search_dialog.dart';
import '../widgets/reader_trash_dialog.dart';
import '../widgets/reader_undo.dart';
import '../webdav/services/webdav_sync_service.dart';
import '../webdav/widgets/webdav_sync_sheet.dart';

enum BookshelfSortType {
  recentRead, // 最近阅读
  recentAdded, // 最近加入
  bookName, // 书名
}

enum BookshelfViewMode {
  list, // 单列列表
  grid3, // 三列宫格
}

class BookshelfScreen extends StatefulWidget {
  final VoidCallback? onGoToDiscover;
  final VoidCallback? onGoToNotes;
  final bool isActive;
  final BookshelfService? bookshelfService;
  final HistoryService? historyService;
  final ApiService? apiService;

  const BookshelfScreen({
    super.key,
    this.onGoToDiscover,
    this.onGoToNotes,
    this.isActive = true,
    this.bookshelfService,
    this.historyService,
    this.apiService,
  });

  @override
  State<BookshelfScreen> createState() => BookshelfScreenState();
}

class BookshelfScreenState extends State<BookshelfScreen> with RouteAware {
  late final BookshelfService _bookshelfService =
      widget.bookshelfService ?? BookshelfService();
  late final HistoryService _downloadHistoryService =
      widget.historyService ?? HistoryService();
  late final ApiService _apiService = widget.apiService ?? ApiService();

  // 0: 全部收藏, 1: 已下载
  int _currentSubTab = 0;

  List<BookshelfBook> _books = [];
  List<DownloadHistory> _downloadedBooks = [];
  bool _isLoading = true;
  bool _loaded = false, _reloadRequested = false, _covered = false;
  Future<void>? _loadRequest, _coverRequest;
  String? _snapshot;
  final Map<String, DateTime> _coverAttempts = {};
  PageRoute<dynamic>? _route;
  String? _openingBookId;

  bool _isSelectionMode = false;
  final Set<String> _selectedBookIds = {};
  BookshelfSortType _sortType = BookshelfSortType.recentRead;
  BookshelfViewMode _viewMode = BookshelfViewMode.list;
  final _library = ReaderLibraryService();
  final _query = TextEditingController();
  final _queryFocus = FocusNode(debugLabel: 'shelf-search');
  String _groupFilter = '';
  ReaderBookStatus? _statusFilter;
  bool _onlyUpdatedFilter = false;
  bool _filtersOpen = false;
  bool _cachingUpdates = false;
  bool _cancelUpdateCache = false;
  UpdateCacheProgress? _updateCacheProgress;
  bool get _composing =>
      _query.value.composing.isValid && !_query.value.composing.isCollapsed;
  int get _updatedBooksCount => _books.where((b) => b.hasUpdate).length;
  List<BookshelfBook> get _visibleBooks => _books
      .where(
        (b) =>
            (!_onlyUpdatedFilter || b.hasUpdate) &&
            _matches(
              b.bookId,
              b.bookName,
              b.author,
              hasRead: b.lastReadTime != null,
            ),
      )
      .toList();
  List<DownloadHistory> get _visibleDownloads => _downloadedBooks
      .where((b) => _matches(b.bookId, b.bookName, b.author))
      .toList();
  bool _matches(String id, String name, String author, {bool hasRead = false}) {
    final query = _query.text.trim().toLowerCase();
    final group = _library.groupFor(id);
    return (query.isEmpty || '$name\n$author'.toLowerCase().contains(query)) &&
        (_groupFilter.isEmpty ||
            (_groupFilter == '-' ? group.isEmpty : group == _groupFilter)) &&
        (_statusFilter == null ||
            _library.statusFor(id, hasRead: hasRead) == _statusFilter);
  }

  void focusSearch() {
    _queryFocus.requestFocus();
  }

  void _libraryChanged() {
    if (!mounted) return;
    setState(() {
      if (_groupFilter != '-' &&
          !_library.snapshot.groups.containsKey(_groupFilter)) {
        _groupFilter = '';
      }
    });
  }

  Future<void> _libraryDialog([Set<String> ids = const {}]) async {
    await showDialog<void>(
      context: context,
      builder: (_) => ReaderLibraryDialog(
        bookIds: ids,
        hasRead:
            ids.length == 1 &&
            _books.any((e) => e.bookId == ids.first && e.lastReadTime != null),
      ),
    );
  }

  @override
  void initState() {
    super.initState();
    _loadPreferences().then((_) {
      if (!mounted) return;
      _loadData().then((_) => _startBackgroundMaintenance());
    });
    _bookshelfService.changeNotifier.addListener(_onBookshelfChanged);
    _downloadHistoryService.changeNotifier.addListener(_onBookshelfChanged);
    _library.addListener(_libraryChanged);
    unawaited(_library.load().catchError((_) {}));
  }

  @override
  void dispose() {
    _bookshelfService.changeNotifier.removeListener(_onBookshelfChanged);
    _downloadHistoryService.changeNotifier.removeListener(_onBookshelfChanged);
    readerRouteObserver.unsubscribe(this);
    _apiService.dispose();
    _library.removeListener(_libraryChanged);
    _query.dispose();
    _queryFocus.dispose();
    super.dispose();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final route = ModalRoute.of(context);
    if (route is PageRoute && !identical(route, _route)) {
      readerRouteObserver.unsubscribe(this);
      _route = route;
      readerRouteObserver.subscribe(this, route);
    }
  }

  @override
  void didUpdateWidget(covariant BookshelfScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!oldWidget.isActive && widget.isActive) {
      _startBackgroundMaintenance();
    }
  }

  @override
  void didPushNext() => _covered = true;

  @override
  void didPopNext() {
    _covered = false;
    if (_reloadRequested) unawaited(_loadData());
  }

  void _onBookshelfChanged() {
    if (!mounted) return;
    _reloadRequested = true;
    if (!_covered) unawaited(_loadData());
  }

  /// Refresh the local snapshot without blanking content or starting network work.
  Future<void> refresh() => _loadData();

  void _startBackgroundMaintenance() {
    if (!mounted || !_loaded || !widget.isActive || _covered) return;
    unawaited(_backgroundMaintenance());
  }

  Future<void> _backgroundMaintenance() async {
    try {
      await Future.wait([
        _bookshelfService.checkBookshelfUpdates(),
        _fetchMissingCovers(),
      ]);
    } catch (_) {
      /* Preserve the visible local snapshot on storage/network failure. */
    }
  }

  Future<void> _refreshFromNetwork() async {
    try {
      await Future.wait([
        _bookshelfService.checkBookshelfUpdates(force: true),
        _fetchMissingCovers(force: true),
      ]);
    } catch (_) {}
    if (mounted) await _loadData();
  }

  Future<void> _loadPreferences() async {
    final prefs = await SharedPreferences.getInstance();
    final modeStr = prefs.getString('bookshelf_view_mode') ?? 'list';
    if (mounted) {
      setState(() {
        _viewMode = modeStr == 'grid3'
            ? BookshelfViewMode.grid3
            : BookshelfViewMode.list;
      });
    }
  }

  Future<void> _toggleViewMode() async {
    final nextMode = _viewMode == BookshelfViewMode.list
        ? BookshelfViewMode.grid3
        : BookshelfViewMode.list;
    setState(() {
      _viewMode = nextMode;
    });
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      'bookshelf_view_mode',
      nextMode == BookshelfViewMode.grid3 ? 'grid3' : 'list',
    );
  }

  Future<void> _showImportLocalBookDialog() async {
    final result = await showDialog<LocalImportResult>(
      context: context,
      barrierDismissible: false,
      builder: (_) => const LocalBookImportDialog(),
    );
    if (!mounted || result == null) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          result.alreadyExists
              ? '已保留《${result.book.bookName}》原阅读数据'
              : '已导入《${result.book.bookName}》共 ${result.chapterCount} 章',
        ),
      ),
    );
    _loadData(silent: true);
  }

  Future<void> _loadData({bool silent = false}) {
    if (!mounted) return Future.value();
    _reloadRequested = true;
    final pending = _loadRequest;
    if (pending != null) return pending;
    late final Future<void> request;
    request =
        () async {
          do {
            _reloadRequested = false;
            await _bookshelfService.initialize();
            List<DownloadHistory> downloads;
            try {
              downloads = await _downloadHistoryService.getHistoryList();
            } catch (_) {
              downloads = _downloadedBooks;
            }
            if (!mounted) return;
            if (_covered && _loaded) {
              _reloadRequested = true;
              return;
            }
            // Read the current shelf AFTER asynchronous work; never publish a stale
            // pre-await snapshot over a more recent reading-progress notification.
            final shelf = List<BookshelfBook>.of(_bookshelfService.books);
            _sortBooks(shelf);
            final snapshot = jsonEncode([
              shelf.map((b) => b.toJson()).toList(),
              downloads.map((b) => b.toJson()).toList(),
            ]);
            if (!_loaded || _snapshot != snapshot) {
              setState(() {
                _books = shelf;
                _downloadedBooks = downloads;
                _snapshot = snapshot;
                _isLoading = false;
                _loaded = true;
              });
            }
          } while (_reloadRequested && !_covered);
        }().whenComplete(() {
          if (identical(_loadRequest, request)) _loadRequest = null;
        });
    _loadRequest = request;
    return request;
  }

  /// 安全的 URL 清洗（升级协议为 https，保留完整有效链接）
  static String? cleanCoverUrl(String? url) {
    if (url == null || url.isEmpty) return null;
    var clean = url.trim();
    if (clean.startsWith('http://')) {
      clean = clean.replaceFirst('http://', 'https://');
    }
    return clean.startsWith('https://') ? clean : null;
  }

  Future<void> _fetchMissingCovers({bool force = false}) {
    final pending = _coverRequest;
    if (pending != null) return pending;
    late final Future<void> request;
    request = _repairMissingCovers(force).whenComplete(() {
      if (identical(_coverRequest, request)) _coverRequest = null;
    });
    _coverRequest = request;
    return request;
  }

  Future<void> _repairMissingCovers(bool force) async {
    final shelf = _bookshelfService.books;
    final downloads = await _downloadHistoryService.getHistoryList();
    final covers = <String, String>{};
    final missing = <String, String>{};
    for (final b in [
      ...shelf.map((b) => b.toBook()),
      ...downloads.map((d) => d.toBook()),
    ]) {
      final cover = cleanCoverUrl(b.thumbUrl);
      if (cover != null) covers[b.bookId] = cover;
      if (cover == null) missing[b.bookId] = b.bookName;
    }
    for (final entry in missing.entries) {
      if (!mounted) return;
      final id = entry.key;
      var cover = covers[id];
      if (cover == null && !id.startsWith('local_')) {
        final now = DateTime.now();
        if (!force &&
            _coverAttempts[id] != null &&
            now.difference(_coverAttempts[id]!) <
                BookshelfService.updateInterval) {
          continue;
        }
        _coverAttempts[id] = now;
        try {
          final results = await _apiService.searchBooks(entry.value);
          for (final book in results) {
            if (book.bookId == id) {
              cover = cleanCoverUrl(book.thumbUrl);
              break;
            }
          }
          cover ??= cleanCoverUrl(
            (await _apiService.getBookDetail(id))?.thumbUrl,
          );
        } catch (_) {}
      }
      if (!mounted) return;
      if (cover != null) {
        await _bookshelfService.updateCover(id, cover);
        await _downloadHistoryService.updateCover(id, cover);
      }
    }
  }

  void _sortBooks(List<BookshelfBook> list) {
    list.sort((a, b) {
      // 置顶书籍始终优先排在书架顶部
      if (a.isPinned != b.isPinned) {
        return a.isPinned ? -1 : 1;
      }
      if (a.isPinned && b.isPinned) {
        final ap = a.pinnedTime ?? a.lastReadTime ?? a.addedTime;
        final bp = b.pinnedTime ?? b.lastReadTime ?? b.addedTime;
        final pinOrder = bp.compareTo(ap);
        if (pinOrder != 0) return pinOrder;
      }
      switch (_sortType) {
        case BookshelfSortType.recentRead:
          final aTime = a.lastReadTime ?? a.addedTime;
          final bTime = b.lastReadTime ?? b.addedTime;
          final order = bTime.compareTo(aTime);
          return order != 0 ? order : a.bookId.compareTo(b.bookId);
        case BookshelfSortType.recentAdded:
          final order = b.addedTime.compareTo(a.addedTime);
          return order != 0 ? order : a.bookId.compareTo(b.bookId);
        case BookshelfSortType.bookName:
          final order = a.bookName.compareTo(b.bookName);
          return order != 0 ? order : a.bookId.compareTo(b.bookId);
      }
    });
  }

  Future<void> _togglePinBook(BookshelfBook book) async {
    final pinned = await _bookshelfService.togglePin(book.bookId);
    if (!mounted) return;
    await _loadData(silent: true);
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          pinned ? '已置顶《${book.bookName}》' : '已取消置顶《${book.bookName}》',
        ),
        duration: const Duration(seconds: 2),
      ),
    );
  }

  Future<void> _togglePinSelected() async {
    if (_selectedBookIds.isEmpty || _currentSubTab != 0) return;
    final selected = _books
        .where((b) => _selectedBookIds.contains(b.bookId))
        .toList();
    final allPinned = selected.isNotEmpty && selected.every((b) => b.isPinned);
    await _bookshelfService.setPinned(_selectedBookIds.toList(), !allPinned);
    if (!mounted) return;
    setState(() {
      _isSelectionMode = false;
      _selectedBookIds.clear();
    });
    await _loadData(silent: true);
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          allPinned
              ? '已取消置顶 ${selected.length} 本书'
              : '已置顶 ${selected.length} 本书',
        ),
      ),
    );
  }

  /// 一键增量离线缓存所有有更新的连载书籍新章节
  Future<void> _cacheAllUpdatedChapters() async {
    if (_cachingUpdates) return;
    final targets = _books
        .where((b) => b.hasUpdate && !b.bookId.startsWith('local_'))
        .toList();
    if (targets.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('当前没有检测到有新章节更新的书籍')),
      );
      return;
    }
    setState(() {
      _cachingUpdates = true;
      _cancelUpdateCache = false;
      _updateCacheProgress = UpdateCacheProgress(
        processedBooks: 0,
        totalBooks: targets.length,
        cachedChapters: 0,
        failedBooks: 0,
        currentBookName: targets.first.bookName,
        message: '准备增量缓存 ${targets.length} 本更新书籍…',
      );
    });
    try {
      final service = BookshelfUpdateCacheService(
        apiService: _apiService,
        bookshelfService: _bookshelfService,
      );
      final summary = await service.cacheUpdatedBooks(
        targets,
        isCancelled: () => _cancelUpdateCache || !mounted,
        onProgress: (p) {
          if (mounted) {
            setState(() => _updateCacheProgress = p);
          }
        },
      );
      if (mounted) {
        await _loadData(silent: true);
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(summary.summaryText)),
        );
      }
    } finally {
      if (mounted) {
        setState(() {
          _cachingUpdates = false;
          _cancelUpdateCache = false;
          _updateCacheProgress = null;
        });
      }
    }
  }

  Future<void> _showAppThemeDialog() async {
    final service = AppThemeService();
    await showDialog<void>(
      context: context,
      builder: (ctx) => SimpleDialog(
        title: const Text('应用外围外观模式'),
        children: [
          for (final pref in AppThemePreference.values)
            SimpleDialogOption(
              onPressed: () {
                unawaited(service.setPreference(pref));
                Navigator.pop(ctx);
              },
              child: Row(
                children: [
                  Text(AppThemeService.labelOf(pref)),
                  if (service.preference == pref) ...[
                    const Spacer(),
                    const Icon(Icons.check, color: AppTheme.primaryColor),
                  ],
                ],
              ),
            ),
        ],
      ),
    );
  }

  void _changeSort(BookshelfSortType type) {
    setState(() {
      _sortType = type;
      _sortBooks(_books);
    });
  }

  void _toggleSelection(String bookId) {
    setState(() {
      if (_selectedBookIds.contains(bookId)) {
        _selectedBookIds.remove(bookId);
        if (_selectedBookIds.isEmpty) {
          _isSelectionMode = false;
        }
      } else {
        _selectedBookIds.add(bookId);
      }
    });
  }

  int get _currentTabTotalCount =>
      _currentSubTab == 0 ? _visibleBooks.length : _visibleDownloads.length;

  void _selectAll() {
    setState(() {
      if (_selectedBookIds.length == _currentTabTotalCount) {
        _selectedBookIds.clear();
      } else {
        if (_currentSubTab == 0) {
          _selectedBookIds.addAll(_visibleBooks.map((b) => b.bookId));
        } else {
          _selectedBookIds.addAll(_visibleDownloads.map((d) => d.bookId));
        }
      }
    });
  }

  Future<void> _deleteSelected() async {
    if (_selectedBookIds.isEmpty) return;

    final selectedIds = _selectedBookIds.toList();
    final isDownloadedTab = _currentSubTab == 1;
    final downloadedIdSet = _downloadedBooks.map((d) => d.bookId).toSet();
    final hasLocalImports =
        !isDownloadedTab && selectedIds.any((id) => id.startsWith('local_'));
    final hasRelatedDownloads =
        !isDownloadedTab && selectedIds.any(downloadedIdSet.contains);
    final hasLocalCacheOption = hasRelatedDownloads || hasLocalImports;
    var removeDownloadsToo = hasRelatedDownloads;

    final webdavService = WebDavSyncService();
    await webdavService.initialize();
    if (!mounted) return;
    final hasWebDav = webdavService.config.hasCredentials;
    var removeRemoteCloudToo = false;

    final dialogTitle = isDownloadedTab ? '删除已下载书籍' : '移出书架';
    final dialogContent = isDownloadedTab
        ? '确定要删除选中的 ${selectedIds.length} 条已下载小说吗？未在书架中的离线缓存将一并清理。'
        : '确定将选中的 ${selectedIds.length} 本书籍移出书架吗？';

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) => AlertDialog(
          title: Text(dialogTitle),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(dialogContent),
              if (hasLocalCacheOption) ...[
                const SizedBox(height: 10),
                CheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  dense: true,
                  visualDensity: VisualDensity.compact,
                  controlAffinity: ListTileControlAffinity.leading,
                  value: removeDownloadsToo,
                  onChanged: (v) =>
                      setDialogState(() => removeDownloadsToo = v ?? false),
                  title: Text(
                    hasLocalImports && !hasRelatedDownloads
                        ? '同时删除本地离线正文文件（不可从回收站恢复正文）'
                        : '同时移除下载记录与本地离线缓存',
                    style: const TextStyle(fontSize: 13),
                  ),
                ),
              ],
              if (hasWebDav) ...[
                const SizedBox(height: 4),
                CheckboxListTile(
                  key: const ValueKey('shelf-delete-remote-checkbox'),
                  contentPadding: EdgeInsets.zero,
                  dense: true,
                  visualDensity: VisualDensity.compact,
                  controlAffinity: ListTileControlAffinity.leading,
                  value: removeRemoteCloudToo,
                  onChanged: (v) =>
                      setDialogState(() => removeRemoteCloudToo = v ?? false),
                  title: const Text(
                    '同时从 WebDAV 云端彻底删除备份',
                    style: TextStyle(fontSize: 13),
                  ),
                ),
              ],
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消'),
            ),
            FilledButton(
              style: FilledButton.styleFrom(backgroundColor: Colors.red),
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('删除'),
            ),
          ],
        ),
      ),
    );

    if (confirmed == true && mounted) {
      ReaderTrashEntry? undo;
      try {
        if (isDownloadedTab) {
          await _downloadHistoryService.deleteHistories(selectedIds);
          for (final id in selectedIds) {
            if (!_bookshelfService.isInBookshelf(id)) {
              await webdavService.deleteLocalOfflineBook(
                id,
                removeDownloadRecord: false,
              );
            }
          }
        } else {
          undo = await _bookshelfService.removeMultipleWithUndo(selectedIds);
          if (removeDownloadsToo) {
            final toCleanDownloads = selectedIds
                .where(downloadedIdSet.contains)
                .toList();
            if (toCleanDownloads.isNotEmpty) {
              await _downloadHistoryService.deleteHistories(toCleanDownloads);
            }
            for (final id in selectedIds) {
              if (downloadedIdSet.contains(id) || id.startsWith('local_')) {
                await webdavService.deleteLocalOfflineBook(
                  id,
                  removeDownloadRecord: false,
                );
              }
            }
          }
        }
      } catch (_) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('操作未保存，原记录和书籍文件保留；请检查存储或回收站容量')),
          );
        }
        return;
      }

      if (removeRemoteCloudToo && hasWebDav) {
        unawaited(
          webdavService
              .deleteRemoteBooks(
                selectedIds,
                removeFromCloudShelf: !isDownloadedTab,
              )
              .catchError((_) {}),
        );
      } else if (!isDownloadedTab && webdavService.config.canSync) {
        // 立即将书架移除墓碑后台同步至 WebDAV 云端，防止云端残留旧书架记录
        unawaited(
          webdavService
              .triggerLightweightProgressSync(force: true)
              .catchError((_) => null),
        );
      }

      setState(() {
        _selectedBookIds.clear();
        _isSelectionMode = false;
      });
      unawaited(_loadData());

      // 等待底部批量栏卸载帧完成后再弹出浮动提示栏，彻底消除底部几何高度跳变与遮挡错位
      final capturedUndo = undo;
      final cleanedLocal = removeDownloadsToo;
      final cleanedCloud = removeRemoteCloudToo && hasWebDav;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        if (capturedUndo != null && !cleanedLocal && !cleanedCloud) {
          showReaderUndo(
            context,
            '已移出书架，原书、进度和笔记保留',
            [capturedUndo],
          );
          return;
        }
        final msg = isDownloadedTab
            ? (cleanedCloud ? '已删除下载记录并清理云端备份' : '已删除选中的下载记录')
            : (cleanedCloud
                  ? '已移出书架并同步删除云端备份'
                  : '已移出书架并清理离线缓存');
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(
            SnackBar(
              content: Text(msg),
              behavior: SnackBarBehavior.floating,
              margin: const EdgeInsets.fromLTRB(12, 0, 12, 10),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(12),
              ),
              duration: const Duration(seconds: 3),
            ),
          );
      });
    }
  }

  Future<void> _continueReading(BookshelfBook book) =>
      _openShelfReader(book.toBook(), book.lastReadChapterIndex ?? 0);

  void _openBookDetail(Book book) {
    Navigator.push(
      context,
      BookPageRoute(builder: (_) => BookDetailScreen(book: book)),
    ).then((_) {
      if (mounted) _loadData();
    });
  }

  Future<void> _readDownloadedBook(DownloadHistory download) async {
    final prefs = await SharedPreferences.getInstance();
    if (!mounted) return;
    await _openShelfReader(
      download.toBook(),
      prefs.getInt('read_progress_index_${download.bookId}') ?? 0,
      filePath: download.filePath,
    );
  }

  Future<void> _openShelfReader(
    Book book,
    int index, {
    String? filePath,
  }) async {
    if (_openingBookId != null) return;
    setState(() => _openingBookId = book.bookId);
    try {
      List<Chapter> chapters = [];
      try {
        chapters = await _apiService.getBookChapters(book.bookId);
      } catch (_) {}
      if (chapters.isEmpty && filePath != null) {
        chapters = await _parseChaptersFromLocalFile(filePath);
      }
      if (!mounted) return;
      if (chapters.isEmpty) {
        _openBookDetail(book);
        return;
      }
      final settings = await ReaderSettingsRepository().load(book.bookId);
      if (!mounted) return;
      final route = Navigator.push(
        context,
        BookPageRoute(
          builder: (_) => ReaderScreen(
            book: book,
            chapters: chapters,
            initialChapterIndex: index.clamp(0, chapters.length - 1),
            initialSettings: settings,
          ),
        ),
      );
      unawaited(_bookshelfService.clearBookUpdateBadge(book.bookId));
      unawaited(
        route.then((_) {
          if (mounted) _loadData();
        }),
      );
    } finally {
      if (mounted) setState(() => _openingBookId = null);
    }
  }

  /// 从本地 TXT 文件解析章节
  Future<List<Chapter>> _parseChaptersFromLocalFile(String path) async {
    try {
      final file = File(path);
      if (!await file.exists()) return [];

      final content = await file.readAsString();
      final reg = RegExp(
        r'\n(?=(?:第[0-9一二三四五六七八九十百千]+[章回节卷集幕篇部]|[0-9]+[、\s]))',
      );
      final splits = content.split(reg);

      final chapters = <Chapter>[];
      for (int i = 0; i < splits.length; i++) {
        final part = splits[i].trim();
        if (part.isEmpty) continue;
        final lines = part.split('\n');
        final title = lines.first.trim();
        chapters.add(
          Chapter(
            itemId: 'local_$i',
            title: title.length > 40 ? title.substring(0, 40) : title,
            order: i + 1,
            content: part,
          ),
        );
      }
      return chapters;
    } catch (_) {
      return [];
    }
  }

  String _formatTime(DateTime? time) {
    if (time == null) return '未读';
    final diff = DateTime.now().difference(time);
    if (diff.inMinutes < 1) return '刚刚';
    if (diff.inMinutes < 60) return '${diff.inMinutes}分钟前';
    if (diff.inHours < 24) return '${diff.inHours}小时前';
    if (diff.inDays < 7) return '${diff.inDays}天前';
    return '${time.month}月${time.day}日';
  }

  @override
  Widget build(BuildContext context) {
    final compactBar = MediaQuery.sizeOf(context).width < 480;
    return Scaffold(
      appBar: AppBar(
        title: Text(
          _isSelectionMode
              ? '已选择 ${_selectedBookIds.length} 项'
              : '我的书架 (${_currentSubTab == 0 ? _books.length : _downloadedBooks.length})',
        ),
        leading: _isSelectionMode
            ? IconButton(
                icon: const Icon(Icons.close),
                onPressed: () {
                  setState(() {
                    _isSelectionMode = false;
                    _selectedBookIds.clear();
                  });
                },
              )
            : null,
        actions: [
          if (!_isSelectionMode) ...[
            WebDavSyncActionButton(
              onSyncFinished: () {
                if (mounted) _loadData(silent: true);
              },
            ),
            const DownloadActionButton(),
            // 导入、视图、排序与管理统一入口（窄屏收纳避免顶栏拥挤）
            PopupMenuButton<String>(
              icon: Icon(
                compactBar ? Icons.more_vert_rounded : Icons.file_upload_outlined,
              ),
              tooltip: compactBar ? '更多操作' : '导入与备份',
              onSelected: (value) async {
                if (value == 'import') {
                  await _showImportLocalBookDialog();
                } else if (value == 'webdav') {
                  await showWebDavSyncSheet(context);
                  if (mounted) _loadData(silent: true);
                } else if (value == 'toggleView') {
                  await _toggleViewMode();
                } else if (value == 'sortRecentRead') {
                  _changeSort(BookshelfSortType.recentRead);
                } else if (value == 'sortRecentAdded') {
                  _changeSort(BookshelfSortType.recentAdded);
                } else if (value == 'sortBookName') {
                  _changeSort(BookshelfSortType.bookName);
                } else if (value == 'batchManage') {
                  setState(() => _isSelectionMode = true);
                } else if (value == 'activity') {
                  await showDialog<void>(
                    context: context,
                    builder: (_) => const ReadingActivityDialog(),
                  );
                } else if (value == 'groups') {
                  await _libraryDialog();
                } else if (value == 'offlineSearch') {
                  await showDialog<void>(
                    context: context,
                    builder: (_) => const OfflineLibrarySearchDialog(),
                  );
                } else if (value == 'trash') {
                  await showDialog<void>(
                    context: context,
                    builder: (_) => const ReaderTrashDialog(),
                  );
                } else if (value == 'cacheUpdates') {
                  unawaited(_cacheAllUpdatedChapters());
                } else if (value == 'theme') {
                  await _showAppThemeDialog();
                } else if (value == 'notes') {
                  widget.onGoToNotes?.call();
                } else {
                  await showDialog<void>(
                    context: context,
                    barrierDismissible: false,
                    builder: (_) => const ReaderBackupDialog(),
                  );
                  if (mounted) _loadData(silent: true);
                }
              },
              itemBuilder: (_) => [
                if (compactBar) ...[
                  PopupMenuItem(
                    value: 'toggleView',
                    child: Text(
                      _viewMode == BookshelfViewMode.list
                          ? '切换为三列宫格'
                          : '切换为列表视图',
                    ),
                  ),
                  if (_currentSubTab == 0 && _books.isNotEmpty) ...[
                    CheckedPopupMenuItem(
                      value: 'sortRecentRead',
                      checked: _sortType == BookshelfSortType.recentRead,
                      child: const Text('按最近阅读排序'),
                    ),
                    CheckedPopupMenuItem(
                      value: 'sortRecentAdded',
                      checked: _sortType == BookshelfSortType.recentAdded,
                      child: const Text('按最近加入排序'),
                    ),
                    CheckedPopupMenuItem(
                      value: 'sortBookName',
                      checked: _sortType == BookshelfSortType.bookName,
                      child: const Text('按书名排序'),
                    ),
                  ],
                  if (_currentTabTotalCount > 0)
                    const PopupMenuItem(
                      value: 'batchManage',
                      child: Text('批量管理书籍'),
                    ),
                  const PopupMenuDivider(),
                ],
                const PopupMenuItem(value: 'import', child: Text('导入本地小说')),
                const PopupMenuItem(value: 'webdav', child: Text('WebDAV 云同步')),
                const PopupMenuItem(value: 'backup', child: Text('备份与恢复')),
                const PopupMenuItem(value: 'activity', child: Text('阅读统计')),
                if (widget.onGoToNotes != null)
                  const PopupMenuItem(value: 'notes', child: Text('跨书笔记工作台')),
                PopupMenuItem(
                  value: 'cacheUpdates',
                  child: Text(
                    _updatedBooksCount > 0
                        ? '一键缓存更新章节 ($_updatedBooksCount本)'
                        : '一键缓存更新章节',
                  ),
                ),
                const PopupMenuItem(value: 'theme', child: Text('应用外观与深色模式')),
                const PopupMenuItem(value: 'groups', child: Text('管理分组与阅读状态')),
                const PopupMenuItem(value: 'offlineSearch', child: Text('搜索所有离线正文')),
                const PopupMenuItem(value: 'trash', child: Text('回收站与修改历史')),
              ],
            ),
            if (!compactBar) ...[
              // 切换 列表 / 三列 视图按钮
              IconButton(
                icon: Icon(
                  _viewMode == BookshelfViewMode.list
                      ? Icons.grid_view_rounded
                      : Icons.view_list_rounded,
                ),
                tooltip: _viewMode == BookshelfViewMode.list
                    ? '切换为三列视图'
                    : '切换为列表视图',
                onPressed: _toggleViewMode,
              ),
              // 排序选项 (仅收藏页支持)
              if (_currentSubTab == 0 && _books.isNotEmpty)
                PopupMenuButton<BookshelfSortType>(
                  icon: const Icon(Icons.sort_rounded),
                  tooltip: '排序方式',
                  onSelected: _changeSort,
                  itemBuilder: (context) => [
                    CheckedPopupMenuItem(
                      value: BookshelfSortType.recentRead,
                      checked: _sortType == BookshelfSortType.recentRead,
                      child: const Text('最近阅读优先'),
                    ),
                    CheckedPopupMenuItem(
                      value: BookshelfSortType.recentAdded,
                      checked: _sortType == BookshelfSortType.recentAdded,
                      child: const Text('最近加入优先'),
                    ),
                    CheckedPopupMenuItem(
                      value: BookshelfSortType.bookName,
                      checked: _sortType == BookshelfSortType.bookName,
                      child: const Text('按书名排序'),
                    ),
                  ],
                ),
              // 批量管理
              if (_currentTabTotalCount > 0)
                IconButton(
                  icon: const Icon(Icons.checklist_rounded),
                  tooltip: '批量管理',
                  onPressed: () {
                    setState(() => _isSelectionMode = true);
                  },
                ),
            ],
          ],
          if (_isSelectionMode)
            IconButton(
              icon: Icon(
                _selectedBookIds.length == _currentTabTotalCount
                    ? Icons.deselect_rounded
                    : Icons.select_all_rounded,
              ),
              tooltip: _selectedBookIds.length == _currentTabTotalCount
                  ? '取消全选'
                  : '全选',
              onPressed: _selectAll,
            ),
        ],
      ),
      body: Column(
        children: [
          _buildSubTabBar(),
          _buildLibraryFilters(),
          if (_cachingUpdates && _updateCacheProgress != null)
            _buildUpdateCacheBanner(_updateCacheProgress!),
          SizedBox(
            height: 2,
            child: _openingBookId == null
                ? null
                : const LinearProgressIndicator(key: ValueKey('shelf-opening')),
          ),
          Expanded(child: _buildBody()),
        ],
      ),
      bottomNavigationBar: _isSelectionMode ? _buildBatchBottomBar() : null,
    );
  }

  /// 顶部快捷子标签：全部收藏 vs 已下载
  Widget _buildLibraryFilters() => Padding(
    padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
    child: Column(
      children: [
        Row(
          children: [
            Expanded(
              child: TextField(
                key: const ValueKey('shelf-query'),
                controller: _query,
                focusNode: _queryFocus,
                maxLength: 128,
                decoration: const InputDecoration(
                  hintText: '搜索书架书名 / 作者',
                  prefixIcon: Icon(Icons.search),
                  counterText: '',
                  isDense: true,
                ),
                onChanged: (_) {
                  if (!_composing) setState(() => _selectedBookIds.clear());
                },
                onSubmitted: (_) {
                  if (!_composing) setState(() => _selectedBookIds.clear());
                },
              ),
            ),
            IconButton(
              tooltip: '分组与状态筛选',
              icon: const Icon(Icons.filter_list),
              onPressed: () => setState(() => _filtersOpen = !_filtersOpen),
            ),
            IconButton(
              tooltip: '搜索所有离线正文',
              icon: const Icon(Icons.manage_search),
              onPressed: () => showDialog<void>(
                context: context,
                builder: (_) => const OfflineLibrarySearchDialog(),
              ),
            ),
          ],
        ),
        if (_filtersOpen)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: LayoutBuilder(
              builder: (context, constraints) {
                final isNarrow = constraints.maxWidth < 420;
                final dropWidth = isNarrow
                    ? (constraints.maxWidth - 12) / 2
                    : 170.0;
                return Align(
                  alignment: Alignment.centerLeft,
                  child: Wrap(
                    spacing: 12,
                    runSpacing: 4,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      SizedBox(
                        width: dropWidth,
                        child: DropdownButton<String>(
                          isExpanded: true,
                          value: _groupFilter,
                          items: [
                            const DropdownMenuItem(
                              value: '',
                              child: Text('全部分组'),
                            ),
                            const DropdownMenuItem(
                              value: '-',
                              child: Text('未分组'),
                            ),
                            for (final group
                                in _library.snapshot.groups.entries)
                              DropdownMenuItem(
                                value: group.key,
                                child: Text(
                                  group.value['name'],
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                          ],
                          onChanged: (value) => setState(() {
                            _groupFilter = value ?? '';
                            _selectedBookIds.clear();
                          }),
                        ),
                      ),
                      SizedBox(
                        width: dropWidth,
                        child: DropdownButton<ReaderBookStatus>(
                          isExpanded: true,
                          value: _statusFilter,
                          hint: const Text(
                            '全部阅读状态',
                            overflow: TextOverflow.ellipsis,
                          ),
                          items: [
                            for (final status in ReaderBookStatus.values)
                              DropdownMenuItem(
                                value: status,
                                child: Text(readerBookStatusLabels[status]!),
                              ),
                          ],
                          onChanged: (value) => setState(() {
                            _statusFilter = value;
                            _selectedBookIds.clear();
                          }),
                        ),
                      ),
                      TextButton(
                        onPressed: () => setState(() {
                          _statusFilter = null;
                          _groupFilter = '';
                          _onlyUpdatedFilter = false;
                          _query.clear();
                          _selectedBookIds.clear();
                        }),
                        child: const Text('清除筛选'),
                      ),
                      TextButton(
                        onPressed: () => _libraryDialog(
                          _isSelectionMode ? _selectedBookIds : {},
                        ),
                        child: Text(_isSelectionMode ? '设置所选书籍' : '管理分组'),
                      ),
                    ],
                  ),
                );
              },
            ),
          ),
        if (_currentSubTab == 0 && (_updatedBooksCount > 0 || _onlyUpdatedFilter))
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Row(
              children: [
                FilterChip(
                  key: const ValueKey('shelf-filter-updated'),
                  label: Text('仅看有更新 ($_updatedBooksCount)'),
                  selected: _onlyUpdatedFilter,
                  visualDensity: VisualDensity.compact,
                  onSelected: (v) => setState(() {
                    _onlyUpdatedFilter = v;
                    _selectedBookIds.clear();
                  }),
                ),
                const Spacer(),
                if (_updatedBooksCount > 0 && !_cachingUpdates)
                  TextButton.icon(
                    key: const ValueKey('shelf-cache-updates-btn'),
                    onPressed: _cacheAllUpdatedChapters,
                    icon: const Icon(Icons.cloud_download_outlined, size: 16),
                    label: const Text('一键缓存更新'),
                    style: TextButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                    ),
                  ),
              ],
            ),
          ),
      ],
    ),
  );

  Widget _buildUpdateCacheBanner(UpdateCacheProgress p) {
    final progress = p.totalBooks > 0
        ? (p.processedBooks / p.totalBooks).clamp(0.0, 1.0)
        : null;
    return Container(
      margin: const EdgeInsets.fromLTRB(16, 0, 16, 8),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: AppTheme.primarySoftOf(context),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: AppTheme.primaryColor.withValues(alpha: 0.3)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const SizedBox(
                width: 14,
                height: 14,
                child: CircularProgressIndicator(
                  strokeWidth: 2,
                  color: AppTheme.primaryColor,
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  '${p.message}（已缓存 ${p.cachedChapters} 章）',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: AppTheme.primaryAccentTextOf(context),
                  ),
                ),
              ),
              TextButton(
                onPressed: () => setState(() => _cancelUpdateCache = true),
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(horizontal: 6),
                ),
                child: const Text('取消', style: TextStyle(fontSize: 12)),
              ),
            ],
          ),
          const SizedBox(height: 6),
          ClipRRect(
            borderRadius: BorderRadius.circular(3),
            child: LinearProgressIndicator(
              value: progress,
              minHeight: 4,
              color: AppTheme.primaryColor,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildSubTabBar() {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: Row(
        children: [
          Expanded(
            child: _buildPillTab(
              0,
              '全部收藏 (${_books.length})',
              Icons.collections_bookmark_rounded,
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: _buildPillTab(
              1,
              '已下载 (${_downloadedBooks.length})',
              Icons.download_done_rounded,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildPillTab(int index, String label, IconData icon) {
    final isSelected = _currentSubTab == index;
    final unselectedColor = AppTheme.textSecondaryOf(context);
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () {
        setState(() {
          _currentSubTab = index;
          _isSelectionMode = false;
          _selectedBookIds.clear();
        });
      },
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
        decoration: BoxDecoration(
          color: isSelected
              ? AppTheme.primaryColor.withValues(alpha: 0.14)
              : AppTheme.inputFillOf(context),
          borderRadius: BorderRadius.circular(20),
          border: isSelected
              ? Border.all(
                  color: AppTheme.primaryColor.withValues(alpha: 0.5),
                  width: 1.5,
                )
              : Border.all(color: Colors.transparent, width: 1.5),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              icon,
              size: 16,
              color: isSelected ? AppTheme.primaryColor : unselectedColor,
            ),
            const SizedBox(width: 6),
            Flexible(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: isSelected ? FontWeight.bold : FontWeight.normal,
                  color: isSelected ? AppTheme.primaryColor : unselectedColor,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildBody() {
    if (_isLoading) {
      return const Center(child: CircularProgressIndicator());
    }

    if (_currentSubTab == 0) {
      if (_books.isNotEmpty && _visibleBooks.isEmpty) {
        return const Center(child: Text('暂无匹配书籍，可清除筛选'));
      }
      return _buildFavoritesView();
    } else {
      if (_downloadedBooks.isNotEmpty && _visibleDownloads.isEmpty) {
        return const Center(child: Text('暂无匹配下载，可清除筛选'));
      }
      return _buildDownloadsView();
    }
  }

  /// 构建收藏列表（支持列表和三列展示）
  Widget _buildFavoritesView() {
    if (_books.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.collections_bookmark_outlined,
                size: 72,
                color: Colors.grey.shade400,
              ),
              const SizedBox(height: 16),
              Text(
                '书架空空如也',
                style: TextStyle(
                  fontSize: 18,
                  fontWeight: FontWeight.bold,
                  color: AppTheme.textPrimaryOf(context),
                ),
              ),
              const SizedBox(height: 8),
              Text(
                '在主页或搜索中，点击卡片上的书签即可收藏到书架',
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 13,
                  color: AppTheme.textSecondaryOf(context),
                ),
              ),
              const SizedBox(height: 24),
              ElevatedButton.icon(
                onPressed: widget.onGoToDiscover,
                icon: const Icon(Icons.explore_outlined),
                label: const Text('去发现好书'),
                style: ElevatedButton.styleFrom(
                  backgroundColor: AppTheme.primaryColor,
                  foregroundColor: Colors.white,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 24,
                    vertical: 12,
                  ),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(20),
                  ),
                ),
              ),
            ],
          ),
        ),
      );
    }

    return RefreshIndicator(
      onRefresh: _refreshFromNetwork,
      child: _viewMode == BookshelfViewMode.grid3
          ? _buildFavoritesGrid()
          : _buildFavoritesList(),
    );
  }

  /// 单列列表呈现
  Widget _buildFavoritesList() {
    final books = _visibleBooks;
    return ListView.builder(
      key: const PageStorageKey('favorites-list'),
      findChildIndexCallback: (key) {
        final index = books.indexWhere((b) => ValueKey(b.bookId) == key);
        return index < 0 ? null : index;
      },
      padding: const EdgeInsets.symmetric(vertical: 4),
      itemCount: books.length,
      itemBuilder: (context, index) {
        final shelfBook = books[index];
        final isSelected = _selectedBookIds.contains(shelfBook.bookId);

        return Container(
          key: ValueKey(shelfBook.bookId),
          margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
          decoration: BoxDecoration(
            color: AppTheme.surfaceOf(context),
            borderRadius: BorderRadius.circular(12),
            border: shelfBook.isPinned
                ? Border.all(
                    color: AppTheme.primaryColor.withValues(alpha: 0.35),
                    width: 1,
                  )
                : (AppTheme.isDark(context)
                    ? Border.all(color: AppTheme.darkCardBorderColor)
                    : null),
            boxShadow: AppTheme.isDark(context)
                ? null
                : [
                    BoxShadow(
                      color: Colors.black.withValues(alpha: 0.03),
                      blurRadius: 6,
                      offset: const Offset(0, 2),
                    ),
                  ],
          ),
          child: Material(
            color: Colors.transparent,
            borderRadius: BorderRadius.circular(12),
            child: ListTile(
              contentPadding: const EdgeInsets.symmetric(
                horizontal: 12,
                vertical: 6,
              ),
              leading: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (_isSelectionMode)
                    Padding(
                      padding: const EdgeInsets.only(right: 8),
                      child: Checkbox(
                        value: isSelected,
                        onChanged: (_) => _toggleSelection(shelfBook.bookId),
                      ),
                    ),
                  // 点击书封 -> 立即进入阅读！
                  GestureDetector(
                    onTap: () {
                      if (_isSelectionMode) {
                        _toggleSelection(shelfBook.bookId);
                      } else {
                        _continueReading(shelfBook);
                      }
                    },
                    child: Stack(
                      children: [
                        ClipRRect(
                          borderRadius: BorderRadius.circular(6),
                          child: SizedBox(
                            width: 52,
                            height: 74,
                            child: BookCoverWidget(
                              bookId: shelfBook.bookId,
                              bookName: shelfBook.bookName,
                              thumbUrl: shelfBook.thumbUrl,
                              iconSize: 22,
                            ),
                          ),
                        ),
                        if (shelfBook.hasUpdate)
                          Positioned(
                            top: 0,
                            right: 0,
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 4,
                                vertical: 1,
                              ),
                              decoration: const BoxDecoration(
                                color: Colors.redAccent,
                                borderRadius: BorderRadius.only(
                                  topRight: Radius.circular(6),
                                  bottomLeft: Radius.circular(6),
                                ),
                              ),
                              child: const Text(
                                '更新',
                                style: TextStyle(
                                  color: Colors.white,
                                  fontSize: 9,
                                  fontWeight: FontWeight.bold,
                                ),
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                ],
              ),
              // 点击书名 -> 进入书籍详情！
              title: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () {
                  if (_isSelectionMode) {
                    _toggleSelection(shelfBook.bookId);
                  } else {
                    _openBookDetail(shelfBook.toBook());
                  }
                },
                child: Row(
                  children: [
                    if (shelfBook.isPinned)
                      Container(
                        margin: const EdgeInsets.only(right: 6),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 5,
                          vertical: 1,
                        ),
                        decoration: BoxDecoration(
                          color: AppTheme.primaryColor.withValues(alpha: 0.14),
                          borderRadius: BorderRadius.circular(4),
                        ),
                        child: const Text(
                          '置顶',
                          style: TextStyle(
                            fontSize: 10,
                            fontWeight: FontWeight.w600,
                            color: AppTheme.primaryColor,
                          ),
                        ),
                      ),
                    Expanded(
                      child: Text(
                        shelfBook.bookName,
                        style: const TextStyle(
                          fontWeight: FontWeight.bold,
                          fontSize: 15,
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ],
                ),
              ),
              subtitle: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () {
                  if (_isSelectionMode) {
                    _toggleSelection(shelfBook.bookId);
                  } else {
                    _openBookDetail(shelfBook.toBook());
                  }
                },
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const SizedBox(height: 4),
                    Text(
                      '作者: ${shelfBook.author}',
                      style: TextStyle(
                        fontSize: 12,
                        color: AppTheme.textSecondaryOf(context),
                      ),
                      maxLines: 1,
                    ),
                    Text(
                      _library.labelFor(
                        shelfBook.bookId,
                        hasRead: shelfBook.lastReadTime != null,
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11,
                        color: AppTheme.textHintOf(context),
                      ),
                    ),
                    const SizedBox(height: 4),
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            shelfBook.lastReadChapterTitle != null
                                ? '读至: ${shelfBook.lastReadChapterTitle}'
                                : '尚未开始阅读',
                            style: TextStyle(
                              fontSize: 11,
                              color: shelfBook.lastReadChapterTitle != null
                                  ? AppTheme.primaryColor
                                  : AppTheme.textHintOf(context),
                              fontWeight: shelfBook.lastReadChapterTitle != null
                                  ? FontWeight.w500
                                  : FontWeight.normal,
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        Text(
                          _formatTime(shelfBook.lastReadTime),
                          style: TextStyle(
                            fontSize: 10,
                            color: AppTheme.textHintOf(context),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
              trailing: !_isSelectionMode
                  ? Wrap(
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        PopupMenuButton<String>(
                          tooltip: '书籍操作',
                          icon: const Icon(Icons.more_horiz, size: 18),
                          onSelected: (action) {
                            if (action == 'pin') {
                              unawaited(_togglePinBook(shelfBook));
                            } else if (action == 'group') {
                              unawaited(_libraryDialog({shelfBook.bookId}));
                            }
                          },
                          itemBuilder: (_) => [
                            PopupMenuItem(
                              value: 'pin',
                              child: Text(shelfBook.isPinned ? '取消置顶' : '置顶书籍'),
                            ),
                            const PopupMenuItem(
                              value: 'group',
                              child: Text('分组与阅读状态'),
                            ),
                          ],
                        ),
                        OutlinedButton(
                          onPressed: () => _continueReading(shelfBook),
                          style: OutlinedButton.styleFrom(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 10,
                              vertical: 4,
                            ),
                            minimumSize: const Size(0, 32),
                            side: BorderSide(
                              color: AppTheme.primaryColor.withValues(
                                alpha: 0.6,
                              ),
                            ),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(16),
                            ),
                          ),
                          child: Text(
                            shelfBook.lastReadChapterIndex != null
                                ? '续读'
                                : '开读',
                            style: const TextStyle(
                              fontSize: 12,
                              color: AppTheme.primaryColor,
                            ),
                          ),
                        ),
                      ],
                    )
                  : null,
              onTap: () {
                if (_isSelectionMode) {
                  _toggleSelection(shelfBook.bookId);
                } else {
                  Navigator.push(
                    context,
                    BookPageRoute(
                      builder: (_) =>
                          BookDetailScreen(book: shelfBook.toBook()),
                    ),
                  ).then((_) => _loadData(silent: true));
                }
              },
              onLongPress: () {
                if (!_isSelectionMode) {
                  setState(() {
                    _isSelectionMode = true;
                    _selectedBookIds.add(shelfBook.bookId);
                  });
                }
              },
            ),
          ),
        );
      },
    );
  }

  /// 三列宫格呈现
  Widget _buildFavoritesGrid() {
    final books = _visibleBooks;
    final screenWidth = MediaQuery.of(context).size.width;
    final isWide = screenWidth > 900;
    final columns = ReaderPlatform.isDesktop
        ? ((math.min(screenWidth, 900) - 32) / 170).floor().clamp(2, 5)
        : 3;
    final width =
        ((isWide ? 900.0 : screenWidth) - 32 - 14 * (columns - 1)) / columns;
    final scaler = MediaQuery.textScalerOf(context);
    final titleHeight = 36 * scaler.scale(13) / 13;
    final authorHeight = 16 * scaler.scale(11) / 11;

    return Center(
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: isWide ? 900 : double.infinity),
        child: GridView.builder(
          key: const PageStorageKey('favorites-grid'),
          findChildIndexCallback: (key) {
            final index = books.indexWhere((b) => ValueKey(b.bookId) == key);
            return index < 0 ? null : index;
          },
          padding: const EdgeInsets.all(16),
          gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: columns,
            mainAxisExtent: width * 1.42 + titleHeight + authorHeight + 12,
            crossAxisSpacing: 14,
            mainAxisSpacing: 16,
          ),
          itemCount: books.length,
          itemBuilder: (context, index) {
            final shelfBook = books[index];
            final isSelected = _selectedBookIds.contains(shelfBook.bookId);

            return Column(
              key: ValueKey(shelfBook.bookId),
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // 1. 封面容器（严格固定 1 : 1.42 长方形比例，点击进入阅读）
                AspectRatio(
                  aspectRatio: 1 / 1.42,
                  child: GestureDetector(
                    onTap: () {
                      if (_isSelectionMode) {
                        _toggleSelection(shelfBook.bookId);
                      } else {
                        _continueReading(shelfBook); // 点击封面 -> 直接进入阅读！
                      }
                    },
                    onLongPress: () {
                      if (!_isSelectionMode) {
                        setState(() {
                          _isSelectionMode = true;
                          _selectedBookIds.add(shelfBook.bookId);
                        });
                      }
                    },
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        Container(
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(8),
                            boxShadow: [
                              BoxShadow(
                                color: Colors.black.withValues(alpha: 0.12),
                                blurRadius: 6,
                                offset: const Offset(1, 3),
                              ),
                            ],
                          ),
                          child: ClipRRect(
                            borderRadius: BorderRadius.circular(8),
                            child: BookCoverWidget(
                              bookId: shelfBook.bookId,
                              bookName: shelfBook.bookName,
                              thumbUrl: shelfBook.thumbUrl,
                              iconSize: 28,
                            ),
                          ),
                        ),
                        if (_isSelectionMode)
                          Positioned(
                            top: 4,
                            right: 4,
                            child: Container(
                              decoration: BoxDecoration(
                                color: Colors.white,
                                shape: BoxShape.circle,
                                boxShadow: [
                                  BoxShadow(
                                    color: Colors.black.withValues(alpha: 0.2),
                                    blurRadius: 4,
                                  ),
                                ],
                              ),
                              child: Icon(
                                isSelected
                                    ? Icons.check_circle
                                    : Icons.radio_button_unchecked,
                                size: 24,
                                color: isSelected
                                    ? AppTheme.primaryColor
                                    : Colors.grey,
                              ),
                            ),
                          ),
                        // 置顶徽标
                        if (!_isSelectionMode && shelfBook.isPinned)
                          Positioned(
                            top: 4,
                            left: 4,
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 5,
                                vertical: 2,
                              ),
                              decoration: BoxDecoration(
                                color: AppTheme.primaryColor,
                                borderRadius: BorderRadius.circular(6),
                              ),
                              child: const Text(
                                '置顶',
                                style: TextStyle(
                                  color: Colors.white,
                                  fontSize: 9,
                                  fontWeight: FontWeight.bold,
                                ),
                              ),
                            ),
                          ),
                        // 追更红点徽标
                        if (!_isSelectionMode && shelfBook.hasUpdate)
                          Positioned(
                            top: 4,
                            right: 4,
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 5,
                                vertical: 2,
                              ),
                              decoration: BoxDecoration(
                                color: Colors.redAccent,
                                borderRadius: BorderRadius.circular(6),
                                boxShadow: [
                                  BoxShadow(
                                    color: Colors.black.withValues(alpha: 0.25),
                                    blurRadius: 4,
                                  ),
                                ],
                              ),
                              child: const Text(
                                '更新',
                                style: TextStyle(
                                  color: Colors.white,
                                  fontSize: 9,
                                  fontWeight: FontWeight.bold,
                                ),
                              ),
                            ),
                          ),
                        // 阅读进度标签浮层
                        if (!_isSelectionMode &&
                            shelfBook.lastReadChapterIndex != null)
                          Positioned(
                            bottom: 0,
                            left: 0,
                            right: 0,
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 4,
                                vertical: 2,
                              ),
                              decoration: BoxDecoration(
                                color: Colors.black.withValues(alpha: 0.65),
                                borderRadius: const BorderRadius.vertical(
                                  bottom: Radius.circular(8),
                                ),
                              ),
                              child: Text(
                                '读至第${(shelfBook.lastReadChapterIndex ?? 0) + 1}章',
                                textAlign: TextAlign.center,
                                style: const TextStyle(
                                  fontSize: 10,
                                  color: Colors.white,
                                  fontWeight: FontWeight.w500,
                                ),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 6),
                // 2. 书名与作者（严格固定高度，点击书名/作者 -> 进书籍详情！）
                GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () {
                    if (_isSelectionMode) {
                      _toggleSelection(shelfBook.bookId);
                    } else {
                      _openBookDetail(shelfBook.toBook()); // 点击名称 -> 进入书籍详情！
                    }
                  },
                  onLongPress: () {
                    if (!_isSelectionMode) {
                      setState(() {
                        _isSelectionMode = true;
                        _selectedBookIds.add(shelfBook.bookId);
                      });
                    }
                  },
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      SizedBox(
                        height: titleHeight, // 严格固定两行高度，确保所有卡片对齐
                        child: Text(
                          shelfBook.bookName,
                          style: const TextStyle(
                            fontWeight: FontWeight.bold,
                            fontSize: 13,
                            height: 1.3,
                          ),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      const SizedBox(height: 2),
                      SizedBox(
                        height: authorHeight,
                        child: Text(
                          shelfBook.author,
                          style: TextStyle(
                            fontSize: 11,
                            color: AppTheme.textSecondaryOf(context),
                          ),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            );
          },
        ),
      ),
    );
  }

  /// 构建已下载小说视图（支持列表和三列展示）
  Widget _buildDownloadsView() {
    if (_downloadedBooks.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.download_done_rounded,
                size: 72,
                color: Colors.grey.shade400,
              ),
              const SizedBox(height: 16),
              Text(
                '暂无已下载小说',
                style: TextStyle(
                  fontSize: 18,
                  fontWeight: FontWeight.bold,
                  color: AppTheme.textPrimaryOf(context),
                ),
              ),
              const SizedBox(height: 8),
              Text(
                '在书籍详情中下载的小说会直接保存在这里，离线也可快速阅读',
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 13,
                  color: AppTheme.textSecondaryOf(context),
                ),
              ),
              const SizedBox(height: 24),
              ElevatedButton.icon(
                onPressed: widget.onGoToDiscover,
                icon: const Icon(Icons.search),
                label: const Text('去挑选书籍下载'),
                style: ElevatedButton.styleFrom(
                  backgroundColor: AppTheme.primaryColor,
                  foregroundColor: Colors.white,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 24,
                    vertical: 12,
                  ),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(20),
                  ),
                ),
              ),
            ],
          ),
        ),
      );
    }

    return RefreshIndicator(
      onRefresh: _refreshFromNetwork,
      child: _viewMode == BookshelfViewMode.grid3
          ? _buildDownloadsGrid()
          : _buildDownloadsList(),
    );
  }

  /// 已下载书籍单列列表
  Widget _buildDownloadsList() {
    final downloads = _visibleDownloads;
    return ListView.builder(
      key: const PageStorageKey('downloads-list'),
      findChildIndexCallback: (key) {
        final index = downloads.indexWhere((b) => ValueKey(b.bookId) == key);
        return index < 0 ? null : index;
      },
      padding: const EdgeInsets.symmetric(vertical: 4),
      itemCount: downloads.length,
      itemBuilder: (context, index) {
        final download = downloads[index];
        final isSelected = _selectedBookIds.contains(download.bookId);

        return Container(
          key: ValueKey(download.bookId),
          margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
          decoration: BoxDecoration(
            color: AppTheme.surfaceOf(context),
            borderRadius: BorderRadius.circular(12),
            border: AppTheme.isDark(context)
                ? Border.all(color: AppTheme.darkCardBorderColor)
                : null,
            boxShadow: AppTheme.isDark(context)
                ? null
                : [
                    BoxShadow(
                      color: Colors.black.withValues(alpha: 0.03),
                      blurRadius: 6,
                      offset: const Offset(0, 2),
                    ),
                  ],
          ),
          child: Material(
            color: Colors.transparent,
            borderRadius: BorderRadius.circular(12),
            child: ListTile(
              contentPadding: const EdgeInsets.symmetric(
                horizontal: 12,
                vertical: 6,
              ),
              leading: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (_isSelectionMode)
                    Padding(
                      padding: const EdgeInsets.only(right: 8),
                      child: Checkbox(
                        value: isSelected,
                        onChanged: (_) => _toggleSelection(download.bookId),
                      ),
                    ),
                  // 点击书封 -> 立即进入阅读！
                  GestureDetector(
                    onTap: () {
                      if (_isSelectionMode) {
                        _toggleSelection(download.bookId);
                      } else {
                        _readDownloadedBook(download);
                      }
                    },
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(6),
                      child: SizedBox(
                        width: 52,
                        height: 74,
                        child: BookCoverWidget(
                          bookId: download.bookId,
                          bookName: download.bookName,
                          thumbUrl: download.thumbUrl,
                          epubPath: download.filePath,
                          iconSize: 22,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
              // 点击书名 -> 进入书籍详情！
              title: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () {
                  if (_isSelectionMode) {
                    _toggleSelection(download.bookId);
                  } else {
                    _openBookDetail(download.toBook());
                  }
                },
                child: Text(
                  download.bookName,
                  style: const TextStyle(
                    fontWeight: FontWeight.bold,
                    fontSize: 15,
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              subtitle: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () {
                  if (_isSelectionMode) {
                    _toggleSelection(download.bookId);
                  } else {
                    _openBookDetail(download.toBook());
                  }
                },
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const SizedBox(height: 4),
                    Text(
                      '作者: ${download.author}',
                      style: TextStyle(
                        fontSize: 12,
                        color: AppTheme.textSecondaryOf(context),
                      ),
                      maxLines: 1,
                    ),
                    const SizedBox(height: 4),
                    Row(
                      children: [
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 2,
                          ),
                          decoration: BoxDecoration(
                            color: AppTheme.primaryColor.withValues(alpha: 0.1),
                            borderRadius: BorderRadius.circular(4),
                          ),
                          child: Text(
                            download.displayFormat,
                            style: const TextStyle(
                              fontSize: 10,
                              color: AppTheme.primaryColor,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Text(
                          download.formattedFileSize,
                          style: TextStyle(
                            fontSize: 11,
                            color: AppTheme.textHintOf(context),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
              trailing: !_isSelectionMode
                  ? ElevatedButton.icon(
                      onPressed: () => _readDownloadedBook(download),
                      icon: const Icon(Icons.menu_book_rounded, size: 15),
                      label: const Text(
                        '阅读',
                        maxLines: 1,
                        softWrap: false,
                        style: TextStyle(fontSize: 12),
                      ),
                      style: ElevatedButton.styleFrom(
                        backgroundColor: AppTheme.primaryColor,
                        foregroundColor: Colors.white,
                        textStyle: const TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                        ),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 6,
                        ),
                        minimumSize: const Size(0, 32),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(16),
                        ),
                      ),
                    )
                  : null,
              onLongPress: () {
                if (!_isSelectionMode) {
                  setState(() {
                    _isSelectionMode = true;
                    _selectedBookIds.add(download.bookId);
                  });
                }
              },
            ),
          ),
        );
      },
    );
  }

  /// 已下载书籍三列宫格
  Widget _buildDownloadsGrid() {
    final downloads = _visibleDownloads;
    final screenWidth = MediaQuery.of(context).size.width;
    final isWide = screenWidth > 900;
    final columns = ReaderPlatform.isDesktop
        ? ((math.min(screenWidth, 900) - 32) / 170).floor().clamp(2, 5)
        : 3;
    final width =
        ((isWide ? 900.0 : screenWidth) - 32 - 14 * (columns - 1)) / columns;
    final scaler = MediaQuery.textScalerOf(context);
    final titleHeight = 36 * scaler.scale(13) / 13;
    final authorHeight = 16 * scaler.scale(11) / 11;

    return Center(
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: isWide ? 900 : double.infinity),
        child: GridView.builder(
          key: const PageStorageKey('downloads-grid'),
          findChildIndexCallback: (key) {
            final index = downloads.indexWhere(
              (b) => ValueKey(b.bookId) == key,
            );
            return index < 0 ? null : index;
          },
          padding: const EdgeInsets.all(16),
          gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: columns,
            mainAxisExtent: width * 1.42 + titleHeight + authorHeight + 12,
            crossAxisSpacing: 14,
            mainAxisSpacing: 16,
          ),
          itemCount: downloads.length,
          itemBuilder: (context, index) {
            final download = downloads[index];
            final isSelected = _selectedBookIds.contains(download.bookId);

            return Column(
              key: ValueKey(download.bookId),
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // 1. 封面容器（严格固定 1 : 1.42 比例，点击进入阅读）
                AspectRatio(
                  aspectRatio: 1 / 1.42,
                  child: GestureDetector(
                    onTap: () {
                      if (_isSelectionMode) {
                        _toggleSelection(download.bookId);
                      } else {
                        _readDownloadedBook(download); // 点击封面 -> 直接进入阅读！
                      }
                    },
                    onLongPress: () {
                      if (!_isSelectionMode) {
                        setState(() {
                          _isSelectionMode = true;
                          _selectedBookIds.add(download.bookId);
                        });
                      }
                    },
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        Container(
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(8),
                            boxShadow: [
                              BoxShadow(
                                color: Colors.black.withValues(alpha: 0.12),
                                blurRadius: 6,
                                offset: const Offset(1, 3),
                              ),
                            ],
                          ),
                          child: ClipRRect(
                            borderRadius: BorderRadius.circular(8),
                            child: BookCoverWidget(
                              bookId: download.bookId,
                              bookName: download.bookName,
                              thumbUrl: download.thumbUrl,
                              epubPath: download.filePath,
                              iconSize: 28,
                            ),
                          ),
                        ),
                        if (_isSelectionMode)
                          Positioned(
                            top: 4,
                            right: 4,
                            child: Container(
                              decoration: BoxDecoration(
                                color: Colors.white,
                                shape: BoxShape.circle,
                                boxShadow: [
                                  BoxShadow(
                                    color: Colors.black.withValues(alpha: 0.2),
                                    blurRadius: 4,
                                  ),
                                ],
                              ),
                              child: Icon(
                                isSelected
                                    ? Icons.check_circle
                                    : Icons.radio_button_unchecked,
                                size: 24,
                                color: isSelected
                                    ? AppTheme.primaryColor
                                    : Colors.grey,
                              ),
                            ),
                          ),
                        // 已下载格式标记
                        Positioned(
                          bottom: 4,
                          right: 4,
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 5,
                              vertical: 2,
                            ),
                            decoration: BoxDecoration(
                              color: AppTheme.primaryColor,
                              borderRadius: BorderRadius.circular(4),
                            ),
                            child: Text(
                              download.displayFormat,
                              style: const TextStyle(
                                fontSize: 9,
                                color: Colors.white,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 6),
                // 2. 书名与作者（严格固定高度，点击进入书籍详情）
                GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () {
                    if (_isSelectionMode) {
                      _toggleSelection(download.bookId);
                    } else {
                      _openBookDetail(download.toBook()); // 点击名称 -> 进书籍详情！
                    }
                  },
                  onLongPress: () {
                    if (!_isSelectionMode) {
                      setState(() {
                        _isSelectionMode = true;
                        _selectedBookIds.add(download.bookId);
                      });
                    }
                  },
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      SizedBox(
                        height: titleHeight, // 严格固定两行高度
                        child: Text(
                          download.bookName,
                          style: const TextStyle(
                            fontWeight: FontWeight.bold,
                            fontSize: 13,
                            height: 1.3,
                          ),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      const SizedBox(height: 2),
                      SizedBox(
                        height: authorHeight,
                        child: Text(
                          '${download.author} · ${download.formattedFileSize}',
                          style: TextStyle(
                            fontSize: 10,
                            color: AppTheme.textSecondaryOf(context),
                          ),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _buildBatchBottomBar() {
    final count = _selectedBookIds.length;
    final selectedFavorites = _books
        .where((b) => _selectedBookIds.contains(b.bookId))
        .toList();
    final allPinned =
        selectedFavorites.isNotEmpty &&
        selectedFavorites.every((b) => b.isPinned);

    return Container(
      key: const ValueKey('shelf-batch-bottom-bar'),
      decoration: BoxDecoration(
        color: AppTheme.surfaceOf(context),
        border: Border(
          top: BorderSide(color: AppTheme.dividerOf(context)),
        ),
        boxShadow: AppTheme.isDark(context)
            ? null
            : [
                BoxShadow(
                  color: Colors.black.withValues(alpha: 0.06),
                  blurRadius: 6,
                  offset: const Offset(0, -2),
                ),
              ],
      ),
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          child: LayoutBuilder(
            builder: (context, constraints) {
              final ultraCompact = constraints.maxWidth < 340;
              final deleteLabel = _currentSubTab == 1
                  ? (ultraCompact ? '删除($count)' : '删除下载 ($count)')
                  : (ultraCompact ? '移出($count)' : '移出书架 ($count)');
              final pinLabel = allPinned
                  ? (ultraCompact ? '取消' : '取消置顶')
                  : '置顶';

              return Row(
                children: [
                  Expanded(
                    child: Text(
                      ultraCompact ? '已选 $count' : '已选 $count 项',
                      maxLines: 1,
                      softWrap: false,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: AppTheme.textSecondaryOf(context),
                      ),
                    ),
                  ),
                  if (_currentSubTab == 0) ...[
                    TextButton.icon(
                      key: const ValueKey('shelf-batch-pin-btn'),
                      onPressed: count == 0 ? null : _togglePinSelected,
                      style: TextButton.styleFrom(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 6,
                        ),
                        minimumSize: const Size(0, 36),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        visualDensity: VisualDensity.compact,
                        textStyle: const TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                      icon: Icon(
                        allPinned ? Icons.push_pin_outlined : Icons.push_pin,
                        size: 15,
                      ),
                      label: Text(
                        pinLabel,
                        maxLines: 1,
                        softWrap: false,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    const SizedBox(width: 4),
                  ],
                  TextButton(
                    key: const ValueKey('shelf-batch-cancel-btn'),
                    onPressed: () {
                      setState(() {
                        _isSelectionMode = false;
                        _selectedBookIds.clear();
                      });
                    },
                    style: TextButton.styleFrom(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 6,
                      ),
                      minimumSize: const Size(0, 36),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      visualDensity: VisualDensity.compact,
                      textStyle: const TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                    child: const Text(
                      '取消',
                      maxLines: 1,
                      softWrap: false,
                    ),
                  ),
                  const SizedBox(width: 6),
                  FilledButton.icon(
                    key: const ValueKey('shelf-batch-delete-btn'),
                    onPressed: count == 0 ? null : _deleteSelected,
                    icon: const Icon(Icons.delete_outline, size: 16),
                    label: Text(
                      deleteLabel,
                      maxLines: 1,
                      softWrap: false,
                      overflow: TextOverflow.ellipsis,
                    ),
                    style: FilledButton.styleFrom(
                      backgroundColor: Colors.red,
                      foregroundColor: Colors.white,
                      disabledBackgroundColor: Colors.red.withValues(alpha: 0.35),
                      disabledForegroundColor: Colors.white70,
                      textStyle: const TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                      ),
                      padding: EdgeInsets.symmetric(
                        horizontal: ultraCompact ? 10 : 12,
                        vertical: 8,
                      ),
                      minimumSize: const Size(0, 36),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(18),
                      ),
                    ),
                  ),
                ],
              );
            },
          ),
        ),
      ),
    );
  }
}
