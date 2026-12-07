part of 'media_library.dart';

List<int> _missingNumbers(
  Iterable<int> ascending, {
  int after = 0,
  int limit = 12,
}) {
  final missing = <int>[];
  var previous = after;
  for (final number in ascending) {
    for (
      var gap = previous + 1;
      gap < number && missing.length < limit;
      gap++
    ) {
      missing.add(gap);
    }
    if (number > previous) previous = number;
  }
  return missing;
}

String missingEpisodesLabel(List<int> missing) {
  if (missing.isEmpty) return '';
  return '缺少第 ${missing.join('、')}${missing.length == 12 ? '…' : ''} 集';
}

List<int> missingMergeEpisodes(List<DownloadJob> selected) {
  final numbers = selected.map((job) => job.episode.number).toList()..sort();
  return _missingNumbers(numbers);
}

List<int> missingAppendEpisodes(
  LocalMediaItem base,
  List<DownloadJob> selected,
) {
  if (base.episodes.isEmpty || selected.isEmpty) return const [];
  final numbers = selected.map((job) => job.episode.number).toList()..sort();
  return _missingNumbers(numbers, after: base.episodes.last);
}

String mergeEpisodesSummary(List<int> episodes) {
  if (episodes.isEmpty) return '没有集数';
  final first = episodes.first;
  final last = episodes.last;
  final continuous =
      episodes.length == 1 ||
      (episodes.length == last - first + 1 &&
          episodes.indexed.every(
            (row) => row.$1 == 0 || row.$2 == episodes[row.$1 - 1] + 1,
          ));
  if (episodes.length == 1) return '第 $first 集';
  if (continuous) return '第 $first–$last 集';
  return '第 $first–$last 集（共 ${episodes.length} 集，含缺集）';
}

List<DownloadJob> continuousMergeJobs(
  List<DownloadJob> selected, {
  bool allowGaps = false,
}) {
  final jobs = List<DownloadJob>.of(selected)
    ..sort((a, b) => a.episode.number.compareTo(b.episode.number));
  if (jobs.length < 2 ||
      jobs.length > 10000 ||
      jobs.any((job) => !job.hasLocalMedia) ||
      jobs.map((job) => job.drama.id).toSet().length != 1 ||
      jobs.map((job) => job.episode.number).toSet().length != jobs.length) {
    throw AppFailure('请选择同一部剧 2 至 10000 集已下载的视频，集数不能重复');
  }
  final missing = missingMergeEpisodes(jobs);
  if (!allowGaps && missing.isNotEmpty) {
    throw AppFailure('分集不连续，${missingEpisodesLabel(missing)}，请补齐后合并');
  }
  return jobs;
}

List<DownloadJob> continuousAppendJobs(
  LocalMediaItem base,
  List<DownloadJob> selected, {
  bool allowGaps = false,
}) {
  final jobs = List<DownloadJob>.of(selected)
    ..sort((a, b) => a.episode.number.compareTo(b.episode.number));
  final startsAfter =
      jobs.isNotEmpty &&
      base.episodes.isNotEmpty &&
      jobs.first.episode.number > base.episodes.last;
  if (base.episodes.isEmpty ||
      jobs.isEmpty ||
      jobs.length > 10000 ||
      jobs.any((job) => !job.hasLocalMedia) ||
      jobs.map((job) => job.drama.id).toSet().length != 1 ||
      jobs.first.drama.id != base.drama.id ||
      jobs.map((job) => job.episode.number).toSet().length != jobs.length ||
      !startsAfter ||
      (!allowGaps && jobs.first.episode.number != base.episodes.last + 1)) {
    throw AppFailure(allowGaps ? '请选择成品之后的已下载分集，集数不能重复' : '请选择紧接成品末尾的连续新增分集');
  }
  final missing = missingAppendEpisodes(base, jobs);
  if (!allowGaps && missing.isNotEmpty) {
    throw AppFailure('新增分集不连续，${missingEpisodesLabel(missing)}');
  }
  return jobs;
}

String _mergeDigest(Object value) =>
    sha256.convert(utf8.encode(jsonEncode(value))).toString();

