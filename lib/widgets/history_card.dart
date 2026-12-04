import 'package:flutter/material.dart';
import 'book_cover_widget.dart';
import '../models/download_history.dart';
import '../app_theme.dart';

/// 历史记录卡片组件
/// 用于下载历史列表展示，支持选择模式
class HistoryCard extends StatelessWidget {
  final DownloadHistory history;
  final bool isSelectionMode;
  final bool isSelected;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;
  final ValueChanged<bool?>? onCheckChanged;

  const HistoryCard({
    super.key,
    required this.history,
    this.isSelectionMode = false,
    this.isSelected = false,
    this.onTap,
    this.onLongPress,
    this.onCheckChanged,
  });

  @override
  Widget build(BuildContext context) {
    return Card(
      margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: InkWell(
        onTap: onTap,
        onLongPress: onLongPress,
        borderRadius: BorderRadius.circular(12),
        child: Container(
          decoration: isSelected
              ? BoxDecoration(
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: AppTheme.primaryColor, width: 2),
                )
              : null,
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // 选择模式下显示紧凑 Checkbox
                if (isSelectionMode) ...[
                  Padding(
                    padding: const EdgeInsets.only(top: 4),
                    child: SizedBox(
                      width: 24,
                      height: 24,
                      child: Checkbox(
                        value: isSelected,
                        onChanged: onCheckChanged,
                        activeColor: AppTheme.primaryColor,
                        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                    ),
                  ),
                  const SizedBox(width: 10),
                ],
                // 封面图片
                _buildCover(),
                const SizedBox(width: 12),
                // 书籍信息
                Expanded(child: _buildInfo(context)),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 构建封面图片
  Widget _buildCover() {
    return ClipRRect(
      borderRadius: BorderRadius.circular(8),
      child: SizedBox(
        width: 80,
        height: 110,
        child: BookCoverWidget(
          bookId: history.bookId,
          bookName: history.bookName,
          thumbUrl: history.thumbUrl,
          epubPath: history.filePath,
        ),
      ),
    );
  }

  /// 构建书籍信息
  Widget _buildInfo(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // 书名
        Text(
          history.bookName,
          style: Theme.of(
            context,
          ).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.bold),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
        const SizedBox(height: 4),

        // 作者
        Row(
          children: [
            Icon(
              Icons.person_outline,
              size: 14,
              color: AppTheme.textSecondaryOf(context),
            ),
            const SizedBox(width: 4),
            Expanded(
              child: Text(
                history.author,
                style: Theme.of(context).textTheme.bodyMedium,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ],
        ),
        const SizedBox(height: 6),

        // 下载信息（使用 Wrap 防止窄屏及多选模式下横向溢出）
        Wrap(
          spacing: 12,
          runSpacing: 4,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  Icons.access_time,
                  size: 14,
                  color: AppTheme.textSecondaryOf(context),
                ),
                const SizedBox(width: 4),
                Text(
                  history.formattedDownloadTime,
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ],
            ),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  Icons.folder_outlined,
                  size: 14,
                  color: AppTheme.textSecondaryOf(context),
                ),
                const SizedBox(width: 4),
                Text(
                  history.formattedFileSize,
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ],
            ),
          ],
        ),
        const SizedBox(height: 8),

        // 标签
        Wrap(
          spacing: 8,
          runSpacing: 4,
          children: [
            // 格式标签
            _buildTag(history.displayFormat, AppTheme.accentColor),
            // 分类标签
            if (history.category != null && history.category!.isNotEmpty)
              _buildTag(history.category!, AppTheme.tagCategory),
            // 连载状态标签
            _buildTag(
              history.creationStatus,
              history.creationStatus == '完结'
                  ? AppTheme.tagCompleted
                  : AppTheme.tagSerializing,
            ),
          ],
        ),
      ],
    );
  }

  /// 构建标签
  Widget _buildTag(String text, Color color) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.15),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Text(
        text,
        style: TextStyle(
          fontSize: 11,
          color: color,
          fontWeight: FontWeight.w500,
        ),
      ),
    );
  }
}
