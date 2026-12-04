import 'dart:convert';
import 'dart:io';
import 'package:firebase_storage/firebase_storage.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'api_service.dart';

/// A content item with a path to the locally downloaded copy of the file.
class LocalContentItem {
  final String id;
  final String title;
  final String type;
  final String remoteUrl;
  final String localPath;
  final int duration;

  LocalContentItem({
    required this.id,
    required this.title,
    required this.type,
    required this.remoteUrl,
    required this.localPath,
    required this.duration,
  });

  Map<String, dynamic> toJson() => {
        'id': id,
        'title': title,
        'type': type,
        'remoteUrl': remoteUrl,
        'localPath': localPath,
        'duration': duration,
      };

  factory LocalContentItem.fromJson(Map<String, dynamic> json) {
    return LocalContentItem(
      id: json['id']?.toString() ?? '',
      title: json['title']?.toString() ?? '',
      type: json['type']?.toString() ?? 'image',
      remoteUrl: json['remoteUrl']?.toString() ?? '',
      localPath: json['localPath']?.toString() ?? '',
      duration: json['duration'] is int
          ? json['duration'] as int
          : int.tryParse('${json['duration']}') ?? 5,
    );
  }
}

/// Handles downloading synced Firebase Storage content to local app storage
/// and persisting metadata so playback continues smoothly and offline.
class StorageService {
  static const _metadataKey = 'signage_local_playlist';

  /// Downloads any content items not already present locally from Firebase Storage
  /// or remote URLs, removes stale files, and returns the local playlist.
  static Future<List<LocalContentItem>> syncAndDownload(
    List<ContentItem> remoteContents,
  ) async {
    final dir = await getApplicationDocumentsDirectory();
    final existing = await getLocalPlaylist();
    final existingById = {for (final c in existing) c.id: c};

    final List<LocalContentItem> updated = [];

    for (final item in remoteContents) {
      if (item.type.toLowerCase() == 'web') {
        updated.add(LocalContentItem(
          id: item.id,
          title: item.title,
          type: 'web',
          remoteUrl: item.url,
          localPath: '',
          duration: item.duration,
        ));
        continue;
      }

      final already = existingById[item.id];
      final ext = _extensionFromUrl(item.url, item.type);
      final safeId = item.id.replaceAll(RegExp(r'[^a-zA-Z0-9_\-]'), '_');
      final targetPath = '${dir.path}/cached_content_$safeId$ext';
      final targetFile = File(targetPath);

      // Check if current cached copy is already downloaded, non-empty, and URL matches
      if (already != null &&
          already.remoteUrl == item.url &&
          await targetFile.exists() &&
          (await targetFile.length()) > 0) {
        updated.add(LocalContentItem(
          id: item.id,
          title: item.title,
          type: item.type,
          remoteUrl: item.url,
          localPath: targetPath,
          duration: item.duration,
        ));
        continue;
      }

      // Download from Firebase Storage or remote HTTP URL
      final downloadSuccess = await _downloadFile(
        remoteUrl: item.url,
        targetFile: targetFile,
        contentType: item.type,
      );

      if (downloadSuccess && await targetFile.exists() && (await targetFile.length()) > 0) {
        updated.add(LocalContentItem(
          id: item.id,
          title: item.title,
          type: item.type,
          remoteUrl: item.url,
          localPath: targetPath,
          duration: item.duration,
        ));
      } else if (already != null &&
          await File(already.localPath).exists() &&
          (await File(already.localPath).length()) > 0) {
        // Keep old copy if available as offline fallback
        updated.add(already);
      } else {
        // Keep item in playlist so VideoPlayer can stream directly via remoteUrl
        updated.add(LocalContentItem(
          id: item.id,
          title: item.title,
          type: item.type,
          remoteUrl: item.url,
          localPath: targetPath,
          duration: item.duration,
        ));
      }
    }

    // Persist active playlist metadata
    await _savePlaylist(updated);

    // Prune orphaned cached files from disk to prevent storage buildup
    _cleanupOrphanedFiles(dir, updated);

    return updated;
  }

  static final Set<String> _activeDownloads = {};