List<DownloadJob> jobsAfterBase(
  LocalMediaItem base,
  Iterable<DownloadJob> jobs,
) {
  if (base.episodes.isEmpty) return const [];
  final result = [
    for (final job in jobs)
      if (job.hasLocalMedia &&
          job.drama.id == base.drama.id &&
          job.drama.source == base.drama.source &&
          job.episode.number > base.episodes.last)
        job,
  ]..sort((a, b) => a.episode.number.compareTo(b.episode.number));
  return result;
}

List<DownloadJob> contiguousJobsAfter(
  LocalMediaItem base,
  Iterable<DownloadJob> jobs,
) {
  if (base.episodes.isEmpty) return const [];
  final byNumber = {
    for (final job in jobsAfterBase(base, jobs)) job.episode.number: job,
  };
  final result = <DownloadJob>[];
  for (
    var number = base.episodes.last + 1;
    byNumber.containsKey(number);
    number++
  ) {
    result.add(byNumber[number]!);
  }
  return result;
}

const mergedLibraryDirectory = '已合并';

String mergedSpecialSourceVersion(LocalMediaItem merged) =>
    '${merged.id}-${merged.bytes}-${merged.sourceVersion}';

String mergedOutputFileName(String title) {
  var name = _safeName(title);
  name = name.trim().replaceAll(RegExp(r'[. ]+$'), '');
  if (name.isEmpty) name = '短剧';
  return '$name.mkv';
}

bool _isLegacyMergedFile(String relativePath) {
  final parts = relativePath.split(RegExp(r'[/\\]'));
  return parts.length >= 2 && parts.first == 'library';
}

bool _isInMergedDirectory(String relativePath) {
  final parts = relativePath.split(RegExp(r'[/\\]'));
  return parts.length == 2 &&
      parts.first == mergedLibraryDirectory &&
      parts.last.isNotEmpty;
}

Future<String> _allocateMergedRelativePath(
  String directory,
  String title, {
  required Iterable<LocalMediaItem> items,
  String? excludeId,
  String? currentFile,
}) async {
  final baseFile = mergedOutputFileName(title);
  final stem = baseFile.substring(0, baseFile.length - 4);
  final used = <String>{
    for (final entry in items)
      if (entry.id != excludeId) entry.file.replaceAll('\\', '/').toLowerCase(),
  };
  final currentNormalized = currentFile?.replaceAll('\\', '/').toLowerCase();
  for (var suffix = 1; ; suffix++) {
    final fileName = suffix == 1 ? '$stem.mkv' : '$stem ($suffix).mkv';
    final relative = path.join(mergedLibraryDirectory, fileName);
    final normalized = relative.replaceAll('\\', '/').toLowerCase();
    if (used.contains(normalized)) continue;
    if (currentNormalized != null && normalized == currentNormalized) {
      return relative;
    }
    final candidate = File(path.join(directory, relative));
    final backup = File('${candidate.path}.bak');
    if (!await candidate.exists() && !await backup.exists()) {
      return relative;
    }
  }
}

Future<void> _cleanupLegacyMergedDirectories(
  String rootDirectory,
  String legacyRelativeFile,
) async {
  if (!_isLegacyMergedFile(legacyRelativeFile)) return;
  final legacyRoot = Directory(path.join(rootDirectory, 'library'));
  var current = File(path.join(rootDirectory, legacyRelativeFile)).parent;
  while (path.isWithin(rootDirectory, current.path)) {
    try {
      if (!await current.exists()) break;
      final entries = await current.list(followLinks: false).toList();
      if (entries.isNotEmpty) break;
      await current.delete();
    } catch (_) {
      break;
    }
    if (path.equals(current.path, legacyRoot.path)) break;
    current = current.parent;
  }
}

extension MediaMergeOperations on MediaLibrary {
  Future<LocalMediaItem> merge(
    List<DownloadJob> selected, {
    bool allowGaps = false,
  }) async {
    final jobs = continuousMergeJobs(selected, allowGaps: allowGaps);
    return _task(
      '准备合并',
      (temporary) => _mergeFiles(
        jobs,
        temporary,
        'merged-${DateTime.now().microsecondsSinceEpoch}',
      ),
      sources: {jobs.first.drama.source},
    );
  }

