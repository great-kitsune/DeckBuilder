import 'dart:io';
import 'dart:isolate';
import 'package:sqlite3/sqlite3.dart';
import 'package:workmanager/workmanager.dart';
import 'catalog.dart';
import 'sync.dart';

const catalogTask = 'catalog-download';
const syncStaleTimeout = Duration(minutes: 5);

String catalogWorkName(String id) => '$catalogTask-$id';

ForegroundServiceConfig catalogForegroundServiceConfig() =>
    ForegroundServiceConfig(
      notificationTitle: '카드 데이터 다운로드',
      notificationText: '공식 카드 데이터를 내려받고 있습니다.',
      notificationChannelId: 'catalog_sync',
      notificationChannelName: '카드 데이터 동기화',
      foregroundServiceType: ForegroundServiceType.dataSync,
    );

Future<void> downloadInWorker(String path, [String? id]) =>
    updateCatalog(path, (_) {}, jobId: id);

Future<void> downloadOnDesktop(String path, [String? id]) =>
    Isolate.run(() => downloadInWorker(path, id));

Future<void> cancelCatalogSync(String path, Catalog live, String id) async {
  await cancelSync(path, live, id);
  if (Platform.isAndroid) {
    try {
      await Workmanager().cancelByUniqueName(catalogWorkName(id));
    } catch (_) {
      // Cancellation is already persisted in SQLite; ignore platform channel errors.
    }
  }
}

bool isSyncHeartbeatStale(String? updatedAt, {DateTime? now}) {
  final parsed = DateTime.tryParse(updatedAt ?? '');
  if (parsed == null) return true;
  final current = (now ?? DateTime.now()).toUtc();
  return current.difference(parsed.toUtc()) > syncStaleTimeout;
}

@pragma('vm:entry-point')
void catalogDispatcher() {
  Workmanager().executeTask((task, data) async {
    if (task != catalogTask) return true;
    final path = data?['path'] as String?;
    if (path == null || path.isEmpty) return true;
    try {
      await downloadInWorker(path, data?['id'] as String?);
      return true;
    } on SyncProblem catch (e) {
      // Retry transient errors via WorkManager backoff while DB stays paused.
      return !e.transient;
    } catch (_) {
      return true;
    }
  }, onTaskStopped: (_, _) async {});
}

Future<IntegrityResult> inspectCatalogFile(String path) => Isolate.run(() {
  final db = sqlite3.open(path);
  try {
    return Catalog(db).inspect();
  } finally {
    db.close();
  }
});
