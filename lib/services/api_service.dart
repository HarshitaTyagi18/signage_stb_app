import 'dart:convert';
import 'dart:math';

import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_database/firebase_database.dart';
import 'package:firebase_storage/firebase_storage.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

/// See mobile_app's lib/services/api_service.dart for the full schema
/// this reads/writes, and database.rules.json for the security rules.
class ContentItem {
  final String id;
  final String title;
  final String type;
  final String url;
  final int duration;

  ContentItem({
    required this.id,
    required this.title,
    required this.type,
    required this.url,
    required this.duration,
  });

  Map<String, dynamic> toJson() => {
        'id': id,
        'title': title,
        'type': type,
        'url': url,
        'duration': duration,
      };
}

class ApiException implements Exception {
  final String message;
  ApiException(this.message);
  @override
  String toString() => message;
}

class StbApiService {
  static FirebaseDatabase get _db => FirebaseDatabase.instance;
  static DatabaseReference get _devicesRef => _db.ref('devices');
  static DatabaseReference get _contentsRef => _db.ref('contents');
  static DatabaseReference get _pairingRef => _db.ref('pairing_sessions');

  static const int _pairingExpiryMinutes = 10;
  static const String storageBucketName = 'thelocads-d72b4.firebasestorage.app';

  /// Ensures FirebaseAuth has an active session (retries anonymous sign-in if boot was offline).
  static Future<void> _ensureSignedIn() async {
    try {
      if (FirebaseAuth.instance.currentUser == null) {
        await FirebaseAuth.instance
            .signInAnonymously()
            .timeout(const Duration(seconds: 6));
      }
    } catch (e) {
      debugPrint('Anonymous auth check failed: $e');
    }
  }

  /// Registers the device with Firebase (idempotent) and returns a
  /// pairing token for QR generation - mirrors the old
  /// POST /api/devices/register endpoint.
  static Future<Map<String, dynamic>> registerDevice(String deviceUid) async {
    await _ensureSignedIn();
    final deviceRef = _devicesRef.child(deviceUid);
    final snap = await deviceRef.get().timeout(const Duration(seconds: 6));

    String status = 'pending';
    if (!snap.exists) {
      await deviceRef.set({
        'device_name': 'Device $deviceUid',
        'status': 'pending',
        'created_at': DateTime.now().toIso8601String(),
      }).timeout(const Duration(seconds: 6));
    } else {
      final data = Map<String, dynamic>.from(snap.value as Map);
      status = data['status']?.toString() ?? 'pending';
    }

    final pairingToken = await _createPairingSession(deviceUid);

    return {
      'success': true,
      'device_uid': deviceUid,
      'pairing_token': pairingToken,
      'status': status,
    };
  }

  static Future<String> _createPairingSession(String deviceUid) async {
    final token = _generateToken();
    final expiresAt = DateTime.now()
        .add(const Duration(minutes: _pairingExpiryMinutes))
        .millisecondsSinceEpoch;

    await _pairingRef.child(deviceUid).set({
      'pairing_token': token,
      'status': 'pending',
      'expires_at': expiresAt,
    }).timeout(const Duration(seconds: 6));

    return token;
  }

  static String _generateToken() {
    const chars =
        'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789';
    final rand = Random.secure();
    return List.generate(32, (_) => chars[rand.nextInt(chars.length)]).join();
  }

  /// Refreshes pairing info (used if the QR/token has expired).
  static Future<Map<String, dynamic>> getPairingInfo(String deviceUid) async {
    final snap = await _pairingRef.child(deviceUid).get().timeout(const Duration(seconds: 6));
    final deviceSnap = await _devicesRef.child(deviceUid).get().timeout(const Duration(seconds: 6));
    final deviceStatus = deviceSnap.exists
        ? (Map<String, dynamic>.from(deviceSnap.value as Map))['status']?.toString()
        : null;

    if (!snap.exists) {
      final token = await _createPairingSession(deviceUid);
      return {'success': true, 'device_uid': deviceUid, 'pairing_token': token};
    }

    final session = Map<String, dynamic>.from(snap.value as Map);
    final expiresAt = session['expires_at'] as int?;
    final isExpired = expiresAt == null ||
        DateTime.now().millisecondsSinceEpoch > expiresAt ||
        session['status'] == 'expired';

    if (isExpired && deviceStatus != 'active') {
      final token = await _createPairingSession(deviceUid);
      return {'success': true, 'device_uid': deviceUid, 'pairing_token': token};
    }

    return {
      'success': true,
      'device_uid': deviceUid,
      'pairing_token': session['pairing_token'],
    };
  }

  static Future<Map<String, dynamic>> getStatus(String deviceUid) async {
    await _ensureSignedIn();
    final snap = await _devicesRef.child(deviceUid).get().timeout(const Duration(seconds: 6));
    if (!snap.exists) {
      throw ApiException('Device not found.');
    }
    final data = Map<String, dynamic>.from(snap.value as Map);
    final status = data['status']?.toString() ?? 'pending';
    return {
      'success': true,
      'device_uid': deviceUid,
      'status': status,
      'paired': status == 'active',
    };
  }

