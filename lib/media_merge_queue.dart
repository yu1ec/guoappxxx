part of 'media_library.dart';

class MergeQueueJob {
  const MergeQueueJob({
    required this.id,
    required this.owner,
    required this.drama,
    required this.jobIds,
    required this.episodes,
    required this.versions,
    required this.created,
    this.state = 'queued',
    this.error = '',
    this.cleanup = false,
    this.allowGaps = false,
    this.baseItemId = '',
    this.baseVersion = '',
    this.baseEpisodes = const [],
  });
  final String id, owner, state, error;
  final Drama drama;
  final List<String> jobIds;
  final List<int> episodes;
  final Map<String, String> versions;
  final DateTime created;
  final bool cleanup, allowGaps;
  final String baseItemId, baseVersion;
  final List<int> baseEpisodes;
  bool get append => baseItemId.isNotEmpty;
  String get outputId => append ? baseItemId : 'merged-$id';
  bool get active =>
      state == 'queued' || state == 'running' || state == 'cleanup';
  String get label => switch (state) {
    'queued' => '等待合并',
    'running' => '正在合并',
    'cleanup' => '正在清理原分集',
    'paused' => '已暂停，可继续',
    'failed' => '处理失败，可重试',
    'completed' => '已完成',
    'cancelled' => '已取消',
    _ => '等待更新',
  };
  MergeQueueJob copyWith({String? state, String? error, bool? allowGaps}) =>
      MergeQueueJob(
        id: id,
        owner: owner,
        drama: drama,
        jobIds: jobIds,
        episodes: episodes,
        versions: versions,
        created: created,
        state: state ?? this.state,
        error: error ?? this.error,
        cleanup: cleanup,
        allowGaps: allowGaps ?? this.allowGaps,
        baseItemId: baseItemId,
        baseVersion: baseVersion,
        baseEpisodes: baseEpisodes,
      );
  Map<String, dynamic> toJson() => {
    'id': id,
    'owner': owner,
    'drama': drama.toJson(),
    'jobIds': jobIds,
    'episodes': episodes,
    'versions': versions,
    'created': created.toIso8601String(),
    'state': state,
    'error': error,
    'cleanup': cleanup,
    if (allowGaps) 'allowGaps': true,
    if (append) 'baseItemId': baseItemId,
    if (append) 'baseVersion': baseVersion,
    if (append) 'baseEpisodes': baseEpisodes,
  };
  factory MergeQueueJob.fromJson(Map<String, dynamic> data) {
    final id = data['id'] as String,
        owner = data['owner'] as String,
        state = data['state'] as String;
    final ids = (data['jobIds'] as List).cast<String>();
    final episodes = (data['episodes'] as List).cast<int>();
    final versions = Map<String, String>.from(data['versions'] as Map);
    final baseItemId = data['baseItemId'] as String? ?? '';
    final baseVersion = data['baseVersion'] as String? ?? '';
    final baseEpisodes = (data['baseEpisodes'] as List? ?? [])
        .map(intValue)
        .toList();
    final allowGaps = data['allowGaps'] == true;
    final minJobs = baseItemId.isEmpty ? 2 : 1;
    final newEpisodes =
        baseItemId.isEmpty || episodes.length <= baseEpisodes.length
        ? <int>[]
        : episodes.sublist(baseEpisodes.length);
    if (!RegExp(r'^[a-zA-Z0-9_-]{1,100}$').hasMatch(id) ||
        !RegExp(r'^[a-zA-Z0-9_-]{1,64}$').hasMatch(owner) ||
        !{
          'queued',
          'running',
          'cleanup',
          'paused',
          'failed',
          'completed',
          'cancelled',
        }.contains(state) ||
        ids.length < minJobs ||
        ids.length > 10000 ||
        ids.toSet().length != ids.length ||
        ids.any(
          (id) =>
              !RegExp(r'^[a-zA-Z0-9_-]{1,100}$').hasMatch(id) ||
              !versions.containsKey(id),
        ) ||
        episodes.any((episode) => episode < 1 || episode > 100000) ||
        episodes.indexed.any(
          (row) => row.$1 > 0 && row.$2 <= episodes[row.$1 - 1],
        )) {
      throw const FormatException('合并队列记录无效');
    }
    if (baseItemId.isNotEmpty) {
      if (!RegExp(r'^[a-zA-Z0-9_-]{1,100}$').hasMatch(baseItemId) ||
          baseEpisodes.isEmpty ||
          !listEquals(
            episodes.take(baseEpisodes.length).toList(),
            baseEpisodes,
          ) ||
          newEpisodes.length != ids.length ||
          newEpisodes.first <= baseEpisodes.last ||
          (!allowGaps &&
              (newEpisodes.first != baseEpisodes.last + 1 ||
                  newEpisodes.indexed.any(
                    (row) =>
                        row.$1 > 0 && row.$2 != newEpisodes[row.$1 - 1] + 1,
                  )))) {
        throw const FormatException('合并队列记录无效');
      }
    } else if (ids.length != episodes.length ||
        (!allowGaps &&
            episodes.indexed.any(
              (row) => row.$1 > 0 && row.$2 != episodes[row.$1 - 1] + 1,
            ))) {
      throw const FormatException('合并队列记录无效');
    }
    return MergeQueueJob(
      id: id,
      owner: owner,
      drama: Drama.fromJson(Map<String, dynamic>.from(data['drama'] as Map)),
      jobIds: ids,
      episodes: episodes,
      versions: versions,
      created: DateTime.parse(data['created'] as String),
      state: state,
      error: data['error'] as String? ?? '',
      cleanup: data['cleanup'] == true,
      allowGaps: allowGaps,
      baseItemId: baseItemId,
      baseVersion: baseVersion,
      baseEpisodes: baseEpisodes,
    );
  }
}

