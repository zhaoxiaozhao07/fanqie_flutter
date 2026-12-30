import 'package:flutter/material.dart';
import '../models/comment.dart';
import '../services/api_service.dart';

/// 段落评论与回复弹窗（BottomSheet 抽屉）
class ParagraphCommentSheet extends StatefulWidget {
  final String bookId;
  final String chapterId;
  final int? paraIndex;
  final String paraText;
  final String chapterTitle;
  final bool isBookReview;
  final bool isChapterComment;
  final Color backgroundColor;
  final Color textColor;
  final Color secondaryColor;
  final Color highlightColor;
  final VoidCallback? onLocateParagraph;
  final ApiService? apiService;

  const ParagraphCommentSheet({
    super.key,
    required this.bookId,
    required this.chapterId,
    this.paraIndex,
    required this.paraText,
    required this.chapterTitle,
    this.isBookReview = false,
    this.isChapterComment = false,
    required this.backgroundColor,
    required this.textColor,
    required this.secondaryColor,
    required this.highlightColor,
    this.onLocateParagraph,
    this.apiService,
  });

  static Future<void> show({
    required BuildContext context,
    required String bookId,
    required String chapterId,
    int? paraIndex,
    required String paraText,
    required String chapterTitle,
    bool isBookReview = false,
    bool isChapterComment = false,
    required Color backgroundColor,
    required Color textColor,
    required Color secondaryColor,
    required Color highlightColor,
    VoidCallback? onLocateParagraph,
    ApiService? apiService,
  }) {
    return showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: Colors.transparent,
      builder: (ctx) => Theme(
        data: ThemeData(
          colorScheme: ColorScheme.fromSeed(
            seedColor: textColor,
            brightness: backgroundColor.computeLuminance() < .2
                ? Brightness.dark
                : Brightness.light,
            surface: backgroundColor,
            onSurface: textColor,
          ),
        ),
        child: ParagraphCommentSheet(
          bookId: bookId,
          chapterId: chapterId,
          paraIndex: paraIndex,
          paraText: paraText,
          chapterTitle: chapterTitle,
          isBookReview: isBookReview,
          isChapterComment: isChapterComment,
          backgroundColor: backgroundColor,
          textColor: textColor,
          secondaryColor: secondaryColor,
          highlightColor: highlightColor,
          onLocateParagraph: onLocateParagraph,
          apiService: apiService,
        ),
      ),
    );
  }

  @override
  State<ParagraphCommentSheet> createState() => _ParagraphCommentSheetState();
}

class _ParagraphCommentSheetState extends State<ParagraphCommentSheet> {
  late final ApiService _apiService = widget.apiService ?? ApiService();
  ScrollController? _activeScrollController;

  int _currentSort = 1; // 1=最热, 3=最新
  bool _isLoading = true;
  bool _isLoadingMore = false;
  String? _errorMessage;
  List<CommentItem> _comments = [];
  String _cursor = '';
  bool _hasMore = false;
  int _totalCount = 0;
  int _commentsGeneration = 0;
  String? _loadMoreError;
  String? _sourceWarning;
  int _emptyChapterPages = 0;

  // 展开回复的评论 ID 映射表及其回复列表与加载状态
  final Map<String, List<CommentReplyItem>> _repliesMap = {};
  final Map<String, bool> _repliesLoadingMap = {};
  final Map<String, String> _repliesCursorMap = {};
  final Map<String, bool> _repliesHasMoreMap = {};
  final Map<String, String> _repliesErrorMap = {};
  final Map<String, int> _repliesTokens = {};

  @override
  void initState() {
    super.initState();
    _loadComments();
  }

  @override
  void dispose() {
    if (widget.apiService == null) _apiService.dispose();
    super.dispose();
  }

  void _checkLoadMore(ScrollMetrics metrics) {
    if (metrics.extentAfter <= 200 &&
        !_isLoading &&
        !_isLoadingMore &&
        _loadMoreError == null &&
        _hasMore) {
      _loadMoreComments();
    }
  }