  static Future<void> sendHeartbeat(String deviceUid) async {
    await _ensureSignedIn();
    await _devicesRef
        .child(deviceUid)
        .update({'last_seen': DateTime.now().millisecondsSinceEpoch});
  }

  /// Realtime stream that emits whenever content assignments change in Firebase
  static Stream<DatabaseEvent> watchDeviceContents(String deviceUid) {
    return _devicesRef.child(deviceUid).child('contents').onValue;
  }

  /// Fetches media files from Firebase Storage belonging ONLY to this specific device (content/$deviceUid/).
  /// Guarantees that each screen only sees and plays its own dedicated media storage!
  static Future<List<ContentItem>> fetchContentFromStorage({required String deviceUid}) async {
    final List<ContentItem> results = [];
    final Set<String> seenUrls = {};
    final devicePrefix = 'content/$deviceUid/';

    // 1. Try Firebase Storage SDK strictly for this device folder
    try {
      final storage = FirebaseStorage.instance;
      final deviceFolder = await storage.ref('content/$deviceUid').listAll();
      for (final item in deviceFolder.items) {
        final url = await item.getDownloadURL();
        if (seenUrls.add(url)) {
          results.add(_contentItemFromRef(item, url));
        }
      }
    } catch (e) {
      debugPrint('Storage SDK listing error for content/$deviceUid: $e');
    }

    // 2. High-reliability REST API fallback, strictly filtered by this device's prefix
    if (results.isEmpty) {
      try {
        final prefixParam = Uri.encodeComponent(devicePrefix);
        final restUriWithPrefix = Uri.parse(
            'https://firebasestorage.googleapis.com/v0/b/$storageBucketName/o?prefix=$prefixParam');
        var response =
            await http.get(restUriWithPrefix).timeout(const Duration(seconds: 10));

        if (response.statusCode != 200) {
          final restUriRoot = Uri.parse(
              'https://firebasestorage.googleapis.com/v0/b/$storageBucketName/o');
          response =
              await http.get(restUriRoot).timeout(const Duration(seconds: 10));
        }

        if (response.statusCode == 200) {
          final data = jsonDecode(response.body) as Map<String, dynamic>;
          final items = data['items'] as List<dynamic>? ?? [];

          for (final item in items) {
            if (item is Map) {
              final name = item['name']?.toString() ?? '';
              // Strict device isolation: MUST belong to content/$deviceUid/
              if (!name.startsWith(devicePrefix)) continue;

              final encodedName = Uri.encodeComponent(name);
              final directUrl =
                  'https://firebasestorage.googleapis.com/v0/b/$storageBucketName/o/$encodedName?alt=media';

              if (seenUrls.add(directUrl)) {
                final filename = name.split('/').last;
                final contentType =
                    item['contentType']?.toString().toLowerCase() ?? '';
                final isVideo = _isVideoFile(name) ||
                    _isVideoFile(directUrl) ||
                    contentType.startsWith('video');

                results.add(ContentItem(
                  id: name.replaceAll(RegExp(r'[^a-zA-Z0-9_\-]'), '_'),
                  title: filename.isNotEmpty ? filename : name,
                  type: isVideo ? 'video' : 'image',
                  url: directUrl,
                  duration: isVideo ? 15 : 8,
                ));
              }
            }
          }
        }
      } catch (e) {
        debugPrint('Firebase Storage REST API error for $devicePrefix: $e');
      }
    }

    return results;
  }


  static bool _isVideoFile(String path) {
    final clean = (Uri.tryParse(path)?.path ?? path.split('?').first).toLowerCase();
    return clean.endsWith('.mp4') ||
        clean.endsWith('.mov') ||
        clean.endsWith('.webm') ||
        clean.endsWith('.mkv') ||
        clean.endsWith('.avi') ||
        clean.endsWith('.m4v') ||
        clean.endsWith('.3gp') ||
        clean.endsWith('.ts') ||
        clean.endsWith('.m3u8');
  }

  static bool _isImageFile(String path) {
    final clean = (Uri.tryParse(path)?.path ?? path.split('?').first).toLowerCase();
    return clean.endsWith('.jpg') ||
        clean.endsWith('.jpeg') ||
        clean.endsWith('.png') ||
        clean.endsWith('.webp') ||
        clean.endsWith('.gif') ||
        clean.endsWith('.bmp');
  }

  static String normalizeWebUrl(String raw) {
    var url = raw.trim();
    if (url.isEmpty) return '';
    // Fix accidental double scheme like https://https://example.com
    url = url.replaceFirstMapped(
      RegExp(r'^https?://(https?://)', caseSensitive: false),
      (m) => m.group(1)!,
    );
    if (!url.startsWith('http://') && !url.startsWith('https://')) {
      url = 'https://$url';
    }
    return url;
  }

