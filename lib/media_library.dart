import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:duanju_app/xigua/storage_access.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as path;

import 'background_downloads.dart';
import 'core_bridge.dart';
import 'local_store.dart';
import 'media_pipeline.dart';
import 'models.dart';

part 'media_merge_queue.dart';
part 'media_merge.dart';
part 'media_exports.dart';

class LocalMediaItem {
  LocalMediaItem({
    required this.id,
    required this.drama,
    required this.file,
    required this.kind,
    required this.episodes,
    required this.duration,
    required this.bytes,
    required this.created,
    this.videoTranscodes = 0,
    this.audioTranscodes = 0,
    this.jobId = '',
    this.sourceVersion = '',
    this.decodeVerified = false,
    this.specialNumber = 0,
    this.revision = 0,
    this.audioCanonical = false,
  });
  final String id, file, kind, jobId, sourceVersion;
  final bool decodeVerified;
  final int specialNumber;
  final int revision;
  final bool audioCanonical;
  bool get special => kind == 'special';
  final Drama drama;
  final List<int> episodes;
  final double duration;
  final int bytes, videoTranscodes, audioTranscodes;
  final DateTime created;
  bool get merged => kind == 'merged';
  LocalMediaItem copyWith({String? file}) => LocalMediaItem(
    id: id,
    drama: drama,
    file: file ?? this.file,
    kind: kind,
    episodes: episodes,
    duration: duration,
    bytes: bytes,
    created: created,
    videoTranscodes: videoTranscodes,
    audioTranscodes: audioTranscodes,
    jobId: jobId,
    sourceVersion: sourceVersion,
    decodeVerified: decodeVerified,
    specialNumber: specialNumber,
    revision: revision,
    audioCanonical: audioCanonical,
  );
  Map<String, dynamic> toJson() => {
    'id': id,
    'drama': drama.toJson(),
    'file': file,
    'kind': kind,
    'episodes': episodes,
    'duration': duration,
    'bytes': bytes,
    'created': created.toIso8601String(),
    'videoTranscodes': videoTranscodes,
    'audioTranscodes': audioTranscodes,
    'jobId': jobId,
    'sourceVersion': sourceVersion,
    'decodeVerified': decodeVerified,
    'specialNumber': specialNumber,
    'revision': revision,
    'audioCanonical': audioCanonical,
  };
  factory LocalMediaItem.fromJson(Map<String, dynamic> value) {
    final file = value['file'] as String;
    if (path.isAbsolute(file) || file.split(RegExp(r'[/\\]')).contains('..')) {
      throw const FormatException('媒体路径无效');
    }
    return LocalMediaItem(
      id: value['id'] as String,
      drama: Drama.fromJson(Map<String, dynamic>.from(value['drama'] as Map)),
      file: file,
      kind: value['kind'] as String,
      episodes: (value['episodes'] as List).map(intValue).toList(),
      duration: (value['duration'] as num).toDouble(),
      bytes: intValue(value['bytes']),
      created: DateTime.parse(value['created'] as String),
      videoTranscodes: intValue(value['videoTranscodes']),
      audioTranscodes: intValue(value['audioTranscodes']),
      jobId: value['jobId'] as String? ?? '',
      sourceVersion: value['sourceVersion'] as String? ?? '',
      decodeVerified: value['decodeVerified'] == true,
      specialNumber: intValue(value['specialNumber']),
      revision: intValue(value['revision']),
      audioCanonical: value['audioCanonical'] == true,
    );
  }
}

String xmlText(String value) => value
    .replaceAll(RegExp(r'[\x00-\x08\x0B\x0C\x0E-\x1F]'), '')
    .replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;')
    .replaceAll('"', '&quot;')
    .replaceAll("'", '&apos;');

