import 'package:duanju_app/core_bridge.dart';
import 'package:duanju_app/download_collections.dart';
import 'package:duanju_app/media_library.dart';
import 'package:duanju_app/media_pipeline.dart';
import 'package:duanju_app/models.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fixtures.dart';

MediaProbe _probe() => MediaProbe({
  'format': {'duration': '4'},
  'streams': [
    {
      'codec_type': 'video',
      'codec_name': 'h264',
      'width': 320,
      'height': 180,
      'pix_fmt': 'yuv420p',
      'sample_aspect_ratio': '1:1',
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

DownloadJob _job(
  int number, {
  bool purged = false,
  bool archived = false,
  Drama? drama,
  int created = 0,
}) => DownloadJob(
  id: 'job-$number',
  drama: drama ?? FixtureRepository.free,
  episode: Episode({'id': '$number', 'currentEpisode': number}, number),
  state: 'completed',
  mediaPurged: purged,
  archived: archived || purged,
  created: created == 0 ? number : created,
);

void main() {
  test('download collections keep purged receipts in default list', () {
    final jobs = [_job(1), _job(2, purged: true)];
    final all = downloadCollections(jobs);
    expect(all.single.jobs.length, 2);
    expect(downloadCollections(jobs, filter: 'purged').single.jobs.length, 1);
    expect(downloadCollections([_job(1, archived: true)]).isEmpty, isTrue);
  });

  test('download collection purged stats and sorting', () {
    final jobs = [_job(1, purged: true), _job(2, purged: true)];
    final collection = downloadCollections(jobs).single;
    expect(collection.purged, 2);
    expect(collection.allPurged, isTrue);
    expect(collection.maxEpisode, 2);

    final dramaA = Drama.fromJson({
      ...FixtureRepository.free.toJson(),
      'id': 'drama-a',
    });
    final dramaB = Drama.fromJson({
      ...FixtureRepository.free.toJson(),
      'id': 'drama-b',
    });
    final mixed = [
      _job(1, drama: dramaB, created: 100),
      _job(1, purged: true, drama: dramaA, created: 200),
    ];
    final ordered = downloadCollections(mixed);
    expect(ordered.first.drama.id, 'drama-b');
    expect(ordered.last.allPurged, isTrue);
  });

  test('completed filter excludes purged local media', () {
    final jobs = [_job(1), _job(2, purged: true)];
    expect(
      downloadCollections(jobs, filter: 'completed').single.jobs.length,
      1,
    );
  });

  test('DownloadJob.hasLocalMedia excludes purged receipts', () {
    expect(_job(1).hasLocalMedia, isTrue);
    expect(_job(2, purged: true).hasLocalMedia, isFalse);
    expect(_job(2, purged: true).completed, isTrue);
  });

  test('mergedOutputFileName matches fixture drama title', () {
    expect(
      mergedOutputFileName(FixtureRepository.free.title),
      '${FixtureRepository.free.title}.mkv',
    );
  });

  test('gap helpers describe skipped episodes and allow a forced merge', () {
    final jobs = [_job(1), _job(2), _job(4)];
    expect(missingMergeEpisodes(jobs), [3]);
    expect(
      () => continuousMergeJobs(jobs),
      throwsA(
        isA<AppFailure>().having(
          (error) => error.message,
          'message',
          contains('缺少第 3 集'),
        ),
      ),
    );
    expect(
      continuousMergeJobs(
        jobs,
        allowGaps: true,
      ).map((job) => job.episode.number),
      [1, 2, 4],
    );
    expect(mergeEpisodesSummary([1, 2, 4]), '第 1–4 集（共 3 集，含缺集）');
    expect(mergeEpisodesSummary([1, 2, 3]), '第 1–3 集');

    final base = LocalMediaItem(
      id: 'merged-1',
      drama: FixtureRepository.free,
      file: 'library/merged-1/full.mkv',
      kind: 'merged',
      episodes: [1, 2, 4],
      duration: 90,
      bytes: 1000,
      created: DateTime(2024),
      decodeVerified: true,
    );
    final tail = [_job(6), _job(7)];
    expect(
      jobsAfterBase(base, [...tail, _job(4)]).map((job) => job.episode.number),
      [6, 7],
    );
    expect(missingAppendEpisodes(base, tail), [5]);
    expect(() => continuousAppendJobs(base, tail), throwsA(isA<AppFailure>()));
    expect(
      continuousAppendJobs(
        base,
        tail,
        allowGaps: true,
      ).map((job) => job.episode.number),
      [6, 7],
    );
    expect(
      contiguousJobsAfter(base, [
        _job(5),
        _job(6),
        _job(8),
      ]).map((job) => job.episode.number),
      [5, 6],
    );
  });

  test(
    'merge queue accepts a gapped base followed by a continuous episode',
    () {
      final drama = FixtureRepository.free.toJson();
      MergeQueueJob read(Map<String, dynamic> extra) => MergeQueueJob.fromJson({
        'id': 'queue-1',
        'owner': 'default',
        'drama': drama,
        'created': '2024-01-01T00:00:00.000',
        'state': 'queued',
        'versions': {'job-5': 'v'},
        ...extra,
      });
      expect(
        () => read({
          'jobIds': ['job-1', 'job-3'],
          'episodes': [1, 3],
          'versions': {'job-1': 'v', 'job-3': 'v'},
        }),
        throwsFormatException,
      );
      final forced = read({
        'jobIds': ['job-1', 'job-3'],
        'episodes': [1, 3],
        'versions': {'job-1': 'v', 'job-3': 'v'},
        'allowGaps': true,
      });
      expect(forced.allowGaps, isTrue);
      expect(MergeQueueJob.fromJson(forced.toJson()).episodes, [1, 3]);

      final continued = read({
        'jobIds': ['job-5'],
        'episodes': [1, 2, 4, 5],
        'baseItemId': 'merged-1',
        'baseVersion': '1-v',
        'baseEpisodes': [1, 2, 4],
      });
      expect(continued.allowGaps, isFalse);
      expect(continued.append, isTrue);
      expect(
        () => read({
          'jobIds': ['job-6'],
          'episodes': [1, 2, 4, 6],
          'versions': {'job-6': 'v'},
          'baseItemId': 'merged-1',
          'baseVersion': '1-v',
          'baseEpisodes': [1, 2, 4],
        }),
        throwsFormatException,
      );
      final forcedAppend = read({
        'jobIds': ['job-6'],
        'episodes': [1, 2, 4, 6],
        'versions': {'job-6': 'v'},
        'baseItemId': 'merged-1',
        'baseVersion': '1-v',
        'baseEpisodes': [1, 2, 4],
        'allowGaps': true,
      });
      expect(forcedAppend.allowGaps, isTrue);
      expect(forcedAppend.episodes, [1, 2, 4, 6]);
    },
  );

  test('contiguousJobsAfter picks tail segments', () {
    final base = LocalMediaItem(
      id: 'merged-1',
      drama: FixtureRepository.free,
      file: 'library/merged-1/full.mkv',
      kind: 'merged',
      episodes: [1, 2, 3],
      duration: 90,
      bytes: 1000,
      created: DateTime(2024),
      decodeVerified: true,
    );
    final jobs = [_job(4), _job(5), _job(7)];
    final tail = contiguousJobsAfter(base, jobs);
    expect(tail.map((job) => job.episode.number).toList(), [4, 5]);
  });

  test('MergePlan.createForAppend keeps base video untouched', () {
    final base = _probe();
    final additions = [_probe(), _probe()];
    final plan = MergePlan.createForAppend(base, additions);
    expect(plan.videoChanges.first, isFalse);
    expect(plan.videoChanges.length, additions.length + 1);
  });
}