  Future<LocalMediaItem> _mergeQueued(MergeQueueJob task) => _task(
    '恢复合并进度',
    (temporary) async {
      final existing = _items
          .where(
            (item) =>
                item.id == task.outputId && item.merged && item.decodeVerified,
          )
          .firstOrNull;
      if (existing != null &&
          existing.drama.id == task.drama.id &&
          listEquals(existing.episodes, task.episodes) &&
          await File(fileFor(existing)).exists() &&
          await File(fileFor(existing)).length() == existing.bytes) {
        return existing;
      }
      final current = {
        for (final job in await repository.downloads()) job.id: job,
      };
      _check();
      final jobs = <DownloadJob>[];
      for (final id in task.jobIds) {
        final job = current[id];
        if (job == null ||
            !job.hasLocalMedia ||
            _sourceVersion(job) != task.versions[id]) {
          throw AppFailure('原分集已删除、重新下载或未完成，请重新建立合并任务；已保存的处理进度保留');
        }
        jobs.add(job);
      }
      if (task.append) {
        final base = _items
            .where(
              (item) =>
                  item.id == task.baseItemId &&
                  item.merged &&
                  item.decodeVerified,
            )
            .firstOrNull;
        if (base == null) {
          throw AppFailure('续合底座成品不存在，请重新建立任务');
        }
        if ('${base.bytes}-${base.sourceVersion}' != task.baseVersion) {
          throw AppFailure('合并成品已更新，请取消此任务后重新加入续合');
        }
        return _appendMergeFiles(
          base,
          continuousAppendJobs(base, jobs, allowGaps: task.allowGaps),
          task,
          temporary,
        );
      }
      return _mergeFiles(
        continuousMergeJobs(jobs, allowGaps: task.allowGaps),
        temporary,
        task.outputId,
      );
    },
    workspace: task.id,
    sources: {task.drama.source},
  );

  Future<void> _decodeOutput(
    String file,
    double duration, {
    double base = .9,
    double weight = .09,
  }) async {
    _check();
    status = '完整解码校验成品';
    notifyListeners();
    await executor.run(
      [
        '-xerror',
        '-err_detect',
        'explode',
        '-i',
        file,
        '-map',
        '0:v:0',
        '-map',
        '0:a:0?',
        '-sn',
        '-dn',
        '-f',
        'null',
        '-',
      ],
      duration: duration,
      progress: (value) {
        progress = base + weight * value;
        notifyListeners();
      },
    );
    _check();
  }

  Future<void> _decodeOutputFrom(
    String file,
    double start,
    double span, {
    double base = .9,
    double weight = .09,
  }) async {
    if (span <= 0) return;
    _check();
    status = '校验续合成品';
    notifyListeners();
    await executor.run(
      [
        '-xerror',
        '-err_detect',
        'explode',
        if (start > 0) ...['-ss', start.toStringAsFixed(3)],
        '-i',
        file,
        '-map',
        '0:v:0',
        '-map',
        '0:a:0?',
        '-sn',
        '-dn',
        '-f',
        'null',
        '-',
      ],
      duration: span,
      progress: (value) {
        progress = base + weight * value;
        notifyListeners();
      },
    );
    _check();
  }