String embyShowNfo(Drama drama, {bool localPoster = false}) {
  final uri = Uri.tryParse(drama.cover);
  final cover = localPoster
      ? 'poster.jpg'
      : uri != null && {'https', 'http'}.contains(uri.scheme)
      ? drama.cover
      : '';
  return '<?xml version="1.0" encoding="utf-8"?>\n<tvshow>'
      '<title>${xmlText(drama.title)}</title><plot>${xmlText(drama.description)}</plot>'
      '<uniqueid type="quanjushijie" default="true">${xmlText(drama.id)}</uniqueid>'
      '${cover.isEmpty ? '' : '<thumb aspect="poster">${xmlText(cover)}</thumb>'}'
      '<season>1</season><episode>${drama.episodes}</episode></tvshow>\n';
}

String embyEpisodeNfo(DownloadJob job) =>
    '<?xml version="1.0" encoding="utf-8"?>\n'
    '<episodedetails><title>${xmlText(job.episode.title)}</title>'
    '<showtitle>${xmlText(job.drama.title)}</showtitle><season>1</season><episode>${job.episode.number}</episode>'
    '<plot>${xmlText(job.drama.description)}</plot>'
    '<uniqueid type="quanjushijie" default="true">${xmlText(job.id)}</uniqueid></episodedetails>\n';

String _safeName(String name) {
  var result = name
      .replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1F]'), '_')
      .trim()
      .replaceAll(RegExp(r'[. ]+$'), '');
  if (result.isEmpty) result = '短剧';
  return String.fromCharCodes(result.runes.take(60));
}

class MediaLibrary extends ChangeNotifier {
  MediaLibrary(
    this.repository,
    this.store, {
    MediaExecutor? executor,
    this.automaticWorker = false,
    this.isMergeQueueActive,
  }) : executor = executor ?? FFmpegExecutor() {
    _observedEpoch = store.profileEpoch;
    store.addListener(_accessChanged);
  }
  static const mergeActiveMarkerName = '.merge-queue-active';
  static const _mergeActiveMarkerTtl = Duration(minutes: 5);
  final AppRepository repository;
  final LocalStore store;
  final MediaExecutor executor;
  final bool automaticWorker;
  final bool Function()? isMergeQueueActive;
  static MediaLibrary? current;
  MergeQueue? _merges;
  MergeQueue get merges => _merges ??= MergeQueue(this);
  bool _hasActiveMergeQueue() => _merges?.hasPendingWork ?? false;
  Future<bool> hasActiveMergeMarker() async {
    try {
      final directory = root ?? await repository.downloadDirectory();
      if (directory.isEmpty) return false;
      final marker = File(path.join(directory, mergeActiveMarkerName));
      final stat = await marker.stat();
      if (stat.type != FileSystemEntityType.file) return false;
      return DateTime.now().difference(stat.modified) <= _mergeActiveMarkerTtl;
    } catch (_) {
      return false;
    }
  }

  Future<bool> _shouldDeferAutomatic() async {
    if (_hasActiveMergeQueue() || (isMergeQueueActive?.call() ?? false)) {
      return true;
    }
    if (automaticWorker && await hasActiveMergeMarker()) {
      return true;
    }
    return false;
  }
  int? _taskEpoch;
  late int _observedEpoch;
  Set<String> _taskSources = const {};
  final _showFolders = <String, String>{};
  final _specialNumbers = <String, int>{};

  void _accessChanged() {
    if (_observedEpoch != store.profileEpoch || !store.canDownload) {
      _observedEpoch = store.profileEpoch;
      unawaited(_merges?.pauseUnavailable() ?? Future<void>.value());
      if (busy) unawaited(cancel());
    }
  }

  bool _disposed = false;
  int _downloadsRevision = 0;
  int get downloadsRevision => _downloadsRevision;

  void notifyDownloadsChanged() {
    _downloadsRevision++;
    notifyListeners();
  }

  @override
  void notifyListeners() {
    if (!_disposed) super.notifyListeners();
  }

