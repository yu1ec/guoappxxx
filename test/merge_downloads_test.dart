import 'dart:io';

import 'package:duanju_app/downloads_screen.dart';
import 'package:duanju_app/local_media_screen.dart';
import 'package:duanju_app/merge_queue_screen.dart';
import 'package:duanju_app/models.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'fixtures.dart';

class _DownloadRepository extends FixtureRepository {
  _DownloadRepository(this.root, this.jobs);
  final String root;
  final List<DownloadJob> jobs;
  @override
  bool get supportsDownloads => true;
  @override
  Future<String> downloadDirectory() async => root;
  @override
  Future<List<DownloadJob>> downloads() async => jobs;
}

DownloadJob _job(Drama drama, int number) => DownloadJob(
  id: '${drama.id}-$number',
  drama: drama,
  episode: Episode({'id': '$number', 'currentEpisode': number}, number),
  state: 'completed',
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
}
