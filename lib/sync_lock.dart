import 'package:sqlite3/sqlite3.dart';

// Non-blocking exclusive lock backed by SQLite's per-inode (intra-process) and
// OS (inter-process) locking. Avoids blocking File.lock() calls on the UI thread
// and POSIX fcntl close-releases-all hazards across isolates in the same process.
class SyncLock {
  final Database guard;
  bool _closed = false;
  SyncLock._(this.guard);

  static Future<SyncLock?> acquire(String path) async {
    final guard = sqlite3.open('$path.sync-guard');
    try {
      guard.execute('PRAGMA busy_timeout=0');
      guard.execute('BEGIN IMMEDIATE');
      return SyncLock._(guard);
    } on SqliteException catch (e) {
      guard.close();
      final code = e.resultCode & 255;
      if (code == 5 || code == 6) return null;
      rethrow;
    } catch (_) {
      guard.close();
      rethrow;
    }
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    try {
      if (!guard.autocommit) {
        guard.execute('ROLLBACK');
      }
    } catch (_) {
      // Closing the connection releases the lock even if rollback fails.
    } finally {
      guard.close();
    }
  }
}
