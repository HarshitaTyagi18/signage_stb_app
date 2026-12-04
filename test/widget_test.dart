import 'package:flutter_test/flutter_test.dart';
import 'package:signage_stb_app/services/api_service.dart';
import 'package:signage_stb_app/services/storage_service.dart';

void main() {
  group('Firebase Storage & Content Models', () {
    test('ContentItem and LocalContentItem serialization', () {
      final content = ContentItem(
        id: '101',
        title: 'Promotion Video',
        type: 'video',
        url: 'https://firebasestorage.googleapis.com/v0/b/thelocads-d72b4.firebasestorage.app/o/contents%2Fpromo.mp4?alt=media',
        duration: 15,
      );

      expect(content.id, '101');
      expect(content.type, 'video');

      final local = LocalContentItem(
        id: content.id,
        title: content.title,
        type: content.type,
        remoteUrl: content.url,
        localPath: '/data/user/0/com.example.signage_stb_app/app_flutter/cached_content_101.mp4',
        duration: content.duration,
      );

      final json = local.toJson();
      final reconstructed = LocalContentItem.fromJson(json);

      expect(reconstructed.id, '101');
      expect(reconstructed.title, 'Promotion Video');
      expect(reconstructed.type, 'video');
      expect(reconstructed.remoteUrl, content.url);
      expect(reconstructed.localPath, local.localPath);
      expect(reconstructed.duration, 15);
    });

    test('Web URL normalization and LocalContentItem web round-trip', () {
      expect(StbApiService.normalizeWebUrl('example.com'), 'https://example.com');
      expect(StbApiService.normalizeWebUrl('  http://192.168.1.5:8080/menu  '), 'http://192.168.1.5:8080/menu');
      expect(StbApiService.normalizeWebUrl('https://https://example.com/page'), 'https://example.com/page');
      expect(StbApiService.normalizeWebUrl('https://http://example.com'), 'http://example.com');

      final webItem = LocalContentItem(
        id: '202',
        title: 'Menu Page',
        type: 'web',
        remoteUrl: StbApiService.normalizeWebUrl('https://example.com/menu'),
        localPath: '',
        duration: 30,
      );
      final reconstructed = LocalContentItem.fromJson(webItem.toJson());
      expect(reconstructed.type, 'web');
      expect(reconstructed.remoteUrl, 'https://example.com/menu');
      expect(reconstructed.duration, 30);
    });
  });
}
