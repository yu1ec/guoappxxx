import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as path;
import 'package:duanju_app/local_store.dart';
import 'package:duanju_app/media_library.dart';
import 'package:duanju_app/media_pipeline.dart';
import 'package:duanju_app/models.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'fixtures.dart';

class StubMediaExecutor implements MediaExecutor {
  final commands = <List<String>>[];

  @override
  Future<MediaProbe> probe(String file) async => fixtureProbe();

  @override
  Future<void> run(
    List<String> arguments, {
    double duration = 0,
    void Function(double)? progress,
  }) async {
    commands.add(List<String>.from(arguments));
    await File(arguments.last).writeAsBytes(List<int>.filled(4096, 7));
    progress?.call(1);
  }

  @override
  Future<void> cancel() async {}
}

class DurationMediaExecutor implements MediaExecutor {
  DurationMediaExecutor({this.defaultDuration = 4});

  final commands = <List<String>>[];
  final fileDurations = <String, double>{};
  final double defaultDuration;

  @override
  Future<MediaProbe> probe(String file) async {
    final duration = fileDurations[file] ?? defaultDuration;
    return MediaProbe({
      'format': {'duration': '$duration'},
      'streams': fixtureProbe().streams
          .map((stream) => Map<String, dynamic>.from(stream))
          .toList(),
    });
  }

  @override
  Future<void> run(
    List<String> arguments, {
    double duration = 0,
    void Function(double)? progress,
  }) async {
    commands.add(List<String>.from(arguments));
    final output = arguments.last;
    if (output != '-') {
      await File(output).writeAsBytes(List<int>.filled(4096, 7));
      if (duration > 0) {
        fileDurations[output] = duration;
      } else {
        fileDurations.putIfAbsent(output, () => defaultDuration);
      }
    }
    progress?.call(1);
  }

  @override
  Future<void> cancel() async {}
}

Future<void> waitForMergeQueue(MediaLibrary library) async {
  for (var attempt = 0; attempt < 600; attempt++) {
    await Future<void>.delayed(const Duration(milliseconds: 50));
    final jobs = library.merges.items;
    if (jobs.any((job) => job.state == 'failed')) {
      throw StateError(
        jobs.map((job) => '${job.state}: ${job.error}').join('\n'),
      );
    }
    if (!library.busy &&
        !library.merges.running &&
        jobs.isNotEmpty &&
        jobs.every(
          (job) => job.state == 'completed' || job.state == 'cancelled',
        )) {
      return;
    }
  }
  throw StateError(
    '合并队列未在预期时间内完成 ${library.merges.items.map((job) => '${job.state} ${job.error}').join('; ')} ${library.error}',
  );
}

class ProcessMediaExecutor implements MediaExecutor {
  final commands = <List<String>>[];
  Process? _process;

  @override
  Future<MediaProbe> probe(String file) async {
    final result = await Process.run('ffprobe', [
      '-v',
      'error',
      '-show_format',
      '-show_streams',
      '-show_data_hash',
      'sha256',
      '-of',
      'json',
      file,
    ]);
    if (result.exitCode != 0) throw StateError(result.stderr.toString());
    return MediaProbe(
      jsonDecode(result.stdout as String) as Map<String, dynamic>,
    );
  }

  @override
  Future<void> run(
    List<String> arguments, {
    double duration = 0,
    void Function(double)? progress,
  }) async {
    commands.add(List.from(arguments));
    final process = await Process.start('ffmpeg', [
      '-v',
      'error',
      '-y',
      '-protocol_whitelist',
      'file,crypto,data',
      ...arguments,
    ]);
    _process = process;
    final stdout = utf8.decoder.bind(process.stdout).join();
    final stderr = utf8.decoder.bind(process.stderr).join();
    final code = await process.exitCode;
    await stdout;
    final errors = await stderr;
    _process = null;
    if (code != 0) throw StateError(errors);
    progress?.call(1);
  }

  @override
  Future<void> cancel() async {
    _process?.kill();
  }
}

class FileRepository extends FixtureRepository {
  FileRepository(this.root, this.files, this.jobs);
  final String root;
  final List<String> files;
  final List<DownloadJob> jobs;
  bool leased = false;
  final finalized = <String>[];
  void Function(String jobId)? finalizeHook;
  void Function()? onLocalPlayback;
  @override
  Future<String> downloadDirectory() async => root;
  @override
  Future<int> workLease(String id, String command) async {
    if (command == 'start') {
      if (leased) throw StateError('leased');
      leased = true;
    } else if (command == 'end') {
      leased = false;
    }
    return leased ? 1 : 0;
  }

  @override
  Future<List<DownloadJob>> downloads() async => jobs;
  @override
  Future<void> finalizeStreamDownload(String jobId) async {
    finalized.add(jobId);
    finalizeHook?.call(jobId);
  }