class MergeQueue {
  MergeQueue(this.library) {
    if (!library.automaticWorker) {
      _timer = Timer.periodic(const Duration(seconds: 3), (_) => _start());
    }
  }
  final MediaLibrary library;
  List<MergeQueueJob> _jobs = [];
  Future<void> _writes = Future.value();
  Future<void>? _loading, _cancelling;
  Timer? _timer;
  String? _root, _running;
  int _sequence = 0;
  bool _disposed = false, _loaded = false, _pumping = false;
  String error = '';
  List<MergeQueueJob> get items => _jobs
      .where(
        (job) =>
            library.store.canDownload &&
            job.owner == library.store.profile.id &&
            library.store.allowsSource(job.drama.source),
      )
      .toList();
  bool get running => _running != null;
  bool get hasPendingWork =>
      _pumping || _running != null || _jobs.any((job) => job.active);
  MergeQueueJob? _find(String id) =>
      _jobs.where((job) => job.id == id).firstOrNull;
  String _nextJobId() =>
      'q${DateTime.now().microsecondsSinceEpoch}-${_sequence++}';

  Future<void> load() {
    if (_loading != null) return _loading!;
    final future = _load();
    _loading = future;
    return future.whenComplete(() => _loading = null);
  }

  Future<void> _load() {
    if (_disposed || library.automaticWorker) return Future<void>.value();
    final task = _writes.then((_) async {
      if (_disposed || library.automaticWorker) return;
      final root = await library.repository.downloadDirectory();
      if (_loaded && _root == root) return;
      if (_running != null) return;
      await library.repository.workLease('mergeQueue', 'start');
      try {
        _root = await library.repository.downloadDirectory();
        final file = File(path.join(_root!, 'merge-queue.json'));
        var jobs = <MergeQueueJob>[];
        if (await file.exists()) {
          if (await file.length() > 8 * 1024 * 1024) {
            throw AppFailure('合并队列过大，原记录已保留');
          }
          final data = jsonDecode(await file.readAsString()) as Map;
          if ((data['schema'] != 1 && data['schema'] != 2) ||
              data['jobs'] is! List ||
              (data['jobs'] as List).length > 500) {
            throw AppFailure('合并队列无法读取，原记录已保留');
          }
          jobs = (data['jobs'] as List)
              .map(
                (entry) => MergeQueueJob.fromJson(
                  Map<String, dynamic>.from(entry as Map),
                ),
              )
              .toList();
          if (jobs.map((job) => job.id).toSet().length != jobs.length) {
            throw AppFailure('合并队列编号重复，原记录已保留');
          }
        }
        final interrupted = jobs.any((job) => job.active);
        _jobs = jobs
            .map(
              (job) => job.active
                  ? job.copyWith(state: 'paused', error: '上次处理已中断，可从已保存的进度继续')
                  : job,
            )
            .toList();
        if (interrupted) await _save();
        _loaded = true;
        error = '';
        library.notifyListeners();
      } catch (failure) {
        error = failure.toString();
        rethrow;
      } finally {
        await library.repository.workLease('mergeQueue', 'end');
      }
    });
    _writes = task.catchError((Object _) {});
    return task;
  }