  Timer? _timer;
  MediaLibrary? _automatic;
  String? root;
  List<LocalMediaItem> _items = [];
  final _skipped = <String>{};
  bool busy = false, _checking = false, _remuxChecking = false, _cancelled = false, _suspended = false;
  final _remuxing = <String>{};
  final _scannedMedia = <String>{};
  bool get suspended => _suspended;
  set suspended(bool value) {
    _suspended = value;
    _automatic?.suspended = value;
    if (value) {
      unawaited(_merges?.pauseUnavailable(all: true) ?? Future<void>.value());
    }
  }

  String status = '', error = '';
  double progress = 0;
  DateTime _retryAfter = DateTime(2000);

  static void attach(AppRepository repository, LocalStore store) {
    current?.dispose();
    final library = MediaLibrary(repository, store);
    current = library;
    if (store.canDownload) {
      unawaited(library.reload().catchError((Object _) {}));
    }
    if (Platform.isAndroid && store.autoExport) {
      unawaited(
        BackgroundDownloads.ensureStarted().catchError((Object error) {
          library.error = error.toString();
        }),
      );
    }
    if (Platform.isAndroid && store.canDownload) {
      library._timer = Timer.periodic(
        const Duration(seconds: 8),
        (_) => unawaited(library.maybeRemuxStreams()),
      );
    }
    if (!Platform.isAndroid) {
      final automatic = MediaLibrary(
        repository is NativeRepository
            ? NativeRepository(background: true)
            : repository,
        store,
        automaticWorker: true,
        isMergeQueueActive: library._hasActiveMergeQueue,
      );
      library._automatic = automatic;
      library._timer = Timer.periodic(
        const Duration(seconds: 8),
        (_) {
          unawaited(automatic.maybeExport());
          unawaited(automatic.maybeRemuxStreams());
        },
      );
    }
  }

  List<LocalMediaItem> get items =>
      _items
          .where(
            (item) =>
                store.canDownload && store.allowsSource(item.drama.source),
          )
          .toList()
        ..sort((a, b) => b.created.compareTo(a.created));
  String fileFor(LocalMediaItem item) {
    if (root == null) throw AppFailure('媒体目录尚未就绪');
    final file = path.join(root!, item.file);
    if (!path.isWithin(root!, file)) throw AppFailure('媒体路径无效');
    return file;
  }

  Future<void>? _reloadInFlight;

  Future<
    ({
      List<LocalMediaItem> items,
      Set<String> skipped,
      Map<String, String> folders,
      Map<String, int> numbers,
    })
  >
  _readLibraryIndex(String directory) async {
    final file = File(path.join(directory, 'media-library.json'));
    var items = <LocalMediaItem>[];
    final skipped = <String>{},
        folders = <String, String>{},
        numbers = <String, int>{};
    if (await file.exists()) {
      if (await file.length() > 16 * 1024 * 1024) {
        throw AppFailure('本地媒体记录过大，原文件已保留');
      }
      final data = jsonDecode(await file.readAsString()) as Map;
      items = (data['items'] as List)
          .map(
            (value) => LocalMediaItem.fromJson(
              Map<String, dynamic>.from(value as Map),
            ),
          )
          .toList();
      if (items.map((item) => item.id).toSet().length != items.length) {
        throw AppFailure('本地媒体记录重复，原文件已保留');
      }
      skipped.addAll((data['skipped'] as List? ?? []).cast<String>());
      for (final entry in (data['showFolders'] as Map? ?? {}).entries) {
        final folder = entry.value as String;
        if (!_validShowFolder(folder)) throw AppFailure('导出目录记录无效，原文件已保留');
        folders[entry.key as String] = folder;
      }
      for (final entry in (data['specialNumbers'] as Map? ?? {}).entries) {
        final number = intValue(entry.value);
        if (number < 1 || number > 100000) throw AppFailure('特别篇编号无效，原文件已保留');
        numbers[entry.key as String] = number;
      }
      for (final item in items.where((item) => !item.merged)) {
        final folder = path.dirname(path.dirname(item.file));
        if (_validShowFolder(folder)) {
          folders.putIfAbsent(item.drama.id, () => folder);
        }
      }
      if (folders.values.toSet().length != folders.length) {
        throw AppFailure('不同剧集的导出目录冲突，原文件已保留');
      }
      for (final item in items.where(
        (item) =>
            item.special &&
            item.specialNumber > 0 &&
            item.id.startsWith('special-'),
      )) {
        numbers.putIfAbsent(
          '${item.drama.id}\u0000${item.id.substring(8)}',
          () => item.specialNumber,
        );
      }
      final uniqueNumbers = <String>{};
      for (final entry in numbers.entries) {
        final show = entry.key.split('\u0000').first;
        if (!uniqueNumbers.add('$show\u0000${entry.value}')) {
          throw AppFailure('特别篇编号重复，原文件已保留');
        }
      }
    }
    return (
      items: items,
      skipped: skipped,
      folders: folders,
      numbers: numbers,
    );
  }

