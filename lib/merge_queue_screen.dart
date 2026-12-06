import 'dart:async';

import 'package:flutter/material.dart';

import 'core_bridge.dart';
import 'local_store.dart';
import 'media_library.dart';
import 'models.dart';
import 'widgets.dart';

class MergeQueueScreen extends StatefulWidget {
  const MergeQueueScreen({
    super.key,
    required this.library,
    required this.repository,
    required this.store,
    this.addOnOpen = false,
  });
  final MediaLibrary library;
  final AppRepository repository;
  final LocalStore store;
  final bool addOnOpen;
  @override
  State<MergeQueueScreen> createState() => _MergeQueueScreenState();
}

class _MergeQueueScreenState extends State<MergeQueueScreen> {
  bool _loading = true, _adding = false;
  String? _error;
  late final int _epoch = widget.store.profileEpoch;
  bool get _allowed =>
      widget.store.canDownload && widget.store.profileEpoch == _epoch;
  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      await widget.library.merges.load();
      if (mounted && _allowed && widget.addOnOpen) await _add();
    } catch (error) {
      if (mounted) setState(() => _error = error.toString());
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _add() async {
    if (_adding || !_allowed) return;
    setState(() => _adding = true);
    try {
      final jobs = await widget.repository.downloads();
      await widget.library.reload();
      if (!mounted || !_allowed) return;
      final groups = <String, List<DownloadJob>>{};
      for (final job in jobs.where((job) => job.hasLocalMedia)) {
        (groups[job.drama.id] ??= []).add(job);
      }
      final request = await showMergeEnqueueDialog(
        context,
        choices: mergeDramaChoices(
          groups: groups,
          mergedByDrama: {
            for (final item in widget.library.items.where(
              (item) => item.merged && item.decodeVerified,
            ))
              item.drama.id: item,
          },
        ),
      );
      if (request == null || !mounted || !_allowed) return;
      final count = await widget.library.merges.enqueueBatch(
        groups: request.groups,
        appends: request.appends,
        cleanup: request.cleanup,
        allowGaps: request.allowGaps,
      );
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('已加入 $count 部，已有合并任务自动跳过')));
      }
    } catch (error) {
      if (mounted) setState(() => _error = error.toString());
    } finally {
      if (mounted) setState(() => _adding = false);
    }
  }

  Future<void> _control(MergeQueueJob job, String action) async {
    if (!_allowed) return;
    try {
      await widget.library.merges.control(job.id, action);
    } catch (error) {
      if (mounted) setState(() => _error = error.toString());
    }
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: widget.library,
    builder: (context, _) {
      final jobs = widget.library.merges.items;
      return Scaffold(
        appBar: AppBar(
          title: const Text('合并队列'),
          actions: [
            IconButton(
              tooltip: '添加多部剧',
              onPressed: _adding || !_allowed ? null : _add,
              icon: const Icon(Icons.add_rounded),
            ),
          ],
        ),
        body: !_allowed
            ? const StatusPanel(title: '当前用户已切换', message: '请返回后重新打开合并队列。')
            : _loading
            ? const Center(child: CircularProgressIndicator())
            : Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (_adding) const LinearProgressIndicator(),
                  if (_error != null || widget.library.merges.error.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.all(16),
                      child: Text(_error ?? widget.library.merges.error),
                    ),
                  Expanded(
                    child: jobs.isEmpty
                        ? StatusPanel(
                            title: '还没有合并任务',
                            message: '选择多部剧加入队列，依次合并已下载的连续分集。',
                            secondaryAction: FilledButton.icon(
                              onPressed: _adding ? null : _add,
                              icon: const Icon(Icons.add_rounded),
                              label: const Text('添加剧集'),
                            ),
                          )
                        : ListView.builder(
                            padding: const EdgeInsets.all(12),
                            itemCount: jobs.length,
                            itemBuilder: (_, index) {
                              final job = jobs[index];
                              final processing =
                                  job.state == 'running' ||
                                  job.state == 'cleanup';
                              return Card(
                                child: Padding(
                                  padding: const EdgeInsets.all(16),
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.stretch,
                                    children: [
                                      Text(
                                        job.drama.title,
                                        style: Theme.of(
                                          context,
                                        ).textTheme.titleMedium,
                                      ),
                                      const SizedBox(height: 6),
                                      Text(
                                        '${mergeEpisodesSummary(job.episodes)} · ${job.label}${job.allowGaps ? ' · 强制合并' : ''}${job.cleanup ? ' · 完成后清理分集' : ''}',
                                      ),
                                      if (processing) ...[
                                        const SizedBox(height: 10),
                                        LinearProgressIndicator(
                                          value: widget.library.progress > 0
                                              ? widget.library.progress
                                              : null,
                                        ),
                                        const SizedBox(height: 6),
                                        Text(widget.library.status),
                                      ],
                                      if (job.error.isNotEmpty)
                                        Padding(
                                          padding: const EdgeInsets.only(
                                            top: 8,
                                          ),
                                          child: Text(job.error),
                                        ),
                                      Wrap(
                                        spacing: 8,
                                        children: [
                                          if (job.active)
                                            TextButton.icon(
                                              onPressed: () =>
                                                  _control(job, 'pause'),
                                              icon: const Icon(
                                                Icons.pause_rounded,
                                              ),
                                              label: const Text('暂停'),
                                            ),
                                          if (job.state == 'paused' ||
                                              job.state == 'failed')
                                            TextButton.icon(
                                              onPressed: () =>
                                                  _control(job, 'resume'),
                                              icon: const Icon(
                                                Icons.play_arrow_rounded,
                                              ),
                                              label: Text(
                                                job.state == 'failed'
                                                    ? '重试'
                                                    : '继续',
                                              ),
                                            ),
                                          if (job.state != 'completed' &&
                                              job.state != 'cancelled')
                                            TextButton(
                                              onPressed: () =>
                                                  _control(job, 'cancel'),
                                              child: const Text('取消任务'),
                                            ),
                                          if (job.state == 'completed' ||
                                              job.state == 'cancelled')
                                            TextButton(
                                              onPressed: () =>
                                                  _control(job, 'forget'),
                                              child: const Text('清理记录'),
                                            ),
                                        ],
                                      ),
                                    ],
                                  ),
                                ),
                              );
                            },
                          ),
                  ),
                ],
              ),
      );
    },
  );
}

