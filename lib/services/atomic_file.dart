import 'dart:io';

/// Same-directory staging + rename keeps readers on the old or the new file,
/// never an empty/truncated intermediate value.
class AtomicFile {
  static final Map<String, Future<void>> _writes = {};
  static int _stagingSeq = 0;

  static bool _isTransientWindowsLock(FileSystemException error) {
    if (!Platform.isWindows) return false;
    final code = error.osError?.errorCode;
    // ERROR_ACCESS_DENIED (5)、ERROR_SHARING_VIOLATION (32) 与
    // ERROR_LOCK_VIOLATION (33) 在 Windows NTFS 并发读取或杀毒软件
    // 扫描目标文件时偶发出现，短暂退避后重命名即可恢复。
    return code == 5 || code == 32 || code == 33;
  }

  static Future<void> _renameWithRetry(File staging, String targetPath) async {
    const maxAttempts = 15;
    for (var attempt = 0; attempt < maxAttempts; attempt++) {
      try {
        await staging.rename(targetPath);
        return;
      } on FileSystemException catch (error) {
        if (!_isTransientWindowsLock(error) || attempt == maxAttempts - 1) {
          rethrow;
        }
        final delayMs = (15 * (attempt + 1)).clamp(15, 150);
        await Future<void>.delayed(Duration(milliseconds: delayMs));
      }
    }
  }

  static Future<void> _deleteStagingBestEffort(File staging) async {
    for (var attempt = 0; attempt < 4; attempt++) {
      if (!await staging.exists()) return;
      try {
        await staging.delete();
        return;
      } on FileSystemException catch (error) {
        if (!_isTransientWindowsLock(error) || attempt == 3) return;
        await Future<void>.delayed(Duration(milliseconds: 10 * (attempt + 1)));
      }
    }
  }

  static Future<void> writeString(File file, String value) =>
      _write(file, (staging) => staging.writeAsString(value, flush: true));

  static Future<void> writeBytes(File file, List<int> value) =>
      _write(file, (staging) => staging.writeAsBytes(value, flush: true));

  static Future<void> _write(File file, Future<File> Function(File) write) {
    late final Future<void> next;
    next = (_writes[file.path] ?? Future<void>.value())
        .catchError((_) {})
        .then((_) async {
          await file.parent.create(recursive: true);
          final seq = ++_stagingSeq;
          final staging = File('${file.path}.pending.$seq');
          try {
            await write(staging);
            await _renameWithRetry(staging, file.path);
          } finally {
            await _deleteStagingBestEffort(staging);
          }
        })
        .whenComplete(() {
          if (identical(_writes[file.path], next)) _writes.remove(file.path);
        });
    _writes[file.path] = next;
    return next;
  }
}