  Future<void> _writeLibraryIndex(
    String directory, {
    required List<LocalMediaItem> items,
    required Set<String> skipped,
    required Map<String, String> showFolders,
    required Map<String, int> specialNumbers,
  }) async {
    final content = jsonEncode({
      'items': items.map((item) => item.toJson()).toList(),
      'skipped': skipped.toList(),
      'showFolders': showFolders,
      'specialNumbers': specialNumbers,
    });
    if (utf8.encode(content).length > 16 * 1024 * 1024) {
      throw AppFailure('本地媒体记录已满，请先整理成品记录');
    }
    await _writeText(File(path.join(directory, 'media-library.json')), content);
  }

  Future<void> _recoverMergedBackups(
    String directory,
    List<LocalMediaItem> items,
  ) async {
    for (final item in items.where((item) => item.merged)) {
      final output = File(path.join(directory, item.file));
      final backup = File('${output.path}.bak');
      if (!await output.exists() && await backup.exists()) {
        await backup.rename(output.path);
      } else if (await output.exists() &&
          await backup.exists() &&
          await output.length() == item.bytes) {
        try {
          await backup.delete();
        } catch (_) {}
      }
    }
  }

  Future<void> _migrateLegacyMergedItems(
    String directory, {
    required List<LocalMediaItem> items,
    required Set<String> skipped,
    required Map<String, String> folders,
    required Map<String, int> numbers,
  }) async {
    for (var i = 0; i < items.length; i++) {
      final item = items[i];
      if (!item.merged || !_isLegacyMergedFile(item.file)) continue;
      final sourcePath = path.join(directory, item.file);
      if (!path.isWithin(directory, sourcePath)) continue;
      final source = File(sourcePath);
      if (!await source.exists()) continue;
      final relative = await _allocateMergedRelativePath(
        directory,
        item.drama.title,
        items: items,
        excludeId: item.id,
        currentFile: item.file,
      );
      final target = File(path.join(directory, relative));
      try {
        await target.parent.create(recursive: true);
        await source.rename(target.path);
      } catch (_) {
        continue;
      }
      items[i] = item.copyWith(file: relative);
      try {
        await _writeLibraryIndex(
          directory,
          items: items,
          skipped: skipped,
          showFolders: folders,
          specialNumbers: numbers,
        );
      } catch (_) {
        items[i] = item;
        try {
          if (await target.exists() && !await source.exists()) {
            await target.rename(source.path);
          }
        } catch (_) {}
        continue;
      }
      await _cleanupLegacyMergedDirectories(directory, item.file);
      unawaited(scanMediaFile(target.path));
    }
  }

