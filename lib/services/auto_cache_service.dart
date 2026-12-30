import 'dart:async';
import 'dart:convert' show jsonDecode, jsonEncode;
import 'dart:io' show Directory, File;

import 'package:PiliPlus/models/common/video/base_quality.dart';
import 'package:PiliPlus/models_new/download/bili_download_entry_info.dart';
import 'package:PiliPlus/services/download/download_manager.dart';
import 'package:PiliPlus/utils/extension/file_ext.dart';
import 'package:PiliPlus/utils/extension/string_ext.dart';
import 'package:PiliPlus/utils/path_utils.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:PiliPlus/utils/storage_key.dart';
import 'package:PiliPlus/utils/storage_pref.dart';
import 'package:flutter/foundation.dart' show debugPrint, kDebugMode;
import 'package:get/get.dart';
import 'package:path/path.dart' as path;
import 'package:synchronized/synchronized.dart';

class AutoCacheService extends GetxService {
  static const _cacheDirName = 'auto_cache';
  static const _entryFile = 'entry.json';
  static const _bytesPerGb = 1024 * 1024 * 1024;

  final _initLock = Lock();
  final _downloadLock = Lock();

  bool _initialized = false;
  late String _cacheDirPath;

  final _completedEntries = <int, BiliDownloadEntryInfo>{};
  final _playCounts = <String, int>{};
  final _lruTimestamps = <String, int>{};
  final _activeCids = <int>{};

  DownloadManager? _videoManager;
  DownloadManager? _audioManager;

  Future<void> ensureInitialized() {
    if (_initialized) return Future.value();
    return _initLock.synchronized(_initInternal);
  }

  Future<void> _initInternal() async {
    if (_initialized) return;
    _cacheDirPath = path.join(appSupportDirPath, _cacheDirName);
    _loadMaps();

    final dir = Directory(_cacheDirPath);
    if (dir.existsSync()) {
      await for (final entity in dir.list()) {
        if (entity is! Directory) continue;
        final entryFile = File(path.join(entity.path, _entryFile));
        if (!entryFile.existsSync()) {
          await entity.tryDel(recursive: true);
          continue;
        }
        try {
          final entryJson = await entryFile.readAsString();
          final entry =
              BiliDownloadEntryInfo.fromJson(
                  jsonDecode(entryJson) as Map<String, dynamic>,
                  entity.path,
                )
                ..pageDirPath = _cacheDirPath
                ..entryDirPath = entity.path;
          if (entry.isCompleted && _entryFilesExist(entry)) {
            _completedEntries[entry.cid] = entry;
          } else {
            await entity.tryDel(recursive: true);
          }
        } catch (e) {
          if (kDebugMode) debugPrint('auto_cache read error: $e');
          await entity.tryDel(recursive: true);
        }
      }
    }

    _initialized = true;
    unawaited(enforceMaxSize());
  }

  void _loadMaps() {
    _playCounts.clear();
    final rawCounts = GStorage.localCache.get(LocalCacheKey.autoCachePlayCounts);
    if (rawCounts is Map) {
      rawCounts.forEach((k, v) {
        if (v is num) {
          _playCounts[k.toString()] = v.toInt();
        }
      });
    }

    _lruTimestamps.clear();
    final rawLru = GStorage.localCache.get(LocalCacheKey.autoCacheLru);
    if (rawLru is Map) {
      rawLru.forEach((k, v) {
        if (v is num) {
          _lruTimestamps[k.toString()] = v.toInt();
        }
      });
    }
  }

  bool _entryFilesExist(BiliDownloadEntryInfo entry) {
    final typeTag = entry.typeTag;
    if (typeTag == null) return false;
    final isMp4 = entry.mediaType == 1;
    final videoFile = File(
      path.join(
        entry.entryDirPath,
        typeTag,
        isMp4 ? PathUtils.videoNameType1 : PathUtils.videoNameType2,
      ),
    );
    if (!videoFile.existsSync()) return false;
    if (!entry.audioOnly && !isMp4 && entry.hasDashAudio) {
      final audioFile = File(
        path.join(entry.entryDirPath, typeTag, PathUtils.audioNameType2),
      );
      if (!audioFile.existsSync()) return false;
    }
    return true;
  }

