import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive_io.dart';
import 'package:crypto/crypto.dart';
import 'package:sqlite3/sqlite3.dart';
import 'catalog.dart';

const backupFormat = 2;
const backupByteLimit = 384 * 1024 * 1024;
const userSettings = [
  'thumbnailGrid',
  'graphicsTheme',
  'deckSwipeEdge',
  'lastDeckZone',
];
const _legacyUsers = {
  'decks': 'id,name',
  'spoiler_cards': 'id,name,norm,spoiler,active,effect,payload,photo',
  'spoiler_editions': 'id,card,set_code,number,rarity,payload,position',
  'spoiler_tags': 'card,kind,value',
  'replacements': 'local_id,official_id',
  'deck_entries': 'deck,zone,card,edition,quantity',
  'metadata': 'key,value',
};
const _users = {
  ..._legacyUsers,
  'tournaments':
      'id,name,event_date,format,deck_id,deck_snapshot,notes,status,final_placement,created_at,updated_at,finished_at',
  'tournament_rounds':
      'id,tournament_id,round_number,stage,top_cut_stage,opponent_name,opponent_champion,status,result,notes,created_at,updated_at',
  'round_games': 'round_id,game_number,result,created_at,updated_at',
  // Preserve archived 0.5.0 rows when users restore or re-export their backups.
  'round_life':
      'round_id,game_number,life1,life2,player,turn,previous_life1,previous_life2',
};
const _official = {
  'cards': 'id,name,norm,spoiler,active,effect,payload,photo',
  'editions': 'id,card,set_code,number,rarity,payload,position',
  'tags': 'card,kind,value',
  'retired_editions': 'id,card,payload',
  'install_manifest': 'kind,id,digest',
};
String get _preferences =>
    "key IN (${userSettings.map((s) => "'$s'").join(',')})";

class _DigestSink implements Sink<Digest> {
  late Digest value;
  @override
  void add(Digest data) => value = data;
  @override
  void close() {}
}

String _hash(List<int> bytes) => sha256.convert(bytes).toString();

String _hashFileSync(File file) {
  final sink = _DigestSink();
  final input = sha256.startChunkedConversion(sink);
  final raf = file.openSync();
  try {
    final buffer = Uint8List(64 * 1024);
    while (true) {
      final read = raf.readIntoSync(buffer);
      if (read == 0) break;
      input.add(
        read == buffer.length ? buffer : Uint8List.sublistView(buffer, 0, read),
      );
    }
  } finally {
    raf.closeSync();
    input.close();
  }
  return sink.value.toString();
}

void _require(bool ok, String message) {
  if (!ok) throw FormatException(message);
}

void _check(Database db) {
  _require(
    db.select('PRAGMA integrity_check').every((r) => r.values.first == 'ok') &&
        db.select('PRAGMA foreign_key_check').isEmpty,
    'SQLite 무결성 또는 참조 오류',
  );
}

// A valid SQLite file can still contain a round whose saved score disagrees
// with the individual games. Validate the staged rows before replacing live data.
void _checkRoundRecords(Database db) {
  for (final row in db.select("""
    SELECT t.format,r.result,
      max(CASE WHEN g.game_number=1 THEN g.result END) first_game,
      max(CASE WHEN g.game_number=2 THEN g.result END) second_game,
      max(CASE WHEN g.game_number=3 THEN g.result END) third_game
    FROM tournament_rounds r JOIN tournaments t ON t.id=r.tournament_id
    LEFT JOIN round_games g ON r.id=g.round_id GROUP BY r.id""")) {
    final sets = <String?>[
      row['first_game'],
      row['second_game'],
      row['third_game'],
    ];
    if (row['format'] == 'bo1') {
      _require(sets.nonNulls.isEmpty, 'BO1에 세트 결과가 있습니다.');
    } else {
      try {
        _require(
          bo3Preview(sets, allowLegacyThirdGame: true) == row['result'],
          '세트 기록과 라운드 결과가 다릅니다.',
        );
      } on StateError {
        throw const FormatException('BO3 세트 기록 순서가 잘못되었습니다.');
      }
    }
  }
  _require(
    db.select(
      """SELECT 1 FROM round_life l JOIN tournament_rounds r ON r.id=l.round_id
      JOIN tournaments t ON t.id=r.tournament_id WHERE (t.format='bo1' AND l.game_number<>1)
      OR (l.previous_life1 IS NULL)<>(l.previous_life2 IS NULL) LIMIT 1""",
    ).isEmpty,
    'Life 상태가 일치하지 않습니다.',
  );
}