  Future<void> _save() {
    final content = jsonEncode({
      'schema': _jobs.any((job) => job.append || job.allowGaps) ? 2 : 1,
      'jobs': _jobs.map((job) => job.toJson()).toList(),
    });
    if (utf8.encode(content).length > 8 * 1024 * 1024) {
      throw AppFailure('合并队列记录已满，请先清理已结束的任务');
    }
    return library._writeText(
      File(path.join(_root!, 'merge-queue.json')),
      content,
    );
  }

  Future<void> _change(void Function() update) {
    final task = _writes.then((_) async {
      if (_disposed || !_loaded) return;
      var lease = false;
      final previous = List<MergeQueueJob>.of(_jobs);
      try {
        if (library.store.canDownload) {
          await library.repository.workLease('mergeQueue', 'start');
          lease = true;
          _root = await library.repository.downloadDirectory();
        }
        update();
        await _save();
        error = '';
      } catch (failure) {
        _jobs = previous;
        error = failure.toString();
        rethrow;
      } finally {
        if (lease) await library.repository.workLease('mergeQueue', 'end');
        library.notifyListeners();
      }
    });
    _writes = task.catchError((Object _) {});
    return task;
  }

  Future<int> enqueue(
    List<List<DownloadJob>> groups, {
    bool cleanup = false,
    bool allowGaps = false,
  }) => enqueueBatch(groups: groups, cleanup: cleanup, allowGaps: allowGaps);

  Future<int> enqueueBatch({
    List<List<DownloadJob>> groups = const [],
    List<(LocalMediaItem, List<DownloadJob>)> appends = const [],
    bool cleanup = false,
    bool allowGaps = false,
  }) async {
    final epoch = library.store.profileEpoch;
    final total = groups.length + appends.length;
    if (!library.store.canDownload || total == 0 || total > 50) {
      throw AppFailure('一次请选择 1 至 50 部剧加入合并队列');
    }
    final selections = groups
        .map((group) => continuousMergeJobs(group, allowGaps: allowGaps))
        .toList();
    for (final jobs in selections) {
      if (!library.store.allowsSource(jobs.first.drama.source)) {
        throw AppFailure('当前用户无权合并此站源内容');
      }
    }
    final appendSelections = <(LocalMediaItem, List<DownloadJob>)>[];
    for (final (base, jobs) in appends) {
      if (!library.store.allowsSource(base.drama.source)) {
        throw AppFailure('当前用户无权合并此站源内容');
      }
      appendSelections.add((
        base,
        continuousAppendJobs(base, jobs, allowGaps: allowGaps),
      ));
    }
    await load();
    if (epoch != library.store.profileEpoch || !library.store.canDownload) {
      throw AppFailure('用户已切换，请重新操作');
    }
    var count = 0;
    await _change(() {
      if (epoch != library.store.profileEpoch || !library.store.canDownload) {
        throw AppFailure('用户已切换，请重新操作');
      }
      for (final (base, selected) in appendSelections) {
        final ids = selected.map((job) => job.id).toList();
        final versions = {
          for (final job in selected) job.id: library._sourceVersion(job),
        };
        final baseVersion = '${base.bytes}-${base.sourceVersion}';
        if (_jobs.any(
          (job) =>
              job.owner == library.store.profile.id &&
              job.active &&
              job.baseItemId == base.id,
        )) {
          continue;
        }
        if (_jobs.any(
          (job) =>
              job.owner == library.store.profile.id &&
              job.state != 'cancelled' &&
              job.state != 'completed' &&
              job.append &&
              job.baseItemId == base.id &&
              listEquals(job.jobIds, ids) &&
              mapEquals(job.versions, versions),
        )) {
          continue;
        }
        if (_jobs.length >= 500) throw AppFailure('合并队列记录已满，请清理已结束的任务记录');
        _jobs.add(
          MergeQueueJob(
            id: _nextJobId(),
            owner: library.store.profile.id,
            drama: base.drama,
            jobIds: ids,
            episodes: [
              ...base.episodes,
              ...selected.map((job) => job.episode.number),
            ],
            versions: versions,
            created: DateTime.now(),
            cleanup: cleanup,
            allowGaps:
                allowGaps && missingAppendEpisodes(base, selected).isNotEmpty,
            baseItemId: base.id,
            baseVersion: baseVersion,
            baseEpisodes: List<int>.of(base.episodes),
          ),
        );
        count++;
      }
      for (final jobs in selections) {
        final ids = jobs.map((job) => job.id).toList();
        final versions = {
          for (final job in jobs) job.id: library._sourceVersion(job),
        };
        if (_jobs.any(
          (job) =>
              job.owner == library.store.profile.id &&
              job.state != 'cancelled' &&
              job.state != 'completed' &&
              listEquals(job.jobIds, ids) &&
              mapEquals(job.versions, versions),
        )) {
          continue;
        }
        if (_jobs.length >= 500) throw AppFailure('合并队列记录已满，请清理已结束的任务记录');
        _jobs.add(
          MergeQueueJob(
            id: _nextJobId(),
            owner: library.store.profile.id,
            drama: jobs.first.drama,
            jobIds: ids,
            episodes: jobs.map((job) => job.episode.number).toList(),
            versions: versions,
            created: DateTime.now(),
            cleanup: cleanup,
            allowGaps: allowGaps && missingMergeEpisodes(jobs).isNotEmpty,
          ),
        );
        count++;
      }
    });
    _start();
    return count;
  }

