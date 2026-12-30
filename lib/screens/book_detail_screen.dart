import '../widgets/book_page_route.dart';
import 'dart:async';
import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';
import '../widgets/book_cover_widget.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../app_theme.dart';
import '../models/book.dart';
import '../models/chapter.dart';
import '../models/comment.dart';
import '../services/api_service.dart';
import '../services/bookshelf_service.dart';
import '../services/download_service.dart';
import '../widgets/download_dialog.dart';
import '../widgets/loading_widget.dart';
import '../widgets/paragraph_comment_sheet.dart';
import 'reader_screen.dart';
import 'search_results_screen.dart';
import '../services/reader_platform.dart';
import '../services/reader_settings_repository.dart';
import '../webdav/services/webdav_sync_service.dart';

/// 书籍详情页面
class BookDetailScreen extends StatefulWidget {
  final Book book;
  final ApiService? apiService;

  const BookDetailScreen({super.key, required this.book, this.apiService});

  @override
  State<BookDetailScreen> createState() => _BookDetailScreenState();
}

class _BookDetailScreenState extends State<BookDetailScreen> {
  late final ApiService _apiService = widget.apiService ?? ApiService();
  final BookshelfService _bookshelfService = BookshelfService();
  final DownloadService _downloadService = DownloadService();

  Book? _bookDetail;
  List<Chapter>? _chapters;
  bool _isLoading = true;
  String? _directoryError;
  String? _directoryNotice;
  Future<void>? _directoryRequest;
  bool _abstractExpanded = false;
  bool _isInBookshelf = false;
  CommentPageData? _bookReviews;
  bool _isLoadingReviews = false;
  List<Book> _authorBooks = const [];
  List<Book> _similarBooks = const [];
  bool _recommendationsLoaded = false;

  int? _lastReadIndex;
  String? _lastReadTitle;

  /// 已校验存在的下载文件信息（null 表示未下载或文件已被删除）
  VerifiedDownloadInfo? _verifiedDownload;
  bool _wasDownloading = false;

  @override
  void initState() {
    super.initState();
    _wasDownloading = _downloadService.isDownloading(widget.book.bookId);
    _downloadService.addListener(_onDownloadChanged);
    _loadBookDetail();
    _loadBookReviews();
    unawaited(_refreshDownloadedState());
    unawaited(_loadRelatedRecommendations(widget.book));
  }

  @override
  void dispose() {
    _downloadService.removeListener(_onDownloadChanged);
    _apiService.dispose();
    super.dispose();
  }

  /// 下载任务状态变化时，在任务结束后重新校验本地文件
  void _onDownloadChanged() {
    final downloading = _downloadService.isDownloading(widget.book.bookId);
    if (_wasDownloading && !downloading) {
      unawaited(_refreshDownloadedState());
    }
    _wasDownloading = downloading;
  }

  /// 确认历史下载文件是否仍然存在，存在才显示为已下载
  Future<void> _refreshDownloadedState() async {
    try {
      final info = await _downloadService.checkVerifiedDownload(
        _bookDetail ?? widget.book,
      );
      if (mounted) setState(() => _verifiedDownload = info);
    } catch (_) {
      if (mounted) setState(() => _verifiedDownload = null);
    }
  }

  /// Detail HTML is optional metadata, not a prerequisite for reading.
  Future<void> _loadBookDetail() async {
    unawaited(_loadMetadata());
    await _loadDirectory(refresh: false);
  }

  Future<void> _loadMetadata() async {
    try {
      final detail = await _apiService.getBookDetail(widget.book.bookId);
      if (mounted && detail != null) {
        setState(() => _bookDetail = detail);
        unawaited(_refreshDownloadedState());
        if (!_recommendationsLoaded ||
            (_similarBooks.isEmpty && (detail.category?.isNotEmpty == true))) {
          unawaited(_loadRelatedRecommendations(detail));
        }
      }
    } catch (_) {
      /* Keep the book metadata supplied by home/search. */
    }
  }

  /// 异步加载同作者其他作品与同类相似推荐（失败静默，不阻塞详情浏览）
  Future<void> _loadRelatedRecommendations(Book book) async {
    _recommendationsLoaded = true;
    final author = book.author.trim();
    final category = book.category?.trim() ?? '';
    final futures = <Future<void>>[];

    if (author.isNotEmpty && author != '未知作者' && _authorBooks.isEmpty) {
      futures.add(() async {
        try {
          final found = await _apiService.searchBooks(author);
          final filtered = found
              .where(
                (b) =>
                    b.bookId != book.bookId &&
                    (b.author.trim() == author ||
                        b.author.contains(author) ||
                        author.contains(b.author.trim())),
              )
              .take(6)
              .toList();
          if (mounted && filtered.isNotEmpty) {
            setState(() => _authorBooks = filtered);
          }
        } catch (_) {}
      }());
    }

    if (category.isNotEmpty && _similarBooks.isEmpty) {
      futures.add(() async {
        try {
          final found = await _apiService.searchBooks(category);
          final filtered = found
              .where((b) => b.bookId != book.bookId)
              .take(8)
              .toList();
          if (mounted && filtered.isNotEmpty) {
            setState(() => _similarBooks = filtered);
          }
        } catch (_) {}
      }());
    }

    if (futures.isNotEmpty) {
      await Future.wait(futures);
    }
  }

