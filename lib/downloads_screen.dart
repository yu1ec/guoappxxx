import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'app_layout.dart';
import 'core_bridge.dart';
import 'detail_screen.dart';
import 'download_collections.dart';
import 'local_store.dart';
import 'local_media_screen.dart';
import 'media_library.dart';
import 'merge_queue_screen.dart';
import 'models.dart';
import 'player_screen.dart';
import 'remote_widgets.dart';
import 'settings_screen.dart';
import 'widgets.dart';

VoidCallback? _embeddedDownloadsOpener;

void registerEmbeddedDownloadsOpener(VoidCallback opener) {
  _embeddedDownloadsOpener = opener;
}

void unregisterEmbeddedDownloadsOpener(VoidCallback opener) {
  if (_embeddedDownloadsOpener == opener) {
    _embeddedDownloadsOpener = null;
  }
}

void showDownloadEnqueueNotice(
  BuildContext context, {
  required int added,
  required AppRepository repository,
  required LocalStore store,
}) {
  final navigator = Navigator.of(context, rootNavigator: true);
  final origin = context;
  ScaffoldMessenger.of(context).showSnackBar(
    SnackBar(
      duration: const Duration(seconds: 4),
      persist: false,
      content: Text(
        added == 0 ? '所选集数已下载或已在下载列表中' : '已加入 $added 集，已下载和已有任务自动跳过',
      ),
      action: SnackBarAction(
        label: '查看',
        onPressed: () => _openDownloadsView(
          origin: origin,
          navigator: navigator,
          repository: repository,
          store: store,
        ),
      ),
    ),
  );
}

void _openDownloadsView({
  required BuildContext origin,
  required NavigatorState navigator,
  required AppRepository repository,
  required LocalStore store,
}) {
  if (!navigator.mounted) return;
  if (origin.mounted && (ModalRoute.of(origin)?.isCurrent ?? false)) {
    navigator.push(_downloadsRoute(repository, store));
    return;
  }
  navigator.popUntil((route) => route.isFirst);
  final opener = _embeddedDownloadsOpener;
  if (opener != null) {
    opener();
    return;
  }
  navigator.push(_downloadsRoute(repository, store));
}

MaterialPageRoute<void> _downloadsRoute(
  AppRepository repository,
  LocalStore store,
) => MaterialPageRoute<void>(
  builder: (_) => DownloadsScreen(repository: repository, store: store),
);

class DownloadsScreen extends StatefulWidget {
  const DownloadsScreen({
    super.key,
    required this.repository,
    required this.store,
    this.embedded = false,
    this.playerBuilder,
  });
  final AppRepository repository;
  final LocalStore store;
  final bool embedded;
  @visibleForTesting
  final Widget Function(DramaDetail, int, double)? playerBuilder;
  @override
  State<DownloadsScreen> createState() => _DownloadsScreenState();
}

