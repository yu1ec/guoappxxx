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
    expect(downloadCollections(jobs, filter: 'completed').single.jobs.length, 1);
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