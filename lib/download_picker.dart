import 'package:flutter/material.dart';

import 'app_layout.dart';
import 'models.dart';
import 'download_preferences.dart';
import 'episode_browser.dart';

class DownloadSelection {
  const DownloadSelection(
    this.episodes,
    this.quality, {
    this.redownload = false,
  });
  final List<Episode> episodes;
  final int quality;
  final bool redownload;
}

class DownloadPicker extends StatefulWidget {
  const DownloadPicker({
    super.key,
    required this.detail,
    this.preferences = const DownloadPreferences(),
    this.embedded = false,
    this.completedNumbers = const {},
    this.purgedNumbers = const {},
    this.onSubmit,
  });
  final DramaDetail detail;
  final DownloadPreferences preferences;
  final bool embedded;
  final Set<int> completedNumbers;
  final Set<int> purgedNumbers;
  final Future<void> Function(DownloadSelection selection)? onSubmit;

  @override
  State<DownloadPicker> createState() => _DownloadPickerState();
}

class _DownloadPickerState extends State<DownloadPicker> {
  late final _selected = widget.detail.episodes
      .where(
        (episode) =>
            (widget.preferences.includeVip || !episode.vip) &&
            !widget.completedNumbers.contains(episode.number),
      )
      .take(500)
      .map((episode) => episode.number)
      .toSet();
  late int _quality = widget.preferences.quality;
  bool _submitting = false;

  Set<int> get _markedDownloaded => {
    ...widget.completedNumbers,
    ...widget.purgedNumbers,
  };