class MergeDramaChoice {
  const MergeDramaChoice({
    required this.dramaId,
    required this.title,
    required this.jobs,
    this.base,
    this.append = const [],
    this.missing = const [],
    this.blocked = '',
  });
  final String dramaId, title, blocked;
  final List<DownloadJob> jobs;
  final LocalMediaItem? base;
  final List<DownloadJob> append;
  final List<int> missing;
  bool get appendMode => base != null && append.isNotEmpty;
  bool get needsForce => blocked.isEmpty && missing.isNotEmpty;
  bool get selectable => blocked.isEmpty;
}

class MergeEnqueueRequest {
  const MergeEnqueueRequest({
    required this.groups,
    required this.appends,
    required this.cleanup,
    required this.allowGaps,
  });
  final List<List<DownloadJob>> groups;
  final List<(LocalMediaItem, List<DownloadJob>)> appends;
  final bool cleanup;
  final bool allowGaps;
}

List<MergeDramaChoice> mergeDramaChoices({
  required Map<String, List<DownloadJob>> groups,
  required Map<String, LocalMediaItem> mergedByDrama,
}) {
  final choices = <MergeDramaChoice>[];
  for (final entry in groups.entries) {
    final local = entry.value.where((job) => job.hasLocalMedia).toList()
      ..sort((a, b) => a.episode.number.compareTo(b.episode.number));
    if (local.isEmpty) continue;
    final title = local.first.drama.title;
    final numbers = local.map((job) => job.episode.number).toList();
    if (numbers.toSet().length != numbers.length) {
      choices.add(
        MergeDramaChoice(
          dramaId: entry.key,
          title: title,
          jobs: local,
          blocked: '集数不能重复',
        ),
      );
      continue;
    }
    if (local.length > 10000) {
      choices.add(
        MergeDramaChoice(
          dramaId: entry.key,
          title: title,
          jobs: local,
          blocked: '一次最多合并 10000 集',
        ),
      );
      continue;
    }
    final base = mergedByDrama[entry.key];
    if (base != null && base.episodes.isNotEmpty) {
      final after = jobsAfterBase(base, local);
      if (after.isNotEmpty) {
        final afterNumbers = after.map((job) => job.episode.number).toList();
        choices.add(
          MergeDramaChoice(
            dramaId: entry.key,
            title: title,
            jobs: local,
            base: base,
            append: after,
            missing: afterNumbers.toSet().length == afterNumbers.length
                ? missingAppendEpisodes(base, after)
                : const [],
            blocked: afterNumbers.toSet().length == afterNumbers.length
                ? ''
                : '集数不能重复',
          ),
        );
        continue;
      }
    }
    if (local.length < 2) {
      choices.add(
        MergeDramaChoice(
          dramaId: entry.key,
          title: title,
          jobs: local,
          blocked: '请先下载至少两集视频',
        ),
      );
      continue;
    }
    choices.add(
      MergeDramaChoice(
        dramaId: entry.key,
        title: title,
        jobs: local,
        missing: missingMergeEpisodes(local),
      ),
    );
  }
  return choices;
}

String mergeChoiceSubtitle(MergeDramaChoice choice) {
  if (choice.blocked.isNotEmpty) return choice.blocked;
  final summary = choice.appendMode
      ? '续合更新：已有${mergeEpisodesSummary(choice.base!.episodes)} + 新增 ${choice.append.length} 集（${choice.append.first.episode.number}–${choice.append.last.episode.number}）'
      : '已下载 ${choice.jobs.length} 集 · ${mergeEpisodesSummary(choice.jobs.map((job) => job.episode.number).toList())}';
  if (choice.missing.isEmpty) return summary;
  return '$summary\n${missingEpisodesLabel(choice.missing)}，可强制合并';
}

