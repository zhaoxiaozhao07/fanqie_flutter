import 'dart:async';

import '../widgets/book_page_route.dart';
import 'package:flutter/material.dart';
import '../widgets/book_cover_widget.dart';
import '../app_theme.dart';
import '../models/download_history.dart';
import '../models/reading_history.dart';
import '../models/chapter.dart';
import '../services/api_service.dart';
import '../services/bookshelf_service.dart';
import '../services/history_service.dart';
import '../services/download_service.dart';
import '../services/reading_history_service.dart';
import '../webdav/services/webdav_sync_service.dart';
import '../widgets/history_card.dart';
import '../widgets/loading_widget.dart';
import '../widgets/download_action_button.dart';
import 'book_detail_screen.dart';
import 'reader_screen.dart';
import '../services/reader_settings_repository.dart';

/// 历史页面 - 分为“阅读历史”与“下载历史”
class HistoryScreen extends StatefulWidget {
  const HistoryScreen({super.key});

  @override
  HistoryScreenState createState() => HistoryScreenState();
}

class HistoryScreenState extends State<HistoryScreen>
    with SingleTickerProviderStateMixin {
  final HistoryService _downloadHistoryService = HistoryService();
  final ReadingHistoryService _readingHistoryService = ReadingHistoryService();
  final ApiService _apiService = ApiService();
  final DownloadService _downloadService = DownloadService();

  late TabController _tabController;

  // 阅读历史状态
  List<ReadingHistory> _readingList = [];
  bool _isLoadingReading = true;
  bool _isReadingSelectionMode = false;
  final Set<String> _selectedReadingIds = {};
  String? _openingBookId;

  // 下载历史状态
  List<DownloadHistory> _downloadList = [];
  bool _isLoadingDownload = true;
  bool _isDownloadSelectionMode = false;
  final Set<String> _selectedDownloadIds = {};

  @override
  void initState() {
    super.initState();
    _tabController = TabController(length: 2, vsync: this);
    _tabController.addListener(() {
      if (mounted) setState(() {});
    });
    _loadAllHistory();
    _readingHistoryService.changeNotifier.addListener(_onReadingHistoryChanged);
    _downloadService.addListener(_onDownloadServiceChanged);
  }

  @override
  void dispose() {
    _readingHistoryService.changeNotifier.removeListener(
      _onReadingHistoryChanged,
    );
    _downloadService.removeListener(_onDownloadServiceChanged);
    _tabController.dispose();
    _apiService.dispose();
    super.dispose();
  }

  void _onReadingHistoryChanged() {
    _loadReadingHistory(silent: true);
  }

  void _onDownloadServiceChanged() {
    if (mounted) {
      _loadDownloadHistory();
    }
  }

  /// 公开的刷新方法
  void refreshHistory() {
    _loadAllHistory();
  }

  Future<void> _loadAllHistory() async {
    await Future.wait([_loadReadingHistory(), _loadDownloadHistory()]);
  }

  Future<void> _loadReadingHistory({bool silent = false}) async {
    if (!silent) {
      setState(() => _isLoadingReading = true);
    }
    try {
      final list = await _readingHistoryService.getHistoryList();
      if (mounted) {
        setState(() {
          _readingList = list;
          _isLoadingReading = false;
        });
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          _readingList = [];
          _isLoadingReading = false;
        });
      }
    }
  }

  Future<void> _loadDownloadHistory() async {
    setState(() => _isLoadingDownload = true);
    try {
      final list = await _downloadHistoryService.getHistoryList();
      if (mounted) {
        setState(() {
          _downloadList = list;
          _isLoadingDownload = false;
        });
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          _downloadList = [];
          _isLoadingDownload = false;
        });
      }
    }
  }

  bool get _isCurrentSelectionMode => _tabController.index == 0
      ? _isReadingSelectionMode
      : _isDownloadSelectionMode;

  int get _currentSelectedCount => _tabController.index == 0
      ? _selectedReadingIds.length
      : _selectedDownloadIds.length;

  int get _currentListCount =>
      _tabController.index == 0 ? _readingList.length : _downloadList.length;

  void _toggleSelectAll() {
    setState(() {
      if (_tabController.index == 0) {
        if (_selectedReadingIds.length == _readingList.length) {
          _selectedReadingIds.clear();
        } else {
          _selectedReadingIds.addAll(_readingList.map((r) => r.bookId));
        }
      } else {
        if (_selectedDownloadIds.length == _downloadList.length) {
          _selectedDownloadIds.clear();
        } else {
          _selectedDownloadIds.addAll(_downloadList.map((d) => d.bookId));
        }
      }
    });
  }

  void _exitSelectionMode() {
    setState(() {
      if (_tabController.index == 0) {
        _isReadingSelectionMode = false;
        _selectedReadingIds.clear();
      } else {
        _isDownloadSelectionMode = false;
        _selectedDownloadIds.clear();
      }
    });
  }

  Future<void> _deleteSelected() async {
    final count = _currentSelectedCount;
    if (count == 0) return;

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除记录'),
        content: Text('确定要删除选中的 $count 条历史记录吗？'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('删除', style: TextStyle(color: Colors.red)),
          ),
        ],
      ),
    );

    if (confirmed == true && mounted) {
      final webdavService = WebDavSyncService();
      if (_tabController.index == 0) {
        final selectedIds = _selectedReadingIds.toList();
        final removed = _readingList
            .where((r) => _selectedReadingIds.contains(r.bookId))
            .toList();
        await _readingHistoryService.deleteHistories(selectedIds);
        if (webdavService.config.canSync) {
          unawaited(
            webdavService
                .triggerLightweightProgressSync(force: true)
                .catchError((_) => null),
          );
        }
        setState(() {
          _isReadingSelectionMode = false;
          _selectedReadingIds.clear();
        });
        await _loadReadingHistory(silent: true);
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted) return;
          ScaffoldMessenger.of(context)
            ..hideCurrentSnackBar()
            ..showSnackBar(
              SnackBar(
                content: Text('已删除 ${removed.length} 条阅读历史'),
                behavior: SnackBarBehavior.floating,
                margin: const EdgeInsets.fromLTRB(12, 0, 12, 10),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(12),
                ),
                action: SnackBarAction(
                  label: '撤销',
                  onPressed: () async {
                    for (final item in removed.reversed) {
                      await _readingHistoryService.recordReading(
                        book: item.toBook(),
                        chapterIndex: item.lastReadChapterIndex,
                        chapterTitle: item.lastReadChapterTitle,
                      );
                    }
                    if (webdavService.config.canSync) {
                      unawaited(
                        webdavService
                            .triggerLightweightProgressSync(force: true)
                            .catchError((_) => null),
                      );
                    }
                    if (mounted) await _loadReadingHistory(silent: true);
                  },
                ),
              ),
            );
        });
      } else {
        final selectedIds = _selectedDownloadIds.toList();
        await _downloadHistoryService.deleteHistories(selectedIds);
        final shelf = BookshelfService();
        await shelf.initialize();
        for (final id in selectedIds) {
          if (!shelf.isInBookshelf(id)) {
            await webdavService.deleteLocalOfflineBook(
              id,
              removeDownloadRecord: false,
            );
          }
        }
        setState(() {
          _isDownloadSelectionMode = false;
          _selectedDownloadIds.clear();
        });
        unawaited(_loadDownloadHistory());
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted) return;
          ScaffoldMessenger.of(context)
            ..hideCurrentSnackBar()
            ..showSnackBar(
              SnackBar(
                content: const Text('已删除选中的下载记录'),
                behavior: SnackBarBehavior.floating,
                margin: const EdgeInsets.fromLTRB(12, 0, 12, 10),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(12),
                ),
              ),
            );
        });
      }
    }
  }

  Future<void> _clearCurrentTab() async {
    final isReading = _tabController.index == 0;
    final title = isReading ? '清空阅读历史' : '清空下载历史';
    final content = isReading ? '确定要清空所有阅读历史吗？' : '确定要清空所有下载记录吗？';

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(title),
        content: Text(content),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('清空', style: TextStyle(color: Colors.red)),
          ),
        ],
      ),
    );

    if (confirmed == true && mounted) {
      if (isReading) {
        await _readingHistoryService.clearAll();
        if (WebDavSyncService().config.canSync) {
          unawaited(
            WebDavSyncService()
                .triggerLightweightProgressSync(force: true)
                .catchError((_) => null),
          );
        }
        unawaited(_loadReadingHistory());
      } else {
        await _downloadHistoryService.clearAllHistory();
        unawaited(_loadDownloadHistory());
      }

      if (mounted) {
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(
            SnackBar(
              content: const Text('已清空全部记录'),
              behavior: SnackBarBehavior.floating,
              margin: const EdgeInsets.fromLTRB(12, 0, 12, 10),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(12),
              ),
            ),
          );
      }
    }
  }

  /// 直接从阅读历史中非阻塞快速续读（避免弱网全屏转圈卡死返回）
  Future<void> _continueReading(ReadingHistory item) async {
    if (_openingBookId != null) return;
    final book = item.toBook();
    setState(() => _openingBookId = book.bookId);
    try {
      List<Chapter> chapters = [];
      try {
        chapters = await _apiService.getBookChapters(book.bookId);
      } catch (_) {}

      if (!mounted) return;

      if (chapters.isEmpty) {
        Navigator.push(
          context,
          BookPageRoute(builder: (_) => BookDetailScreen(book: book)),
        );
        return;
      }

      final targetIndex = item.lastReadChapterIndex.clamp(
        0,
        chapters.length - 1,
      );
      final readerSettings = await ReaderSettingsRepository().load(book.bookId);
      if (!mounted) return;
      Navigator.push(
        context,
        BookPageRoute(
          builder: (_) => ReaderScreen(
            book: book,
            chapters: chapters,
            initialChapterIndex: targetIndex,
            initialSettings: readerSettings,
          ),
        ),
      ).then((_) {
        if (mounted) _loadReadingHistory(silent: true);
      });
    } finally {
      if (mounted) setState(() => _openingBookId = null);
    }
  }

  String _formatTime(DateTime time) {
    final diff = DateTime.now().difference(time);
    if (diff.inMinutes < 1) return '刚刚';
    if (diff.inMinutes < 60) return '${diff.inMinutes}分钟前';
    if (diff.inHours < 24) return '${diff.inHours}小时前';
    if (diff.inDays < 7) return '${diff.inDays}天前';
    return '${time.month}月${time.day}日';
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(
          _isCurrentSelectionMode
              ? '已选择 $_currentSelectedCount 项'
              : (_tabController.index == 0 ? '阅读历史' : '下载历史'),
        ),
        leading: _isCurrentSelectionMode
            ? IconButton(
                icon: const Icon(Icons.close),
                onPressed: _exitSelectionMode,
              )
            : null,
        actions: [
          if (!_isCurrentSelectionMode) const DownloadActionButton(),
          if (!_isCurrentSelectionMode && _currentListCount > 0) ...[
            IconButton(
              icon: const Icon(Icons.checklist_rounded),
              tooltip: '批量管理',
              onPressed: () {
                setState(() {
                  if (_tabController.index == 0) {
                    _isReadingSelectionMode = true;
                  } else {
                    _isDownloadSelectionMode = true;
                  }
                });
              },
            ),
            IconButton(
              icon: const Icon(Icons.delete_sweep_rounded),
              tooltip: '清空记录',
              onPressed: _clearCurrentTab,
            ),
          ],
          if (_isCurrentSelectionMode)
            IconButton(
              icon: Icon(
                _currentSelectedCount == _currentListCount
                    ? Icons.deselect_rounded
                    : Icons.select_all_rounded,
              ),
              tooltip: _currentSelectedCount == _currentListCount
                  ? '取消全选'
                  : '全选',
              onPressed: _toggleSelectAll,
            ),
        ],
        bottom: TabBar(
          controller: _tabController,
          indicatorColor: AppTheme.primaryColor,
          labelColor: AppTheme.primaryColor,
          unselectedLabelColor: AppTheme.textSecondaryOf(context),
          labelStyle: const TextStyle(
            fontWeight: FontWeight.bold,
            fontSize: 15,
          ),
          tabs: [
            Tab(text: '阅读历史 (${_readingList.length})'),
            Tab(text: '下载历史 (${_downloadList.length})'),
          ],
        ),
      ),
      body: Column(
        children: [
          SizedBox(
            height: 2,
            child: _openingBookId == null
                ? null
                : const LinearProgressIndicator(),
          ),
          Expanded(
            child: TabBarView(
              controller: _tabController,
              children: [_buildReadingHistoryList(), _buildDownloadHistoryList()],
            ),
          ),
        ],
      ),
      bottomNavigationBar: _isCurrentSelectionMode
          ? _buildBatchBottomBar()
          : null,
    );
  }

  Widget _buildReadingHistoryList() {
    if (_isLoadingReading) {
      return const LoadingWidget(message: '加载阅读历史...');
    }

    if (_readingList.isEmpty) {
      return const EmptyStateWidget(
        icon: Icons.auto_stories_outlined,
        title: '暂无阅读历史',
        subtitle: '打开阅读过的书籍会在这里展示',
      );
    }

    return RefreshIndicator(
      onRefresh: () => _loadReadingHistory(silent: false),
      child: ListView.builder(
        padding: const EdgeInsets.symmetric(vertical: 8),
        itemCount: _readingList.length,
        itemBuilder: (context, index) {
          final item = _readingList[index];
          final isSelected = _selectedReadingIds.contains(item.bookId);

          return Container(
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
                    if (_isReadingSelectionMode)
                      Padding(
                        padding: const EdgeInsets.only(right: 8),
                        child: Checkbox(
                          value: isSelected,
                          onChanged: (_) {
                            setState(() {
                              if (isSelected) {
                                _selectedReadingIds.remove(item.bookId);
                                if (_selectedReadingIds.isEmpty) {
                                  _isReadingSelectionMode = false;
                                }
                              } else {
                                _selectedReadingIds.add(item.bookId);
                              }
                            });
                          },
                        ),
                      ),
                    ClipRRect(
                      borderRadius: BorderRadius.circular(6),
                      child: SizedBox(
                        width: 50,
                        height: 70,
                        child: BookCoverWidget(
                          bookId: item.bookId,
                          bookName: item.bookName,
                          thumbUrl: item.thumbUrl,
                        ),
                      ),
                    ),
                  ],
                ),
                title: Text(
                  item.bookName,
                  style: const TextStyle(
                    fontWeight: FontWeight.bold,
                    fontSize: 15,
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                subtitle: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const SizedBox(height: 4),
                    Text(
                      '作者: ${item.author}',
                      style: TextStyle(
                        fontSize: 12,
                        color: AppTheme.textSecondaryOf(context),
                      ),
                      maxLines: 1,
                    ),
                    const SizedBox(height: 4),
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            '读至: ${item.lastReadChapterTitle}',
                            style: const TextStyle(
                              fontSize: 11,
                              color: AppTheme.primaryColor,
                              fontWeight: FontWeight.w500,
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        Text(
                          _formatTime(item.lastReadTime),
                          style: TextStyle(
                            fontSize: 10,
                            color: AppTheme.textHintOf(context),
                          ),
                        ),
                      ],
                    ),
                    if (item.lastReadPreview.isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.only(top: 4),
                        child: Text(
                          item.lastReadPreview,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 11,
                            color: AppTheme.textSecondaryOf(context),
                          ),
                        ),
                      ),
                  ],
                ),
                trailing: !_isReadingSelectionMode
                    ? OutlinedButton(
                        onPressed: () => _continueReading(item),
                        style: OutlinedButton.styleFrom(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 4,
                          ),
                          minimumSize: const Size(0, 32),
                          side: BorderSide(
                            color: AppTheme.primaryColor.withValues(alpha: 0.6),
                          ),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(16),
                          ),
                        ),
                        child: const Text(
                          '续读',
                          style: TextStyle(
                            fontSize: 12,
                            color: AppTheme.primaryColor,
                          ),
                        ),
                      )
                    : null,
                onTap: () {
                  if (_isReadingSelectionMode) {
                    setState(() {
                      if (isSelected) {
                        _selectedReadingIds.remove(item.bookId);
                        if (_selectedReadingIds.isEmpty) {
                          _isReadingSelectionMode = false;
                        }
                      } else {
                        _selectedReadingIds.add(item.bookId);
                      }
                    });
                  } else {
                    Navigator.push(
                      context,
                      BookPageRoute(
                        builder: (_) => BookDetailScreen(book: item.toBook()),
                      ),
                    ).then((_) => _loadReadingHistory(silent: true));
                  }
                },
                onLongPress: () {
                  if (!_isReadingSelectionMode) {
                    setState(() {
                      _isReadingSelectionMode = true;
                      _selectedReadingIds.add(item.bookId);
                    });
                  }
                },
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _buildDownloadHistoryList() {
    return AnimatedBuilder(
      animation: _downloadService,
      builder: (context, _) {
        final activeTasks = _downloadService.activeTasks;

        if (_isLoadingDownload && activeTasks.isEmpty) {
          return const LoadingWidget(message: '加载下载历史...');
        }

        if (_downloadList.isEmpty && activeTasks.isEmpty) {
          return const EmptyStateWidget(
            icon: Icons.download_done_rounded,
            title: '暂无下载记录',
            subtitle: '下载完结的小说会展示在这里',
          );
        }

        return RefreshIndicator(
          onRefresh: _loadDownloadHistory,
          child: ListView.builder(
            padding: const EdgeInsets.symmetric(vertical: 8),
            itemCount: activeTasks.length + _downloadList.length,
            itemBuilder: (context, index) {
              if (index < activeTasks.length) {
                final task = activeTasks[index];
                return _buildActiveTaskCard(task);
              }

              final historyIndex = index - activeTasks.length;
              final history = _downloadList[historyIndex];
              final isSelected = _selectedDownloadIds.contains(history.bookId);

              return HistoryCard(
                history: history,
                isSelectionMode: _isDownloadSelectionMode,
                isSelected: isSelected,
                onCheckChanged: (_) {
                  setState(() {
                    if (isSelected) {
                      _selectedDownloadIds.remove(history.bookId);
                      if (_selectedDownloadIds.isEmpty) {
                        _isDownloadSelectionMode = false;
                      }
                    } else {
                      _selectedDownloadIds.add(history.bookId);
                    }
                  });
                },
                onTap: () {
                  if (_isDownloadSelectionMode) {
                    setState(() {
                      if (isSelected) {
                        _selectedDownloadIds.remove(history.bookId);
                        if (_selectedDownloadIds.isEmpty) {
                          _isDownloadSelectionMode = false;
                        }
                      } else {
                        _selectedDownloadIds.add(history.bookId);
                      }
                    });
                  } else {
                    Navigator.push(
                      context,
                      BookPageRoute(
                        builder: (context) =>
                            BookDetailScreen(book: history.toBook()),
                      ),
                    );
                  }
                },
                onLongPress: () {
                  if (!_isDownloadSelectionMode) {
                    setState(() {
                      _isDownloadSelectionMode = true;
                      _selectedDownloadIds.add(history.bookId);
                    });
                  }
                },
              );
            },
          ),
        );
      },
    );
  }

  Widget _buildActiveTaskCard(DownloadTask task) {
    return Container(
      margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: AppTheme.surfaceOf(context),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: AppTheme.primaryColor.withValues(alpha: 0.3)),
        boxShadow: AppTheme.isDark(context)
            ? null
            : [
                BoxShadow(
                  color: Colors.black.withValues(alpha: 0.04),
                  blurRadius: 6,
                  offset: const Offset(0, 2),
                ),
              ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(6),
                child: SizedBox(
                  width: 44,
                  height: 60,
                  child: BookCoverWidget(
                    bookId: task.book.bookId,
                    bookName: task.book.bookName,
                    thumbUrl: task.book.thumbUrl,
                  ),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            task.book.bookName,
                            style: const TextStyle(
                              fontWeight: FontWeight.bold,
                              fontSize: 15,
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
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
                            task.displayFormat,
                            style: const TextStyle(
                              fontSize: 10,
                              fontWeight: FontWeight.bold,
                              color: AppTheme.primaryColor,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 4),
                    Text(
                      '作者: ${task.book.author}',
                      style: const TextStyle(
                        fontSize: 12,
                        color: AppTheme.textSecondary,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      task.message,
                      style: const TextStyle(
                        fontSize: 11,
                        color: AppTheme.primaryColor,
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ],
                ),
              ),
              IconButton(
                icon: const Icon(Icons.cancel_outlined, color: Colors.red),
                tooltip: '取消下载',
                onPressed: () =>
                    _downloadService.cancelDownload(task.book.bookId),
              ),
            ],
          ),
          const SizedBox(height: 8),
          ClipRRect(
            borderRadius: BorderRadius.circular(3),
            child: LinearProgressIndicator(
              value: task.progress > 0 ? task.progress : null,
              backgroundColor: AppTheme.primaryLight,
              color: AppTheme.primaryColor,
              minHeight: 5,
            ),
          ),
          const SizedBox(height: 4),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(
                '下载中: ${task.current} / ${task.total} 章',
                style: const TextStyle(
                  fontSize: 11,
                  color: AppTheme.textSecondary,
                ),
              ),
              Text(
                '${(task.progress * 100).toStringAsFixed(1)}%',
                style: const TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.bold,
                  color: AppTheme.primaryColor,
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildBatchBottomBar() {
    final count = _currentSelectedCount;
    return Container(
      key: const ValueKey('history-batch-bottom-bar'),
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
          child: Row(
            children: [
              Expanded(
                child: Text(
                  '已选 $count 项',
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
              TextButton(
                onPressed: _exitSelectionMode,
                style: TextButton.styleFrom(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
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
                child: const Text('取消', maxLines: 1, softWrap: false),
              ),
              const SizedBox(width: 8),
              FilledButton.icon(
                key: const ValueKey('history-batch-delete-btn'),
                onPressed: count == 0 ? null : _deleteSelected,
                icon: const Icon(Icons.delete_outline, size: 16),
                label: Text(
                  '删除 ($countText)',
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
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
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
          ),
        ),
      ),
    );
  }

  String get countText => '$_currentSelectedCount';
}