void _size(int bytes) =>
    _require(bytes <= backupByteLimit, '백업 크기 한도(384 MB)를 초과했습니다.');

/// Stream-write both the JSON and optional full catalog from the same WAL snapshot
/// directly to [outputZipPath] without buffering the entire archive in memory.
void createBackupToFile(
  String path,
  bool full,
  String appVersion,
  String outputZipPath,
) {
  final dir = Directory.systemTemp.createTempSync('deck-backup-');
  try {
    final snapshot = File('${dir.path}/snapshot.sqlite');
    final live = sqlite3.open(path, mode: OpenMode.readOnly);
    try {
      live.execute('PRAGMA busy_timeout=5000');
      live.execute('VACUUM INTO ?', [snapshot.path]);
    } finally {
      live.close();
    }
    final stagedFiles = <String, File>{};
    final hashes = <String, String>{};
    final data = <String, List<Json>>{};
    var totalUncompressed = 0;
    final db = sqlite3.open(snapshot.path, mode: OpenMode.readOnly);
    String? updated;
    final schemaVersion = db.userVersion;
    final tables = schemaVersion < 3 ? _legacyUsers : _users;
    try {
      _check(db);
      updated =
          db
                  .select("SELECT value FROM metadata WHERE key='updated'")
                  .firstOrNull?['value']
              as String?;
      for (final entry in tables.entries) {
        final rows = <Json>[];
        for (final r in db.select(
          'SELECT ${entry.value} FROM ${entry.key} ${entry.key == 'metadata' ? 'WHERE $_preferences' : ''}',
        )) {
          final row = Json.of(r);
          if (row['photo'] is Uint8List) {
            final photoBytes = row['photo'] as Uint8List;
            final key = 'spoilers/${rows.length}.bin';
            totalUncompressed += photoBytes.length;
            _size(totalUncompressed);
            final photoFile = File('${dir.path}/$key')
              ..parent.createSync(recursive: true)
              ..writeAsBytesSync(photoBytes, flush: true);
            stagedFiles[key] = photoFile;
            hashes[key] = _hash(photoBytes);
            row['photo'] = key;
          }
          rows.add(row);
        }
        data[entry.key] = rows;
      }
    } finally {
      db.close();
    }
    final userDataBytes = utf8.encode(jsonEncode(data));
    totalUncompressed += userDataBytes.length;
    _size(totalUncompressed);
    final userDataFile = File('${dir.path}/user_data.json')
      ..writeAsBytesSync(userDataBytes, flush: true);
    stagedFiles['user_data.json'] = userDataFile;
    hashes['user_data.json'] = _hash(userDataBytes);

    if (full) {
      final snapSize = snapshot.lengthSync();
      _size(snapSize);
      totalUncompressed += snapSize;
      _size(totalUncompressed);
      stagedFiles['catalog.sqlite'] = snapshot;
      hashes['catalog.sqlite'] = _hashFileSync(snapshot);
    }

    final manifestFile = File('${dir.path}/manifest.json')
      ..writeAsBytesSync(
        utf8.encode(
          jsonEncode({
            'format_version': schemaVersion < 3 ? 1 : backupFormat,
            'app_version': appVersion,
            'created_at': DateTime.now().toUtc().toIso8601String(),
            'catalog_updated_at': updated,
            'includes_catalog': full,
            'schema_version': schemaVersion,
            'sha256': hashes,
            'counts': data.map((k, v) => MapEntry(k, v.length)),
          }),
        ),
        flush: true,
      );

    final encoder = ZipFileEncoder();
    encoder.create(outputZipPath);
    try {
      for (final entry in stagedFiles.entries) {
        encoder.addFileSync(entry.value, entry.key);
      }
      encoder.addFileSync(manifestFile, 'manifest.json');
    } finally {
      encoder.closeSync();
    }
    _size(File(outputZipPath).lengthSync());
  } catch (_) {
    final out = File(outputZipPath);
    if (out.existsSync()) out.deleteSync();
    rethrow;
  } finally {
    dir.deleteSync(recursive: true);
  }
}

/// Obtain both the JSON and optional full catalog from the same WAL snapshot.
Uint8List createBackup(String path, bool full, String appVersion) {
  final dir = Directory.systemTemp.createTempSync('deck-backup-bytes-');
  try {
    final zipPath = '${dir.path}/backup.zip';
    createBackupToFile(path, full, appVersion, zipPath);
    return File(zipPath).readAsBytesSync();
  } finally {
    dir.deleteSync(recursive: true);
  }
}