  Future<BiliDownloadEntryInfo?> getCompletedEntry(int cid) async {
    if (!Pref.enableAutoCache) return null;
    await ensureInitialized();
    final entry = _completedEntries[cid];
    if (entry == null) return null;
    if (!_entryFilesExist(entry)) {
      _completedEntries.remove(cid);
      _lruTimestamps.remove(cid.toString());
      await _saveLru();
      return null;
    }
    await touchEntry(cid);
    return entry;
  }

  Future<void> touchEntry(int cid) async {
    _lruTimestamps[cid.toString()] = DateTime.now().millisecondsSinceEpoch;
    await _saveLru();
  }

  Future<void> recordPlayAndMaybeCache({
    required int cid,
    required int aid,
    required String bvid,
    required String title,
    required String cover,
    required int durationMs,
    required int videoQuality,
    int? audioQuality,
    required int width,
    required int height,
    required String videoUrl,
    String? audioUrl,
  }) async {
    if (!Pref.enableAutoCache) return;
    if (durationMs <= 0) return;
    final maxDurationMs = Pref.autoCacheMaxDurationMin * 60 * 1000;
    if (durationMs >= maxDurationMs) return;
    if (videoUrl.isEmpty || videoUrl.startsWith('edl://')) return;

    await ensureInitialized();

    final key = cid.toString();
    final count = (_playCounts[key] ?? 0) + 1;
    _playCounts[key] = count;
    await _savePlayCounts();

    if (count < Pref.autoCachePlayCount) return;
    if (_completedEntries.containsKey(cid) || _activeCids.contains(cid)) return;

    _activeCids.add(cid);
    unawaited(
      _enqueueDownload(
        cid: cid,
        aid: aid,
        bvid: bvid,
        title: title,
        cover: cover,
        durationMs: durationMs,
        videoQuality: videoQuality,
        audioQuality: audioQuality,
        width: width,
        height: height,
        videoUrl: videoUrl,
        audioUrl: audioUrl,
      ),
    );
  }

  Future<void> _enqueueDownload({
    required int cid,
    required int aid,
    required String bvid,
    required String title,
    required String cover,
    required int durationMs,
    required int videoQuality,
    int? audioQuality,
    required int width,
    required int height,
    required String videoUrl,
    String? audioUrl,
  }) {
    return _downloadLock.synchronized(() async {
      final entryDir = Directory(path.join(_cacheDirPath, 'c_$cid'));
      try {
        final hasDashAudio = audioUrl != null && audioUrl.isNotEmpty;
        final isMp4 = !hasDashAudio;
        final typeTag = videoQuality.toString();
        final mediaDir = Directory(path.join(entryDir.path, typeTag));
        if (!mediaDir.existsSync()) {
          await mediaDir.create(recursive: true);
        }

        final videoPath = path.join(
          mediaDir.path,
          isMp4 ? PathUtils.videoNameType1 : PathUtils.videoNameType2,
        );
        final videoCompleter = Completer<Object?>();
        _videoManager = DownloadManager(
          url: videoUrl,
          path: videoPath,
          onReceiveProgress: null,
          onDone: ([error]) {
            if (!videoCompleter.isCompleted) {
              videoCompleter.complete(error);
            }
          },
        );

        Completer<Object?>? audioCompleter;
        String? audioPath;
        if (hasDashAudio) {
          audioPath = path.join(mediaDir.path, PathUtils.audioNameType2);
          audioCompleter = Completer<Object?>();
          _audioManager = DownloadManager(
            url: audioUrl,
            path: audioPath,
            onReceiveProgress: null,
            onDone: ([error]) {
              if (!audioCompleter!.isCompleted) {
                audioCompleter.complete(error);
              }
            },
          );
        }

        final videoError = await videoCompleter.future;
        final audioError = audioCompleter != null
            ? await audioCompleter.future
            : null;
        _videoManager = null;
        _audioManager = null;

        if (videoError != null || audioError != null) {
          if (entryDir.existsSync()) {
            await entryDir.tryDel(recursive: true);
          }
          return;
        }

        final videoFile = File(videoPath);
        int totalBytes = videoFile.existsSync() ? await videoFile.length() : 0;
        if (audioPath != null) {
          final audioFile = File(audioPath);
          if (audioFile.existsSync()) {
            totalBytes += await audioFile.length();
          }
        }

        final now = DateTime.now().millisecondsSinceEpoch;
        final vq = VideoQuality.safeFromCode(videoQuality);
        final aq = audioQuality != null
            ? AudioQuality.fromCode(audioQuality)
            : null;
        final entry = BiliDownloadEntryInfo(
          mediaType: isMp4 ? 1 : 2,
          hasDashAudio: hasDashAudio,
          audioOnly: false,
          isCompleted: true,
          totalBytes: totalBytes,
          downloadedBytes: totalBytes,
          title: title,
          typeTag: typeTag,
          cover: cover.http2https,
          videoQuality: videoQuality,
          audioQuality: audioQuality,
          preferedVideoQuality: videoQuality,
          preferedAudioQuality: audioQuality,
          qualityPithyDescription: vq?.shortDesc ?? typeTag,
          audioQualityPithyDescription: aq?.desc,
          guessedTotalBytes: totalBytes,
          totalTimeMilli: durationMs,
          danmakuCount: 0,
          timeUpdateStamp: now,
          timeCreateStamp: now,
          canPlayInAdvance: true,
          interruptTransformTempFile: false,
          avid: aid,
          spid: 0,
          bvid: bvid,
          pageData: PageInfo(
            cid: cid,
            page: 1,
            width: width,
            height: height,
            rotate: 0,
            hasAlias: false,
            tid: 0,
            downloadTitle: '自动缓存完成',
            downloadSubtitle: title,
          ),
        )
          ..pageDirPath = _cacheDirPath
          ..entryDirPath = entryDir.path;

        final entryFile = File(path.join(entryDir.path, _entryFile));
        await entryFile.writeAsString(jsonEncode(entry.toJson()));

        _completedEntries[cid] = entry;
        _lruTimestamps[cid.toString()] = now;
        await _saveLru();
        await enforceMaxSize();
      } catch (e) {
        if (kDebugMode) debugPrint('auto_cache download error: $e');
        if (entryDir.existsSync()) {
          await entryDir.tryDel(recursive: true);
        }
      } finally {
        _videoManager = null;
        _audioManager = null;
        _activeCids.remove(cid);
      }
    });
  }