  Future<void> reload({bool duringTask = false}) {
    if (busy && !duringTask) return Future<void>.value();
    if (!duringTask && _reloadInFlight != null) return _reloadInFlight!;
    final future = _reload(duringTask: duringTask);
    if (!duringTask) {
      _reloadInFlight = future;
      return future.whenComplete(() {
        if (identical(_reloadInFlight, future)) _reloadInFlight = null;
      });
    }
    return future;
  }

  Future<void> _reload({required bool duringTask}) async {
    if (busy && !duringTask) return;
    final directory = await repository.downloadDirectory();
    if (directory.isEmpty) throw AppFailure('无法读取下载位置');
    var index = await _readLibraryIndex(directory);
    if (busy && !duringTask) return;
    await _recoverMergedBackups(directory, index.items);
    final hasLegacy = index.items.any(
      (item) => item.merged && _isLegacyMergedFile(item.file),
    );
    if (hasLegacy && !automaticWorker) {
      if (duringTask) {
        await _migrateLegacyMergedItems(
          directory,
          items: index.items,
          skipped: index.skipped,
          folders: index.folders,
          numbers: index.numbers,
        );
      } else if (!busy) {
        var leased = false;
        try {
          await repository.workLease('media', 'start');
          leased = true;
          if (!busy) {
            index = await _readLibraryIndex(directory);
            await _recoverMergedBackups(directory, index.items);
            await _migrateLegacyMergedItems(
              directory,
              items: index.items,
              skipped: index.skipped,
              folders: index.folders,
              numbers: index.numbers,
            );
          }
        } catch (_) {
          // 租约占用或临时迁移失败时保留旧记录，待下次加载再迁移。
        } finally {
          if (leased) {
            try {
              await repository.workLease('media', 'end');
            } catch (_) {}
          }
        }
      }
    }
    if (busy && !duringTask) return;
    root = directory;
    _items = index.items;
    _skipped
      ..clear()
      ..addAll(index.skipped);
    _showFolders
      ..clear()
      ..addAll(index.folders);
    _specialNumbers
      ..clear()
      ..addAll(index.numbers);
    notifyListeners();
  }

  Future<void> _writeText(File target, String content) async {
    await target.parent.create(recursive: true);
    final temporary = File('${target.path}.writing');
    await temporary.writeAsString(content, flush: true);
    await temporary.rename(target.path);
  }

  Future<void> _save() => _writeLibraryIndex(
    root!,
    items: _items,
    skipped: _skipped,
    showFolders: _showFolders,
    specialNumbers: _specialNumbers,
  );

  void _check() {
    if (_disposed ||
        _cancelled ||
        suspended ||
        !store.canDownload ||
        _taskEpoch != null && _taskEpoch != store.profileEpoch ||
        _taskSources.any((source) => !store.allowsSource(source))) {
      throw AppFailure('本地媒体处理已停止，原分集和恢复记录保留');
    }
  }