  Future<int> enqueueAppend(
    LocalMediaItem base,
    List<DownloadJob> jobs, {
    bool cleanup = false,
    bool allowGaps = false,
  }) async {
    final selected = continuousAppendJobs(base, jobs, allowGaps: allowGaps);
    final epoch = library.store.profileEpoch;
    if (!library.store.canDownload) {
      throw AppFailure('当前用户没有媒体处理权限');
    }
    if (!library.store.allowsSource(base.drama.source)) {
      throw AppFailure('当前用户无权合并此站源内容');
    }
    await load();
    if (epoch != library.store.profileEpoch || !library.store.canDownload) {
      throw AppFailure('用户已切换，请重新操作');
    }
    final ids = selected.map((job) => job.id).toList();
    final versions = {
      for (final job in selected) job.id: library._sourceVersion(job),
    };
    final baseVersion = '${base.bytes}-${base.sourceVersion}';
    var count = 0;
    await _change(() {
      if (epoch != library.store.profileEpoch || !library.store.canDownload) {
        throw AppFailure('用户已切换，请重新操作');
      }
      if (_jobs.any(
        (job) =>
            job.owner == library.store.profile.id &&
            job.active &&
            job.baseItemId == base.id,
      )) {
        throw AppFailure('该合并成品已有进行中的续合任务');
      }
      if (_jobs.any(
        (job) =>
            job.owner == library.store.profile.id &&
            job.state != 'cancelled' &&
            job.state != 'completed' &&
            job.append &&
            job.baseItemId == base.id &&
            listEquals(job.jobIds, ids) &&
            mapEquals(job.versions, versions),
      )) {
        return;
      }
      if (_jobs.length >= 500) throw AppFailure('合并队列记录已满，请清理已结束的任务记录');
      _jobs.add(
        MergeQueueJob(
          id: _nextJobId(),
          owner: library.store.profile.id,
          drama: base.drama,
          jobIds: ids,
          episodes: [
            ...base.episodes,
            ...selected.map((job) => job.episode.number),
          ],
          versions: versions,
          created: DateTime.now(),
          cleanup: cleanup,
          allowGaps:
              allowGaps && missingAppendEpisodes(base, selected).isNotEmpty,
          baseItemId: base.id,
          baseVersion: baseVersion,
          baseEpisodes: List<int>.of(base.episodes),
        ),
      );
      count++;
    });
    _start();
    return count;
  }

  Future<void> control(String id, String command) async {
    await load();
    final job = _find(id);
    if (job == null || !items.any((job) => job.id == id)) {
      throw AppFailure('合并任务不存在或当前用户无权操作');
    }
    final epoch = library.store.profileEpoch;
    if (command == 'resume' && _running == id) {
      throw AppFailure('正在结束当前步骤，请稍后继续');
    }
    await _change(() {
      if (epoch != library.store.profileEpoch) throw AppFailure('用户已切换，请重新操作');
      final index = _jobs.indexWhere((job) => job.id == id);
      if (index < 0) return;
      if (command == 'forget') {
        if (_running == id || _jobs[index].active) throw AppFailure('请先停止任务');
        _jobs.removeAt(index);
      } else {
        final state = switch (command) {
          'pause' => 'paused',
          'resume' => 'queued',
          'cancel' => 'cancelled',
          _ => throw AppFailure('不支持的队列操作'),
        };
        if (_jobs[index].state == 'completed' && command != 'cancel') return;
        _jobs[index] = _jobs[index].copyWith(state: state, error: '');
      }
    });
    if (_running == id && command != 'resume') {
      final cancel = library.cancel();
      _cancelling = cancel;
      await cancel;
    }
    if (_running != id && (command == 'cancel' || command == 'forget')) {
      await _cleanWorkspace(id);
    }
    _start();
  }