MergeEnqueueRequest _requestFrom(
  Iterable<MergeDramaChoice> picked, {
  required bool cleanup,
}) {
  final selected = picked.toList();
  return MergeEnqueueRequest(
    groups: [
      for (final choice in selected)
        if (!choice.appendMode) choice.jobs,
    ],
    appends: [
      for (final choice in selected)
        if (choice.appendMode) (choice.base!, choice.append),
    ],
    cleanup: cleanup,
    allowGaps: selected.any((choice) => choice.needsForce),
  );
}

Future<MergeEnqueueRequest?> showMergeEnqueueDialog(
  BuildContext context, {
  required List<MergeDramaChoice> choices,
  bool preselect = false,
}) {
  if (choices.length == 1 && choices.single.selectable) {
    return _showSingleMergeDialog(context, choices.single);
  }
  return _showBatchMergeDialog(context, choices, preselect: preselect);
}

Future<MergeEnqueueRequest?> _showSingleMergeDialog(
  BuildContext context,
  MergeDramaChoice choice,
) {
  var cleanup = false;
  final force = choice.needsForce;
  final append = choice.appendMode;
  return showDialog<MergeEnqueueRequest>(
    context: context,
    builder: (context) => StatefulBuilder(
      builder: (context, change) => AlertDialog(
        title: Text(append ? '续合新增分集？' : '合并已下载分集？'),
        content: SizedBox(
          width: 420,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(choice.title),
              const SizedBox(height: 8),
              Text(mergeChoiceSubtitle(choice)),
              if (force) ...[
                const SizedBox(height: 12),
                Text(
                  append
                      ? '强制续合会跳过缺失分集，按现有视频顺序接到成品后面。'
                      : '强制合并会跳过缺失分集，按现有视频顺序拼接。',
                ),
              ],
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                value: cleanup,
                title: Text(append ? '完成后清理新增分集原视频' : '完成后删除原分集'),
                subtitle: const Text('删除原视频但保留已下载记录，避免重复下载'),
                onChanged: (value) => change(() => cleanup = value == true),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(
              context,
              _requestFrom([choice], cleanup: cleanup),
            ),
            child: Text(
              force ? (append ? '强制续合' : '强制合并') : (append ? '加入续合' : '加入合并'),
            ),
          ),
        ],
      ),
    ),
  );
}

Future<MergeEnqueueRequest?> _showBatchMergeDialog(
  BuildContext context,
  List<MergeDramaChoice> choices, {
  required bool preselect,
}) {
  final selected = <String>{
    if (preselect)
      for (final choice
          in choices.where((choice) => choice.selectable).take(50))
        choice.dramaId,
  };
  var cleanup = false, allowForce = false;
  final hasGaps = choices.any((choice) => choice.needsForce);
  return showDialog<MergeEnqueueRequest>(
    context: context,
    builder: (context) => StatefulBuilder(
      builder: (context, change) {
        final picked = choices.where(
          (choice) => selected.contains(choice.dramaId),
        );
        final needsForce = picked.any((choice) => choice.needsForce);
        final canSubmit = selected.isNotEmpty && (!needsForce || allowForce);
        return AlertDialog(
          title: const Text('选择要合并的剧'),
          content: SizedBox(
            width: 520,
            height: MediaQuery.sizeOf(context).height * .6,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const Text('按已有分集合并，每次最多加入 50 部。缺集需要确认后才会强制合并。中断后可从保存的步骤继续。'),
                const SizedBox(height: 8),
                Expanded(
                  child: choices.isEmpty
                      ? const Center(child: Text('请先下载至少两集视频'))
                      : ListView.builder(
                          itemCount: choices.length,
                          itemBuilder: (_, index) {
                            final choice = choices[index];
                            return CheckboxListTile(
                              contentPadding: EdgeInsets.zero,
                              value: selected.contains(choice.dramaId),
                              title: Text(choice.title),
                              subtitle: Text(mergeChoiceSubtitle(choice)),
                              onChanged: !choice.selectable
                                  ? null
                                  : (value) => change(() {
                                      if (value == true &&
                                          selected.length < 50) {
                                        selected.add(choice.dramaId);
                                      } else {
                                        selected.remove(choice.dramaId);
                                      }
                                    }),
                            );
                          },
                        ),
                ),
                if (hasGaps)
                  CheckboxListTile(
                    contentPadding: EdgeInsets.zero,
                    value: allowForce,
                    title: const Text('允许缺集强制合并'),
                    subtitle: const Text('跳过缺失集数，按现有分集顺序拼接'),
                    onChanged: (value) =>
                        change(() => allowForce = value == true),
                  ),
                CheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  value: cleanup,
                  title: const Text('完成后删除原分集'),
                  subtitle: const Text('清理时删除原视频文件但保留已下载记录，避免重复下载；默认保留原视频。'),
                  onChanged: (value) => change(() => cleanup = value == true),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: canSubmit
                  ? () => Navigator.pop(
                      context,
                      _requestFrom(picked, cleanup: cleanup),
                    )
                  : null,
              child: Text('加入 ${selected.length} 部'),
            ),
          ],
        );
      },
    ),
  );
}
