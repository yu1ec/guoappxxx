import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as path;
import 'package:duanju_app/core_bridge.dart';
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

  test(
    'merge stores merged file directly under 已合并/<title>.mkv and disambiguates duplicates',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'zgj-merge-title-',
      );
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
        expect(item.file, path.join(mergedLibraryDirectory, expectedName));
        expect(item.file, isNot(contains('full.mkv')));
        expect(item.file, isNot(contains('library')));
        expect(await File(library.fileFor(item)).exists(), isTrue);

        // 同名再次合并时自动加序号，且删除其一不会误删另一部。
        final second = await library.merge(jobs);
        expect(
          second.file,
          path.join(mergedLibraryDirectory, '合并剧名测试 (2).mkv'),
        );
        expect(await File(library.fileFor(second)).exists(), isTrue);

        await library.remove(item);
        expect(await File(library.fileFor(item)).exists(), isFalse);
        expect(await File(library.fileFor(second)).exists(), isTrue);
      } finally {
        library.dispose();
        store.dispose();
        await directory.delete(recursive: true);
      }
    },
  );

  test(
    'reload migrates legacy library/merged-* files into 已合并 and cleans empty folders',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'zgj-migrate-legacy-',
      );
      SharedPreferences.setMockInitialValues({});
      final store = LocalStore(await SharedPreferences.getInstance());
      const drama1 = Drama(
        id: 'hongguo:migrate-1',
        source: 'hongguo',
        title: '同名老成品',
        episodes: 4,
      );
      const drama2 = Drama(
        id: 'fanqie:migrate-2',
        source: 'fanqie',
        title: '同名老成品',
        episodes: 4,
      );
      final dir1 = Directory(path.join(directory.path, 'library', 'merged-1'));
      final dir2 = Directory(path.join(directory.path, 'library', 'merged-2'));
      await dir1.create(recursive: true);
      await dir2.create(recursive: true);
      final file1 = File(path.join(dir1.path, 'full.mkv'));
      final file2 = File(path.join(dir2.path, '同名老成品.mkv'));
      await file1.writeAsBytes(List<int>.filled(4096, 1));
      await file2.writeAsBytes(List<int>.filled(4096, 2));
      final item1 = LocalMediaItem(
        id: 'merged-1',
        drama: drama1,
        file: 'library/merged-1/full.mkv',
        kind: 'merged',
        episodes: [1, 2],
        duration: 8.0,
        bytes: 4096,
        created: DateTime(2024, 1, 1),
        decodeVerified: true,
        sourceVersion: 'legacy-1',
      );
      final item2 = LocalMediaItem(
        id: 'merged-2',
        drama: drama2,
        file: 'library/merged-2/同名老成品.mkv',
        kind: 'merged',
        episodes: [1, 2],
        duration: 8.0,
        bytes: 4096,
        created: DateTime(2024, 1, 2),
        decodeVerified: true,
        sourceVersion: 'legacy-2',
      );
      await File(path.join(directory.path, 'media-library.json')).writeAsString(
        jsonEncode({
          'items': [item1.toJson(), item2.toJson()],
          'skipped': <String>[],
          'showFolders': <String, String>{},
          'specialNumbers': <String, int>{},
        }),
      );
      final repository = FileRepository(directory.path, const [], const []);
      final library = MediaLibrary(
        repository,
        store,
        executor: DurationMediaExecutor(),
      );
      try {
        await library.reload();
        final migrated1 = library.items.firstWhere((e) => e.id == 'merged-1');
        final migrated2 = library.items.firstWhere((e) => e.id == 'merged-2');
        expect(
          migrated1.file,
          path.join(mergedLibraryDirectory, '同名老成品.mkv'),
        );
        expect(
          migrated2.file,
          path.join(mergedLibraryDirectory, '同名老成品 (2).mkv'),
        );
        expect(await File(library.fileFor(migrated1)).exists(), isTrue);
        expect(await File(library.fileFor(migrated2)).exists(), isTrue);
        expect(await file1.exists(), isFalse);
        expect(await file2.exists(), isFalse);
        expect(
          await Directory(path.join(directory.path, 'library')).exists(),
          isFalse,
        );
      } finally {
        library.dispose();
        store.dispose();
        await directory.delete(recursive: true);
      }
    },
  );

  test(
    'reload migration avoids overwriting existing files on disk and keeps non-empty library dir',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'zgj-migrate-safe-',
      );
      SharedPreferences.setMockInitialValues({});
      final store = LocalStore(await SharedPreferences.getInstance());
      const drama = Drama(
        id: 'hongguo:migrate-safe',
        source: 'hongguo',
        title: '已有文件不覆盖',
        episodes: 2,
      );
      final mergedDir = Directory(
        path.join(directory.path, mergedLibraryDirectory),
      );
      await mergedDir.create(recursive: true);
      final preExisting = File(path.join(mergedDir.path, '已有文件不覆盖.mkv'));
      await preExisting.writeAsBytes(const [9, 9, 9]);

      final legacyDir = Directory(
        path.join(directory.path, 'library', 'merged-safe'),
      );
      await legacyDir.create(recursive: true);
      final legacyFile = File(path.join(legacyDir.path, 'full.mkv'));
      await legacyFile.writeAsBytes(List<int>.filled(2048, 5));
      final unrelated = File(path.join(directory.path, 'library', 'keep.txt'));
      await unrelated.writeAsString('keep');

      final item = LocalMediaItem(
        id: 'merged-safe',
        drama: drama,
        file: 'library/merged-safe/full.mkv',
        kind: 'merged',
        episodes: [1, 2],
        duration: 8.0,
        bytes: 2048,
        created: DateTime(2024, 1, 1),
        decodeVerified: true,
        sourceVersion: 'legacy-safe',
      );
      await File(path.join(directory.path, 'media-library.json')).writeAsString(
        jsonEncode({
          'items': [item.toJson()],
          'skipped': <String>[],
          'showFolders': <String, String>{},
          'specialNumbers': <String, int>{},
        }),
      );
      final repository = FileRepository(directory.path, const [], const []);
      final library = MediaLibrary(
        repository,
        store,
        executor: DurationMediaExecutor(),
      );
      try {
        await library.reload();
        final migrated = library.items.single;
        expect(
          migrated.file,
          path.join(mergedLibraryDirectory, '已有文件不覆盖 (2).mkv'),
        );
        expect(await preExisting.readAsBytes(), const [9, 9, 9]);
        expect(await File(library.fileFor(migrated)).length(), 2048);
        expect(await legacyDir.exists(), isFalse);
        expect(await unrelated.exists(), isTrue);
      } finally {
        library.dispose();
        store.dispose();
        await directory.delete(recursive: true);
      }
    },
  );

  test('append from legacy full.mkv migrates output into 已合并', () async {
    final directory = await Directory.systemTemp.createTemp(
      'zgj-append-legacy-',
    );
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
    final expectedName = mergedOutputFileName(drama.title);
    final migratedPath = path.join(
      directory.path,
      mergedLibraryDirectory,
      expectedName,
    );
    executor.fileDurations[legacy.path] = oldDuration;
    executor.fileDurations[migratedPath] = oldDuration;
    final library = MediaLibrary(repository, store, executor: executor);
    try {
      await library.reload();
      await library.merges.enqueueAppend(base, [job]);
      await waitForMergeQueue(library);
      await library.reload();
      final item = library.items.firstWhere((entry) => entry.id == id);
      expect(item.file, path.join(mergedLibraryDirectory, expectedName));
      expect(await legacy.exists(), isFalse);
      expect(
        await Directory(path.join(directory.path, 'library')).exists(),
        isFalse,
      );
      expect(await File(library.fileFor(item)).exists(), isTrue);
      expect(File('$migratedPath.bak').existsSync(), isFalse);
    } finally {
      library.dispose();
      store.dispose();
      await directory.delete(recursive: true);
    }
  });

  test('append keeps drama title filename in 已合并 and removes backup', () async {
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
    final mergedDir = Directory(
      path.join(directory.path, mergedLibraryDirectory),
    );
    await mergedDir.create(recursive: true);
    final current = File(path.join(mergedDir.path, fileName));
    await current.writeAsBytes(List<int>.filled(4096, 9));
    const oldDuration = 8.0;
    final base = LocalMediaItem(
      id: id,
      drama: drama,
      file: path.join(mergedLibraryDirectory, fileName),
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
      expect(item.file, path.join(mergedLibraryDirectory, fileName));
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
    final drama = const Drama(
      id: 'hongguo:remux',
      source: 'hongguo',
      title: '封装',
    );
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
      expect(executor.commands.first.last, '${hlsDir.path}/.media.mp4.remux');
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

  test(
    'merge queue executes multiple dramas strictly one by one until all complete',
    () async {
      final directory = await Directory.systemTemp.createTemp('zgj-multi-seq-');
      SharedPreferences.setMockInitialValues({});
      final store = LocalStore(await SharedPreferences.getInstance());
      final dramas = [
        for (var d = 1; d <= 3; d++)
          Drama(
            id: 'hongguo:multi-$d',
            source: 'hongguo',
            title: '多任务合并剧$d',
            episodes: 2,
          ),
      ];
      final filesByKey = <String, String>{};
      final groups = <List<DownloadJob>>[];
      final allJobs = <DownloadJob>[];
      for (var d = 0; d < dramas.length; d++) {
        final group = <DownloadJob>[];
        for (var e = 1; e <= 2; e++) {
          final file = File('${directory.path}/drama-$d-ep-$e.mkv');
          await file.writeAsBytes(List<int>.filled(128, d * 10 + e));
          filesByKey['${dramas[d].id}:$e'] = file.path;
          final job = DownloadJob(
            id: 'multi-$d-$e',
            drama: dramas[d],
            episode: Episode({'id': '$e', 'currentEpisode': e}, e),
            state: 'completed',
            created: d * 10 + e,
          );
          group.add(job);
          allJobs.add(job);
        }
        groups.add(group);
      }
      final repository = _MultiDramaRepository(
        directory.path,
        filesByKey,
        allJobs,
      );
      final executor = _TrackingDurationExecutor();
      final library = MediaLibrary(repository, store, executor: executor);
      try {
        final added = await library.merges.enqueueBatch(groups: groups);
        expect(added, 3);
        await waitForMergeQueue(library);
        expect(executor.maxConcurrentRuns, 1);
        expect(library.merges.items.map((job) => job.state).toList(), [
          'completed',
          'completed',
          'completed',
        ]);
        expect(library.merges.items.map((job) => job.id).toSet().length, 3);
        await library.reload();
        final mergedTitles = library.items
            .where((item) => item.merged)
            .map((item) => item.drama.title)
            .toSet();
        expect(mergedTitles, {'多任务合并剧1', '多任务合并剧2', '多任务合并剧3'});
      } finally {
        library.dispose();
        store.dispose();
        await directory.delete(recursive: true);
      }
    },
  );

  test(
    'merge queue retries next job when transient busy error occurs between jobs',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'zgj-multi-busy-',
      );
      SharedPreferences.setMockInitialValues({});
      final store = LocalStore(await SharedPreferences.getInstance());
      final dramas = [
        for (var d = 1; d <= 2; d++)
          Drama(
            id: 'hongguo:busy-$d',
            source: 'hongguo',
            title: '并发避让剧$d',
            episodes: 2,
          ),
      ];
      final filesByKey = <String, String>{};
      final groups = <List<DownloadJob>>[];
      final allJobs = <DownloadJob>[];
      for (var d = 0; d < dramas.length; d++) {
        final group = <DownloadJob>[];
        for (var e = 1; e <= 2; e++) {
          final file = File('${directory.path}/busy-$d-ep-$e.mkv');
          await file.writeAsBytes(List<int>.filled(128, d * 10 + e));
          filesByKey['${dramas[d].id}:$e'] = file.path;
          final job = DownloadJob(
            id: 'busy-$d-$e',
            drama: dramas[d],
            episode: Episode({'id': '$e', 'currentEpisode': e}, e),
            state: 'completed',
            created: d * 10 + e,
          );
          group.add(job);
          allJobs.add(job);
        }
        groups.add(group);
      }
      var mediaLeaseStarts = 0;
      final repository = _MultiDramaRepository(
        directory.path,
        filesByKey,
        allJobs,
        onWorkLeaseStart: (id) {
          if (id == 'media') {
            mediaLeaseStarts++;
            // 模拟第 2 个任务启动时遇到临时「已有本地媒体任务正在处理」错误
            if (mediaLeaseStarts == 2) {
              throw AppFailure('已有本地媒体任务正在处理');
            }
          }
        },
      );
      final executor = _TrackingDurationExecutor();
      final library = MediaLibrary(repository, store, executor: executor);
      try {
        await library.merges.enqueue(groups);
        await waitForMergeQueue(library);
        expect(mediaLeaseStarts, 3);
        expect(library.merges.items.map((job) => job.state).toList(), [
          'completed',
          'completed',
        ]);
      } finally {
        library.dispose();
        store.dispose();
        await directory.delete(recursive: true);
      }
    },
  );

  test(
    'pausing or cancelling the first merge job continues executing remaining queued jobs',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'zgj-multi-pause-',
      );
      SharedPreferences.setMockInitialValues({});
      final store = LocalStore(await SharedPreferences.getInstance());
      final dramas = [
        for (var d = 1; d <= 2; d++)
          Drama(
            id: 'hongguo:pause-$d',
            source: 'hongguo',
            title: '暂停续跑剧$d',
            episodes: 2,
          ),
      ];
      final filesByKey = <String, String>{};
      final groups = <List<DownloadJob>>[];
      final allJobs = <DownloadJob>[];
      for (var d = 0; d < dramas.length; d++) {
        final group = <DownloadJob>[];
        for (var e = 1; e <= 2; e++) {
          final file = File('${directory.path}/pause-$d-ep-$e.mkv');
          await file.writeAsBytes(List<int>.filled(128, d * 10 + e));
          filesByKey['${dramas[d].id}:$e'] = file.path;
          final job = DownloadJob(
            id: 'pause-$d-$e',
            drama: dramas[d],
            episode: Episode({'id': '$e', 'currentEpisode': e}, e),
            state: 'completed',
            created: d * 10 + e,
          );
          group.add(job);
          allJobs.add(job);
        }
        groups.add(group);
      }
      final firstStarted = Completer<void>();
      final firstGate = Completer<void>();
      final repository = _MultiDramaRepository(
        directory.path,
        filesByKey,
        allJobs,
      );
      final executor = _TrackingDurationExecutor(
        onFirstRun: () async {
          if (!firstStarted.isCompleted) firstStarted.complete();
          await firstGate.future;
        },
        onCancel: () {
          if (!firstGate.isCompleted) firstGate.complete();
        },
      );
      final library = MediaLibrary(repository, store, executor: executor);
      try {
        await library.merges.enqueue(groups);
        await firstStarted.future;
        final firstId = library.merges.items.first.id;
        await library.merges.control(firstId, 'cancel');
        await waitForMergeQueue(library);
        expect(library.merges.items.map((job) => job.state).toList(), [
          'cancelled',
          'completed',
        ]);
      } finally {
        if (!firstGate.isCompleted) firstGate.complete();
        library.dispose();
        store.dispose();
        await directory.delete(recursive: true);
      }
    },
  );

  test(
    'automatic worker defers remux and export while merge queue marker is active',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'zgj-defer-auto-',
      );
      SharedPreferences.setMockInitialValues({});
      final store = LocalStore(await SharedPreferences.getInstance());
      await store.setAutoExport(true);
      const drama = Drama(
        id: 'hongguo:defer',
        source: 'hongguo',
        title: '自动让路测试',
        episodes: 1,
      );
      final hlsDir = Directory('${directory.path}/hls');
      await hlsDir.create();
      final m3u8 = File('${hlsDir.path}/index.m3u8');
      await m3u8.writeAsString('#EXTM3U\n#EXT-X-ENDLIST\n');
      final job = DownloadJob(
        id: 'defer-1',
        drama: drama,
        episode: Episode({'id': '1', 'currentEpisode': 1}, 1),
        state: 'completed',
      );
      final repository = FileRepository(directory.path, [m3u8.path], [job]);
      final executor = StubMediaExecutor();
      final automatic = MediaLibrary(
        repository,
        store,
        executor: executor,
        automaticWorker: true,
      );
      try {
        final marker = File(
          path.join(directory.path, MediaLibrary.mergeActiveMarkerName),
        );
        await marker.writeAsString(
          DateTime.now().millisecondsSinceEpoch.toString(),
        );
        await automatic.maybeRemuxStreams();
        await automatic.maybeExport();
        expect(executor.commands, isEmpty);
        await marker.delete();
        await automatic.maybeRemuxStreams();
        expect(executor.commands, isNotEmpty);
      } finally {
        automatic.dispose();
        store.dispose();
        await directory.delete(recursive: true);
      }
    },
  );

  test('force merge and force append keep skipped episodes', () async {
    final directory = await Directory.systemTemp.createTemp('zgj-force-merge-');
    SharedPreferences.setMockInitialValues({});
    final store = LocalStore(await SharedPreferences.getInstance());
    const drama = Drama(
      id: 'hongguo:force-gap',
      source: 'hongguo',
      title: '缺集强制合并',
      episodes: 5,
    );
    final jobs = [
      for (final number in [1, 3])
        DownloadJob(
          id: 'force-$number',
          drama: drama,
          episode: Episode({'id': '$number', 'currentEpisode': number}, number),
          state: 'completed',
          created: number,
        ),
    ];
    final files = List<String>.filled(5, '');
    for (final number in [1, 3]) {
      final file = File('${directory.path}/source-$number.mkv');
      await file.writeAsBytes(List<int>.filled(128, number));
      files[number - 1] = file.path;
    }
    final repository = FileRepository(directory.path, files, jobs);
    final executor = DurationMediaExecutor();
    final library = MediaLibrary(repository, store, executor: executor);
    try {
      final added = await library.merges.enqueueBatch(
        groups: [jobs],
        allowGaps: true,
      );
      expect(added, 1);
      expect(library.merges.items.single.allowGaps, isTrue);
      expect(library.merges.items.single.episodes, [1, 3]);
      await waitForMergeQueue(library);
      final item = library.items.singleWhere((entry) => entry.merged);
      expect(item.episodes, [1, 3]);
      executor.fileDurations[library.fileFor(item)] = item.duration;
      final saved = MergeQueueJob.fromJson(
        library.merges.items.single.toJson(),
      );
      expect(saved.allowGaps, isTrue);
      expect(saved.episodes, [1, 3]);

      final next = DownloadJob(
        id: 'force-5',
        drama: drama,
        episode: Episode({'id': '5', 'currentEpisode': 5}, 5),
        state: 'completed',
        created: 5,
      );
      final nextFile = File('${directory.path}/source-5.mkv');
      await nextFile.writeAsBytes(List<int>.filled(128, 5));
      files[4] = nextFile.path;
      repository.jobs.add(next);
      final appended = await library.merges.enqueueAppend(item, [
        next,
      ], allowGaps: true);
      expect(appended, 1);
      await waitForMergeQueue(library);
      final updated = library.items.singleWhere((entry) => entry.id == item.id);
      expect(updated.episodes, [1, 3, 5]);
      expect(
        library.merges.items.lastWhere((job) => job.append).allowGaps,
        isTrue,
      );
    } finally {
      library.dispose();
      store.dispose();
      await directory.delete(recursive: true);
    }
  });
}