  Future<void> pauseUnavailable({bool all = false}) async {
    if (!_loaded || _disposed) return;
    try {
      await _change(() {
        _jobs = _jobs
            .map(
              (job) =>
                  job.active &&
                      (all ||
                          !library.store.canDownload ||
                          job.owner != library.store.profile.id ||
                          !library.store.allowsSource(job.drama.source))
                  ? job.copyWith(state: 'paused', error: '任务已暂停，原分集和处理进度保留')
                  : job,
            )
            .toList();
      });
    } catch (_) {}
  }

  Future<void> _setState(String id, String state, [String message = '']) =>
      _change(() {
        final index = _jobs.indexWhere((job) => job.id == id);
        if (index < 0 ||
            state == 'running' && _jobs[index].state != 'queued' ||
            {'cancelled', 'paused', 'completed'}.contains(_jobs[index].state)) {
          return;
        }
        _jobs[index] = _jobs[index].copyWith(state: state, error: message);
      });

  Future<void> _safeSetState(
    String id,
    String state, [
    String message = '',
  ]) async {
    try {
      await _setState(id, state, message);
    } catch (failure) {
      error = failure.toString();
      final index = _jobs.indexWhere((job) => job.id == id);
      if (index >= 0 &&
          !{'cancelled', 'paused', 'completed'}.contains(_jobs[index].state)) {
        _jobs[index] = _jobs[index].copyWith(state: state, error: message);
      }
      library.notifyListeners();
    }
  }

  Future<void> _recoverOrphanedActiveJobs() async {
    final orphaned = items.any(
      (job) => job.state == 'running' || job.state == 'cleanup',
    );
    if (!orphaned) return;
    try {
      await _change(() {
        _jobs = _jobs
            .map(
              (job) =>
                  (job.state == 'running' || job.state == 'cleanup') &&
                      job.owner == library.store.profile.id &&
                      library.store.allowsSource(job.drama.source)
                  ? job.copyWith(state: 'queued', error: '')
                  : job,
            )
            .toList();
      });
    } catch (_) {
      for (var i = 0; i < _jobs.length; i++) {
        final job = _jobs[i];
        if ((job.state == 'running' || job.state == 'cleanup') &&
            job.owner == library.store.profile.id &&
            library.store.allowsSource(job.drama.source)) {
          _jobs[i] = job.copyWith(state: 'queued', error: '');
        }
      }
      library.notifyListeners();
    }
  }

  void _start() {
    if (_disposed ||
        !_loaded ||
        _pumping ||
        library.busy ||
        library.suspended ||
        !library.store.canDownload ||
        !items.any((job) => job.active)) {
      return;
    }
    unawaited(
      _pump().catchError((Object failure) {
        error = failure.toString();
        library.notifyListeners();
      }),
    );
  }

  bool _queueAllowed(int epoch) =>
      !_disposed &&
      library.store.canDownload &&
      !library.suspended &&
      epoch == library.store.profileEpoch;

  bool _allowed(MergeQueueJob job, int epoch) =>
      _queueAllowed(epoch) &&
      job.owner == library.store.profile.id &&
      library.store.allowsSource(job.drama.source) &&
      _find(job.id)?.active == true;

  bool _isBusyFailure(String message) =>
      message.contains('已有本地任务') || message.contains('已有本地媒体任务');

  Future<void> _touchActiveMarker() async {
    final root = _root;
    if (root == null || root.isEmpty) return;
    try {
      final file = File(path.join(root, MediaLibrary.mergeActiveMarkerName));
      await file.parent.create(recursive: true);
      await file.writeAsString(
        DateTime.now().millisecondsSinceEpoch.toString(),
        flush: true,
      );
    } catch (_) {}
  }

  Future<void> _clearActiveMarker() async {
    final root = _root;
    if (root == null || root.isEmpty) return;
    try {
      final file = File(path.join(root, MediaLibrary.mergeActiveMarkerName));
      if (await file.exists()) await file.delete();
    } catch (_) {}
  }