typedef BackupPreview = ({
  String stage,
  bool full,
  int decks,
  int tournaments,
  int spoilers,
  int entries,
});
void _copy(Database db, Map<String, String> tables, {String source = 'donor'}) {
  for (final t in tables.entries) {
    db.execute(
      'INSERT INTO main.${t.key}(${t.value}) SELECT ${t.value} FROM $source.${t.key}',
    );
  }
}

void _missingOfficial(Database db, String id) {
  db.execute(
    'INSERT OR IGNORE INTO cards(id,name,norm,spoiler,active,effect,payload) VALUES(?,?,?,0,0,?,?)',
    [
      id,
      id,
      normalizedName(id),
      '',
      jsonEncode({'uuid': id, 'name': id}),
    ],
  );
}

/// Stream-extract and validate a backup ZIP on disk without buffering the entire
/// archive or SQLite snapshot in memory.
BackupPreview prepareRestoreFromFile(
  String zipPath,
  bool full,
  String scratch,
) {
  final zipFile = File(zipPath);
  _size(zipFile.lengthSync());
  final extractedDir = Directory('$scratch/extracted');
  if (extractedDir.existsSync()) extractedDir.deleteSync(recursive: true);
  extractedDir.createSync(recursive: true);
  final stage = '$scratch/validated.sqlite';
  _require(!File(stage).existsSync(), '임시 DB 경로 충돌');

  var succeeded = false;
  try {
    final files = <String, File>{};
    var total = 0;
    final input = InputFileStream(zipPath);
    try {
      final archive = ZipDecoder().decodeStream(input, throwOnError: true);
      for (final f in archive) {
        _require(
          f.isFile &&
              !f.isSymbolicLink &&
              !files.containsKey(f.name) &&
              ([
                    'manifest.json',
                    'user_data.json',
                    'catalog.sqlite',
                  ].contains(f.name) ||
                  RegExp(r'^spoilers/[0-9]+\.bin$').hasMatch(f.name)),
          '알 수 없는 백업 파일',
        );
        total += f.size;
        _size(total);
        final dest = File('${extractedDir.path}/${f.name}')
          ..parent.createSync(recursive: true);
        final out = OutputFileStream(dest.path);
        try {
          f.writeContent(out);
        } finally {
          out.closeSync();
        }
        final written = dest.lengthSync();
        _require(written == f.size, '파일 길이 오류');
        files[f.name] = dest;
      }
    } finally {
      input.closeSync();
    }

    final manifestFile = files.remove('manifest.json');
    _require(manifestFile != null, '백업 메타데이터(manifest.json)가 누락되었습니다.');
    final m = jsonDecode(manifestFile!.readAsStringSync()) as Json;
    _require(
      (m['format_version'] == backupFormat ||
              (m['format_version'] == 1 &&
                  m['schema_version'] is int &&
                  m['schema_version'] < 3)) &&
          m['schema_version'] is int &&
          m['schema_version'] <= catalogSchemaVersion,
      '지원하지 않는 백업 또는 DB 버전',
    );
    _require(
      m['includes_catalog'] == full &&
          full == files.containsKey('catalog.sqlite'),
      '선택한 복원 방식과 백업 종류가 다릅니다.',
    );
    final hashes = m['sha256'] as Json;
    _require(
      hashes.length == files.length &&
          files.entries.every((e) => hashes[e.key] == _hashFileSync(e.value)),
      '백업 파일 해시 불일치',
    );
    final userDataFile = files.remove('user_data.json');
    _require(userDataFile != null, '사용자 데이터(user_data.json)가 누락되었습니다.');
    final rows = jsonDecode(userDataFile!.readAsStringSync()) as Json;
    final counts = m['counts'] as Json;
    final userTables = m['format_version'] == 1 ? _legacyUsers : _users;
    final db = sqlite3.open(stage);
    try {
      final catalog = Catalog(db);
      if (full) {
        final snapshot = files.remove('catalog.sqlite')!;
        final raw = sqlite3.open(snapshot.path, mode: OpenMode.readOnly);
        try {
          raw.execute('PRAGMA trusted_schema=OFF');
          _require(raw.userVersion == m['schema_version'], '일치하지 않는 DB 버전');
          final tables = raw
              .select(
                "SELECT name FROM pragma_table_list WHERE schema='main' AND type='table'",
              )
              .map((r) => r['name'])
              .toSet();
          _require(
            [..._official.keys, ...userTables.keys].every(tables.contains),
            '필수 DB 테이블 누락',
          );
          _check(raw);
        } finally {
          raw.close();
        }
        db.execute('PRAGMA trusted_schema=OFF');
        db.execute('ATTACH DATABASE ? AS donor', [snapshot.path]);
      }
      catalog.transaction(() {
        if (full) {
          _copy(db, _official);
          db.execute(
            'INSERT INTO main.metadata SELECT key,value FROM donor.metadata WHERE NOT ($_preferences)',
          );
        }
        for (final t in userTables.entries) {
          final records = rows[t.key] as List;
          _require(records.length == counts[t.key], '레코드 수 불일치 · ${t.key}');
          final columns = t.value.split(',');
          final insert = db.prepare(
            'INSERT INTO ${t.key}(${t.value}) VALUES(${List.filled(columns.length, '?').join(',')})',
          );
          try {
            for (final value in records) {
              final row = Json.of(value as Json);
              _require(
                row.length == columns.length && columns.every(row.containsKey),
                '레코드 필드 오류',
              );
              if (t.key == 'metadata') {
                _require(userSettings.contains(row['key']), '설정 키 오류');
              }
              if (row['photo'] != null) {
                final photoFile = files.remove(row['photo']);
                _require(photoFile != null, '스포일러 이미지 누락');
                row['photo'] = photoFile!.readAsBytesSync();
              }
              if (t.key == 'spoiler_cards' || t.key == 'spoiler_editions') {
                final payload = jsonDecode(row['payload'] as String);
                _require(
                  payload is Map && payload['uuid'] == row['id'],
                  '스포일러 UUID 오류',
                );
              }
              if (t.key == 'replacements' && !full) {
                _missingOfficial(db, row['official_id'] as String);
              }
              insert.execute([for (final key in columns) row[key]]);
            }
          } finally {
            insert.close();
          }
        }
        _require(files.isEmpty, '참조되지 않은 백업 파일');
        _checkRoundRecords(db);
        _check(db);
      });
      if (full) {
        final integrity = catalog.inspect(resolveSpoilers: false);
        _require(
          integrity.damaged == 0 && integrity.missing == 0,
          '공식 DB 무결성 검사 실패',
        );
      }
      succeeded = true;
      return (
        stage: stage,
        full: full,
        tournaments: counts['tournaments'] as int? ?? 0,
        decks: counts['decks'] as int,
        spoilers: counts['spoiler_cards'] as int,
        entries: counts['deck_entries'] as int,
      );
    } finally {
      db.close();
    }
  } finally {
    if (extractedDir.existsSync()) extractedDir.deleteSync(recursive: true);
    if (!succeeded) {
      final stageFile = File(stage);
      if (stageFile.existsSync()) stageFile.deleteSync();
    }
  }
}

