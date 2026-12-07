import 'dart:async';

import 'package:flutter/foundation.dart';

import 'core_bridge.dart';
import 'media_library.dart';
import 'models.dart';

/// A live projection of persisted download receipts, not a second local cache.
///
/// Match the native queue's identity: source-qualified series ID + episode
/// number. Providers give separate series IDs to seasons; neither titles nor
/// signed/expiring media URLs are identities. This also recognizes legacy jobs
/// whose chapter IDs were absent or have changed after refreshing a source.
class PlaybackDownloads extends ChangeNotifier {
  PlaybackDownloads(this.repository, this.drama, {this.allowed})
    : _library = MediaLibrary.current {
    final library = _library;
    if (library != null) {
      _observedDownloadsRevision = library.downloadsRevision;
      library.addListener(_libraryChanged);
    }
    unawaited(refresh());
    _timer = Timer.periodic(const Duration(seconds: 2), (_) => refresh());
  }

  final AppRepository repository;
  final Drama drama;
  final bool Function()? allowed;
  final MediaLibrary? _library;
  int _observedDownloadsRevision = 0;
  Timer? _timer;
  bool _disposed = false;
  bool _refreshing = false;
  bool _refreshPending = false;
  Set<int> _completed = const {}, _purged = const {};
  Set<int> get completed => _completed;
  Set<int> get purged => _purged;

  void _libraryChanged() {
    final library = _library;
    if (_disposed || library == null) return;
    if (library.downloadsRevision != _observedDownloadsRevision) {
      _observedDownloadsRevision = library.downloadsRevision;
      unawaited(refresh(force: true));
    }
  }

  Future<void> refresh({bool force = false}) async {
    if (_disposed) return;
    if (_refreshing) {
      if (force) _refreshPending = true;
      return;
    }
    _refreshing = true;
    try {
      do {
        _refreshPending = false;
        final jobs = repository.supportsDownloads && (allowed?.call() ?? true)
            ? await repository.downloads()
            : const <DownloadJob>[];
        if (_disposed) return;
        final dramaJobs = (allowed?.call() ?? true)
            ? jobs.where(
                (job) =>
                    job.drama.id == drama.id && job.drama.source == drama.source,
              )
            : const <DownloadJob>[];
        final completed = dramaJobs
            .where((job) => job.completed)
            .map((job) => job.episode.number)
            .toSet();
        final purged = dramaJobs
            .where((job) => job.mediaPurged)
            .map((job) => job.episode.number)
            .toSet();
        if (!setEquals(completed, _completed) || !setEquals(purged, _purged)) {
          _completed = Set.unmodifiable(completed);
          _purged = Set.unmodifiable(purged);
          notifyListeners();
        }
      } while (_refreshPending && !_disposed);
    } catch (_) {
      // A transient core/poll error is not proof the user deleted a receipt.
    } finally {
      _refreshing = false;
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _timer?.cancel();
    _library?.removeListener(_libraryChanged);
    super.dispose();
  }
}