  static ContentItem _contentItemFromRef(Reference ref, String downloadUrl) {
    final name = ref.name;
    final isVideo = _isVideoFile(name) || _isVideoFile(downloadUrl);
    return ContentItem(
      id: ref.fullPath.replaceAll(RegExp(r'[^a-zA-Z0-9_\-]'), '_'),
      title: name,
      type: isVideo ? 'video' : 'image',
      url: downloadUrl,
      duration: isVideo ? 15 : 8,
    );
  }

  static Map<String, dynamic> _toMap(dynamic val) {
    if (val == null) return {};
    if (val is Map) {
      return val.map((k, v) => MapEntry(k.toString(), v));
    }
    if (val is List) {
      final map = <String, dynamic>{};
      for (var i = 0; i < val.length; i++) {
        if (val[i] != null) {
          map[i.toString()] = val[i];
        }
      }
      return map;
    }
    return {};
  }

  /// Returns the current playlist for this device.
  /// Uses live Firebase Storage bucket contents for this deviceUid as the primary source of truth
  /// so additions and deletions in Firebase Storage for this screen are immediately reflected.
  static Future<List<ContentItem>> sync(String deviceUid) async {
    await _ensureSignedIn();

    // 1. Fetch current live files directly from Firebase Storage bucket
    final storageItems = await fetchContentFromStorage(deviceUid: deviceUid);

    // 2. Also check if Realtime Database has items (e.g. custom web streams or database-only items)
    final rtdbItems = <ContentItem>[];
    try {
      final linkSnap =
          await _devicesRef.child(deviceUid).child('contents').get();
      if (linkSnap.exists && linkSnap.value != null) {
        final linked = _toMap(linkSnap.value);
        for (final e in linked.entries) {
          final contentId = e.key.toString();
          if (contentId.isEmpty) continue;

          final cSnap = await _contentsRef.child(contentId).get();
          if (!cSnap.exists || cSnap.value == null) continue;
          final cData = _toMap(cSnap.value);
          if (cData.isEmpty) continue;

          final status = cData['status']?.toString().toLowerCase() ?? 'active';
          if (status == 'inactive') continue;

          final rawUrl = cData['url'] ??
              cData['download_url'] ??
              cData['storage_path'] ??
              cData['media_url'] ??
              '';
          final trimmedUrl = rawUrl.toString().trim();
          if (trimmedUrl.isEmpty) continue;

          final contentTypeLower = cData['content_type']?.toString().toLowerCase() ?? '';
          final isDeclaredWeb = contentTypeLower.contains('web') ||
              contentTypeLower.contains('url') ||
              contentTypeLower.contains('page');

          final normalizedUrl = isDeclaredWeb ? normalizeWebUrl(trimmedUrl) : trimmedUrl;
          final isDirectVideo = _isVideoFile(normalizedUrl) ||
              (!isDeclaredWeb && contentTypeLower.contains('video'));
          final isDirectImage = !isDirectVideo &&
              (_isImageFile(normalizedUrl) ||
                  (!isDeclaredWeb && contentTypeLower.contains('image')));
          final resolvedType = isDirectVideo
              ? 'video'
              : (isDirectImage ? 'image' : (isDeclaredWeb ? 'web' : 'image'));

          rtdbItems.add(ContentItem(
            id: contentId,
            title: cData['title']?.toString() ?? 'Content $contentId',
            type: resolvedType,
            url: normalizedUrl,
            duration: cData['duration'] is int
                ? cData['duration'] as int
                : int.tryParse('${cData['duration']}') ??
                    (resolvedType == 'web' ? 30 : (resolvedType == 'video' ? 15 : 8)),
          ));
        }
      }
    } catch (e) {
      debugPrint('RTDB sync error for $deviceUid: $e');
    }

    // Live Firebase Storage items represent real uploaded media (additions/deletions);
    // keep RTDB web pages (and any RTDB-only items) merged in the playlist.
    if (storageItems.isNotEmpty) {
      final merged = List<ContentItem>.from(storageItems);
      if (rtdbItems.isNotEmpty) {
        final rtdbMap = {for (final r in rtdbItems) r.title: r};
        for (int i = 0; i < merged.length; i++) {
          final s = merged[i];
          final match = rtdbMap[s.title];
          if (match != null && match.duration > 0) {
            merged[i] = ContentItem(
              id: s.id,
              title: match.title.isNotEmpty ? match.title : s.title,
              type: s.type,
              url: s.url,
              duration: match.duration,
            );
          }
        }
        final storageBaseUrls =
            merged.map((s) => s.url.split('?').first).toSet();
        for (final r in rtdbItems) {
          final baseUrl = r.url.split('?').first;
          if (r.type == 'web' || !storageBaseUrls.contains(baseUrl)) {
            merged.add(r);
          }
        }
      }
      merged.sort((a, b) => a.title.compareTo(b.title));
      return merged;
    }

    return rtdbItems;
  }
}