class _DownloadsScreenState extends State<DownloadsScreen>
    with WidgetsBindingObserver {
  Timer? _timer;
  final _search = TextEditingController();
  final _selected = <String>{};
  final _expanded = <String>{};
  late final DownloadCollectionUpdater _updater;
  late final MediaLibrary _library;
  late final int _epoch;
  int _observedDownloadsRevision = 0;
  bool _ownsLibrary = false;
  List<DownloadJob> _jobs = [];
  bool _loading = true,
      _refreshing = false,
      _refreshPending = false,
      _opening = false,
      _selecting = false,
      _busy = false,
      _stopBatch = false;
  String? _error, _retryCommand;
  String _filter = 'all', _release = '', _operation = '';
  bool get _allowed =>
      widget.store.profileEpoch == _epoch && widget.store.canDownload;
  List<DownloadCollection> get _collections => downloadCollections(
    _jobs,
    query: _search.text,
    filter: _filter,
    release: _release,
  );

  @override
  void initState() {
    super.initState();
    _epoch = widget.store.profileEpoch;
    final current = MediaLibrary.current;
    if (current == null) {
      _library = MediaLibrary(widget.repository, widget.store);
      _ownsLibrary = true;
    } else {
      _library = current;
    }
    _observedDownloadsRevision = _library.downloadsRevision;
    _library.addListener(_libraryChanged);
    WidgetsBinding.instance.addObserver(this);
    _updater = DownloadCollectionUpdater(widget.repository, widget.store)
      ..addListener(_changed);
    widget.store.addListener(_changed);
    _refresh();
    _timer = Timer.periodic(const Duration(seconds: 2), (_) => _refresh());
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  void _libraryChanged() {
    if (!mounted || !_allowed) return;
    if (_library.downloadsRevision != _observedDownloadsRevision) {
      _observedDownloadsRevision = _library.downloadsRevision;
      unawaited(_refresh(force: true));
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && mounted && _allowed) {
      unawaited(_refresh(force: true));
    }
  }

  @override
  void dispose() {
    _stopBatch = true;
    _timer?.cancel();
    _search.dispose();
    WidgetsBinding.instance.removeObserver(this);
    _library.removeListener(_libraryChanged);
    widget.store.removeListener(_changed);
    _updater.removeListener(_changed);
    _updater.dispose();
    if (_ownsLibrary && !_library.busy) _library.dispose();
    super.dispose();
  }

  Future<void> _refresh({bool force = false}) async {
    if (!_allowed) return;
    if (_refreshing) {
      if (force) _refreshPending = true;
      return;
    }
    _refreshing = true;
    try {
      do {
        _refreshPending = false;
        final jobs = await widget.repository.downloads();
        if (mounted && _allowed) {
          setState(() {
            _jobs = jobs;
            _selected.retainAll(jobs.map((job) => job.id));
            _error = null;
          });
          if (jobs.any((job) => job.hasLocalMedia)) {
            unawaited(MediaLibrary.current?.maybeRemuxStreams());
          }
        }
      } while (_refreshPending && mounted && _allowed);
    } catch (error) {
      if (mounted && _allowed) setState(() => _error = error.toString());
    } finally {
      _refreshing = false;
      if (mounted) setState(() => _loading = false);
    }
  }

  void _message(String message) {
    if (mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(message)));
    }
  }

  Future<void> _batch(String command, Iterable<DownloadJob> source) async {
    if (_busy || !_allowed) return;
    final jobs = source
        .where(
          (job) => switch (command) {
            'pause' => job.active,
            'resume' => job.resumable,
            'archive' => job.hasLocalMedia && !job.archived && !job.mediaPurged,
            'restore' => job.completed && job.archived && !job.mediaPurged,
            'purgeMedia' => job.hasLocalMedia,
            'redownload' => job.completed,
            'remove' => true,
            _ => false,
          },
        )
        .toList();
    if (jobs.isEmpty) {
      _message('没有适合此操作的任务');
      return;
    }
    if (command == 'redownload') {
      final count = jobs.where((job) => job.completed).length;
      final accepted = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('重新下载所选分集？'),
          content: Text('共 $count 项将重新加入下载队列，已有本地文件会先删除。'),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('重新下载'),
            ),
          ],
        ),
      );
      if (accepted != true || !mounted || !_allowed) return;
    }
    if (command == 'purgeMedia') {
      final accepted = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('删除原视频但保留已下载记录？'),
          content: Text('共 ${jobs.length} 项将删除本地视频文件，并记为已下载，避免“更新本剧”时重复下载。'),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('删除视频'),
            ),
          ],
        ),
      );
      if (accepted != true || !mounted || !_allowed) return;
    }
    if (command == 'remove') {
      final completed = jobs.where((job) => job.completed).length;
      final accepted = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(completed > 0 ? '彻底删除所选记录？' : '取消所选下载？'),
          content: Text(
            '共 ${jobs.length} 项${completed > 0 ? '，包含 $completed 个已下载记录' : ''}。'
            '${completed > 0 ? '将清除下载回执，之后可重新下载。若只想释放空间，请使用“删视频留记录”。' : '文件也会删除。'}\n'
            '需要保留下载记录时，请选择“删视频留记录”。',
          ),
          actions: [
            TextButton(
              autofocus: AppLayout.isTelevision(context),
              onPressed: () => Navigator.pop(context, false),
              child: const Text('保留'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('确认删除'),
            ),
          ],
        ),
      );
      if (accepted != true || !mounted || !_allowed) return;
    }
    setState(() {
      _busy = true;
      _stopBatch = false;
      _retryCommand = null;
    });
    final failures = <String, String>{};
    var completed = 0;
    try {
      for (var offset = 0; offset < jobs.length; offset += 500) {
        if (!mounted || !_allowed || _stopBatch) break;
        setState(
          () => _operation =
              '正在处理 ${math.min(offset + 500, jobs.length)}/${jobs.length} 项',
        );
        final ids = jobs
            .sublist(offset, math.min(offset + 500, jobs.length))
            .map((job) => job.id)
            .toList();
        try {
          final result = await widget.repository.controlDownloadBatch(
            command,
            ids,
          );
          if (!mounted || !_allowed) return;
          completed += result.completed.length;
          _selected.removeAll(result.completed);
          failures.addAll(result.failures);
        } catch (error) {
          failures.addAll({for (final id in ids) id: error.toString()});
        }
      }
      if (!mounted || !_allowed) return;
      if (failures.isNotEmpty) {
        _selected.addAll(failures.keys);
        _selecting = true;
        _retryCommand = command;
        _message(
          '已处理 $completed 项，${failures.length} 项失败：${failures.values.first}',
        );
      } else {
        _message(
          _stopBatch
              ? '已停止，已处理 $completed 项'
              : command == 'archive'
              ? '已清理 $completed 项任务，视频仍可本地播放'
              : command == 'purgeMedia'
              ? '已删除 $completed 项原视频，已下载记录保留'
              : command == 'redownload'
              ? '已重新加入 $completed 项下载'
              : '已处理 $completed 项',
        );
      }
      if (completed > 0) {
        _observedDownloadsRevision = _library.downloadsRevision + 1;
        _library.notifyDownloadsChanged();
      }
      await _refresh(force: true);
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _operation = '';
        });
      }
    }
  }

  Future<void> _update(Drama drama) async {
    await _updater.update(drama);
    if (mounted && _allowed) {
      _message(_updater.error ?? _updater.status);
      await _refresh(force: true);
    }
  }

  Future<void> _openDetail(Drama drama) async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => DetailScreen(
          drama: drama,
          repository: widget.repository,
          store: widget.store,
        ),
      ),
    );
    if (mounted) await _refresh();
  }

  String _collectionSubtitle(DownloadCollection collection) {
    final release = collection.drama.releaseLabel;
    final releaseBit = release.isNotEmpty && release != '未知'
        ? ' · $release'
        : '';
    if (collection.allPurged) {
      return '已下 ${collection.completed} 集（至第 ${collection.maxEpisode} 集）· 原视频已清理$releaseBit';
    }
    final buffer = StringBuffer(
      '${collection.completed}/${collection.jobs.length} 集已下载',
    );
    if (collection.purged > 0) {
      if (collection.localMedia > 0) {
        buffer.write(
          ' · 本地 ${collection.localMedia} 集 · ${storageSize(collection.bytes)}',
        );
      }
      buffer.write(' · 已清理 ${collection.purged} 集');
    } else if (collection.localMedia > 0) {
      buffer.write(' · ${storageSize(collection.bytes)}');
    }
    if (collection.active > 0) {
      buffer.write(' · ${collection.active} 项进行中');
    }
    if (collection.failed > 0) {
      buffer.write(' · ${collection.failed} 项失败');
    }
    buffer.write(releaseBit);
    return buffer.toString();
  }

  String _statsLine(List<DownloadCollection> collections) {
    final episodes = collections.fold<int>(0, (sum, c) => sum + c.jobs.length);
    var line = '${collections.length} 部 · $episodes 集';
    if (_filter == 'all') {
      final withPurged = collections.where((c) => c.purged > 0).length;
      if (withPurged > 0) {
        line += ' · $withPurged 部含已清理视频';
      }
    } else if (_filter == 'archived') {
      line += ' · 已清理任务，视频仍保留';
    } else if (_filter == 'purged') {
      line += ' · 原视频已删，防重复下载';
    }
    return line;
  }

  Widget _quickFilters() => SingleChildScrollView(
    scrollDirection: Axis.horizontal,
    padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
    child: Row(
      children: [
        for (final entry in const {
          'all': '全部',
          'active': '进行中',
          'completed': '有本地视频',
          'purged': '已清理视频',
          'pending': '未完成',
          'archived': '已保留视频',
        }.entries)
          Padding(
            padding: const EdgeInsets.only(right: 8),
            child: ChoiceChip(
              label: Text(entry.value),
              selected: _filter == entry.key,
              onSelected: _busy
                  ? null
                  : (_) => setState(() => _filter = entry.key),
            ),
          ),
      ],
    ),
  );

  Future<void> _play(DownloadJob job) async {
    if (_opening || !_allowed) return;
    _opening = true;
    final completed =
        _jobs
            .where(
              (entry) => entry.hasLocalMedia && entry.drama.id == job.drama.id,
            )
            .toList()
          ..sort((a, b) => a.episode.number.compareTo(b.episode.number));
    final index = completed.indexWhere((entry) => entry.id == job.id);
    if (index < 0) {
      _opening = false;
      return;
    }
    final detail = DramaDetail(
      job.drama,
      completed.map((entry) => entry.episode).toList(),
    );
    final watch = widget.store.watched(job.drama.id);
    final position = watch?.episode == job.episode.number && !watch!.finished
        ? watch.position
        : 0.0;
    try {
      await Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) =>
              widget.playerBuilder?.call(detail, index, position) ??
              PlayerScreen(
                detail: detail,
                initialIndex: index,
                initialPosition: position,
                repository: widget.repository,
                store: widget.store,
                localOnly: true,
              ),
        ),
      );
    } finally {
      _opening = false;
      if (mounted) await _refresh();
    }
  }

  Future<void> _openMergeQueue() async {
    if (!_allowed) return;
    await Navigator.push(
      context,
      MaterialPageRoute<void>(
        builder: (_) => MergeQueueScreen(
          library: _library,
          repository: widget.repository,
          store: widget.store,
        ),
      ),
    );
    if (mounted) await _refresh(force: true);
  }

  Future<void> _openLocalMedia() async {
    if (_busy || !_allowed) return;
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => LocalMediaScreen(
          repository: widget.repository,
          store: widget.store,
        ),
      ),
    );
    if (mounted) await _refresh(force: true);
  }

  Future<void> _mergeSelection(
    Iterable<DownloadJob> source, {
    bool preselect = false,
  }) async {
    if (_busy || !_allowed) return;
    final local = source.where((job) => job.hasLocalMedia).toList();
    if (local.isEmpty) {
      _message('没有可合并的本地视频');
      return;
    }
    try {
      await _library.merges.load();
      await _library.reload();
      if (!mounted || !_allowed) return;
      final groups = <String, List<DownloadJob>>{};
      for (final job in local) {
        (groups[job.drama.id] ??= []).add(job);
      }
      final request = await showMergeEnqueueDialog(
        context,
        preselect: preselect,
        choices: mergeDramaChoices(
          groups: groups,
          mergedByDrama: {
            for (final item in _library.items.where(
              (item) => item.merged && item.decodeVerified,
            ))
              item.drama.id: item,
          },
        ),
      );
      if (request == null || !mounted || !_allowed) return;
      final count = await _library.merges.enqueueBatch(
        groups: request.groups,
        appends: request.appends,
        cleanup: request.cleanup,
        allowGaps: request.allowGaps,
      );
      if (!mounted) return;
      if (count > 0 && _selecting) {
        setState(() {
          _selecting = false;
          _selected.clear();
        });
      }
      final navigator = Navigator.of(context);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('已加入 $count 部，已有合并任务自动跳过'),
          action: SnackBarAction(
            label: '查看队列',
            onPressed: () async {
              if (!navigator.mounted) return;
              await navigator.push(
                MaterialPageRoute<void>(
                  builder: (_) => MergeQueueScreen(
                    library: _library,
                    repository: widget.repository,
                    store: widget.store,
                  ),
                ),
              );
              if (mounted) await _refresh(force: true);
            },
          ),
        ),
      );
    } catch (error) {
      _message(error.toString());
    }
  }

  void _select(Iterable<DownloadJob> jobs) {
    final ids = jobs.map((job) => job.id).toSet();
    setState(() {
      _selecting = true;
      if (ids.every(_selected.contains)) {
        _selected.removeAll(ids);
      } else {
        _selected.addAll(ids);
      }
    });
  }

  Future<void> _filters() async {
    var state = _filter, release = _release;
    final result = await showDialog<bool>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, change) => AlertDialog(
          title: const Text('筛选下载合集'),
          content: SizedBox(
            width: 420,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text('任务状态'),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      for (final entry in const {
                        'all': '全部任务',
                        'pending': '未完成',
                        'active': '进行中',
                        'paused': '已暂停',
                        'failed': '失败',
                        'completed': '已下载',
                        'archived': '已保留视频',
                        'purged': '已清理视频',
                      }.entries)
                        ChoiceChip(
                          label: Text(entry.value),
                          selected: state == entry.key,
                          onSelected: (_) => change(() => state = entry.key),
                        ),
                    ],
                  ),
                  const SizedBox(height: 20),
                  const Text('剧集状态'),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      for (final entry in const {
                        '': '全部',
                        'ongoing': '连载中',
                        'finished': '已完结',
                      }.entries)
                        ChoiceChip(
                          label: Text(entry.value),
                          selected: release == entry.key,
                          onSelected: (_) => change(() => release = entry.key),
                        ),
                    ],
                  ),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('应用'),
            ),
          ],
        ),
      ),
    );
    if (result == true && mounted) {
      setState(() {
        _filter = state;
        _release = release;
      });
    }
  }

  List<Widget> _titleActions(List<DownloadCollection> collections) => [
    if (_selecting) ...[
      IconButton(
        tooltip: '全选当前',
        onPressed: _busy
            ? null
            : () => _select(collections.expand((c) => c.jobs)),
        icon: const Icon(Icons.select_all_rounded),
      ),
      IconButton(
        tooltip: '退出多选',
        onPressed: _busy
            ? null
            : () => setState(() {
                _selecting = false;
                _selected.clear();
                _retryCommand = null;
              }),
        icon: const Icon(Icons.close_rounded),
      ),
    ] else ...[
      IconButton(
        tooltip: '筛选下载合集',
        onPressed: _filters,
        icon: Badge(
          isLabelVisible: _filter != 'all' || _release.isNotEmpty,
          child: const Icon(Icons.filter_list_rounded),
        ),
      ),
      IconButton(
        tooltip: '多选下载任务',
        onPressed: () => setState(() => _selecting = true),
        icon: const Icon(Icons.checklist_rounded),
      ),
      IconButton(
        key: const ValueKey('download-merge-queue'),
        tooltip: '合并队列',
        onPressed: _openMergeQueue,
        icon: const Icon(Icons.merge_rounded),
      ),
      IconButton(
        key: const ValueKey('download-local-media'),
        tooltip: '本地媒体',
        onPressed: _openLocalMedia,
        icon: const Icon(Icons.video_library_outlined),
      ),
    ],
    PopupMenuButton<String>(
      key: const ValueKey('download-queue-actions'),
      tooltip: '队列操作',
      enabled: !_busy,
      onSelected: (value) {
        if (value == 'refresh') {
          _refresh(force: true);
        } else {
          _batch(value, _jobs);
        }
      },
      itemBuilder: (_) => const [
        PopupMenuItem(value: 'pause', child: Text('全部暂停')),
        PopupMenuItem(value: 'resume', child: Text('全部继续')),
        PopupMenuItem(value: 'archive', child: Text('清理已完成任务，保留视频')),
        PopupMenuItem(value: 'refresh', child: Text('刷新记录')),
      ],
    ),
  ];

  Widget _collection(DownloadCollection collection) {
    final count = collection.jobs
        .where((job) => _selected.contains(job.id))
        .length;
    final expanded = _expanded.contains(collection.drama.id);
    final allPurged = collection.allPurged;
    return Card(
      child: ListTile(
        leading: _selecting
            ? Checkbox(
                tristate: true,
                value: count == 0
                    ? false
                    : count == collection.jobs.length
                    ? true
                    : null,
                onChanged: _busy ? null : (_) => _select(collection.jobs),
              )
            : Icon(
                allPurged
                    ? Icons.inventory_2_outlined
                    : expanded
                    ? Icons.folder_open_rounded
                    : Icons.folder_rounded,
              ),
        title: Text(
          collection.drama.title,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontWeight: FontWeight.w600),
        ),
        subtitle: Text(_collectionSubtitle(collection)),
        onTap: () => setState(() {
          if (!_expanded.remove(collection.drama.id)) {
            _expanded.add(collection.drama.id);
          }
        }),
        trailing: _selecting
            ? null
            : Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  IconButton(
                    tooltip: '更新本剧',
                    onPressed: _busy || _updater.busy
                        ? null
                        : () => _update(collection.drama),
                    icon: const Icon(Icons.system_update_alt_rounded),
                  ),
                  PopupMenuButton<String>(
                    tooltip: '${collection.drama.title} · 合集操作',
                    enabled: !_busy,
                    onSelected: (value) {
                      if (value == 'update') {
                        _update(collection.drama);
                      } else if (value == 'detail') {
                        _openDetail(collection.drama);
                      } else if (value == 'select') {
                        _select(collection.jobs);
                      } else if (value == 'merge') {
                        _mergeSelection(
                          _jobs.where(
                            (job) =>
                                job.drama.id == collection.drama.id &&
                                job.hasLocalMedia,
                          ),
                        );
                      } else {
                        _batch(value, collection.jobs);
                      }
                    },
                    itemBuilder: (_) => [
                      PopupMenuItem(
                        value: 'update',
                        enabled: !_updater.busy,
                        child: const Text('更新本剧 · 补充新增与失败'),
                      ),
                      const PopupMenuItem(
                        value: 'detail',
                        child: Text('查看剧集详情'),
                      ),
                      const PopupMenuItem(
                        value: 'select',
                        child: Text('选择本合集'),
                      ),
                      if (collection.localMedia > 0)
                        const PopupMenuItem(
                          value: 'merge',
                          child: Text('合并本合集'),
                        ),
                      if (!allPurged) ...[
                        const PopupMenuItem(
                          value: 'pause',
                          child: Text('暂停本合集'),
                        ),
                        const PopupMenuItem(
                          value: 'resume',
                          child: Text('继续 / 重试本合集'),
                        ),
                        const PopupMenuItem(
                          value: 'archive',
                          child: Text('清理已完成任务，保留视频'),
                        ),
                        if (_filter == 'archived')
                          const PopupMenuItem(
                            value: 'restore',
                            child: Text('恢复到任务列表'),
                          ),
                        const PopupMenuItem(
                          value: 'purgeMedia',
                          child: Text('删视频，保留已下载记录'),
                        ),
                      ],
                      const PopupMenuItem(
                        value: 'redownload',
                        child: Text('重新下载本合集'),
                      ),
                      PopupMenuItem(
                        value: 'remove',
                        child: Text(allPurged ? '彻底删除记录' : '取消任务并删除视频'),
                      ),
                    ],
                  ),
                ],
              ),
      ),
    );
  }

  Widget _episode(DownloadJob job) => Padding(
    padding: const EdgeInsets.only(left: 12),
    child: Card(
      key: ValueKey('download-task-${job.id}'),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ListTile(
            leading: _selecting
                ? Checkbox(
                    value: _selected.contains(job.id),
                    onChanged: _busy ? null : (_) => _select([job]),
                  )
                : Icon(
                    job.mediaPurged
                        ? Icons.inventory_2_outlined
                        : job.completed
                        ? Icons.offline_pin_outlined
                        : job.state == 'failed'
                        ? Icons.error_outline
                        : Icons.downloading_rounded,
                  ),
            title: Text(
              '第 ${job.episode.number} 集${job.episode.vip ? ' · VIP' : ''}',
            ),
            subtitle: Text(
              '${job.mediaPurged
                  ? '原视频已清理 · 已记为已下载（防重复下载）'
                  : job.archived
                  ? '已保留视频'
                  : job.stateLabel}${job.hasLocalMedia ? ' · ${storageSize(job.bytes)}' : ''}'
              '${job.actualQuality > 0 && job.hasLocalMedia ? ' · ${job.actualQuality}P' : ''}${job.error.isNotEmpty ? '\n${job.error}' : ''}',
            ),
            onTap: _busy
                ? null
                : _selecting
                ? () => _select([job])
                : job.hasLocalMedia
                ? () => _play(job)
                : null,
            trailing: _selecting
                ? null
                : PopupMenuButton<String>(
                    enabled: !_busy,
                    tooltip: '分集操作',
                    onSelected: (value) {
                      if (value == 'play') {
                        _play(job);
                      } else {
                        _batch(value, [job]);
                      }
                    },
                    itemBuilder: (_) => [
                      if (job.hasLocalMedia)
                        const PopupMenuItem(value: 'play', child: Text('本地播放')),
                      if (job.active)
                        const PopupMenuItem(value: 'pause', child: Text('暂停')),
                      if (job.resumable)
                        const PopupMenuItem(
                          value: 'resume',
                          child: Text('继续 / 重试'),
                        ),
                      if (job.hasLocalMedia)
                        PopupMenuItem(
                          value: job.archived ? 'restore' : 'archive',
                          child: Text(job.archived ? '恢复任务' : '清理任务，保留视频'),
                        ),
                      if (job.hasLocalMedia)
                        const PopupMenuItem(
                          value: 'purgeMedia',
                          child: Text('删视频，保留已下载记录'),
                        ),
                      if (job.completed)
                        const PopupMenuItem(
                          value: 'redownload',
                          child: Text('重新下载'),
                        ),
                      PopupMenuItem(
                        value: 'remove',
                        child: Text(
                          job.completed
                              ? job.mediaPurged
                                    ? '清除记录（允许重新下载）'
                                    : '彻底删除，允许重下'
                              : '取消下载',
                        ),
                      ),
                    ],
                  ),
          ),
          if (!job.completed)
            LinearProgressIndicator(
              value: job.progress > 0 || !job.active ? job.progress : null,
              minHeight: 2,
            ),
        ],
      ),
    ),
  );

  Widget _batchBar() => Material(
    color: Theme.of(context).colorScheme.surfaceContainerHighest,
    child: SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.all(8),
        child: Wrap(
          spacing: 6,
          runSpacing: 4,
          alignment: WrapAlignment.center,
          children: [
            if (_busy)
              TextButton(
                onPressed: () => setState(() => _stopBatch = true),
                child: const Text('停止批量操作'),
              )
            else ...[
              TextButton(
                onPressed: _selected.isEmpty
                    ? null
                    : () => _mergeSelection(
                        _jobs.where((job) => _selected.contains(job.id)),
                        preselect: true,
                      ),
                child: const Text('合并'),
              ),
              for (final entry in const {
                'pause': '暂停',
                'resume': '继续 / 重试',
                'archive': '保留视频',
                'purgeMedia': '删视频留记录',
                'redownload': '重新下载',
                'remove': '彻底删除',
              }.entries)
                TextButton(
                  onPressed: _selected.isEmpty
                      ? null
                      : () => _batch(
                          entry.key,
                          _jobs.where((job) => _selected.contains(job.id)),
                        ),
                  child: Text(entry.value),
                ),
              if (_retryCommand != null)
                FilledButton(
                  onPressed: () => _batch(
                    _retryCommand!,
                    _jobs.where((job) => _selected.contains(job.id)),
                  ),
                  child: const Text('重试失败项'),
                ),
            ],
          ],
        ),
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    if (!_allowed) {
      return const StatusPanel(title: '当前用户无权访问下载', message: '请返回后重新操作。');
    }
    final collections = _collections;
    final rows = <Object>[
      for (final collection in collections) ...[
        collection,
        if (_expanded.contains(collection.drama.id)) ...collection.jobs,
      ],
    ];
    final title = _selecting ? '已选 ${_selected.length} 项' : '下载合集';
    final actions = _titleActions(collections);
    final body = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (widget.embedded)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 4, 0),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.titleLarge,
                  ),
                ),
                ...actions,
              ],
            ),
          ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
          child: RemoteTextInput(
            child: TextField(
              controller: _search,
              onChanged: (_) => setState(() {}),
              decoration: InputDecoration(
                hintText: '搜索剧名、站源或分类',
                prefixIcon: const Icon(Icons.search_rounded),
                suffixIcon: _search.text.isEmpty
                    ? null
                    : IconButton(
                        tooltip: '清空搜索',
                        onPressed: () => setState(_search.clear),
                        icon: const Icon(Icons.close_rounded),
                      ),
              ),
            ),
          ),
        ),
        if (!_selecting) _quickFilters(),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 4),
          child: Text(
            _statsLine(collections),
            style: Theme.of(context).textTheme.bodySmall,
          ),
        ),
        if (_updater.busy || _busy) LinearProgressIndicator(minHeight: 2),
        if (_updater.busy || _busy)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    _busy ? _operation : _updater.status,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                if (_updater.busy)
                  TextButton(
                    onPressed: _updater.cancel,
                    child: const Text('停止'),
                  ),
              ],
            ),
          ),
        if (_error != null && _jobs.isNotEmpty)
          Padding(padding: const EdgeInsets.all(12), child: Text(_error!)),
        Expanded(
          child: _loading
              ? const Center(child: CircularProgressIndicator())
              : _error != null && _jobs.isEmpty
              ? StatusPanel(
                  title: '无法读取下载记录',
                  message: _error!,
                  onRetry: _refresh,
                )
              : rows.isEmpty
              ? StatusPanel(
                  title: _jobs.isEmpty ? '还没有下载任务' : '暂无符合条件的任务',
                  message: '在剧集详情选择下载，或调整筛选查看已下载与已清理的记录。',
                  icon: Icons.download_outlined,
                )
              : ListView.builder(
                  padding: const EdgeInsets.fromLTRB(12, 4, 12, 20),
                  itemCount: rows.length,
                  itemBuilder: (_, index) => switch (rows[index]) {
                    DownloadCollection collection => _collection(collection),
                    DownloadJob job => _episode(job),
                    _ => const SizedBox.shrink(),
                  },
                ),
        ),
        if (_selecting) _batchBar(),
      ],
    );
    if (widget.embedded) return body;
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.escape): () =>
            Navigator.of(context).maybePop(),
        const SingleActivator(LogicalKeyboardKey.goBack): () =>
            Navigator.of(context).maybePop(),
      },
      child: Scaffold(
        appBar: AppBar(title: Text(title), actions: actions),
        body: SafeArea(top: false, child: body),
      ),
    );
  }
}