  Future<T> _task<T>(
    String name,
    Future<T> Function(Directory temporary) action, {
    String? workspace,
    Set<String> sources = const {},
  }) async {
    if (busy) throw AppFailure('已有本地媒体任务正在处理');
    if (!store.canDownload ||
        sources.any((source) => !store.allowsSource(source))) {
      throw AppFailure('当前用户没有媒体处理权限');
    }
    _taskEpoch = store.profileEpoch;
    _taskSources = sources;
    busy = true;
    status = name;
    error = '';
    progress = 0;
    _cancelled = false;
    notifyListeners();
    Directory? temporary;
    bool lease = false;
    try {
      if (!automaticWorker) {
        if (workspace != null) {
          try {
            await BackgroundDownloads.ensureStarted();
          } catch (_) {}
        } else {
          await BackgroundDownloads.ensureStarted();
        }
      }
      await repository.workLease('media', 'start');
      lease = true;
      await reload(duringTask: true);
      for (final entry in Directory(root!).listSync(followLinks: false)) {
        if (entry is Directory &&
            path.basename(entry.path).startsWith('.media-work-')) {
          await entry.delete(recursive: true);
        }
      }
      if (workspace != null) {
        if (!RegExp(r'^[a-zA-Z0-9_-]{1,100}$').hasMatch(workspace)) {
          throw AppFailure('合并任务编号无效');
        }
        temporary = Directory(path.join(root!, '.merge-work', workspace));
        await temporary.create(recursive: true);
      } else {
        temporary = await Directory(root!).createTemp('.media-work-');
      }
      _check();
      final result = await action(temporary);
      progress = 1;
      status = '处理完成';
      return result;
    } catch (failure) {
      error = failure.toString();
      status = _cancelled ? '已取消' : '处理未完成';
      rethrow;
    } finally {
      if (workspace == null && temporary != null && await temporary.exists()) {
        try {
          await temporary.delete(recursive: true);
        } catch (_) {}
      }
      if (lease) {
        try {
          await repository.workLease('media', 'end');
        } catch (_) {}
      }
      busy = false;
      _taskEpoch = null;
      _taskSources = const {};
      notifyListeners();
      if (_merges != null && !_merges!.running && _merges!.hasPendingWork) {
        scheduleMicrotask(_merges!._start);
      }
    }
  }

  Future<void> cancel() async {
    _cancelled = true;
    await Future.wait([
      executor.cancel(),
      if (_automatic != null) _automatic!.cancel(),
    ]);
  }

  Future<MediaProbe> _prepare(
    DownloadJob job,
    String destination,
    double base,
    double weight,
  ) async {
    _check();
    final plan = await repository.localPlayback(job.drama, job.episode);
    _check();
    if (plan == null || !plan.local) {
      throw AppFailure('第 ${job.episode.number} 集尚未完整下载');
    }
    status = '读取第 ${job.episode.number} 集';
    notifyListeners();
    final input = <String>[];
    if (plan.decryptionKey.isNotEmpty) {
      input.addAll(['-decryption_key', plan.decryptionKey]);
    }
    if (path.extension(plan.url).toLowerCase() == '.m3u8') {
      input.addAll(['-allowed_extensions', 'ALL', '-extension_picky', '0']);
    }
    await executor.run([
      ...input,
      '-i',
      plan.url,
      '-map',
      '0:v:0',
      '-map',
      '0:a:0?',
      '-c',
      'copy',
      '-map_metadata',
      '-1',
      '-avoid_negative_ts',
      'make_zero',
      destination,
    ]);
    _check();
    final probe = await executor.probe(destination);
    _check();
    verifyMediaDuration(probe, 0);
    progress = base + weight;
    notifyListeners();
    return probe;
  }

  String _sourceVersion(DownloadJob job) =>
      '${job.created}-${job.bytes}-${job.actualQuality}'
      '${job.revision > 0 ? '-${job.revision}' : ''}';

  Future<void> _exportMetadata(DownloadJob job, File target) async {
    await _writeShowMetadata(job.drama, target.parent.parent);
    _check();
    await _writeText(
      File(path.setExtension(target.path, '.nfo')),
      embyEpisodeNfo(job),
    );
  }