BackupPreview prepareRestore(Uint8List bytes, bool full, String scratch) {
  _size(bytes.length);
  final tempZip = File('$scratch/input.zip');
  tempZip.writeAsBytesSync(bytes, flush: true);
  try {
    return prepareRestoreFromFile(tempZip.path, full, scratch);
  } finally {
    if (tempZip.existsSync()) tempZip.deleteSync();
  }
}

/// Import only validated table rows, keeping the live WAL and connections intact.
void applyRestore(Catalog live, BackupPreview plan) {
  final db = live.db;
  db.execute('ATTACH DATABASE ? AS donor', [plan.stage]);
  try {
    live.transaction(() {
      for (final table in _users.keys.toList().reversed) {
        db.execute(
          'DELETE FROM main.$table ${table == 'metadata' && !plan.full ? 'WHERE $_preferences' : ''}',
        );
      }
      if (plan.full) {
        live.invalidateSyncBaseline();
        for (final table in _official.keys.toList().reversed) {
          db.execute('DELETE FROM main.$table');
        }
        _copy(db, _official);
      } else {
        for (final row in db.select(
          'SELECT DISTINCT official_id FROM donor.replacements',
        )) {
          _missingOfficial(db, row['official_id'] as String);
        }
      }
      _copy(db, _users);
      _check(db);
    });
  } finally {
    db.execute('DETACH DATABASE donor');
  }
}

/// Apply a validated restore plan on a separate SQLite connection so callers
/// can run the write + integrity check inside a background isolate without
/// blocking the UI thread.
void applyRestoreToFile(String path, BackupPreview plan) {
  final db = sqlite3.open(path);
  try {
    db.execute('PRAGMA journal_mode=WAL');
    applyRestore(Catalog(db), plan);
  } finally {
    db.close();
  }
}