  void _fillChapterCommentViewport() {
    if (!widget.isChapterComment) return;
    // 缓存预览或较短的首屏分页可能不足以触发滚动，布局完成后主动补拉下一页
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final ctrl = _activeScrollController;
      if (ctrl != null && ctrl.hasClients) {
        _checkLoadMore(ctrl.position);
      }
    });
  }

  Future<void> _loadComments() async {
    final generation = ++_commentsGeneration;
    setState(() {
      _isLoading = true;
      _errorMessage = null;
      _loadMoreError = null;
      _isLoadingMore = false;
      _hasMore = false;
      _cursor = '';
      _emptyChapterPages = 0;
      _sourceWarning = null;
      _repliesMap.clear();
      _repliesLoadingMap.clear();
      _repliesCursorMap.clear();
      _repliesHasMoreMap.clear();
      _repliesErrorMap.clear();
      _repliesTokens.clear();
    });

    try {
      final CommentPageData? result;
      if (widget.isBookReview) {
        result = await _apiService.getBookReviews(
          widget.bookId,
          sort: _currentSort,
        );
      } else if (widget.isChapterComment) {
        result = await _apiService.getChapterComments(
          widget.bookId,
          widget.chapterId,
          offset: 0,
          // Fresh data must reach this open sheet, rather than only being
          // written to disk by a cache-first background refresh.
          preferCache: false,
        );
      } else {
        result = await _apiService.getParagraphComments(
          widget.bookId,
          widget.chapterId,
          widget.paraIndex,
          sort: _currentSort,
        );
      }

      if (mounted && generation == _commentsGeneration) {
        setState(() {
          _isLoading = false;
          if (result != null) {
            final seen = <String>{};
            _comments = result.comments
                .where((comment) => seen.add(comment.identityKey))
                .toList();
            _cursor = result.cursor;
            _hasMore = result.hasMore;
            _totalCount = result.total;
            _sourceWarning = result.warning;
          } else {
            _errorMessage = widget.isBookReview
                ? '暂无书评内容或网络不可用'
                : (widget.isChapterComment ? '本章暂无评论' : '暂无评论内容或网络不可用');
          }
        });
        if (result != null) _fillChapterCommentViewport();
      }
    } catch (e) {
      if (mounted && generation == _commentsGeneration) {
        setState(() {
          _isLoading = false;
          _errorMessage = '加载失败: $e';
        });
      }
    }
  }

  Future<void> _loadMoreComments() async {
    if (_isLoading || _isLoadingMore || !_hasMore) return;
    final generation = _commentsGeneration;
    final requestedCursor = _cursor;
    final requestedOffset = int.tryParse(requestedCursor) ?? 0;

    setState(() {
      _isLoadingMore = true;
      _loadMoreError = null;
    });

    try {
      final CommentPageData? result;
      if (widget.isBookReview) {
        result = await _apiService.getBookReviews(
          widget.bookId,
          sort: _currentSort,
          cursor: requestedCursor,
        );
      } else if (widget.isChapterComment) {
        result = await _apiService.getChapterComments(
          widget.bookId,
          widget.chapterId,
          offset: requestedOffset,
          cursor: requestedCursor,
          preferCache: false,
        );
      } else {
        result = await _apiService.getParagraphComments(
          widget.bookId,
          widget.chapterId,
          widget.paraIndex,
          sort: _currentSort,
          cursor: requestedCursor,
        );
      }

      final page = result;
      if (!mounted || generation != _commentsGeneration) return;
      if (page != null) {
        setState(() {
          _isLoadingMore = false;
          final previousLength = _comments.length;
          final seen = _comments
              .map((comment) => comment.identityKey)
              .toSet();
          _comments.addAll(
            page.comments.where((comment) => seen.add(comment.identityKey)),
          );
          _emptyChapterPages = _comments.length == previousLength
              ? _emptyChapterPages + 1
              : 0;
          _cursor = page.cursor;
          _hasMore = page.hasMore;
          if (page.total > 0) _totalCount = page.total;
          if (page.warning != null) _sourceWarning = page.warning;
          if (_hasMore &&
              (page.cursor.isEmpty ||
                  page.cursor == requestedCursor ||
                  (int.tryParse(page.cursor) != null &&
                      int.parse(page.cursor) <= requestedOffset))) {
            _cursor = requestedCursor;
            _loadMoreError = '后续评论分页未推进，请重试';
          } else if (widget.isChapterComment &&
              _hasMore &&
              _emptyChapterPages >= 3) {
            _loadMoreError = '连续分页未返回新评论，请重试';
          }
        });
        if (_loadMoreError == null) _fillChapterCommentViewport();
      } else {
        setState(() {
          _isLoadingMore = false;
          _loadMoreError = '后续评论加载失败，请重试';
        });
      }
    } catch (_) {
      if (mounted && generation == _commentsGeneration) {
        setState(() {
          _isLoadingMore = false;
          _loadMoreError = '后续评论加载失败，请重试';
        });
      }
    }
  }

  Future<void> _toggleReplies(
    String key,
    Future<CommentReplyPageData?> Function(String) load,
  ) async {
    if (_repliesMap.containsKey(key)) {
      setState(() {
        _repliesMap.remove(key);
        _repliesTokens[key] = (_repliesTokens[key] ?? 0) + 1;
        _repliesLoadingMap.remove(key);
      });
      return;
    }
    setState(() {
      // Open immediately so loading is visible and another tap can collapse.
      _repliesMap[key] = [];
      _repliesCursorMap[key] = '';
      _repliesHasMoreMap[key] = false;
    });
    await _loadReplies(key, load);
  }

  Future<void> _loadReplies(
    String key,
    Future<CommentReplyPageData?> Function(String) load,
  ) async {
    if (_repliesLoadingMap[key] == true || !_repliesMap.containsKey(key)) {
      return;
    }
    final cursor = _repliesCursorMap[key] ?? '';
    final generation = _commentsGeneration;
    final token = (_repliesTokens[key] ?? 0) + 1;
    _repliesTokens[key] = token;
    setState(() {
      _repliesLoadingMap[key] = true;
      _repliesErrorMap.remove(key);
    });
    CommentReplyPageData? result;
    try {
      result = await load(cursor);
    } catch (_) {}
    if (!mounted ||
        generation != _commentsGeneration ||
        _repliesTokens[key] != token ||
        !_repliesMap.containsKey(key)) {
      return;
    }
    setState(() {
      _repliesLoadingMap[key] = false;
      final page = result;
      if (page == null) {
        _repliesErrorMap[key] = '回复加载失败，请重试';
        return;
      }
      final replies = _repliesMap[key]!;
      final seen = replies.map((r) => r.replyId).toSet();
      replies.addAll(page.replies.where((r) => seen.add(r.replyId)));
      _repliesHasMoreMap[key] = page.hasMore;
      if (page.hasMore && (page.cursor.isEmpty || page.cursor == cursor)) {
        // Keep the previous cursor, so retry never restarts or skips a page.
        _repliesErrorMap[key] = '回复分页未推进，请重试';
      } else {
        _repliesCursorMap[key] = page.cursor;
      }
    });
  }

  Widget _buildRepliesPanel(
    String key,
    Future<CommentReplyPageData?> Function(String) load, {
    String? postId,
  }) {
    final replies = _repliesMap[key] ?? const <CommentReplyItem>[];
    final loading = _repliesLoadingMap[key] == true;
    final error = _repliesErrorMap[key];
    return Container(
      key: ValueKey('replies-$key'),
      margin: const EdgeInsets.only(top: 8),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: widget.backgroundColor.withValues(alpha: 0.6),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (final reply in replies) ...[
            _buildReplyRow(reply, postId: postId),
            const SizedBox(height: 8),
          ],
          if (loading)
            const Center(
              child: Padding(
                padding: EdgeInsets.all(8),
                child: SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
              ),
            )
          else if (error != null)
            TextButton.icon(
              key: ValueKey('retry-replies-$key'),
              onPressed: () => _loadReplies(key, load),
              icon: const Icon(Icons.refresh, size: 16),
              label: Text(error, textAlign: TextAlign.center),
            )
          else if (_repliesHasMoreMap[key] == true)
            TextButton(
              key: ValueKey('more-replies-$key'),
              onPressed: () => _loadReplies(key, load),
              child: const Text('加载更多回复'),
            )
          else if (replies.isEmpty)
            Text(
              '暂无可见回复',
              style: TextStyle(fontSize: 12, color: widget.secondaryColor),
            ),
        ],
      ),
    );
  }

  void _showImagePreview(BuildContext context, String imageUrl) {
    showDialog(
      context: context,
      builder: (ctx) => Dialog(
        backgroundColor: Colors.transparent,
        insetPadding: const EdgeInsets.all(12),
        child: Stack(
          alignment: Alignment.center,
          children: [
            InteractiveViewer(
              maxScale: 4.0,
              child: ClipRRect(
                borderRadius: BorderRadius.circular(12),
                child: Image.network(
                  imageUrl,
                  fit: BoxFit.contain,
                  loadingBuilder: (context, child, progress) {
                    if (progress == null) return child;
                    return const Center(
                      child: CircularProgressIndicator(color: Colors.white70),
                    );
                  },
                  errorBuilder: (context, error, stackTrace) => Container(
                    padding: const EdgeInsets.all(24),
                    color: Colors.black87,
                    child: const Text(
                      '图片加载失败',
                      style: TextStyle(color: Colors.white),
                    ),
                  ),
                ),
              ),
            ),
            Positioned(
              top: 10,
              right: 10,
              child: IconButton(
                icon: const Icon(Icons.close, color: Colors.white, size: 28),
                onPressed: () => Navigator.of(ctx).pop(),
              ),
            ),
          ],
        ),
      ),
    );
  }

  String _formatTime(int timestamp) {
    if (timestamp <= 0) return '';
    final date = DateTime.fromMillisecondsSinceEpoch(timestamp * 1000);
    final now = DateTime.now();
    final diff = now.difference(date);

    if (diff.inMinutes < 1) {
      return '刚刚';
    } else if (diff.inHours < 1) {
      return '${diff.inMinutes}分钟前';
    } else if (diff.inDays < 1) {
      return '${diff.inHours}小时前';
    } else if (diff.inDays < 30) {
      return '${diff.inDays}天前';
    } else {
      return '${date.year}-${date.month.toString().padLeft(2, '0')}-${date.day.toString().padLeft(2, '0')}';
    }
  }

  @override
  Widget build(BuildContext context) {
    final isDark = widget.backgroundColor.computeLuminance() < 0.2;
    final cardColor = isDark
        ? widget.backgroundColor.withValues(alpha: 0.9)
        : Color.alphaBlend(
            Colors.black.withValues(alpha: 0.04),
            widget.backgroundColor,
          );

    return DraggableScrollableSheet(
      initialChildSize: 0.65,
      minChildSize: 0.38,
      maxChildSize: 0.94,
      expand: false,
      builder: (context, sheetScrollController) {
        _activeScrollController = sheetScrollController;
        return Container(
          decoration: BoxDecoration(
            color: widget.backgroundColor,
            borderRadius: const BorderRadius.vertical(top: Radius.circular(20)),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(alpha: 0.2),
                blurRadius: 20,
                offset: const Offset(0, -4),
              ),
            ],
          ),
          child: SafeArea(
            top: false,
            child: Column(
              children: [
            // 顶部拖拽手柄
            const SizedBox(height: 10),
            Center(
              child: Container(
                width: 36,
                height: 4,
                decoration: BoxDecoration(
                  color: widget.secondaryColor.withValues(alpha: 0.3),
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),
            const SizedBox(height: 10),

            // 标题栏与定位原文
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Row(
                children: [
                  Expanded(
                    child: Wrap(
                      spacing: 8,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Text(
                          widget.isBookReview
                              ? '书籍评价'
                              : (widget.isChapterComment
                                    ? '本章评论'
                                    : (widget.paraIndex == null
                                          ? '本章段评'
                                          : '第 ${widget.paraIndex! + 1} 段评论')),
                          style: TextStyle(
                            fontSize: 18,
                            fontWeight: FontWeight.bold,
                            color: widget.textColor,
                          ),
                        ),
                        if (_totalCount > 0)
                          Text(
                            '($_totalCount)',
                            style: TextStyle(
                              fontSize: 14,
                              color: widget.secondaryColor,
                            ),
                          ),
                      ],
                    ),
                  ),
                  if (widget.onLocateParagraph != null)
                    TextButton.icon(
                      onPressed: () {
                        Navigator.of(context).pop();
                        widget.onLocateParagraph!();
                      },
                      icon: const Icon(Icons.my_location, size: 16),
                      label: const Text('定位原文', style: TextStyle(fontSize: 13)),
                      style: TextButton.styleFrom(
                        foregroundColor: Theme.of(context).primaryColor,
                        visualDensity: VisualDensity.compact,
                      ),
                    ),
                  if (widget.isChapterComment)
                    IconButton(
                      tooltip: '刷新本章评论',
                      onPressed: _isLoading ? null : _loadComments,
                      icon: Icon(
                        Icons.refresh,
                        size: 20,
                        color: widget.secondaryColor,
                      ),
                      visualDensity: VisualDensity.compact,
                    ),
                  IconButton(
                    icon: Icon(
                      Icons.close,
                      size: 20,
                      color: widget.secondaryColor,
                    ),
                    onPressed: () => Navigator.of(context).pop(),
                    visualDensity: VisualDensity.compact,
                  ),
                ],
              ),
            ),

            // 原文引用卡片（如果是段评则显示引用的段落原文）
            if (widget.paraText.trim().isNotEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 4,
                ),
                child: Container(
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 8,
                  ),
                  decoration: BoxDecoration(
                    color: widget.highlightColor.withValues(alpha: 0.5),
                    borderRadius: BorderRadius.circular(8),
                    border: Border(
                      left: BorderSide(
                        color: Theme.of(
                          context,
                        ).primaryColor.withValues(alpha: 0.8),
                        width: 3,
                      ),
                    ),
                  ),
                  child: Text(
                    widget.paraText.trim(),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 13,
                      color: widget.textColor.withValues(alpha: 0.85),
                      fontStyle: FontStyle.italic,
                      height: 1.4,
                    ),
                  ),
                ),
              ),

            // 排序切换选项卡 (最热 / 最新)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
              child: Row(
                children: [
                  if (widget.isChapterComment)
                    Flexible(
                      child: Text(
                        '已加载 ${_comments.length} / $_totalCount 条',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12,
                          color: widget.secondaryColor,
                        ),
                      ),
                    )
                  else ...[
                    _buildSortChip(1, '🔥 热门'),
                    const SizedBox(width: 8),
                    _buildSortChip(3, '🕒 最新'),
                  ],
                  const Spacer(),
                  Text(
                    '数据来自官方社区',
                    style: TextStyle(
                      fontSize: 11,
                      color: widget.secondaryColor.withValues(alpha: 0.6),
                    ),
                  ),
                ],
              ),
            ),
            const Divider(height: 1, thickness: 0.5),
            if (_sourceWarning != null)
              Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 6,
                ),
                child: Text(
                  _sourceWarning!,
                  key: const ValueKey('chapter-discussion-warning'),
                  style: TextStyle(fontSize: 12, color: widget.secondaryColor),
                ),
              ),

            // 评论列表主体（联动分段拖拽抽屉并触底自动续拉）
            Expanded(
              child: NotificationListener<ScrollNotification>(
                onNotification: (notification) {
                  if (notification is ScrollUpdateNotification ||
                      notification is ScrollEndNotification) {
                    _checkLoadMore(notification.metrics);
                  }
                  return false;
                },
                child: _buildListContent(
                  cardColor,
                  isDark,
                  sheetScrollController,
                ),
              ),
            ),
          ],
        ),
      ),
    );
      },
    );
  }

  Widget _buildSortChip(int sortValue, String label) {
    final isSelected = _currentSort == sortValue;
    return GestureDetector(
      onTap: () {
        if (_currentSort != sortValue) {
          setState(() {
            _currentSort = sortValue;
          });
          _loadComments();
        }
      },
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
        decoration: BoxDecoration(
          color: isSelected
              ? Theme.of(context).primaryColor
              : widget.secondaryColor.withValues(alpha: 0.12),
          borderRadius: BorderRadius.circular(16),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 12,
            fontWeight: isSelected ? FontWeight.bold : FontWeight.normal,
            color: isSelected
                ? Colors.white
                : widget.textColor.withValues(alpha: 0.8),
          ),
        ),
      ),
    );
  }

  Widget _buildListContent(
    Color cardColor,
    bool isDark,
    ScrollController scrollController,
  ) {
    if (_isLoading) {
      return ListView(
        controller: scrollController,
        physics: const AlwaysScrollableScrollPhysics(),
        children: [
          const SizedBox(height: 80),
          Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                CircularProgressIndicator(
                  color: Theme.of(context).primaryColor,
                  strokeWidth: 2.5,
                ),
                const SizedBox(height: 12),
                Text(
                  widget.isBookReview
                      ? '正在加载读者书评...'
                      : (widget.isChapterComment ? '正在加载本章评论...' : '正在加载段评...'),
                  style: TextStyle(fontSize: 13, color: widget.secondaryColor),
                ),
              ],
            ),
          ),
        ],
      );
    }

    if (_errorMessage != null && _comments.isEmpty) {
      return ListView(
        controller: scrollController,
        physics: const AlwaysScrollableScrollPhysics(),
        children: [
          const SizedBox(height: 56),
          Center(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Icons.chat_bubble_outline,
                    size: 48,
                    color: widget.secondaryColor.withValues(alpha: 0.5),
                  ),
                  const SizedBox(height: 12),
                  Text(
                    _errorMessage!,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 14,
                      color: widget.secondaryColor,
                    ),
                  ),
                  const SizedBox(height: 16),
                  ElevatedButton.icon(
                    onPressed: _loadComments,
                    icon: const Icon(Icons.refresh, size: 16),
                    label: const Text('重试'),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: Theme.of(context).primaryColor,
                      foregroundColor: Colors.white,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      );
    }

    if (_comments.isEmpty && !_hasMore) {
      return ListView(
        controller: scrollController,
        physics: const AlwaysScrollableScrollPhysics(),
        children: [
          const SizedBox(height: 64),
          Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  Icons.chat_bubble_outline,
                  size: 48,
                  color: widget.secondaryColor.withValues(alpha: 0.4),
                ),
                const SizedBox(height: 10),
                Text(
                  widget.isBookReview
                      ? '暂无读者书评'
                      : (widget.isChapterComment ? '本章暂无评论' : '该段落暂无段评'),
                  style: TextStyle(fontSize: 14, color: widget.secondaryColor),
                ),
              ],
            ),
          ),
        ],
      );
    }

    return ListView.separated(
      controller: scrollController,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      itemCount: _comments.length + (_hasMore ? 1 : 0),
      separatorBuilder: (context, index) => const SizedBox(height: 12),
      itemBuilder: (ctx, index) {
        if (index >= _comments.length) {
          if (_loadMoreError != null) {
            return TextButton.icon(
              key: const ValueKey('retry-more-comments'),
              onPressed: _loadMoreComments,
              icon: const Icon(Icons.refresh, size: 16),
              label: Text(_loadMoreError!, textAlign: TextAlign.center),
            );
          }
          return Padding(
            padding: const EdgeInsets.symmetric(vertical: 16),
            child: Center(
              child: SizedBox(
                width: 20,
                height: 20,
                child: CircularProgressIndicator(
                  strokeWidth: 2,
                  color: Theme.of(context).primaryColor,
                ),
              ),
            ),
          );
        }

        final comment = _comments[index];
        return _buildCommentCard(comment, cardColor, isDark);
      },
    );
  }

  Widget _buildCommentCard(CommentItem comment, Color cardColor, bool isDark) {
    final hasReplies = comment.replyCount > 0;
    final replyKey = comment.identityKey;
    final isExpanded = _repliesMap.containsKey(replyKey);
    Future<CommentReplyPageData?> loadReplies(String cursor) =>
        comment.isDiscussionPost
        ? _apiService.getPostReplies(
            comment.discussionPostId!,
            bookId: comment.bookId,
            cursor: cursor,
          )
        : (widget.isBookReview
              ? _apiService.getBookReviewReplies(
                  comment.id,
                  bookId: widget.bookId,
                  cursor: cursor,
                )
              : _apiService.getCommentReplies(comment.id, cursor: cursor));

    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: cardColor,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // 用户信息行
          Row(
            children: [
              // 用户头像
              CircleAvatar(
                radius: 16,
                backgroundColor: widget.secondaryColor.withValues(alpha: 0.2),
                backgroundImage: comment.avatar.isNotEmpty
                    ? NetworkImage(comment.avatar)
                    : null,
                onBackgroundImageError:
                    comment.avatar.isNotEmpty ? (_, _) {} : null,
                child: comment.avatar.isEmpty
                    ? Text(
                        comment.userName.isNotEmpty ? comment.userName[0] : '友',
                        style: TextStyle(
                          fontSize: 12,
                          color: widget.textColor,
                          fontWeight: FontWeight.bold,
                        ),
                      )
                    : null,
              ),
              const SizedBox(width: 10),

              // 用户名与头衔
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Flexible(
                          child: Text(
                            comment.userName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w600,
                              color: widget.textColor,
                            ),
                          ),
                        ),
                        const SizedBox(width: 6),
                        // 徽章与标签
                        if (comment.isAuthor)
                          _buildBadge('作者', Colors.redAccent)
                        else if (comment.isVip)
                          _buildBadge('VIP', Colors.amber.shade700),
                        for (final t in comment.titles)
                          if (t != '作者' && t != 'VIP')
                            _buildBadge(t, widget.secondaryColor),
                      ],
                    ),
                    const SizedBox(height: 2),
                    Row(
                      children: [
                        Text(
                          _formatTime(comment.createTime),
                          style: TextStyle(
                            fontSize: 11,
                            color: widget.secondaryColor.withValues(alpha: 0.8),
                          ),
                        ),
                        if (widget.isBookReview &&
                            comment.score != null &&
                            comment.score! > 0) ...[
                          const SizedBox(width: 8),
                          _buildReviewScore(comment.score!),
                        ],
                      ],
                    ),
                  ],
                ),
              ),

              // 点赞计数
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Icons.thumb_up_alt_outlined,
                    size: 14,
                    color: widget.secondaryColor,
                  ),
                  const SizedBox(width: 4),
                  Text(
                    comment.diggCount > 0 ? '${comment.diggCount}' : '赞',
                    style: TextStyle(
                      fontSize: 12,
                      color: widget.secondaryColor,
                    ),
                  ),
                ],
              ),
            ],
          ),

          // 评论正文
          if (comment.isForumDiscussion)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(
                comment.isDiscussionTopic ? '书圈话题' : '书圈讨论帖',
                style: TextStyle(fontSize: 11, color: widget.secondaryColor),
              ),
            ),
          Padding(
            padding: const EdgeInsets.only(top: 8, bottom: 4),
            child: Text(
              comment.text,
              style: TextStyle(
                fontSize: 14,
                color: widget.textColor,
                height: 1.45,
              ),
            ),
          ),

          // 评论配图
          if (comment.images.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 6, bottom: 6),
              child: Wrap(
                spacing: 8,
                runSpacing: 8,
                children: comment.images.map((imgUrl) {
                  return GestureDetector(
                    onTap: () => _showImagePreview(context, imgUrl),
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(8),
                      child: Image.network(
                        imgUrl,
                        width: 90,
                        height: 90,
                        fit: BoxFit.cover,
                        errorBuilder: (context, error, stackTrace) => Container(
                          width: 90,
                          height: 90,
                          color: widget.secondaryColor.withValues(alpha: 0.1),
                          child: const Icon(Icons.broken_image, size: 24),
                        ),
                      ),
                    ),
                  );
                }).toList(),
              ),
            ),

          // 楼中楼回复入口
          if (hasReplies && comment.isDiscussionTopic)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                '话题含 ${comment.replyCount} 条讨论（暂不支持展开）',
                style: TextStyle(fontSize: 12, color: widget.secondaryColor),
              ),
            ),
          if (hasReplies && !comment.isDiscussionTopic)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: InkWell(
                key: ValueKey('toggle-replies-$replyKey'),
                onTap: () => _toggleReplies(replyKey, loadReplies),
                borderRadius: BorderRadius.circular(4),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    vertical: 4,
                    horizontal: 2,
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        isExpanded ? '收起回复' : '查看 ${comment.replyCount} 条回复',
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: Theme.of(context).primaryColor,
                        ),
                      ),
                      Icon(
                        isExpanded
                            ? Icons.keyboard_arrow_up
                            : Icons.keyboard_arrow_down,
                        size: 16,
                        color: Theme.of(context).primaryColor,
                      ),
                    ],
                  ),
                ),
              ),
            ),

          // 楼中楼回复列表（内联展开）
          if (isExpanded)
            _buildRepliesPanel(
              replyKey,
              loadReplies,
              postId: comment.discussionPostId,
            ),
        ],
      ),
    );
  }

  Widget _buildReplyRow(CommentReplyItem reply, {String? postId}) {
    final key = 'post-comment:$postId:${reply.replyId}';
    Future<CommentReplyPageData?> loadNested(String cursor) =>
        _apiService.getPostCommentReplies(
          postId!,
          reply.replyId,
          bookId: widget.bookId,
          cursor: cursor,
        );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            CircleAvatar(
              radius: 10,
              backgroundColor: widget.secondaryColor.withValues(alpha: 0.2),
              backgroundImage: reply.avatar.isNotEmpty
                  ? NetworkImage(reply.avatar)
                  : null,
              onBackgroundImageError:
                  reply.avatar.isNotEmpty ? (_, _) {} : null,
              child: reply.avatar.isEmpty
                  ? Text(
                      reply.userName.isNotEmpty ? reply.userName[0] : '友',
                      style: TextStyle(fontSize: 8, color: widget.textColor),
                    )
                  : null,
            ),
            const SizedBox(width: 6),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Wrap(
                    spacing: 6,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text(
                        reply.userName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: widget.textColor.withValues(alpha: 0.9),
                        ),
                      ),
                      if (reply.isAuthor)
                        _buildBadge('作者', Colors.redAccent, fontSize: 9),
                      if (reply.diggCount > 0)
                        Text(
                          '${reply.diggCount}赞',
                          style: TextStyle(
                            fontSize: 10,
                            color: widget.secondaryColor,
                          ),
                        ),
                    ],
                  ),
                  Text(
                    _formatTime(reply.createTime),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 10,
                      color: widget.secondaryColor,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
        if (reply.replyToUserName != null)
          Padding(
            padding: const EdgeInsets.only(left: 26, top: 2),
            child: Text(
              '回复 @${reply.replyToUserName}',
              style: TextStyle(fontSize: 11, color: widget.secondaryColor),
            ),
          ),
        Padding(
          padding: const EdgeInsets.only(left: 26, top: 2),
          child: Text(
            reply.text,
            style: TextStyle(
              fontSize: 13,
              color: widget.textColor.withValues(alpha: 0.95),
              height: 1.35,
            ),
          ),
        ),
        if (reply.images.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(left: 26, top: 4),
            child: Wrap(
              spacing: 6,
              runSpacing: 6,
              children: reply.images
                  .map(
                    (image) => GestureDetector(
                      onTap: () => _showImagePreview(context, image),
                      child: Image.network(
                        image,
                        width: 72,
                        height: 72,
                        fit: BoxFit.cover,
                        errorBuilder: (_, _, _) => const SizedBox(
                          width: 72,
                          height: 72,
                          child: Icon(Icons.broken_image_outlined),
                        ),
                      ),
                    ),
                  )
                  .toList(),
            ),
          ),
        if (postId != null && reply.replyCount > 0)
          TextButton(
            key: ValueKey('toggle-replies-$key'),
            onPressed: () => _toggleReplies(key, loadNested),
            child: Text(
              _repliesMap.containsKey(key)
                  ? '收起楼中楼'
                  : '查看 ${reply.replyCount} 条楼中楼回复',
            ),
          ),
        if (postId != null && _repliesMap.containsKey(key))
          _buildRepliesPanel(key, loadNested),
      ],
    );
  }

  /// 渲染书评星级评分（番茄官方 10 分制对应 5 星）
  Widget _buildReviewScore(int score) {
    final fullStars = (score / 2).floor().clamp(0, 5);
    final hasHalf = score % 2 == 1 && fullStars < 5;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        for (var i = 0; i < 5; i++)
          Icon(
            i < fullStars
                ? Icons.star_rounded
                : (i == fullStars && hasHalf
                      ? Icons.star_half_rounded
                      : Icons.star_outline_rounded),
            size: 12,
            color: Colors.amber.shade700,
          ),
        const SizedBox(width: 3),
        Text(
          '${score.clamp(1, 10)}分',
          style: TextStyle(
            fontSize: 10,
            color: Colors.amber.shade800,
            fontWeight: FontWeight.w600,
          ),
        ),
      ],
    );
  }

  Widget _buildBadge(String text, Color color, {double fontSize = 10}) {
    return Container(
      margin: const EdgeInsets.only(right: 4),
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1.5),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.15),
        borderRadius: BorderRadius.circular(4),
      ),
      child: Text(
        text,
        style: TextStyle(
          fontSize: fontSize,
          color: color,
          fontWeight: FontWeight.bold,
        ),
      ),
    );
  }
}
