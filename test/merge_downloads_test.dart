import 'dart:async';
import 'dart:io';

import 'package:duanju_app/download_collections.dart';
import 'package:duanju_app/downloads_screen.dart';
import 'package:duanju_app/local_media_screen.dart';
import 'package:duanju_app/media_library.dart';
import 'package:duanju_app/media_pipeline.dart';
import 'package:duanju_app/merge_queue_screen.dart';
import 'package:duanju_app/models.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as path;
import 'package:shared_preferences/shared_preferences.dart';

import 'fixtures.dart';

class _DownloadRepository extends FixtureRepository {
  _DownloadRepository(this.root, this.jobs);
  final String root;
  final List<DownloadJob> jobs;
  final Map<String, String> files = {};
  Completer<List<DownloadJob>>? nextDownloadsGate;
  int downloadsCalls = 0;

  @override
  bool get supportsDownloads => true;
  @override
  Future<String> downloadDirectory() async => root;
  @override
  Future<List<DownloadJob>> downloads() async {
    downloadsCalls++;
    final gate = nextDownloadsGate;
    if (gate != null) {
      nextDownloadsGate = null;
      return gate.future;
    }
    return List<DownloadJob>.of(jobs);
  }

  @override
  Future<PlaybackPlan?> localPlayback(Drama drama, Episode episode) async {
    final file = files['${drama.id}-${episode.number}'];
    if (file == null) return null;
    return PlaybackPlan(
      url: file,
      headers: const {},
      session: '',
      local: true,
    );
  }

  @override
  Future<DownloadBatchResult> controlDownloadBatch(
    String command,
    List<String> ids, {
    Map<String, String> expectedVersions = const {},
  }) async {
    if (command != 'purgeMedia') {
      return super.controlDownloadBatch(
        command,
        ids,
        expectedVersions: expectedVersions,
      );
    }
    final completed = <String>[];
    for (final id in ids) {
      final index = jobs.indexWhere((job) => job.id == id);
      if (index < 0) continue;
      final job = jobs[index];
      jobs[index] = DownloadJob(
        id: job.id,
        drama: job.drama,
        episode: job.episode,
        state: 'completed',
        progress: 1,
        bytes: 0,
        total: 0,
        archived: true,
        mediaPurged: true,
        revision: job.revision + 1,
        created: job.created,
      );
      files.remove(id);
      completed.add(id);
    }
    return DownloadBatchResult(completed: completed);
  }
}

class _FakeMergeExecutor extends MediaExecutor {
  @override
  Future<MediaProbe> probe(String input, {String decryptionKey = ''}) async {
    final isMerged = input.contains('merged-') || input.contains('full');
    return MediaProbe({
      'format': {'duration': isMerged ? '8.0' : '4.0'},
      'streams': [
        {
          'codec_type': 'video',
          'codec_name': 'h264',
          'width': 320,
          'height': 180,
          'pix_fmt': 'yuv420p',
          'sample_aspect_ratio': '1:1',
          'avg_frame_rate': '30/1',
        },
        {
          'codec_type': 'audio',
          'codec_name': 'aac',
          'sample_rate': '44100',
          'channels': 2,
          'channel_layout': 'stereo',
        },
      ],
    });
  }

  @override
  Future<void> run(
    List<String> arguments, {
    double duration = 0,
    void Function(double)? progress,
  }) async {
    final output = arguments.last;
    if (output != '-' && !output.startsWith('-')) {
      final file = File(output);
      await file.parent.create(recursive: true);
      await file.writeAsBytes(List<int>.filled(64, 1), flush: true);
    }
    progress?.call(1);
  }

  @override
  Future<void> cancel() async {}
}