  Future<LocalMediaItem> _mergeFiles(
    List<DownloadJob> jobs,
    Directory temporary,
    String id,
  ) async {
    final sources = <Object>[];
    for (final job in jobs) {
      _check();
      final plan = await repository.localPlayback(job.drama, job.episode);
      _check();
      if (plan == null || !plan.local) {
        throw AppFailure('第 ${job.episode.number} 集没有完整的本地文件');
      }
      final stat = await File(plan.url).stat();
      sources.add([
        job.id,
        _sourceVersion(job),
        job.episode.number,
        path.basename(plan.url),
        stat.size,
        stat.modified.microsecondsSinceEpoch,
        _mergeDigest(plan.decryptionKey),
      ]);
    }
    final fingerprint = _mergeDigest(['merge-v3', sources]);
    final checkpointFile = File(path.join(temporary.path, 'checkpoint.json'));
    var checkpoint = <String, dynamic>{
      'fingerprint': fingerprint,
      'prepared': <String, dynamic>{},
      'normalized': <String, dynamic>{},
    };
    if (await checkpointFile.exists()) {
      if (await checkpointFile.length() > 8 * 1024 * 1024) {
        throw AppFailure('合并恢复记录过大，已保留原文件');
      }
      checkpoint = Map<String, dynamic>.from(
        jsonDecode(await checkpointFile.readAsString()) as Map,
      );
      if (checkpoint['fingerprint'] != fingerprint) {
        throw AppFailure('原分集或合并参数已改变，请取消此任务后重新加入；原视频保留');
      }
    }
    final originals = Map<String, dynamic>.from(
      checkpoint['prepared'] as Map? ?? {},
    );
    final parts = Map<String, dynamic>.from(
      checkpoint['normalized'] as Map? ?? {},
    );
    checkpoint['prepared'] = originals;
    checkpoint['normalized'] = parts;

    Future<void> saveCheckpoint() async {
      _check();
      await _writeText(checkpointFile, jsonEncode(checkpoint));
    }

    Future<MediaProbe?> restored(
      Map<String, dynamic> records,
      String key,
      String file,
    ) async {
      final raw = records[key];
      if (raw is! Map) return null;
      final stat = await File(file).stat();
      if (stat.type != FileSystemEntityType.file ||
          stat.size != raw['bytes'] ||
          stat.modified.microsecondsSinceEpoch != raw['modified']) {
        return null;
      }
      try {
        final saved = MediaProbe(
          Map<String, dynamic>.from(raw['probe'] as Map),
        );
        final probe = await executor.probe(file);
        _check();
        verifyMediaDuration(probe, saved.duration);
        if (probe.videoSignature != saved.videoSignature ||
            probe.audioSignature != saved.audioSignature) {
          return null;
        }
        return probe;
      } catch (_) {
        _check();
        return null;
      }
    }

    Future<void> record(
      Map<String, dynamic> records,
      String key,
      String file,
      MediaProbe probe,
    ) async {
      final stat = await File(file).stat();
      records[key] = {
        'bytes': stat.size,
        'modified': stat.modified.microsecondsSinceEpoch,
        'probe': probe.raw,
      };
      await saveCheckpoint();
    }

    final prepared = <String>[], probes = <MediaProbe>[];
    for (var i = 0; i < jobs.length; i++) {
      _check();
      final target = path.join(temporary.path, 'original-$i.mkv');
      var probe = await restored(originals, jobs[i].id, target);
      if (probe == null) {
        probe = await _prepare(
          jobs[i],
          target,
          .2 * i / jobs.length,
          .2 / jobs.length,
        );
        await record(originals, jobs[i].id, target, probe);
      }
      probes.add(probe);
      prepared.add(target);
    }
    final plan = MergePlan.create(probes);
    final planKey = _mergeDigest([
      plan.video.videoSignature,
      plan.audio?.audioSignature,
      plan.videoChanges,
      plan.audioChanges,
      plan.canonicalAac,
      plan.transportStream,
    ]);
    if (checkpoint['plan'] != planKey) {
      parts.clear();
      checkpoint['plan'] = planKey;
      await saveCheckpoint();
    }
    final normalized = <String>[];
    for (var i = 0; i < jobs.length; i++) {
      _check();
      status = plan.videoChanges[i]
          ? '统一第 ${jobs[i].episode.number} 集视频格式'
          : plan.audioChanges[i]
          ? '统一第 ${jobs[i].episode.number} 集音轨'
          : '保留第 ${jobs[i].episode.number} 集码流';
      notifyListeners();
      final target = path.join(
        temporary.path,
        'part-$i.${plan.transportStream ? 'ts' : 'mkv'}',
      );
      var probe = await restored(parts, jobs[i].id, target);
      if (probe == null) {
        await executor.run(
          plan.normalizeArguments(prepared[i], target, probes[i], i),
          duration: probes[i].duration,
          progress: (value) {
            progress = .2 + .5 * (i + value) / jobs.length;
            notifyListeners();
          },
        );
        _check();
        probe = await executor.probe(target);
        _check();
        verifyMediaDuration(probe, probes[i].duration);
        await record(parts, jobs[i].id, target, probe);
      }
      normalized.add(target);
    }
    _check();
    status = '合并视频';
    notifyListeners();
    final list = File(path.join(temporary.path, 'concat.txt'));
    await list.writeAsString(
      'ffconcat version 1.0\n${normalized.map(concatFileLine).join('\n')}\n',
      flush: true,
    );
    final output = path.join(temporary.path, 'full.mkv');
    final duration = probes.fold<double>(
      0,
      (sum, probe) => sum + probe.duration,
    );
    await executor.run(
      [
        '-f',
        'concat',
        '-safe',
        '0',
        '-i',
        list.path,
        '-map',
        '0:v:0',
        '-map',
        '0:a:0?',
        '-c',
        'copy',
        '-avoid_negative_ts',
        'make_zero',
        output,
      ],
      duration: duration,
      progress: (value) {
        progress = .7 + value * .18;
        notifyListeners();
      },
    );
    _check();
    final checked = await executor.probe(output);
    verifyMediaDuration(checked, duration);
    await _decodeOutput(output, checked.duration);
    final relative = await _allocateMergedRelativePath(
      root!,
      jobs.first.drama.title,
      items: _items,
      excludeId: id,
    );
    final target = File(path.join(root!, relative));
    await target.parent.create(recursive: true);
    _check();
    await File(output).rename(target.path);
    final item = LocalMediaItem(
      id: id,
      drama: jobs.first.drama,
      file: relative,
      kind: 'merged',
      episodes: jobs.map((job) => job.episode.number).toList(),
      duration: checked.duration,
      bytes: await target.length(),
      created: DateTime.now(),
      videoTranscodes: plan.videoTranscodes,
      audioTranscodes: plan.audioTranscodes,
      decodeVerified: true,
      sourceVersion: fingerprint,
      audioCanonical: plan.canonicalAac,
    );
    final previous = List<LocalMediaItem>.of(_items);
    _items.removeWhere((item) => item.id == id);
    _items.add(item);
    try {
      _check();
      await _save();
    } catch (_) {
      _items = previous;
      try {
        if (await target.exists()) await target.delete();
      } catch (_) {}
      rethrow;
    }
    unawaited(scanMediaFile(target.path));
    return item;
  }