  Future<void> exportJobs(
    List<DownloadJob> selected, {
    bool automatic = false,
  }) async {
    final jobs = selected.where((job) => job.hasLocalMedia).toList()
      ..sort((a, b) => a.episode.number.compareTo(b.episode.number));
    if (jobs.isEmpty) throw AppFailure('没有已下载的分集');
    await _task('准备导出 Emby', (temporary) async {
      for (var i = 0; i < jobs.length; i++) {
        _check();
        final job = jobs[i], id = 'export-${jobs[i].id}';
        if (automatic && _skipped.contains(job.id)) continue;
        final existing = _items.where((item) => item.id == id).firstOrNull;
        if (existing?.sourceVersion == _sourceVersion(job) &&
            await File(fileFor(existing!)).exists()) {
          if (!automatic) {
            await _exportMetadata(job, File(fileFor(existing)));
          }
          progress = (i + 1) / jobs.length;
          notifyListeners();
          continue;
        }
        final intermediate = path.join(temporary.path, 'export-$i.mkv');
        final probe = await _prepare(
          job,
          intermediate,
          i / jobs.length,
          .8 / jobs.length,
        );
        _check();
        status = '导出第 ${job.episode.number} 集';
        notifyListeners();
        final show = await _showDirectory(job.drama);
        final relative = path.join(
          show,
          'Season 01',
          'S01E${job.episode.number.toString().padLeft(3, '0')}.mkv',
        );
        final target = File(path.join(root!, relative));
        await target.parent.create(recursive: true);
        await File(intermediate).rename(target.path);
        await _exportMetadata(job, target);
        _items.removeWhere((item) => item.id == id);
        _items.add(
          LocalMediaItem(
            id: id,
            drama: job.drama,
            file: relative,
            kind: 'export',
            episodes: [job.episode.number],
            duration: probe.duration,
            bytes: await target.length(),
            created: DateTime.now(),
            jobId: job.id,
            sourceVersion: _sourceVersion(job),
          ),
        );
        _skipped.remove(job.id);
        await _save();
        progress = (i + 1) / jobs.length;
        notifyListeners();
      }
    }, sources: jobs.map((job) => job.drama.source).toSet());
  }

  Future<void> _remuxToMp4(PlaybackPlan plan, String staging, String output) async {
    final input = <String>[];
    if (plan.decryptionKey.isNotEmpty) {
      input.addAll(['-decryption_key', plan.decryptionKey]);
    }
    if (path.extension(plan.url).toLowerCase() == '.m3u8') {
      input.addAll(['-allowed_extensions', 'ALL', '-extension_picky', '0']);
    }
    await executor.run([
      ...input,
      '-i',
      plan.url,
      '-map',
      '0:v:0',
      '-map',
      '0:a:0?',
      '-c',
      'copy',
      '-map_metadata',
      '-1',
      '-avoid_negative_ts',
      'make_zero',
      staging,
    ]);
    _check();
    final probe = await executor.probe(staging);
    _check();
    verifyMediaDuration(probe, 0);
    final staged = File(staging);
    if (await File(output).exists()) await File(output).delete();
    await staged.rename(output);
  }

  Future<void> _remuxJob(DownloadJob job) async {
    await _task('封装下载视频', (_) async {
      final plan = await repository.localPlayback(job.drama, job.episode);
      _check();
      if (plan == null ||
          !plan.local ||
          path.extension(plan.url).toLowerCase() != '.m3u8') {
        return;
      }
      final directory = path.dirname(plan.url);
      final output = path.join(directory, 'media.mp4');
      final staging = path.join(directory, '.media.mp4.remux');
      try {
        status = '封装第 ${job.episode.number} 集';
        notifyListeners();
        await _remuxToMp4(plan, staging, output);
        await repository.finalizeStreamDownload(job.id);
        notifyDownloadsChanged();
        final published = await repository.localPlayback(
          job.drama,
          job.episode,
        );
        if (published != null &&
            published.local &&
            path.extension(published.url).toLowerCase() == '.mp4') {
          _scannedMedia.add(job.id);
          await scanMediaFile(published.url);
        }
      } finally {
        final staged = File(staging);
        if (await staged.exists()) await staged.delete();
      }
    }, sources: {job.drama.source});
  }

