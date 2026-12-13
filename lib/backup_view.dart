import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'package:file_picker/file_picker.dart';
import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'catalog.dart';
import 'sync_lock.dart';
import 'sync.dart' show discardScratch;
import 'backup_service.dart';

const _backupFileChannel = MethodChannel(
  'com.greatkitsune.deck_builder/backup_file',
);

Future<void> _snapshotToFile(
  String path,
  bool full,
  String version,
  String outputZipPath,
) => Isolate.run(() => createBackupToFile(path, full, version, outputZipPath));

Future<BackupPreview> _previewFile(String zipPath, bool full, String scratch) =>
    Isolate.run(() => prepareRestoreFromFile(zipPath, full, scratch));

Future<void> _applyToFile(String path, BackupPreview plan) =>
    Isolate.run(() => applyRestoreToFile(path, plan));

Future<void> _streamXFileToDisk(XFile file, File destination) async {
  final sink = destination.openWrite();
  var written = 0;
  try {
    await for (final chunk in file.openRead()) {
      written += chunk.length;
      if (written > backupByteLimit) {
        throw const FormatException('백업 파일이 너무 큽니다.');
      }
      sink.add(chunk);
    }
    await sink.flush();
  } finally {
    await sink.close();
  }
}

class BackupView extends StatefulWidget {
  final Widget? syncControls;
  final Catalog catalog;
  final String path;
  final FutureOr<void> Function() onRestored;
  const BackupView(
    this.catalog,
    this.path,
    this.onRestored, {
    this.syncControls,
    super.key,
  });
  @override
  State<BackupView> createState() => _BackupViewState();
}

class _BackupViewState extends State<BackupView> {
  bool busy = false;
  String message = '';
  Future<bool> export(bool full, {bool recovery = false}) async {
    final info = await PackageInfo.fromPlatform();
    final version = '${info.version}+${info.buildNumber}';
    final path = widget.path;
    final fileName =
        '${recovery ? 'recovery' : 'backup'}-${full ? 'full' : 'user'}-${DateTime.now().millisecondsSinceEpoch}.deckbuilder-backup.zip';
    final scratch = await Directory.systemTemp.createTemp('deck-export-');
    try {
      final zipPath = '${scratch.path}/$fileName';
      await _snapshotToFile(path, full, version, zipPath);
      if (!mounted) return false;
      if (Platform.isAndroid) {
        final saved = await _backupFileChannel
            .invokeMethod<bool>('saveFileFromPath', {
              'sourcePath': zipPath,
              'fileName': fileName,
              'mimeType': 'application/zip',
            });
        return saved == true;
      }
      final destination = await FilePicker.platform.saveFile(
        dialogTitle: recovery ? '교체 전 복구용 백업 저장' : '백업 저장',
        fileName: fileName,
        type: FileType.custom,
        allowedExtensions: ['zip'],
      );
      if (destination == null) return false;
      final outSink = File(destination).openWrite();
      try {
        await outSink.addStream(File(zipPath).openRead());
        await outSink.flush();
      } finally {
        await outSink.close();
      }
      return true;
    } finally {
      if (await scratch.exists()) await scratch.delete(recursive: true);
    }
  }

  Future<void> restore(bool full) async {
    final file = await openFile(
      acceptedTypeGroups: const [
        XTypeGroup(
          label: '백업 ZIP',
          extensions: ['zip'],
          mimeTypes: ['application/zip', 'application/octet-stream'],
        ),
      ],
    );
    if (file == null) return;
    if (await file.length() > backupByteLimit) {
      throw const FormatException('백업 파일이 너무 큽니다.');
    }
    final scratch = await Directory.systemTemp.createTemp('deck-restore-');
    try {
      final incoming = File('${scratch.path}/incoming.zip');
      await _streamXFileToDisk(file, incoming);
      final plan = await _previewFile(incoming.path, full, scratch.path);
      if (await incoming.exists()) await incoming.delete();
      if (!mounted) return;
      final yes = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(full ? '전체 DB 교체 복원' : '사용자 데이터 교체 복원'),
          content: Text(
            '복원할 대회 ${plan.tournaments}개 · 덱 ${plan.decks}개 · 덱 항목 ${plan.entries}개 · 스포일러 ${plan.spoilers}개\n\n'
            '${full ? '공식 DB와 사용자 데이터' : '덱, 스포일러 및 사용자 설정'}를 교체합니다. 계속하면 현재 데이터의 복구용 ZIP을 먼저 저장합니다.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('취소'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('백업 후 복원'),
            ),
          ],
        ),
      );
      if (yes != true || !mounted) return;
      final lock = await SyncLock.acquire(widget.path);
      if (lock == null) throw StateError('동기화가 진행 중입니다. 완료 또는 취소 후 복원하세요.');
      try {
        final pending = widget.catalog.pendingJob;
        if (pending != null &&
            ['queued', 'running'].contains(pending['status'])) {
          throw StateError('동기화가 대기 중입니다. 취소 후 복원하세요.');
        }
        final revision = widget.catalog.db
            .select('PRAGMA data_version')
            .single
            .values
            .first;
        if (!await export(full, recovery: true) || !mounted) return;
        if (widget.catalog.db
                .select('PRAGMA data_version')
                .single
                .values
                .first !=
            revision) {
          throw StateError('저장 중 DB가 변경되었습니다. 다시 시도하세요.');
        }
        await _applyToFile(widget.path, plan);
        if (full && pending != null) {
          discardScratch(widget.path, pending['id'] as String);
        }
        await widget.onRestored();
        message = '복원을 완료했습니다.';
      } finally {
        await lock.close();
      }
    } finally {
      await scratch.delete(recursive: true);
    }
  }

  Future<void> run(bool full, bool importing) async {
    setState(() {
      busy = true;
      message = '';
    });
    try {
      if (importing) {
        await restore(full);
      } else if (await export(full)) {
        message = '백업을 저장했습니다.';
      }
    } catch (e) {
      message = '작업 실패 · $e';
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !busy,
    child: Scaffold(
      appBar: AppBar(title: const Text('데이터 관리')),
      body: SafeArea(
        child: ListView(
          children: [
            if (widget.syncControls != null) widget.syncControls!,
            for (final full in [false, true])
              for (final importing in [false, true])
                ListTile(
                  title: Text(
                    '${full ? '전체 DB' : '사용자 데이터'} ${importing ? '복원' : '백업'}',
                  ),
                  onTap: busy ? null : () => run(full, importing),
                ),
            if (busy) const LinearProgressIndicator(),
            if (message.isNotEmpty)
              Padding(
                padding: const EdgeInsets.all(16),
                child: SelectableText(message),
              ),
          ],
        ),
      ),
    ),
  );
}