  void _select(Iterable<Episode> episodes) {
    final choices = episodes.toList();
    setState(() {
      _selected.clear();
      _selected.addAll(choices.take(500).map((episode) => episode.number));
    });
    if (choices.length > 500) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('已选前 500 集；可清空后按分组选择其他集数，或从发现页使用整剧批量下载')),
      );
    }
  }

  void _selectPending() {
    _select(
      widget.detail.episodes.where(
        (episode) => !widget.completedNumbers.contains(episode.number),
      ),
    );
  }

  void _toggle(Episode episode) {
    if (!_selected.contains(episode.number) && _selected.length >= 500) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('一次最多加入 500 集，请分批下载')));
      return;
    }
    setState(() {
      if (!_selected.remove(episode.number)) _selected.add(episode.number);
    });
  }

  Future<DownloadSelection?> _confirmSelection() async {
    final episodes = widget.detail.episodes
        .where((episode) => _selected.contains(episode.number))
        .toList();
    final redownload = episodes
        .where((episode) => widget.completedNumbers.contains(episode.number))
        .toList();
    final fresh = episodes
        .where((episode) => !widget.completedNumbers.contains(episode.number))
        .toList();
    if (redownload.isEmpty) {
      return DownloadSelection(fresh, _quality);
    }
    if (fresh.isEmpty) {
      final accepted = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('强制重新下载？'),
          content: Text('所选 ${redownload.length} 集曾经下载过，将重新下载并覆盖本地记录。'),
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
      if (accepted != true) return null;
      return DownloadSelection(redownload, _quality, redownload: true);
    }
    final choice = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('包含已下载集数'),
        content: Text(
          '已选 ${episodes.length} 集中有 ${redownload.length} 集曾经下载过。\n'
          '可仅下载未下载的 ${fresh.length} 集，或全部重新下载。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, 'cancel'),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, 'fresh'),
            child: Text('仅下载新集 · ${fresh.length}'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, 'all'),
            child: Text('全部重新下载 · ${episodes.length}'),
          ),
        ],
      ),
    );
    return switch (choice) {
      'fresh' => DownloadSelection(fresh, _quality),
      'all' => DownloadSelection(episodes, _quality, redownload: true),
      _ => null,
    };
  }

  Future<void> _submit() async {
    if (_selected.isEmpty || _submitting) return;
    final selection = await _confirmSelection();
    if (selection == null || selection.episodes.isEmpty) return;
    if (widget.onSubmit == null) {
      if (mounted) Navigator.pop(context, selection);
      return;
    }
    setState(() => _submitting = true);
    try {
      await widget.onSubmit!(selection);
      if (mounted) setState(() => _selected.clear());
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(error.toString())));
      }
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final episodes = widget.detail.episodes;
    final colors = Theme.of(context).colorScheme;
    final television = AppLayout.isTelevision(context);
    final allSelected =
        episodes.isNotEmpty &&
        episodes.take(500).every((episode) => _selected.contains(episode.number));
    final hasAnyVip = episodes.any((episode) => episode.vip);
    final hasCompleted = widget.completedNumbers.isNotEmpty;
    final hasVip = episodes.any(
      (episode) => episode.vip && _selected.contains(episode.number),
    );
    final actionButtonStyle = television
        ? null
        : OutlinedButton.styleFrom(
            minimumSize: const Size(0, 32),
            padding: const EdgeInsets.symmetric(horizontal: 10),
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            visualDensity: VisualDensity.compact,
            textStyle: const TextStyle(fontSize: 13),
            side: BorderSide(color: colors.outlineVariant),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(8),
            ),
          );
    final content = SafeArea(
      top: false,
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 1000),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: EdgeInsets.fromLTRB(
                  widget.embedded ? 10 : 18,
                  widget.embedded ? 6 : 8,
                  widget.embedded ? 10 : 18,
                  0,
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        widget.embedded ? '下载选集' : widget.detail.drama.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.titleMedium
                            ?.copyWith(fontWeight: FontWeight.w700),
                      ),
                    ),
                    Text(
                      '已选 ${_selected.length} / ${episodes.length}',
                      style: TextStyle(
                        color: colors.onSurfaceVariant,
                        fontSize: 12,
                      ),
                    ),
                  ],
                ),
              ),
              Padding(
                padding: EdgeInsets.fromLTRB(
                  widget.embedded ? 10 : 18,
                  8,
                  widget.embedded ? 10 : 18,
                  6,
                ),
                child: Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    OutlinedButton(
                      key: const ValueKey('download-select-all'),
                      style: actionButtonStyle,
                      onPressed: _submitting || episodes.isEmpty || allSelected
                          ? null
                          : () => _select(episodes),
                      child: const Text('全选'),
                    ),
                    OutlinedButton(
                      key: const ValueKey('download-deselect-all'),
                      style: actionButtonStyle,
                      onPressed: _submitting || _selected.isEmpty
                          ? null
                          : () => setState(() => _selected.clear()),
                      child: const Text('取消全选'),
                    ),
                    if (hasCompleted)
                      OutlinedButton(
                        key: const ValueKey('download-select-pending'),
                        style: actionButtonStyle,
                        onPressed: _submitting ? null : _selectPending,
                        child: const Text('仅未下载'),
                      ),
                    if (hasAnyVip)
                      OutlinedButton(
                        key: const ValueKey('download-select-non-vip'),
                        style: actionButtonStyle,
                        onPressed: _submitting
                            ? null
                            : () => _select(
                                episodes.where((episode) => !episode.vip),
                              ),
                        child: const Text('仅非 VIP'),
                      ),
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          '画质',
                          style: TextStyle(
                            color: colors.onSurfaceVariant,
                            fontSize: 13,
                          ),
                        ),
                        const SizedBox(width: 6),
                        DropdownButton<int>(
                          key: const ValueKey('download-quality'),
                          value: _quality,
                          isDense: !television,
                          onChanged: _submitting
                              ? null
                              : (value) =>
                                    setState(() => _quality = value ?? 0),
                          items: [
                            const DropdownMenuItem(
                              value: 0,
                              child: Text('自动 · 高清'),
                            ),
                            for (final quality in [1080, 720, 480])
                              DropdownMenuItem(
                                value: quality,
                                child: Text('${quality}P'),
                              ),
                          ],
                        ),
                      ],
                    ),
                  ],
                ),
              ),
              Padding(
                padding: EdgeInsets.symmetric(
                  horizontal: widget.embedded ? 10 : 18,
                ),
                child: Text(
                  widget.completedNumbers.isEmpty
                      ? '保存源站原始视频；指定画质不可用时自动使用可用版本。'
                      : '圆点表示已有下载记录（含已清理原视频）；默认只勾选未下载集数。',
                  style: TextStyle(
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                    fontSize: 12,
                  ),
                ),
              ),
              if (hasVip)
                Padding(
                  padding: EdgeInsets.fromLTRB(
                    widget.embedded ? 10 : 18,
                    6,
                    widget.embedded ? 10 : 18,
                    0,
                  ),
                  child: Text(
                    '已选 VIP 集可能只能下载试看内容。',
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.tertiary,
                      fontSize: 12,
                    ),
                  ),
                ),
              Expanded(
                child: EpisodeBrowser(
                  episodes: episodes,
                  selectedNumbers: _selected,
                  downloadedNumbers: _markedDownloaded,
                  keyPrefix: 'download-episode',
                  compact: widget.embedded,
                  onSelected: (index) => _toggle(episodes[index]),
                ),
              ),
              Padding(
                padding: EdgeInsets.fromLTRB(
                  widget.embedded ? 10 : 18,
                  0,
                  widget.embedded ? 10 : 18,
                  widget.embedded ? 8 : 16,
                ),
                child: FilledButton.icon(
                  key: const ValueKey('enqueue-downloads'),
                  onPressed: _selected.isEmpty || _submitting ? null : _submit,
                  icon: _submitting
                      ? const SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.download_rounded),
                  label: Text(
                    _submitting ? '正在加入下载…' : '加入下载 · ${_selected.length} 集',
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
    if (widget.embedded) {
      return ColoredBox(
        color: Theme.of(context).colorScheme.surface,
        child: content,
      );
    }
    return Scaffold(
      appBar: AppBar(
        title: const Text('下载选集'),
        automaticallyImplyLeading: true,
      ),
      body: content,
    );
  }
}