  Future<void> _pump() async {
    _pumping = true;
    var retryLater = false;
    Timer? heartbeat;
    try {
      await _touchActiveMarker();
      heartbeat = Timer.periodic(
        const Duration(seconds: 30),
        (_) => unawaited(_touchActiveMarker()),
      );
      await _recoverOrphanedActiveJobs();
      while (!_disposed &&
          !library.busy &&
          !library.suspended &&
          library.store.canDownload) {
        final job = items.where((job) => job.state == 'queued').firstOrNull;
        if (job == null) break;
        final epoch = library.store.profileEpoch;
        _running = job.id;
        library._cancelled = false;
        try {
          await _setState(job.id, 'running');
          if (!_queueAllowed(epoch)) break;
          if (!_allowed(job, epoch)) continue;
          await _touchActiveMarker();
          final item = await library._mergeQueued(job);
          if (!_queueAllowed(epoch)) break;
          if (!_allowed(job, epoch)) continue;
          if (job.cleanup) {
            await _setState(job.id, 'cleanup');
            if (!_queueAllowed(epoch)) break;
            if (!_allowed(job, epoch)) continue;
            library.status = '正在清理原分集';
            library.progress = 0;
            library.notifyListeners();
            await _cleanupSources(job, item, epoch);
            library.status = '处理完成';
            library.progress = 1;
          }
          if (!_queueAllowed(epoch)) break;
          if (!_allowed(job, epoch)) continue;
          await _setState(job.id, 'completed');
          await _cleanWorkspace(job.id);
        } catch (failure) {
          final cancelled = library._cancelled;
          if (_find(job.id)?.active == true) {
            final message = failure.toString();
            if (_isBusyFailure(message) && _allowed(job, epoch)) {
              await _safeSetState(job.id, 'queued');
              retryLater = true;
              break;
            }
            await _safeSetState(
              job.id,
              !_allowed(job, epoch) || cancelled ? 'paused' : 'failed',
              message,
            );
          }
        } finally {
          final pendingCancel = _cancelling;
          _cancelling = null;
          if (pendingCancel != null) {
            try {
              await pendingCancel;
            } catch (_) {}
          }
          if (_find(job.id)?.state == 'cancelled') {
            await _cleanWorkspace(job.id);
          }
          _running = null;
          library.notifyListeners();
        }
      }
    } finally {
      heartbeat?.cancel();
      await _clearActiveMarker();
      _pumping = false;
      _running = null;
      if (!retryLater &&
          !_disposed &&
          !library.busy &&
          !library.suspended &&
          library.store.canDownload &&
          items.any((job) => job.active)) {
        scheduleMicrotask(_start);
      }
    }
  }

  Future<void> _cleanupSources(
    MergeQueueJob task,
    LocalMediaItem output,
    int epoch,
  ) async {
    if (!_allowed(task, epoch)) throw AppFailure('原分集清理已停止');
    await library.repository.workLease('mergeCleanup', 'start');
    try {
      final file = File(library.fileFor(output));
      if (!output.decodeVerified ||
          !await file.exists() ||
          await file.length() != output.bytes) {
        throw AppFailure('合并成品未确认完整，已保留原分集');
      }
      final current = {
        for (final job in await library.repository.downloads()) job.id: job,
      };
      final ids = <String>[];
      for (final id in task.jobIds) {
        final job = current[id];
        if (job == null) continue;
        if (!job.completed ||
            library._sourceVersion(job) != task.versions[id]) {
          throw AppFailure('原分集已改变，已保留文件；合并成品仍可播放');
        }
        if (!job.hasLocalMedia) continue;
        ids.add(id);
      }
      for (var offset = 0; offset < ids.length; offset += 500) {
        if (!_allowed(task, epoch)) throw AppFailure('原分集清理已停止，合并成品保留');
        final chunk = ids.skip(offset).take(500).toList();
        final result = await library.repository.controlDownloadBatch(
          'purgeMedia',
          chunk,
          expectedVersions: {for (final id in chunk) id: task.versions[id]!},
        );
        if (result.completed.isNotEmpty) {
          library.notifyDownloadsChanged();
        }
        if (result.failures.isNotEmpty) {
          throw AppFailure('成品已保存，部分原分集未能清理：${result.failures.values.first}');
        }
      }
    } finally {
      await library.repository.workLease('mergeCleanup', 'end');
    }
  }

  Future<void> _cleanWorkspace(String id) async {
    if (_root == null) return;
    final directory = Directory(path.join(_root!, '.merge-work', id));
    try {
      if (await directory.exists()) await directory.delete(recursive: true);
    } catch (_) {}
  }

  void dispose() {
    _disposed = true;
    _timer?.cancel();
  }
}