  Future<LocalMediaItem> _appendMergeFiles(
    LocalMediaItem base,
    List<DownloadJob> jobs,
    MergeQueueJob task,
    Directory temporary,
  ) async {
    final basePath = fileFor(base);
    final baseFile = File(basePath);
    if (!await baseFile.exists() || await baseFile.length() != base.bytes) {
      throw AppFailure('续合底座成品缺失或不完整');
    }
    final oldDuration = base.duration;
    final sources = <Object>[
      base.id,
      base.bytes,
      base.sourceVersion,
      base.episodes,
    ];
    for (final job in jobs) {
      _check();
      final plan = await repository.localPlayback(job.drama, job.episode);
      _check();
      if (plan == null || !plan.local) {
        throw AppFailure('第 ${job.episode.number} 集没有完整的本地文件');
      }
      final stat = await File(plan.url).stat();
      sources.add([
        job.id,
        _sourceVersion(job),
        job.episode.number,
        path.basename(plan.url),
        stat.size,
        stat.modified.microsecondsSinceEpoch,
        _mergeDigest(plan.decryptionKey),
      ]);
    }
    final fingerprint = _mergeDigest(['merge-append-v1', sources]);
    final checkpointFile = File(path.join(temporary.path, 'checkpoint.json'));
    var checkpoint = <String, dynamic>{
      'fingerprint': fingerprint,
      'prepared': <String, dynamic>{},
      'normalized': <String, dynamic>{},
    };
    if (await checkpointFile.exists()) {
      checkpoint = Map<String, dynamic>.from(
        jsonDecode(await checkpointFile.readAsString()) as Map,
      );
      if (checkpoint['fingerprint'] != fingerprint) {
        throw AppFailure('续合参数已改变，请取消此任务后重新加入；原成品保留');
      }
    }
    final originals = Map<String, dynamic>.from(
      checkpoint['prepared'] as Map? ?? {},
    );
    final parts = Map<String, dynamic>.from(
      checkpoint['normalized'] as Map? ?? {},
    );
    checkpoint['prepared'] = originals;
    checkpoint['normalized'] = parts;

    Future<void> saveCheckpoint() async {
      _check();
      await _writeText(checkpointFile, jsonEncode(checkpoint));
    }

    Future<MediaProbe?> restored(
      Map<String, dynamic> records,
      String key,
      String file,
    ) async {
      final raw = records[key];
      if (raw is! Map) return null;
      final stat = await File(file).stat();
      if (stat.type != FileSystemEntityType.file ||
          stat.size != raw['bytes'] ||
          stat.modified.microsecondsSinceEpoch != raw['modified']) {
        return null;
      }
      try {
        final saved = MediaProbe(
          Map<String, dynamic>.from(raw['probe'] as Map),
        );
        final probe = await executor.probe(file);
        _check();
        verifyMediaDuration(probe, saved.duration);
        if (probe.videoSignature != saved.videoSignature ||
            probe.audioSignature != saved.audioSignature) {
          return null;
        }
        return probe;
      } catch (_) {
        _check();
        return null;
      }
    }

    Future<void> record(
      Map<String, dynamic> records,
      String key,
      String file,
      MediaProbe probe,
    ) async {
      final stat = await File(file).stat();
      records[key] = {
        'bytes': stat.size,
        'modified': stat.modified.microsecondsSinceEpoch,
        'probe': probe.raw,
      };
      await saveCheckpoint();
    }

    final baseProbe = await executor.probe(basePath);
    _check();
    verifyMediaDuration(baseProbe, oldDuration);

    final prepared = <String>[];
    final newProbes = <MediaProbe>[];
    for (var i = 0; i < jobs.length; i++) {
      _check();
      final target = path.join(temporary.path, 'original-new-$i.mkv');
      var probe = await restored(originals, jobs[i].id, target);
      if (probe == null) {
        probe = await _prepare(
          jobs[i],
          target,
          .15 * i / jobs.length,
          .15 / jobs.length,
        );
        await record(originals, jobs[i].id, target, probe);
      }
      newProbes.add(probe);
      prepared.add(target);
    }
    final plan = MergePlan.createForAppend(
      baseProbe,
      newProbes,
      baseAudioCanonical: base.audioCanonical,
    );
    final planKey = _mergeDigest([
      plan.video.videoSignature,
      plan.audio?.audioSignature,
      plan.videoChanges,
      plan.audioChanges,
      plan.canonicalAac,
      plan.transportStream,
    ]);
    if (checkpoint['plan'] != planKey) {
      parts.clear();
      checkpoint['plan'] = planKey;
      await saveCheckpoint();
    }

    final basePart = path.join(
      temporary.path,
      'base.${plan.transportStream ? 'ts' : 'mkv'}',
    );
    var basePartProbe = await restored(parts, base.id, basePart);
    if (basePartProbe == null) {
      status = plan.audioChanges.first && !plan.videoChanges.first
          ? '统一成品音轨'
          : '准备续合底座';
      notifyListeners();
      if (plan.audioChanges.first || plan.videoChanges.first) {
        await executor.run(
          plan.normalizeArguments(basePath, basePart, baseProbe, 0),
          duration: baseProbe.duration,
          progress: (value) {
            progress = .15 + .1 * value;
            notifyListeners();
          },
        );
      } else if (plan.transportStream) {
        await executor.run([
          '-i',
          basePath,
          '-map',
          '0:v:0',
          '-map',
          '0:a:0?',
          '-c',
          'copy',
          '-bsf:v',
          baseProbe.videoCodec == 'h264'
              ? 'h264_mp4toannexb'
              : 'hevc_mp4toannexb',
          '-mpegts_flags',
          '+resend_headers',
          '-f',
          'mpegts',
          basePart,
        ], duration: baseProbe.duration);
      } else {
        await File(basePath).copy(basePart);
      }
      _check();
      basePartProbe = await executor.probe(basePart);
      verifyMediaDuration(basePartProbe, oldDuration);
      await record(parts, base.id, basePart, basePartProbe);
    }

    final normalized = <String>[basePart];
    for (var i = 0; i < jobs.length; i++) {
      _check();
      final planIndex = i + 1;
      status = plan.videoChanges[planIndex]
          ? '统一第 ${jobs[i].episode.number} 集视频格式'
          : plan.audioChanges[planIndex]
          ? '统一第 ${jobs[i].episode.number} 集音轨'
          : '保留第 ${jobs[i].episode.number} 集码流';
      notifyListeners();
      final target = path.join(
        temporary.path,
        'part-new-$i.${plan.transportStream ? 'ts' : 'mkv'}',
      );
      var probe = await restored(parts, jobs[i].id, target);
      if (probe == null) {
        await executor.run(
          plan.normalizeArguments(prepared[i], target, newProbes[i], planIndex),
          duration: newProbes[i].duration,
          progress: (value) {
            progress = .25 + .45 * (i + value) / jobs.length;
            notifyListeners();
          },
        );
        _check();
        probe = await executor.probe(target);
        _check();
        verifyMediaDuration(probe, newProbes[i].duration);
        await record(parts, jobs[i].id, target, probe);
      }
      normalized.add(target);
    }
    _check();
    status = '拼接续合成品';
    notifyListeners();
    final list = File(path.join(temporary.path, 'concat.txt'));
    await list.writeAsString(
      'ffconcat version 1.0\n${normalized.map(concatFileLine).join('\n')}\n',
      flush: true,
    );
    final output = path.join(temporary.path, 'full.new.mkv');
    final addedDuration = newProbes.fold<double>(
      0,
      (sum, probe) => sum + probe.duration,
    );
    final duration = oldDuration + addedDuration;
    await executor.run(
      [
        '-f',
        'concat',
        '-safe',
        '0',
        '-i',
        list.path,
        '-map',
        '0:v:0',
        '-map',
        '0:a:0?',
        '-c',
        'copy',
        '-avoid_negative_ts',
        'make_zero',
        output,
      ],
      duration: duration,
      progress: (value) {
        progress = .7 + value * .18;
        notifyListeners();
      },
    );
    _check();
    final checked = await executor.probe(output);
    verifyMediaDuration(checked, duration);
    await _decodeOutput(
      output,
      min(3, checked.duration),
      base: .88,
      weight: .02,
    );
    await _decodeOutputFrom(
      output,
      max(0, oldDuration - 10),
      checked.duration - max(0, oldDuration - 10),
      base: .9,
      weight: .08,
    );

    final relative = _isInMergedDirectory(base.file)
        ? base.file
        : await _allocateMergedRelativePath(
            root!,
            base.drama.title,
            items: _items,
            excludeId: base.id,
            currentFile: base.file,
          );
    final target = File(path.join(root!, relative));
    final samePath = path.equals(baseFile.path, target.path);
    final backup = File('${target.path}.bak');
    final previous = List<LocalMediaItem>.of(_items);
    final previousItem = _items.where((item) => item.id == base.id).firstOrNull;
    if (previousItem == null) {
      throw AppFailure('续合成品记录丢失');
    }
    try {
      if (samePath) {
        if (await target.exists()) {
          if (await backup.exists()) await backup.delete();
          await target.rename(backup.path);
        }
        await target.parent.create(recursive: true);
        await File(output).rename(target.path);
      } else {
        await target.parent.create(recursive: true);
        if (await target.exists()) await target.delete();
        await File(output).rename(target.path);
      }
      final item = LocalMediaItem(
        id: base.id,
        drama: base.drama,
        file: relative,
        kind: 'merged',
        episodes: task.episodes,
        duration: checked.duration,
        bytes: await target.length(),
        created: base.created,
        videoTranscodes:
            base.videoTranscodes +
            plan.videoTranscodes -
            (plan.videoChanges.first ? 1 : 0),
        audioTranscodes: base.audioTranscodes + plan.audioTranscodes,
        decodeVerified: true,
        sourceVersion: fingerprint,
        revision: base.revision + 1,
        audioCanonical: plan.canonicalAac || base.audioCanonical,
      );
      _items.removeWhere((entry) => entry.id == base.id);
      _items.add(item);
      _check();
      await _save();
      if (samePath) {
        if (await backup.exists()) await backup.delete();
      } else {
        if (await baseFile.exists()) await baseFile.delete();
        await _cleanupLegacyMergedDirectories(root!, base.file);
      }
      unawaited(scanMediaFile(target.path));
      final watch = store.mediaWatched(base.id);
      if (watch != null && watch.finished) {
        await store.saveMediaWatch(
          base.id,
          WatchEntry(
            drama: base.drama,
            episode: base.episodes.last,
            position: max(0, oldDuration - 2),
            duration: oldDuration,
            updatedAt: DateTime.now(),
          ),
        );
      }
      return item;
    } catch (failure) {
      if (samePath) {
        if (await backup.exists()) {
          if (await target.exists()) await target.delete();
          await backup.rename(target.path);
        }
      } else if (await target.exists()) {
        await target.delete();
      }
      _items = previous;
      throw failure;
    }
  }
}