  @override
  Future<PlaybackPlan?> localPlayback(Drama drama, Episode episode) async {
    onLocalPlayback?.call();
    return PlaybackPlan(
      url: files[episode.number - 1],
      local: true,
      decryptionKey: episode.number == 3
          ? '00112233445566778899aabbccddeeff'
          : '',
    );
  }
}

MediaProbe fixtureProbe({
  String codec = 'h264',
  int width = 320,
  String audio = 'aac',
  int rate = 44100,
}) => MediaProbe({
  'format': {'duration': '4'},
  'streams': [
    {
      'codec_type': 'video',
      'codec_name': codec,
      'width': width,
      'height': 180,
      'pix_fmt': 'yuv420p',
      'sample_aspect_ratio': '1:1',
    },
    if (audio.isNotEmpty)
      {
        'codec_type': 'audio',
        'codec_name': audio,
        'sample_rate': '$rate',
        'channels': 2,
        'channel_layout': 'stereo',
      },
  ],
});

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'merge retains every matching video and normalizes only the minority',
    () {
      final plan = MergePlan.create([
        fixtureProbe(),
        fixtureProbe(),
        fixtureProbe(codec: 'hevc', width: 640),
      ]);
      expect(plan.videoTranscodes, 1);
      expect(plan.audioTranscodes, 0);
      expect(plan.video.videoCodec, 'h264');
      final audioOnly = MergePlan.create([
        fixtureProbe(),
        fixtureProbe(),
        fixtureProbe(rate: 48000),
      ]);
      expect(audioOnly.videoTranscodes, 0);
      expect(audioOnly.audioTranscodes, 3);
      final identical = MergePlan.create([fixtureProbe(), fixtureProbe()]);
      expect(identical.videoTranscodes, 0);
      expect(identical.audioTranscodes, 0);
    },
  );

  test('mergedOutputFileName uses safe drama title with mkv suffix', () {
    expect(mergedOutputFileName('霸道总裁'), '霸道总裁.mkv');
    expect(mergedOutputFileName('甲:乙*?'), '甲_乙__.mkv');
    expect(mergedOutputFileName('   '), '短剧.mkv');
    expect(mergedOutputFileName('...'), '短剧.mkv');
    final truncated = mergedOutputFileName('${'剧' * 59}.结尾');
    expect(truncated, endsWith('.mkv'));
    expect(truncated.substring(0, truncated.length - 4), isNot(endsWith('.')));
    expect(truncated.substring(0, truncated.length - 4), isNot(endsWith(' ')));
  });

  test('merge stores merged file under drama title instead of full.mkv', () async {
    final directory = await Directory.systemTemp.createTemp('zgj-merge-title-');
    SharedPreferences.setMockInitialValues({});
    final store = LocalStore(await SharedPreferences.getInstance());
    const drama = Drama(
      id: 'hongguo:merge-title',
      source: 'hongguo',
      title: '合并剧名测试',
      episodes: 3,
    );
    final jobs = [
      for (var i = 0; i < 2; i++)
        DownloadJob(
          id: 'merge-title-$i',
          drama: drama,
          episode: Episode({'id': '$i', 'currentEpisode': i + 1}, i + 1),
          state: 'completed',
          created: i + 1,
        ),
    ];
    final files = <String>[];
    for (var i = 0; i < 2; i++) {
      final file = File('${directory.path}/source-$i.mkv');
      await file.writeAsBytes(List<int>.filled(128, i + 1));
      files.add(file.path);
    }
    final repository = FileRepository(directory.path, files, jobs);
    final executor = DurationMediaExecutor();
    final library = MediaLibrary(repository, store, executor: executor);
    try {
      final item = await library.merge(jobs);
      final expectedName = mergedOutputFileName(drama.title);
      expect(item.file, 'library/${item.id}/$expectedName');
      expect(item.file, isNot(contains('full.mkv')));
      expect(await File(library.fileFor(item)).exists(), isTrue);
    } finally {
      library.dispose();
      store.dispose();
      await directory.delete(recursive: true);
    }
  });

  test('append from legacy full.mkv renames output to drama title', () async {
    final directory = await Directory.systemTemp.createTemp('zgj-append-legacy-');
    SharedPreferences.setMockInitialValues({});
    final store = LocalStore(await SharedPreferences.getInstance());
    const drama = Drama(
      id: 'hongguo:append-legacy',
      source: 'hongguo',
      title: '续合升级剧名',
      episodes: 4,
    );
    const id = 'merged-legacy';
    final legacyDir = Directory(path.join(directory.path, 'library', id));
    await legacyDir.create(recursive: true);
    final legacy = File(path.join(legacyDir.path, 'full.mkv'));
    await legacy.writeAsBytes(List<int>.filled(4096, 9));
    const oldDuration = 8.0;
    final base = LocalMediaItem(
      id: id,
      drama: drama,
      file: 'library/$id/full.mkv',
      kind: 'merged',
      episodes: [1, 2],
      duration: oldDuration,
      bytes: 4096,
      created: DateTime(2024),
      decodeVerified: true,
      sourceVersion: 'legacy-source',
    );
    await File(path.join(directory.path, 'media-library.json')).writeAsString(
      jsonEncode({
        'items': [base.toJson()],
        'skipped': <String>[],
        'showFolders': <String, String>{},
        'specialNumbers': <String, int>{},
      }),
    );
    final job = DownloadJob(
      id: 'append-job-3',
      drama: drama,
      episode: Episode({'id': '3', 'currentEpisode': 3}, 3),
      state: 'completed',
      created: 3,
    );
    final source = File('${directory.path}/episode-3.mkv');
    await source.writeAsBytes(List<int>.filled(128, 3));
    final repository = FileRepository(
      directory.path,
      ['', '', source.path],
      [job],
    );
    final executor = DurationMediaExecutor();
    executor.fileDurations[legacy.path] = oldDuration;
    final library = MediaLibrary(repository, store, executor: executor);
    try {
      await library.reload();
      await library.merges.enqueueAppend(base, [job]);
      await waitForMergeQueue(library);
      await library.reload();
      final item = library.items.firstWhere((entry) => entry.id == id);
      final expectedName = mergedOutputFileName(drama.title);
      expect(item.file, 'library/$id/$expectedName');
      expect(await legacy.exists(), isFalse);
      expect(await File(library.fileFor(item)).exists(), isTrue);
      expect(
        File(path.join(legacyDir.path, '$expectedName.bak')).existsSync(),
        isFalse,
      );
    } finally {
      library.dispose();
      store.dispose();
      await directory.delete(recursive: true);
    }
  });

  test('append keeps drama title filename and removes backup', () async {
    final directory = await Directory.systemTemp.createTemp('zgj-append-same-');
    SharedPreferences.setMockInitialValues({});
    final store = LocalStore(await SharedPreferences.getInstance());
    const drama = Drama(
      id: 'hongguo:append-same',
      source: 'hongguo',
      title: '同名续合剧',
      episodes: 4,
    );
    const id = 'merged-titled';
    final fileName = mergedOutputFileName(drama.title);
    final showDir = Directory(path.join(directory.path, 'library', id));
    await showDir.create(recursive: true);
    final current = File(path.join(showDir.path, fileName));
    await current.writeAsBytes(List<int>.filled(4096, 9));
    const oldDuration = 8.0;
    final base = LocalMediaItem(
      id: id,
      drama: drama,
      file: 'library/$id/$fileName',
      kind: 'merged',
      episodes: [1, 2],
      duration: oldDuration,
      bytes: 4096,
      created: DateTime(2024),
      decodeVerified: true,
      sourceVersion: 'titled-source',
    );
    await File(path.join(directory.path, 'media-library.json')).writeAsString(
      jsonEncode({
        'items': [base.toJson()],
        'skipped': <String>[],
        'showFolders': <String, String>{},
        'specialNumbers': <String, int>{},
      }),
    );
    final job = DownloadJob(
      id: 'append-same-3',
      drama: drama,
      episode: Episode({'id': '3', 'currentEpisode': 3}, 3),
      state: 'completed',
      created: 3,
    );
    final source = File('${directory.path}/episode-3.mkv');
    await source.writeAsBytes(List<int>.filled(128, 3));
    final repository = FileRepository(
      directory.path,
      ['', '', source.path],
      [job],
    );
    final executor = DurationMediaExecutor();
    executor.fileDurations[current.path] = oldDuration;
    final library = MediaLibrary(repository, store, executor: executor);
    try {
      await library.reload();
      await library.merges.enqueueAppend(base, [job]);
      await waitForMergeQueue(library);
      await library.reload();
      final item = library.items.firstWhere((entry) => entry.id == id);
      expect(item.file, 'library/$id/$fileName');
      expect(await File(library.fileFor(item)).exists(), isTrue);
      expect(File('${current.path}.bak').existsSync(), isFalse);
    } finally {
      library.dispose();
      store.dispose();
      await directory.delete(recursive: true);
    }
  });

  test('missing audio gets silence without discarding existing sound', () {
    final plan = MergePlan.create([
      fixtureProbe(audio: ''),
      fixtureProbe(audio: ''),
      fixtureProbe(),
    ]);
    expect(plan.audio, isNotNull);
    expect(plan.videoTranscodes, 0);
    expect(plan.audioTranscodes, 3);
  });

  test(
    'NFO escapes metadata and includes an HTTP poster URL without fetching it',
    () {
      const drama = Drama(
        id: 'hongguo:1',
        source: 'hongguo',
        title: '甲 & <乙>',
        cover: 'https://example.invalid/poster.jpg?a=1&b=2',
      );
      final body = embyShowNfo(drama);
      expect(body, contains('甲 &amp; &lt;乙&gt;'));
      expect(body, contains('https://example.invalid/poster.jpg?a=1&amp;b=2'));
      expect(body, contains('<thumb aspect="poster">'));
      expect(
        embyShowNfo(drama, localPoster: true),
        contains('>poster.jpg</thumb>'),
      );
      expect(
        embyShowNfo(
          const Drama(
            id: '1',
            source: 'hongguo',
            title: 'x',
            cover: 'file:///secret',
          ),
        ),
        isNot(contains('<thumb')),
      );
      expect(
        () => LocalMediaItem.fromJson({'file': '../elsewhere'}),
        throwsFormatException,
      );
    },
  );

  test('maybeRemux skips completed mp4 and finalizes m3u8 jobs', () async {
    final directory = await Directory.systemTemp.createTemp('zgj-remux-');
    SharedPreferences.setMockInitialValues({});
    final store = LocalStore(await SharedPreferences.getInstance());
    final drama = const Drama(id: 'hongguo:remux', source: 'hongguo', title: '封装');
    final hlsDir = Directory('${directory.path}/hls-job');
    await hlsDir.create();
    final m3u8 = File('${hlsDir.path}/index.m3u8');
    await m3u8.writeAsString('#EXTM3U\n#EXT-X-ENDLIST\n');
    final mp4Dir = Directory('${directory.path}/mp4-job');
    await mp4Dir.create();
  final mp4Only = File('${mp4Dir.path}/media.mp4');
    await mp4Only.writeAsBytes(const [1, 2, 3]);
    final jobs = [
      DownloadJob(
        id: 'remux-hls',
        drama: drama,
        episode: Episode({'id': '1', 'currentEpisode': 1}, 1),
        state: 'completed',
      ),
      DownloadJob(
        id: 'remux-mp4',
        drama: drama,
        episode: Episode({'id': '2', 'currentEpisode': 2}, 2),
        state: 'completed',
      ),
    ];
    final paths = [m3u8.path, mp4Only.path];
    final repository = FileRepository(directory.path, paths, jobs)
      ..finalizeHook = (jobId) {
        if (jobId == 'remux-hls') {
          paths[0] = '${hlsDir.path}/media.mp4';
        }
      };
    final executor = StubMediaExecutor();
    final library = MediaLibrary(repository, store, executor: executor);
    try {
      await library.maybeRemuxStreams();
      expect(repository.finalized, ['remux-hls']);
      expect(executor.commands, isNotEmpty);
      expect(executor.commands.first, contains(m3u8.path));
      expect(
        executor.commands.first.last,
        '${hlsDir.path}/.media.mp4.remux',
      );
      await library.maybeRemuxStreams();
      expect(repository.finalized, ['remux-hls']);
      expect(executor.commands.length, 1);
    } finally {
      library.dispose();
      store.dispose();
      await directory.delete(recursive: true);
    }
  });

  test(
    'cancelling while resolving local media releases the lease without starting FFmpeg',
    () async {
      final directory = await Directory.systemTemp.createTemp('zgj-cancel-');
      SharedPreferences.setMockInitialValues({});
      final store = LocalStore(await SharedPreferences.getInstance());
      final executor = ProcessMediaExecutor();
      const drama = Drama(
        id: 'hongguo:cancel',
        source: 'hongguo',
        title: '取消测试',
      );
      final jobs = [
        for (var i = 0; i < 2; i++)
          DownloadJob(
            id: 'cancel-$i',
            drama: drama,
            episode: Episode({'id': '$i', 'currentEpisode': i + 1}, i + 1),
            state: 'completed',
            created: i + 1,
          ),
      ];
      final repository = FileRepository(directory.path, [
        'unused-1',
        'unused-2',
      ], jobs);
      final library = MediaLibrary(repository, store, executor: executor);
      repository.onLocalPlayback = () => unawaited(library.cancel());
      try {
        await expectLater(
          library.merge(jobs),
          throwsA(
            predicate((Object error) => error.toString().contains('已停止')),
          ),
        );
        expect(executor.commands, isEmpty);
        expect(repository.leased, isFalse);
        expect(library.busy, isFalse);
        expect(directory.listSync(), isEmpty);
      } finally {
        library.dispose();
        store.dispose();
        await directory.delete(recursive: true);
      }
    },
  );
}