  void _openAuthorWorks(String author) {
    final clean = author.trim();
    if (clean.isEmpty) return;
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => SearchResultsScreen(keyword: clean, authorOnly: clean),
      ),
    );
  }

  void _openCategoryWorks(String category) {
    final clean = category.trim();
    if (clean.isEmpty) return;
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => SearchResultsScreen(
          keyword: clean,
          titlePrefix: '分类探索：$clean',
        ),
      ),
    );
  }

  Future<void> _loadDirectory({bool refresh = true}) {
    final pending = _directoryRequest;
    if (pending != null) return pending;
    setState(() {
      _isLoading = _chapters == null;
      _directoryError = null;
    });
    late final Future<void> request;
    request =
        () async {
          try {
            final chapters = await _apiService.getBookChapters(
              widget.book.bookId,
              refresh: refresh,
            );
            if (chapters.isEmpty) throw const FormatException('没有取得有效章节目录');
            if (mounted) {
              setState(() {
                _chapters = chapters;
                _directoryNotice = _apiService.engine.directoryWarning.value;
              });
            }
          } catch (error) {
            if (mounted) {
              setState(() {
                _chapters ??= [];
                _directoryError = error.toString();
              });
            }
          } finally {
            if (mounted) setState(() => _isLoading = false);
          }
          if (mounted) await _loadReadingProgress();
        }().whenComplete(() {
          if (identical(_directoryRequest, request)) _directoryRequest = null;
        });
    _directoryRequest = request;
    return request;
  }

  Future<bool> _ensureDirectory() async {
    if (_chapters?.isNotEmpty == true) return true;
    await _loadDirectory();
    if (!mounted) return false;
    if (_chapters?.isNotEmpty == true) return true;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(_directoryError ?? '章节目录暂不可用，请重试')));
    return false;
  }

  /// 异步加载书籍评价与书评
  Future<void> _loadBookReviews() async {
    setState(() => _isLoadingReviews = true);
    try {
      final reviews = await _apiService.getBookReviews(
        widget.book.bookId,
        count: 5,
      );
      if (mounted) {
        setState(() {
          _bookReviews = reviews;
          _isLoadingReviews = false;
        });
      }
    } catch (_) {
      if (mounted) {
        setState(() => _isLoadingReviews = false);
      }
    }
  }

  void _showAllReviewsModal() {
    ParagraphCommentSheet.show(
      context: context,
      bookId: widget.book.bookId,
      chapterId: '',
      paraIndex: 0,
      paraText: '',
      chapterTitle: '',
      isBookReview: true,
      backgroundColor: AppTheme.surfaceOf(context),
      textColor: AppTheme.textPrimaryOf(context),
      secondaryColor: AppTheme.textSecondaryOf(context),
      highlightColor: AppTheme.primarySoftOf(context),
    );
  }

  /// 加载上次阅读记录
  Future<void> _loadReadingProgress() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final index = prefs.getInt('read_progress_index_${widget.book.bookId}');
      final title = prefs.getString(
        'read_progress_title_${widget.book.bookId}',
      );
      await _bookshelfService.initialize();
      final inShelf = _bookshelfService.isInBookshelf(widget.book.bookId);

      if (mounted) {
        setState(() {
          _lastReadIndex = index;
          _lastReadTitle = title;
          _isInBookshelf = inShelf;
        });
      }
      // 仅浏览书籍详情简介时不主动污染“阅读历史”，真正进入阅读器后再记录
    } catch (_) {}
  }

  Future<void> _toggleBookshelf() async {
    final book = _bookDetail ?? widget.book;
    final added = await _bookshelfService.toggleBookshelf(
      book,
      chapterIndex: _lastReadIndex,
      chapterTitle: _lastReadTitle,
    );
    if (WebDavSyncService().config.canSync) {
      unawaited(
        WebDavSyncService()
            .triggerLightweightProgressSync(force: true)
            .catchError((_) => null),
      );
    }

    if (mounted) {
      setState(() {
        _isInBookshelf = added;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            added ? '已加入书架：《${book.bookName}》' : '已从书架移出：《${book.bookName}》',
          ),
          duration: const Duration(seconds: 2),
        ),
      );
    }
  }

  Future<void> _openReader(
    int chapterIndex, {
    bool resume = false,
    bool autoStartAudio = false,
  }) async {
    if (!await _ensureDirectory() || !mounted) return;

    final targetIndex = chapterIndex.clamp(0, _chapters!.length - 1);
    final readerSettings = await ReaderSettingsRepository().load(
      widget.book.bookId,
    );
    if (!mounted) return;
    Navigator.push(
      context,
      BookPageRoute(
        builder: (context) => ReaderScreen(
          book: _bookDetail ?? widget.book,
          chapters: _chapters!,
          initialChapterIndex: targetIndex,
          resumeSavedPosition: resume,
          initialSettings: readerSettings,
          autoStartAudio: autoStartAudio,
        ),
      ),
    ).then((_) {
      if (mounted) {
        _loadReadingProgress();
      }
    });
  }

  /// 显示完整章节目录弹窗（O(1) 索引、自动滚动定位已读章、支持快速滚动条）
  Future<void> _showAllChaptersModal() async {
    if (!await _ensureDirectory() || !mounted) return;

    final searchController = TextEditingController();
    var isReverse = false;
    var jumpedToCurrent = false;
    final indexedAll = [
      for (var i = 0; i < _chapters!.length; i++) (index: i, chapter: _chapters![i]),
    ];

    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: AppTheme.surfaceOf(context),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (ctx) {
        return StatefulBuilder(
          builder: (context, setModalState) {
            final filter = searchController.text.trim();
            final ordered = isReverse ? indexedAll.reversed.toList() : indexedAll;
            final displayChapters = filter.isEmpty
                ? ordered
                : ordered.where((e) => e.chapter.title.contains(filter)).toList();

            return DraggableScrollableSheet(
              initialChildSize: 0.85,
              minChildSize: 0.5,
              maxChildSize: 0.95,
              expand: false,
              builder: (_, scrollController) {
                if (!jumpedToCurrent &&
                    _lastReadIndex != null &&
                    _lastReadIndex! > 0 &&
                    filter.isEmpty) {
                  jumpedToCurrent = true;
                  final targetRow = isReverse
                      ? (_chapters!.length - 1 - _lastReadIndex!)
                      : _lastReadIndex!;
                  WidgetsBinding.instance.addPostFrameCallback((_) {
                    if (scrollController.hasClients) {
                      final offset = (targetRow * 48.0 - 120.0).clamp(
                        0.0,
                        scrollController.position.maxScrollExtent,
                      );
                      scrollController.jumpTo(offset);
                    }
                  });
                }

                return Column(
                  children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 14, 8, 6),
                      child: Row(
                        children: [
                          Expanded(
                            child: Text(
                              '完整目录 (共 ${_chapters!.length} 章)',
                              style: TextStyle(
                                fontSize: 16,
                                fontWeight: FontWeight.bold,
                                color: AppTheme.textPrimaryOf(context),
                              ),
                            ),
                          ),
                          if (_lastReadIndex != null && filter.isEmpty)
                            TextButton.icon(
                              style: TextButton.styleFrom(
                                visualDensity: VisualDensity.compact,
                              ),
                              onPressed: () {
                                if (!scrollController.hasClients) return;
                                final row = isReverse
                                    ? (_chapters!.length - 1 - _lastReadIndex!)
                                    : _lastReadIndex!;
                                final offset = (row * 48.0 - 120.0).clamp(
                                  0.0,
                                  scrollController.position.maxScrollExtent,
                                );
                                scrollController.animateTo(
                                  offset,
                                  duration: const Duration(milliseconds: 220),
                                  curve: Curves.easeOut,
                                );
                              },
                              icon: const Icon(Icons.my_location, size: 15),
                              label: const Text('定位当前', style: TextStyle(fontSize: 12)),
                            ),
                          IconButton(
                            icon: Icon(
                              isReverse
                                  ? Icons.vertical_align_top
                                  : Icons.vertical_align_bottom,
                              color: AppTheme.textSecondaryOf(context),
                            ),
                            tooltip: isReverse ? '正序' : '倒序',
                            onPressed: () {
                              setModalState(() {
                                isReverse = !isReverse;
                              });
                            },
                          ),
                        ],
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 4,
                      ),
                      child: TextField(
                        controller: searchController,
                        style: TextStyle(
                          fontSize: 14,
                          color: AppTheme.textPrimaryOf(context),
                        ),
                        decoration: InputDecoration(
                          hintText: '搜索章节名...',
                          hintStyle: TextStyle(
                            color: AppTheme.textHintOf(context),
                          ),
                          prefixIcon: const Icon(Icons.search, size: 20),
                          filled: true,
                          fillColor: AppTheme.inputFillOf(context),
                          contentPadding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 8,
                          ),
                          border: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(10),
                            borderSide: BorderSide.none,
                          ),
                        ),
                        onChanged: (_) => setModalState(() {}),
                      ),
                    ),
                    const Divider(height: 1),
                    Expanded(
                      child: Scrollbar(
                        controller: scrollController,
                        interactive: true,
                        thumbVisibility: true,
                        child: ListView.builder(
                          controller: scrollController,
                          itemExtent: 48,
                          itemCount: displayChapters.length,
                          itemBuilder: (context, idx) {
                            final item = displayChapters[idx];
                            final chapter = item.chapter;
                            final originalIndex = item.index;
                            final isCurrent = originalIndex == _lastReadIndex;

                            return ListTile(
                              dense: true,
                              title: Text(
                                chapter.title,
                                style: TextStyle(
                                  fontSize: 14,
                                  color: isCurrent
                                      ? AppTheme.primaryColor
                                      : AppTheme.textPrimaryOf(context),
                                  fontWeight: isCurrent
                                      ? FontWeight.bold
                                      : FontWeight.normal,
                                ),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                              trailing: isCurrent
                                  ? Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 8,
                                        vertical: 2,
                                      ),
                                      decoration: BoxDecoration(
                                        color: AppTheme.primaryColor.withValues(
                                          alpha: 0.1,
                                        ),
                                        borderRadius: BorderRadius.circular(4),
                                      ),
                                      child: const Text(
                                        '已读到',
                                        style: TextStyle(
                                          fontSize: 11,
                                          color: AppTheme.primaryColor,
                                          fontWeight: FontWeight.bold,
                                        ),
                                      ),
                                    )
                                  : null,
                              onTap: () {
                                Navigator.pop(ctx);
                                _openReader(originalIndex);
                              },
                            );
                          },
                        ),
                      ),
                    ),
                  ],
                );
              },
            );
          },
        );
      },
    );
    searchController.dispose();
  }

  /// 启动后台下载
  Future<void> _startDownload(String format) async {
    if (!await _ensureDirectory() || !mounted) return;

    final book = _bookDetail ?? widget.book;
    if (_downloadService.isDownloading(book.bookId)) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('该书籍正在后台下载中')));
      }
      return;
    }

    _downloadService.startBackgroundDownload(
      book: book,
      chapters: _chapters!,
      format: format,
    );

    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('已添加《${book.bookName}》至后台下载任务'),
          duration: const Duration(seconds: 3),
        ),
      );
    }
  }

  void _showDownloadDialog() async {
    final book = _bookDetail ?? widget.book;
    final activeTask = _downloadService.getActiveTask(book.bookId);

    if (activeTask != null) {
      _showDownloadStatusDialog(activeTask);
      return;
    }

    // 已下载且文件仍存在时，先提示已下载，允许用户选择重新下载其他格式
    await _refreshDownloadedState();
    if (!mounted) return;
    final verified = _verifiedDownload;
    if (verified != null) {
      final redownload = await _showAlreadyDownloadedDialog(verified);
      if (redownload != true || !mounted) return;
    }

    final format = await DownloadDialog.show(context, book.bookName);

    if (format != null && mounted) {
      _startDownload(format);
    }
  }

  Future<bool?> _showAlreadyDownloadedDialog(VerifiedDownloadInfo info) {
    return showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('已下载'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('格式：${info.availableFormats.join(' / ')}'),
            const SizedBox(height: 6),
            Text('大小：${info.formattedFileSize}'),
            const SizedBox(height: 6),
            SelectableText(
              '位置：${info.filePath}',
              style: const TextStyle(
                fontSize: 12,
                color: AppTheme.textSecondary,
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('知道了'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('重新下载'),
          ),
        ],
      ),
    );
  }

  void _showDownloadStatusDialog(DownloadTask task) {
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('下载状态：《${task.book.bookName}》'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('格式：${task.format}'),
            const SizedBox(height: 6),
            Text(
              '进度：${task.current} / ${task.total} (${(task.progress * 100).toStringAsFixed(1)}%)',
            ),
            const SizedBox(height: 10),
            LinearProgressIndicator(
              value: task.progress > 0 ? task.progress : null,
              color: AppTheme.primaryColor,
              backgroundColor: AppTheme.primaryLight,
            ),
            const SizedBox(height: 10),
            Text(
              task.message,
              style: const TextStyle(
                fontSize: 12,
                color: AppTheme.textSecondary,
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('后台继续'),
          ),
          TextButton(
            onPressed: () {
              _downloadService.cancelDownload(task.book.bookId);
              Navigator.pop(ctx);
            },
            child: const Text('取消下载', style: TextStyle(color: Colors.red)),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: _isLoading
          ? const LoadingWidget(message: '加载中...')
          : _buildContent(),
      bottomNavigationBar: _isLoading ? null : _buildBottomBar(),
    );
  }

  Widget _buildBottomBar() {
    final book = _bookDetail ?? widget.book;
    final hasReadHistory = _lastReadIndex != null && _lastReadIndex! >= 0;
    final readText = hasReadHistory
        ? '继续阅读 (第${_lastReadIndex! + 1}章)'
        : '开始阅读';

    return AnimatedBuilder(
      animation: _downloadService,
      builder: (context, _) {
        final activeTask = _downloadService.getActiveTask(book.bookId);
        final isDownloading = activeTask != null;

        return Container(
          padding: EdgeInsets.fromLTRB(
            16,
            8,
            16,
            MediaQuery.of(context).padding.bottom + 8,
          ),
          decoration: BoxDecoration(
            color: AppTheme.surfaceOf(context),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(alpha: 0.08),
                blurRadius: 6,
                offset: const Offset(0, -2),
              ),
            ],
          ),
          child: Row(
            children: [
              // 下载按钮（活动状态动态反映后台进度；文件已存在时高亮显示“已下载”）
              OutlinedButton.icon(
                onPressed: _showDownloadDialog,
                icon: isDownloading
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: AppTheme.primaryColor,
                        ),
                      )
                    : Icon(
                        _verifiedDownload != null
                            ? Icons.download_done_rounded
                            : Icons.download_rounded,
                        size: 20,
                      ),
                label: Text(
                  isDownloading
                      ? '下载中 ${(activeTask.progress * 100).toInt()}%'
                      : (_verifiedDownload != null ? '已下载' : '下载'),
                ),
                style: OutlinedButton.styleFrom(
                  foregroundColor: (!isDownloading && _verifiedDownload != null)
                      ? Colors.green.shade700
                      : AppTheme.primaryColor,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 12,
                  ),
                  side: BorderSide(
                    color: (!isDownloading && _verifiedDownload != null)
                        ? Colors.green.shade600
                        : AppTheme.primaryColor,
                  ),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(24),
                  ),
                ),
              ),
              if (ReaderPlatform.capabilities.tts) ...[
                const SizedBox(width: 8),
                OutlinedButton.icon(
                  key: const ValueKey('book-detail-listen-btn'),
                  onPressed: () => _openReader(
                    _lastReadIndex ?? 0,
                    resume: true,
                    autoStartAudio: true,
                  ),
                  icon: const Icon(Icons.headphones_rounded, size: 19),
                  label: const Text('听书'),
                  style: OutlinedButton.styleFrom(
                    foregroundColor: AppTheme.primaryColor,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 12,
                    ),
                    side: BorderSide(
                      color: AppTheme.primaryColor.withValues(alpha: 0.7),
                    ),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(24),
                    ),
                  ),
                ),
              ],
              const SizedBox(width: 10),
              // 阅读按钮
              Expanded(
                child: ElevatedButton.icon(
                  onPressed: () =>
                      _openReader(_lastReadIndex ?? 0, resume: true),
                  icon: const Icon(Icons.menu_book_rounded, size: 20),
                  label: Text(
                    readText,
                    maxLines: 1,
                    softWrap: false,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontWeight: FontWeight.bold,
                      fontSize: 15,
                    ),
                  ),
                  style: ElevatedButton.styleFrom(
                    backgroundColor: AppTheme.primaryColor,
                    foregroundColor: Colors.white,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 12,
                    ),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(24),
                    ),
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildContent() {
    final book = _bookDetail ?? widget.book;

    return AnimatedBuilder(
      animation: _downloadService,
      builder: (context, _) {
        final activeTask = _downloadService.getActiveTask(book.bookId);

        return CustomScrollView(
          slivers: [
            SliverAppBar(
              expandedHeight: 280,
              pinned: true,
              actions: [
                IconButton(
                  icon: const Icon(Icons.refresh, color: Colors.white),
                  tooltip: '刷新章节目录',
                  onPressed: () => _loadDirectory(),
                ),
                IconButton(
                  icon: Icon(
                    _isInBookshelf
                        ? Icons.bookmark_added
                        : Icons.bookmark_add_outlined,
                    color: Colors.white,
                  ),
                  tooltip: _isInBookshelf ? '已在书架（点击移出）' : '加入书架',
                  onPressed: _toggleBookshelf,
                ),
              ],
              flexibleSpace: FlexibleSpaceBar(
                background: _buildHeaderBackground(book),
              ),
            ),
            SliverToBoxAdapter(child: _buildBookInfo(book)),
            SliverToBoxAdapter(child: _buildReviewsSection(book)),
            if (_authorBooks.isNotEmpty)
              SliverToBoxAdapter(
                child: _buildRecommendationShelf(
                  title: '同作者其他作品',
                  books: _authorBooks,
                  actionLabel: '全部作品',
                  onAction: () => _openAuthorWorks(book.author),
                ),
              ),
            if (_similarBooks.isNotEmpty)
              SliverToBoxAdapter(
                child: _buildRecommendationShelf(
                  title: '同类相似推荐',
                  books: _similarBooks,
                  actionLabel: book.category?.isNotEmpty == true ? '更多同类' : null,
                  onAction: book.category?.isNotEmpty == true
                      ? () => _openCategoryWorks(book.category!)
                      : null,
                ),
              ),

            // 如果当前书籍正在后台下载，在此处展示清晰的非阻塞进度卡片
            if (activeTask != null)
              SliverToBoxAdapter(
                child: Container(
                  margin: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 6,
                  ),
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: AppTheme.primarySoftOf(context),
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(
                      color: AppTheme.primaryColor.withValues(alpha: 0.3),
                    ),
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
                              '后台下载中 (${activeTask.format})：${activeTask.current} / ${activeTask.total} (${(activeTask.progress * 100).toInt()}%)',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontWeight: FontWeight.bold,
                                fontSize: 13,
                                color: AppTheme.primaryAccentTextOf(context),
                              ),
                            ),
                          ),
                          TextButton(
                            onPressed: () =>
                                _downloadService.cancelDownload(book.bookId),
                            style: TextButton.styleFrom(
                              visualDensity: VisualDensity.compact,
                              padding: EdgeInsets.zero,
                            ),
                            child: const Text(
                              '取消下载',
                              style: TextStyle(color: Colors.red, fontSize: 12),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 6),
                      ClipRRect(
                        borderRadius: BorderRadius.circular(3),
                        child: LinearProgressIndicator(
                          value: activeTask.progress > 0
                              ? activeTask.progress
                              : null,
                          backgroundColor: AppTheme.inputFillOf(context),
                          color: AppTheme.primaryColor,
                          minHeight: 4,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        activeTask.message,
                        style: TextStyle(
                          fontSize: 11,
                          color: AppTheme.textSecondaryOf(context),
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ],
                  ),
                ),
              ),

            if (_directoryError != null || _directoryNotice != null)
              SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        _directoryError ?? _directoryNotice!,
                        key: const ValueKey('directory-error'),
                      ),
                      TextButton.icon(
                        onPressed: () => _loadDirectory(),
                        icon: const Icon(Icons.refresh),
                        label: const Text('重试章节目录'),
                      ),
                    ],
                  ),
                ),
              ),

            // 目录标题与全部目录入口
            if (_chapters != null && _chapters!.isNotEmpty)
              SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 8,
                  ),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Row(
                        children: [
                          Text(
                            '章节目录',
                            style: Theme.of(context).textTheme.titleMedium,
                          ),
                          const SizedBox(width: 8),
                          Text(
                            '共 ${_chapters!.length} 章',
                            style: Theme.of(context).textTheme.bodySmall,
                          ),
                        ],
                      ),
                      TextButton.icon(
                        onPressed: _showAllChaptersModal,
                        icon: const Icon(Icons.format_list_bulleted, size: 16),
                        label: const Text(
                          '完整目录',
                          style: TextStyle(fontSize: 13),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            // 前 20 章节列表
            if (_chapters != null && _chapters!.isNotEmpty)
              SliverList(
                delegate: SliverChildBuilderDelegate((context, index) {
                  final chapter = _chapters![index];
                  final isCurrent = index == _lastReadIndex;

                  return ListTile(
                    leading: Text(
                      '${index + 1}',
                      style: TextStyle(
                        fontSize: 13,
                        color: isCurrent
                            ? AppTheme.primaryColor
                            : AppTheme.textSecondaryOf(context),
                        fontWeight: isCurrent
                            ? FontWeight.bold
                            : FontWeight.normal,
                      ),
                    ),
                    title: Text(
                      chapter.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 14,
                        color: isCurrent
                            ? AppTheme.primaryColor
                            : AppTheme.textPrimaryOf(context),
                        fontWeight: isCurrent
                            ? FontWeight.bold
                            : FontWeight.normal,
                      ),
                    ),
                    trailing: isCurrent
                        ? const Icon(
                            Icons.bookmark,
                            size: 18,
                            color: AppTheme.primaryColor,
                          )
                        : Icon(
                            Icons.arrow_forward_ios,
                            size: 12,
                            color: AppTheme.textHintOf(context),
                          ),
                    onTap: () => _openReader(index),
                  );
                }, childCount: _chapters!.length > 20 ? 20 : _chapters!.length),
              ),
            // 查看更多提示
            if (_chapters != null && _chapters!.length > 20)
              SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Center(
                    child: OutlinedButton(
                      onPressed: _showAllChaptersModal,
                      style: OutlinedButton.styleFrom(
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(20),
                        ),
                      ),
                      child: Text('查看剩余 ${_chapters!.length - 20} 章全部目录'),
                    ),
                  ),
                ),
              ),
            const SliverToBoxAdapter(child: SizedBox(height: 20)),
          ],
        );
      },
    );
  }

  /// 构建读者书评精选区块
  Widget _buildReviewsSection(Book book) {
    if (book.bookId.startsWith('local_')) return const SizedBox.shrink();
    final reviews = _bookReviews?.comments ?? const [];
    if (_isLoadingReviews && reviews.isEmpty) {
      return const Padding(
        padding: EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        child: Center(
          child: SizedBox(
            width: 18,
            height: 18,
            child: CircularProgressIndicator(
              strokeWidth: 2,
              color: AppTheme.primaryColor,
            ),
          ),
        ),
      );
    }

    if (_bookReviews == null) {
      return Container(
        margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        decoration: BoxDecoration(
          color: AppTheme.surfaceOf(context),
          borderRadius: BorderRadius.circular(12),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: 0.04),
              blurRadius: 8,
              offset: const Offset(0, 2),
            ),
          ],
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Text(
              '读者书评暂未加载',
              style: TextStyle(
                fontSize: 13,
                color: AppTheme.textSecondaryOf(context),
              ),
            ),
            TextButton.icon(
              onPressed: _loadBookReviews,
              icon: const Icon(Icons.refresh, size: 14),
              label: const Text('重试', style: TextStyle(fontSize: 13)),
              style: TextButton.styleFrom(
                visualDensity: VisualDensity.compact,
                padding: EdgeInsets.zero,
              ),
            ),
          ],
        ),
      );
    }

    if (reviews.isEmpty) return const SizedBox.shrink();

    final previewReviews = reviews.take(2).toList();

    return Container(
      margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: AppTheme.surfaceOf(context),
        borderRadius: BorderRadius.circular(12),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.04),
            blurRadius: 8,
            offset: const Offset(0, 2),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Row(
                children: [
                  Text(
                    '读者书评',
                    style: TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.bold,
                      color: AppTheme.textPrimaryOf(context),
                    ),
                  ),
                  const SizedBox(width: 8),
                  if (_bookReviews != null && _bookReviews!.total > 0)
                    Text(
                      '(${_bookReviews!.total}条)',
                      style: TextStyle(
                        fontSize: 12,
                        color: AppTheme.textSecondaryOf(context),
                      ),
                    ),
                ],
              ),
              TextButton.icon(
                onPressed: _showAllReviewsModal,
                icon: const Icon(Icons.arrow_forward_ios, size: 12),
                label: const Text('查看全部', style: TextStyle(fontSize: 13)),
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: EdgeInsets.zero,
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          for (final r in previewReviews) ...[
            InkWell(
              onTap: _showAllReviewsModal,
              borderRadius: BorderRadius.circular(8),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 6),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        CircleAvatar(
                          radius: 11,
                          backgroundColor: AppTheme.inputFillOf(context),
                          backgroundImage: r.avatar.isNotEmpty
                              ? CachedNetworkImageProvider(r.avatar)
                              : null,
                          onBackgroundImageError:
                              r.avatar.isNotEmpty ? (_, _) {} : null,
                          child: r.avatar.isEmpty
                              ? Text(
                                  r.userName.isNotEmpty ? r.userName[0] : '友',
                                  style: TextStyle(
                                    fontSize: 9,
                                    color: AppTheme.textPrimaryOf(context),
                                  ),
                                )
                              : null,
                        ),
                        const SizedBox(width: 6),
                        Flexible(
                          child: Text(
                            r.userName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.bold,
                              color: AppTheme.textPrimaryOf(context),
                            ),
                          ),
                        ),
                        if (r.score != null && r.score! > 0) ...[
                          const SizedBox(width: 6),
                          Icon(
                            Icons.star_rounded,
                            size: 12,
                            color: Colors.amber.shade700,
                          ),
                          const SizedBox(width: 2),
                          Text(
                            '${r.score!.clamp(1, 10)}分',
                            style: TextStyle(
                              fontSize: 11,
                              color: Colors.amber.shade800,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ],
                        const Spacer(),
                        if (r.diggCount > 0)
                          Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                Icons.thumb_up_alt_outlined,
                                size: 11,
                                color: AppTheme.textHintOf(context),
                              ),
                              const SizedBox(width: 3),
                              Text(
                                '${r.diggCount}',
                                style: TextStyle(
                                  fontSize: 11,
                                  color: AppTheme.textHintOf(context),
                                ),
                              ),
                            ],
                          ),
                      ],
                    ),
                    const SizedBox(height: 4),
                    Text(
                      r.text,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 13,
                        color: AppTheme.textSecondaryOf(context),
                        height: 1.4,
                      ),
                    ),
                  ],
                ),
              ),
            ),
            if (r != previewReviews.last)
              Divider(
                height: 12,
                thickness: 0.5,
                color: AppTheme.dividerOf(context),
              ),
          ],
        ],
      ),
    );
  }

  /// 同作者其他作品 / 同类相似推荐横向书架
  Widget _buildRecommendationShelf({
    required String title,
    required List<Book> books,
    String? actionLabel,
    VoidCallback? onAction,
  }) {
    return Container(
      margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
      decoration: BoxDecoration(
        color: AppTheme.surfaceOf(context),
        borderRadius: BorderRadius.circular(12),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.04),
            blurRadius: 8,
            offset: const Offset(0, 2),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Text(
                title,
                style: TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.bold,
                  color: AppTheme.textPrimaryOf(context),
                ),
              ),
              const Spacer(),
              if (actionLabel != null && onAction != null)
                TextButton.icon(
                  onPressed: onAction,
                  icon: const Icon(Icons.arrow_forward_ios, size: 11),
                  label: Text(actionLabel, style: const TextStyle(fontSize: 12)),
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: EdgeInsets.zero,
                  ),
                ),
            ],
          ),
          const SizedBox(height: 10),
          SizedBox(
            height: 166,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              itemCount: books.length,
              separatorBuilder: (_, _) => const SizedBox(width: 12),
              itemBuilder: (context, idx) {
                final item = books[idx];
                return InkWell(
                  key: ValueKey('rec-book-${item.bookId}'),
                  borderRadius: BorderRadius.circular(8),
                  onTap: () => Navigator.push(
                    context,
                    MaterialPageRoute(
                      builder: (_) => BookDetailScreen(book: item),
                    ),
                  ),
                  child: SizedBox(
                    width: 92,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        ClipRRect(
                          borderRadius: BorderRadius.circular(6),
                          child: SizedBox(
                            width: 92,
                            height: 120,
                            child: BookCoverWidget(
                              bookId: item.bookId,
                              bookName: item.bookName,
                              thumbUrl: item.thumbUrl,
                            ),
                          ),
                        ),
                        const SizedBox(height: 6),
                        Text(
                          item.bookName,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            color: AppTheme.textPrimaryOf(context),
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          item.score?.isNotEmpty == true
                              ? '${item.score}分 · ${item.author}'
                              : item.author,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 10,
                            color: AppTheme.textSecondaryOf(context),
                          ),
                        ),
                      ],
                    ),
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }

  /// 构建头部背景
  Widget _buildHeaderBackground(Book book) {
    return Container(
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [AppTheme.primaryColor, AppTheme.primaryDark],
        ),
      ),
      child: SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(8),
                child: SizedBox(
                  width: 120,
                  height: 160,
                  child: BookCoverWidget(
                    bookId: book.bookId,
                    bookName: book.bookName,
                    thumbUrl: book.thumbUrl,
                  ),
                ),
              ),
              const SizedBox(width: 16),
              Expanded(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.end,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      book.bookName,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 20,
                        fontWeight: FontWeight.bold,
                      ),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                    const SizedBox(height: 8),
                    InkWell(
                      key: const ValueKey('book-detail-author-link'),
                      onTap: () => _openAuthorWorks(book.author),
                      borderRadius: BorderRadius.circular(14),
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 4,
                        ),
                        decoration: BoxDecoration(
                          color: Colors.white.withValues(alpha: 0.14),
                          borderRadius: BorderRadius.circular(14),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const Icon(
                              Icons.person_outline,
                              size: 15,
                              color: Colors.white,
                            ),
                            const SizedBox(width: 4),
                            Flexible(
                              child: Text(
                                book.author,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 13,
                                  fontWeight: FontWeight.w500,
                                ),
                              ),
                            ),
                            const SizedBox(width: 2),
                            const Icon(
                              Icons.chevron_right_rounded,
                              size: 15,
                              color: Colors.white70,
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// 构建书籍信息
  Widget _buildBookInfo(Book book) {
    return Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              if (book.score != null && book.score!.isNotEmpty)
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 6,
                  ),
                  decoration: BoxDecoration(
                    color: Colors.amber.withValues(alpha: 0.15),
                    borderRadius: BorderRadius.circular(16),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(Icons.star, size: 14, color: Colors.amber),
                      const SizedBox(width: 4),
                      Text(
                        book.score!,
                        style: const TextStyle(
                          fontSize: 12,
                          color: Colors.amber,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ],
                  ),
                ),
              InkWell(
                onTap: _toggleBookshelf,
                borderRadius: BorderRadius.circular(16),
                child: _buildTag(
                  _isInBookshelf ? '已在书架' : '+ 加入书架',
                  _isInBookshelf
                      ? AppTheme.primaryColor
                      : AppTheme.tagCompleted,
                ),
              ),
              if (_verifiedDownload != null)
                InkWell(
                  onTap: _showDownloadDialog,
                  borderRadius: BorderRadius.circular(16),
                  child: _buildTag(
                    '已下载 (${_verifiedDownload!.availableFormats.join('/')})',
                    Colors.green.shade700,
                  ),
                ),
              _buildTag(
                book.creationStatus,
                book.creationStatus == '完结'
                    ? AppTheme.tagCompleted
                    : AppTheme.tagSerializing,
              ),
              if (book.category != null && book.category!.isNotEmpty)
                InkWell(
                  key: const ValueKey('book-detail-category-link'),
                  onTap: () => _openCategoryWorks(book.category!),
                  borderRadius: BorderRadius.circular(16),
                  child: _buildTag('${book.category!} >', AppTheme.tagCategory),
                ),
              _buildTag(book.formattedWordCount, AppTheme.textSecondary),
              if (_chapters != null)
                _buildTag('${_chapters!.length}章', AppTheme.accentColor),
              if (_lastReadTitle != null)
                _buildTag('已读至: $_lastReadTitle', AppTheme.primaryColor),
            ],
          ),
          const SizedBox(height: 16),

          Text('简介', style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 8),
          GestureDetector(
            onTap: () {
              setState(() => _abstractExpanded = !_abstractExpanded);
            },
            child: Text(
              book.abstract ?? '暂无简介',
              style: Theme.of(context).textTheme.bodyMedium,
              maxLines: _abstractExpanded ? null : 4,
              overflow: _abstractExpanded ? null : TextOverflow.ellipsis,
            ),
          ),
          if (book.abstract != null && book.abstract!.length > 100)
            TextButton(
              onPressed: () {
                setState(() => _abstractExpanded = !_abstractExpanded);
              },
              child: Text(_abstractExpanded ? '收起' : '展开'),
            ),

          const Divider(height: 32),
        ],
      ),
    );
  }

  Widget _buildTag(String text, Color color) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.15),
        borderRadius: BorderRadius.circular(16),
      ),
      child: Text(
        text,
        style: TextStyle(
          fontSize: 12,
          color: color,
          fontWeight: FontWeight.w500,
        ),
      ),
    );
  }
}