  Future<void> maybeRemuxStreams() async {
    if (_remuxChecking ||
        busy ||
        suspended ||
        DateTime.now().isBefore(_retryAfter)) {
      return;
    }
    _remuxChecking = true;
    try {
      if (await _shouldDeferAutomatic()) return;
      if (automaticWorker) await store.reload();
      if (!store.canDownload) return;
      final jobs =
          (await repository.downloads()).where((job) => job.hasLocalMedia).toList();
      final pending = <DownloadJob>[];
      for (final job in jobs) {
        if (_remuxing.contains(job.id)) continue;
        final plan = await repository.localPlayback(job.drama, job.episode);
        if (plan != null &&
            plan.local &&
            path.extension(plan.url).toLowerCase() == '.m3u8') {
          pending.add(job);
        } else if (plan != null &&
            plan.local &&
            path.extension(plan.url).toLowerCase() == '.mp4' &&
            _scannedMedia.add(job.id)) {
          unawaited(scanMediaFile(plan.url));
        }
      }
      if (pending.isEmpty) return;
      if (Platform.isAndroid) {
        await BackgroundDownloads.ensureStarted();
      }
      for (final job in pending) {
        if (await _shouldDeferAutomatic()) return;
        if (_remuxing.contains(job.id)) continue;
        _remuxing.add(job.id);
        try {
          await _remuxJob(job);
        } finally {
          _remuxing.remove(job.id);
        }
      }
    } catch (failure) {
      _retryAfter = DateTime.now().add(const Duration(minutes: 2));
      error = failure.toString();
    } finally {
      _remuxChecking = false;
    }
  }

  Future<void> maybeExport() async {
    if (_checking ||
        busy ||
        suspended ||
        DateTime.now().isBefore(_retryAfter)) {
      return;
    }
    _checking = true;
    try {
      if (await _shouldDeferAutomatic()) return;
      if (automaticWorker) await store.reload();
      if (!store.autoExport) return;
      final jobs = await repository.downloads();
      if (!jobs.any((job) => job.hasLocalMedia)) return;
      await reload();
      final pending = <DownloadJob>[];
      for (final job in jobs.where(
        (job) => job.hasLocalMedia && !_skipped.contains(job.id),
      )) {
        final item = _items
            .where((item) => item.id == 'export-${job.id}')
            .firstOrNull;
        if (item == null ||
            item.sourceVersion != _sourceVersion(job) ||
            !await File(fileFor(item)).exists()) {
          pending.add(job);
        }
      }
      if (await _shouldDeferAutomatic()) return;
      if (pending.isNotEmpty) await exportJobs(pending, automatic: true);
      if (store.autoExport) {
        for (final merged in _items.where(
          (item) => item.merged && item.decodeVerified,
        )) {
          if (await _shouldDeferAutomatic()) return;
          if (!mergedSpecialOutdated(merged)) continue;
          try {
            await exportMerged(merged);
          } catch (_) {
            _check();
          }
        }
      }
    } catch (failure) {
      _retryAfter = DateTime.now().add(const Duration(minutes: 2));
      error = failure.toString();
    } finally {
      _checking = false;
    }
  }

  Future<void> remove(LocalMediaItem selected) async {
    await _task('删除本地媒体', (_) async {
      final item = _items.where((item) => item.id == selected.id).firstOrNull;
      if (item == null) return;
      final file = File(fileFor(item));
      if (item.merged) {
        if (await file.exists()) await file.delete();
        final backup = File('${file.path}.bak');
        if (await backup.exists()) await backup.delete();
        await _cleanupLegacyMergedDirectories(root!, item.file);
      } else {
        if (await file.exists()) await file.delete();
        final metadata = File(path.setExtension(file.path, '.nfo'));
        if (await metadata.exists()) await metadata.delete();
        if (item.jobId.isNotEmpty) _skipped.add(item.jobId);
      }
      _items.removeWhere((entry) => entry.id == item.id);
      await _save();
    }, sources: {selected.drama.source});
  }

  @override
  void dispose() {
    _disposed = true;
    _cancelled = true;
    _timer?.cancel();
    _merges?.dispose();
    store.removeListener(_accessChanged);
    _automatic?.dispose();
    unawaited(executor.cancel());
    super.dispose();
  }
}
