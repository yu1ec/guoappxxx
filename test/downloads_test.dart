import 'package:duanju_app/core_bridge.dart';
import 'package:duanju_app/download_picker.dart';
import 'package:duanju_app/models.dart';
import 'package:duanju_app/playback_loader.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fixtures.dart';

class DownloadRepository extends FixtureRepository {
  int localCalls = 0;
  int onlineCalls = 0;
  bool missing = false;

  Episode episode(int number) => Episode({
    'id': '$number',
    'currentEpisode': number,
    'vip': number == 3,
  }, number);

  @override
  Future<PlaybackPlan?> localPlayback(Drama drama, Episode episode) async {
    localCalls++;
    return missing
        ? null
        : const PlaybackPlan(url: '/synthetic/local.mp4', local: true);
  }

  @override
  Future<PlaybackPlan> resolve(
    Drama drama,
    Episode episode, {
    int quality = 0,
    bool adBlock = true,
    int route = 0,
  }) async {
    final plan = await localPlayback(drama, episode);
    if (plan == null) throw AppFailure('本地文件缺失', code: 'local_media');
    return plan;
  }

  @override
  Future<PlaybackPlan> resolveOnline(
    Drama drama,
    Episode episode, {
    int quality = 0,
    bool adBlock = true,
    int route = 0,
  }) async {
    onlineCalls++;
    return const PlaybackPlan(url: 'https://synthetic.test/online.mp4');
  }

  @override
  Future<PlaybackPlan> fallback(PlaybackPlan current) async {
    throw AppFailure('本地视频不应该自动切线');
  }
}

void main() {
  test(
    'local-only loader never falls through to online; explicit online bypasses it',
    () async {
      final repository = DownloadRepository()..missing = true;
      final loader = PlaybackLoader(repository);
      await expectLater(
        loader.load(
          FixtureRepository.free,
          repository.episode(1),
          localOnly: true,
        ),
        throwsA(
          isA<AppFailure>().having(
            (error) => error.code,
            'code',
            'local_media',
          ),
        ),
      );
      expect(repository.onlineCalls, 0);
      final plan = await loader.load(
        FixtureRepository.free,
        repository.episode(1),
        localOnly: true,
        online: true,
      );
      expect(plan!.local, isFalse);
      expect(repository.localCalls, 1);
      expect(repository.onlineCalls, 1);
      await loader.close();
    },
  );

  testWidgets(
    'DownloadPicker embedded mode shows select-all and deselect-all buttons',
    (tester) async {
      final episodes = [
        for (var i = 1; i <= 5; i++)
          Episode({'id': '$i', 'currentEpisode': i, 'vip': false}, i),
      ];
      final detail = DramaDetail(FixtureRepository.free, episodes);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: DownloadPicker(detail: detail, embedded: true)),
        ),
      );
      await tester.pumpAndSettle();

      final selectAll = find.byKey(const ValueKey('download-select-all'));
      final deselectAll = find.byKey(const ValueKey('download-deselect-all'));
      expect(selectAll, findsOneWidget);
      expect(deselectAll, findsOneWidget);
      expect(find.text('全选'), findsOneWidget);
      expect(find.text('取消全选'), findsOneWidget);
      expect(find.text('已选 5 / 5'), findsOneWidget);
      expect(find.text('仅未下载'), findsNothing);
      expect(find.text('仅非 VIP'), findsNothing);
      expect(tester.widget<OutlinedButton>(selectAll).onPressed, isNull);
      expect(tester.widget<OutlinedButton>(deselectAll).onPressed, isNotNull);

      await tester.tap(deselectAll);
      await tester.pump();

      expect(find.text('已选 0 / 5'), findsOneWidget);
      expect(tester.widget<OutlinedButton>(selectAll).onPressed, isNotNull);
      expect(tester.widget<OutlinedButton>(deselectAll).onPressed, isNull);

      await tester.tap(selectAll);
      await tester.pump();

      expect(find.text('已选 5 / 5'), findsOneWidget);
      expect(tester.widget<OutlinedButton>(selectAll).onPressed, isNull);
      expect(tester.widget<OutlinedButton>(deselectAll).onPressed, isNotNull);
    },
  );

  testWidgets(
    'DownloadPicker shows pending and non-VIP filters when applicable',
    (tester) async {
      final episodes = [
        for (var i = 1; i <= 4; i++)
          Episode({'id': '$i', 'currentEpisode': i, 'vip': i == 4}, i),
      ];
      final detail = DramaDetail(FixtureRepository.free, episodes);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: DownloadPicker(
              detail: detail,
              embedded: true,
              completedNumbers: const {1},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('仅未下载'), findsOneWidget);
      expect(find.text('仅非 VIP'), findsOneWidget);
      expect(find.text('已选 2 / 4'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('download-select-pending')));
      await tester.pump();
      expect(find.text('已选 3 / 4'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('download-select-non-vip')));
      await tester.pump();
      expect(find.text('已选 3 / 4'), findsOneWidget);
    },
  );
}