class _MultiDramaRepository extends FixtureRepository {
  _MultiDramaRepository(
    this.root,
    this.filesByKey,
    this.jobs, {
    this.onWorkLeaseStart,
  });
  final String root;
  final Map<String, String> filesByKey;
  final List<DownloadJob> jobs;
  final void Function(String id)? onWorkLeaseStart;
  final _leases = <String>{};

  @override
  Future<String> downloadDirectory() async => root;

  @override
  Future<int> workLease(String id, String command) async {
    if (command == 'start') {
      onWorkLeaseStart?.call(id);
      if (_leases.contains(id) ||
          id == 'media' && _leases.contains('mergeCleanup') ||
          id == 'mergeCleanup' && _leases.contains('media')) {
        throw AppFailure('已有本地任务正在运行，请稍后重试');
      }
      _leases.add(id);
    } else if (command == 'end') {
      _leases.remove(id);
    }
    return _leases.length;
  }

  @override
  Future<List<DownloadJob>> downloads() async => jobs;

  @override
  Future<PlaybackPlan?> localPlayback(Drama drama, Episode episode) async {
    final file = filesByKey['${drama.id}:${episode.number}'];
    if (file == null) return null;
    return PlaybackPlan(url: file, local: true);
  }
}

class _TrackingDurationExecutor extends DurationMediaExecutor {
  _TrackingDurationExecutor({this.onFirstRun, this.onCancel});
  final Future<void> Function()? onFirstRun;
  final void Function()? onCancel;
  int activeRuns = 0;
  int maxConcurrentRuns = 0;
  bool _firstTriggered = false;
  bool _cancelled = false;

  @override
  Future<void> run(
    List<String> arguments, {
    double duration = 0,
    void Function(double)? progress,
  }) async {
    _cancelled = false;
    activeRuns++;
    if (activeRuns > maxConcurrentRuns) maxConcurrentRuns = activeRuns;
    try {
      if (!_firstTriggered && onFirstRun != null) {
        _firstTriggered = true;
        await onFirstRun!();
        if (_cancelled) throw AppFailure('已取消本地媒体处理');
      }
      await super.run(arguments, duration: duration, progress: progress);
    } finally {
      activeRuns--;
    }
  }

  @override
  Future<void> cancel() async {
    _cancelled = true;
    onCancel?.call();
  }
}