  /// Multi-strategy downloader that handles Firebase Storage references,
  /// gs:// URIs, Firebase Storage download URLs, and general HTTPS URLs.
  static Future<bool> _downloadFile({
    required String remoteUrl,
    required File targetFile,
    required String contentType,
  }) async {
    final cleanUrl = remoteUrl.trim();
    if (cleanUrl.isEmpty) return false;

    if (_activeDownloads.contains(targetFile.path)) {
      return false;
    }
    _activeDownloads.add(targetFile.path);

    final tempFile = File('${targetFile.path}.tmp');

    try {
      // Strategy 1: Firebase Storage Cloud URI (gs://bucket/path)
      if (cleanUrl.startsWith('gs://')) {
        try {
          final ref = FirebaseStorage.instance.refFromURL(cleanUrl);
          await ref.writeToFile(tempFile);
          if (await tempFile.exists() && (await tempFile.length()) > 0) {
            if (await targetFile.exists()) await targetFile.delete();
            await tempFile.rename(targetFile.path);
            return true;
          }
        } catch (e) {
          debugPrint('Firebase Storage gs:// download error: $e');
        }
      }

      // Strategy 2: Firebase Storage HTTP Download URL (firebasestorage.googleapis.com)
      if (cleanUrl.contains('firebasestorage.googleapis.com')) {
        if (!cleanUrl.contains('?')) {
          try {
            final ref = FirebaseStorage.instance.refFromURL(cleanUrl);
            await ref.writeToFile(tempFile);
            if (await tempFile.exists() && (await tempFile.length()) > 0) {
              if (await targetFile.exists()) await targetFile.delete();
              await tempFile.rename(targetFile.path);
              return true;
            }
          } catch (_) {}
        }

        // Direct HTTP streaming fallback (handles videos up to 100MB+)
        final client = http.Client();
        try {
          final request = http.Request('GET', Uri.parse(cleanUrl));
          final streamed =
              await client.send(request).timeout(const Duration(minutes: 3));
          if (streamed.statusCode == 200) {
            final sink = tempFile.openWrite();
            await streamed.stream.pipe(sink);
            await sink.flush();
            await sink.close();
            if (await tempFile.exists() && (await tempFile.length()) > 0) {
              if (await targetFile.exists()) await targetFile.delete();
              await tempFile.rename(targetFile.path);
              return true;
            }
          }
        } catch (e) {
          debugPrint('Streaming download failed for $cleanUrl: $e');
        } finally {
          client.close();
        }
      }

      // Strategy 3: Relative storage path inside default Firebase Storage bucket (e.g. "contents/video.mp4")
      if (!cleanUrl.startsWith('http://') && !cleanUrl.startsWith('https://')) {
        try {
          final ref = FirebaseStorage.instance.ref(cleanUrl);
          await ref.writeToFile(tempFile);
          if (await tempFile.exists() && (await tempFile.length()) > 0) {
            if (await targetFile.exists()) await targetFile.delete();
            await tempFile.rename(targetFile.path);
            return true;
          }
        } catch (e) {
          debugPrint('Firebase Storage relative path download failed: $e');
        }
      }

      // Strategy 4: Direct HTTP/HTTPS streaming URL
      if (cleanUrl.startsWith('http://') || cleanUrl.startsWith('https://')) {
        final client = http.Client();
        try {
          final request = http.Request('GET', Uri.parse(cleanUrl));
          final streamed =
              await client.send(request).timeout(const Duration(minutes: 3));
          if (streamed.statusCode == 200) {
            final sink = tempFile.openWrite();
            await streamed.stream.pipe(sink);
            await sink.flush();
            await sink.close();
            if (await tempFile.exists() && (await tempFile.length()) > 0) {
              if (await targetFile.exists()) await targetFile.delete();
              await tempFile.rename(targetFile.path);
              return true;
            }
          }
        } catch (e) {
          debugPrint('Direct HTTP media streaming error: $e');
        } finally {
          client.close();
        }
      }

      return false;
    } finally {
      _activeDownloads.remove(targetFile.path);
      if (await tempFile.exists() && !await targetFile.exists()) {
        try {
          await tempFile.delete();
        } catch (_) {}
      }
    }
  }

  /// Cleans up any cached files not present in the current active playlist
  static Future<void> _cleanupOrphanedFiles(
    Directory dir,
    List<LocalContentItem> activeItems,
  ) async {
    try {
      final activePaths = activeItems.map((e) => e.localPath).toSet();
      final files = dir.listSync();
      for (final entity in files) {
        if (entity is File &&
            entity.path.contains('cached_content_') &&
            !activePaths.contains(entity.path)) {
          try {
            await entity.delete();
          } catch (_) {}
        }
      }
    } catch (_) {}
  }

  static Future<List<LocalContentItem>> getLocalPlaylist() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_metadataKey);
    if (raw == null || raw.isEmpty) return [];

    try {
      final list = jsonDecode(raw) as List<dynamic>;
      return list
          .map((e) => LocalContentItem.fromJson(e as Map<String, dynamic>))
          .where((item) => item.type == 'web' || File(item.localPath).existsSync())
          .toList();
    } catch (_) {
      return [];
    }
  }

  static Future<void> _savePlaylist(List<LocalContentItem> items) async {
    final prefs = await SharedPreferences.getInstance();
    final raw = jsonEncode(items.map((e) => e.toJson()).toList());
    await prefs.setString(_metadataKey, raw);
  }

  /// Extracts file extension from URL or media type
  static String _extensionFromUrl(String url, String type) {
    try {
      final decodedUrl = Uri.decodeFull(url);
      final withoutQuery = decodedUrl.split('?').first;
      final filename = withoutQuery.split('/').last;
      final dotIndex = filename.lastIndexOf('.');
      if (dotIndex != -1 && dotIndex < filename.length - 1) {
        final ext = filename.substring(dotIndex).toLowerCase();
        if (ext.length <= 6 && RegExp(r'^\.[a-z0-9]+$').hasMatch(ext)) {
          return ext;
        }
      }
    } catch (_) {}

    if (type.toLowerCase() == 'video') {
      return '.mp4';
    }
    return '.jpg';
  }
}