  Future<int> getTotalSizeBytes() async {
    await ensureInitialized();
    int total = 0;
    for (final entry in _completedEntries.values) {
      total += entry.totalBytes;
    }
    return total;
  }

  Future<void> enforceMaxSize() async {
    final maxBytes = Pref.autoCacheMaxSizeGb * _bytesPerGb;
    int total = 0;
    for (final entry in _completedEntries.values) {
      total += entry.totalBytes;
    }
    if (total <= maxBytes) return;

    final entries = _completedEntries.values.toList()
      ..sort((a, b) {
        final ta = _lruTimestamps[a.cid.toString()] ?? a.timeUpdateStamp;
        final tb = _lruTimestamps[b.cid.toString()] ?? b.timeUpdateStamp;
        return ta.compareTo(tb);
      });

    bool removed = false;
    for (final entry in entries) {
      if (total <= maxBytes) break;
      final dir = Directory(entry.entryDirPath);
      if (dir.existsSync()) {
        await dir.tryDel(recursive: true);
      }
      _completedEntries.remove(entry.cid);
      _lruTimestamps.remove(entry.cid.toString());
      total -= entry.totalBytes;
      removed = true;
    }
    if (removed) {
      await _saveLru();
    }
  }

  Future<void> clearAll() async {
    await ensureInitialized();
    await _videoManager?.cancel(isDelete: true);
    await _audioManager?.cancel(isDelete: true);
    _videoManager = null;
    _audioManager = null;

    final dir = Directory(_cacheDirPath);
    if (dir.existsSync()) {
      await dir.tryDel(recursive: true);
    }
    _completedEntries.clear();
    _lruTimestamps.clear();
    await _saveLru();
  }

  Future<void> _savePlayCounts() {
    return GStorage.localCache.put(
      LocalCacheKey.autoCachePlayCounts,
      _playCounts,
    );
  }

  Future<void> _saveLru() {
    return GStorage.localCache.put(
      LocalCacheKey.autoCacheLru,
      _lruTimestamps,
    );
  }
}