DownloadJob _job(Drama drama, int number, {int bytes = 1024}) => DownloadJob(
  id: '${drama.id}-$number',
  drama: drama,
  episode: Episode({'id': '$number', 'currentEpisode': number}, number),
  state: 'completed',
  progress: 1,
  bytes: bytes,
  total: bytes,
  created: number,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('download collections can force-merge a drama with a gap', (
    tester,
  ) async {
    final directory = (await tester.runAsync(
      () => Directory.systemTemp.createTemp('zgj-merge-ui-'),
    ))!;
    addTearDown(() async {
      if (await directory.exists()) await directory.delete(recursive: true);
    });
    SharedPreferences.setMockInitialValues({});
    final store = testStore(await SharedPreferences.getInstance());
    addTearDown(store.dispose);
    const other = Drama(
      id: 'hongguo:101',
      source: 'hongguo',
      title: '第二部',
      episodes: 2,
    );
    final repository = _DownloadRepository(directory.path, [
      _job(FixtureRepository.free, 1),
      _job(FixtureRepository.free, 2),
      _job(FixtureRepository.free, 4),
      _job(other, 1),
      _job(other, 2),
    ]);
    await tester.binding.setSurfaceSize(const Size(1200, 1600));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        home: DownloadsScreen(repository: repository, store: store),
      ),
    );
    await tester.pump();
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
    await tester.pump();

    expect(find.byKey(const ValueKey('download-merge-queue')), findsOneWidget);
    expect(find.byTooltip('本地媒体'), findsOneWidget);
    expect(find.byTooltip('本地媒体与合并'), findsNothing);

    await tester.tap(find.byTooltip('多选下载任务'));
    await tester.pump();
    expect(find.text('合并'), findsOneWidget);
    await tester.tap(find.byTooltip('退出多选'));
    await tester.pump();

    await tester.tap(find.byTooltip('测试短剧 · 合集操作'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('合并本合集'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  testWidgets('force merge dialog names missing episodes', (tester) async {
    const other = Drama(
      id: 'hongguo:101',
      source: 'hongguo',
      title: '第二部',
      episodes: 2,
    );
    final choices = mergeDramaChoices(
      groups: {
        FixtureRepository.free.id: [
          _job(FixtureRepository.free, 1),
          _job(FixtureRepository.free, 2),
          _job(FixtureRepository.free, 4),
        ],
        other.id: [_job(other, 1), _job(other, 2)],
      },
      mergedByDrama: const {},
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => Column(
              children: [
                TextButton(
                  onPressed: () =>
                      showMergeEnqueueDialog(context, choices: [choices.first]),
                  child: const Text('单部'),
                ),
                TextButton(
                  onPressed: () => showMergeEnqueueDialog(
                    context,
                    choices: choices,
                    preselect: true,
                  ),
                  child: const Text('多部'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('单部'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.textContaining('缺少第 3 集'), findsOneWidget);
    expect(find.text('强制合并'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    await tester.tap(find.text('多部'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('允许缺集强制合并'), findsOneWidget);
    expect(find.text('加入 2 部'), findsOneWidget);
    expect(
      tester
          .widget<FilledButton>(find.widgetWithText(FilledButton, '加入 2 部'))
          .onPressed,
      isNull,
    );
    await tester.tap(find.text('允许缺集强制合并'));
    await tester.pump();
    expect(
      tester
          .widget<FilledButton>(find.widgetWithText(FilledButton, '加入 2 部'))
          .onPressed,
      isNotNull,
    );
  });

  testWidgets('local media no longer starts a merge', (tester) async {
    final directory = (await tester.runAsync(
      () => Directory.systemTemp.createTemp('zgj-local-merge-ui-'),
    ))!;
    addTearDown(() async {
      if (await directory.exists()) await directory.delete(recursive: true);
    });
    SharedPreferences.setMockInitialValues({});
    final store = testStore(await SharedPreferences.getInstance());
    addTearDown(store.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: LocalMediaScreen(
          repository: _DownloadRepository(directory.path, const []),
          store: store,
        ),
      ),
    );
    await tester.pump();
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 200)),
    );
    await tester.pump();
    expect(find.text('合并已下载分集'), findsNothing);
    expect(find.textContaining('下载合集'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'downloads screen updates immediately after merge cleanup without waiting for poll timer',
    (tester) async {
      final directory = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('zgj-merge-cleanup-live-'),
      ))!;
      addTearDown(() async {
        MediaLibrary.current = null;
        if (await directory.exists()) await directory.delete(recursive: true);
      });
      SharedPreferences.setMockInitialValues({});
      final store = testStore(await SharedPreferences.getInstance());
      addTearDown(store.dispose);

      final jobs = [
        _job(FixtureRepository.free, 1, bytes: 2048),
        _job(FixtureRepository.free, 2, bytes: 2048),
      ];
      final repository = _DownloadRepository(directory.path, jobs);
      await tester.runAsync(() async {
        for (final job in jobs) {
          final file = File(path.join(directory.path, '${job.episode.number}.mp4'));
          await file.writeAsBytes(List<int>.filled(32, 7), flush: true);
          repository.files[job.id] = file.path;
        }
      });

      final library = MediaLibrary(
        repository,
        store,
        executor: _FakeMergeExecutor(),
      );
      MediaLibrary.current = library;
      addTearDown(() {
        if (MediaLibrary.current == library) MediaLibrary.current = null;
        library.dispose();
      });

      await tester.binding.setSurfaceSize(const Size(1200, 1600));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        MaterialApp(
          home: DownloadsScreen(repository: repository, store: store),
        ),
      );
      await tester.pump();
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pump();

      // Expand drama collection to verify both collection and episode rows update.
      await tester.tap(find.text('测试短剧'));
      await tester.pump();
      expect(find.textContaining('已下载 · 2.0 KB'), findsNWidgets(2));
      expect(find.textContaining('原视频已清理'), findsNothing);

      // Run a merge with cleanup: true and wait for merge queue completion.
      await tester.runAsync(() async {
        await library.merges.enqueueBatch(
          groups: [jobs],
          cleanup: true,
        );
        final deadline = DateTime.now().add(const Duration(seconds: 5));
        while (DateTime.now().isBefore(deadline)) {
          final item = library.merges.items.firstOrNull;
          if (item != null && !item.active) break;
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        // Let the synchronous downloadsRevision listener's refresh finish.
        await Future<void>.delayed(const Duration(milliseconds: 30));
      });

      // Pump ONLY a single frame (0ms elapsed — 2s periodic timer has NOT fired).
      await tester.pump();

      expect(
        library.merges.items.single.state,
        'completed',
        reason: library.merges.items.single.error,
      );
      expect(library.downloadsRevision, greaterThan(0));
      expect(
        find.textContaining('原视频已清理 · 已记为已下载（防重复下载）'),
        findsNWidgets(2),
      );
      expect(find.byIcon(Icons.inventory_2_outlined), findsNWidgets(3));

      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    },
  );

  testWidgets(
    'downloads screen does not lose cleanup update while an older poll is in flight',
    (tester) async {
      final directory = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('zgj-merge-race-'),
      ))!;
      addTearDown(() async {
        MediaLibrary.current = null;
        if (await directory.exists()) await directory.delete(recursive: true);
      });
      SharedPreferences.setMockInitialValues({});
      final store = testStore(await SharedPreferences.getInstance());
      addTearDown(store.dispose);

      final initial = [
        _job(FixtureRepository.free, 1, bytes: 4096),
        _job(FixtureRepository.free, 2, bytes: 4096),
      ];
      final repository = _DownloadRepository(directory.path, initial);
      final library = MediaLibrary(
        repository,
        store,
        executor: _FakeMergeExecutor(),
      );
      MediaLibrary.current = library;
      addTearDown(() {
        if (MediaLibrary.current == library) MediaLibrary.current = null;
        library.dispose();
      });

      await tester.binding.setSurfaceSize(const Size(1200, 1600));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        MaterialApp(
          home: DownloadsScreen(repository: repository, store: store),
        ),
      );
      await tester.pump();
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 30)),
      );
      await tester.pump();
      expect(find.textContaining('2/2 集已下载'), findsOneWidget);

      // Hold the next periodic poll in flight with stale pre-purge jobs.
      final stalePoll = Completer<List<DownloadJob>>();
      repository.nextDownloadsGate = stalePoll;
      await tester.pump(const Duration(seconds: 2));

      // While stalePoll is still running, purgeMedia finishes and notifies.
      await repository.controlDownloadBatch(
        'purgeMedia',
        initial.map((job) => job.id).toList(),
      );
      library.notifyDownloadsChanged();

      // Complete stalePoll with the old pre-purge snapshot.
      stalePoll.complete(List<DownloadJob>.of(initial));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pump();

      // The queued follow-up refresh must have fetched the post-purge state.
      expect(find.textContaining('原视频已清理'), findsOneWidget);

      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    },
  );
}
