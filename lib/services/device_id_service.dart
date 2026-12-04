import 'dart:math';
import 'package:shared_preferences/shared_preferences.dart';

/// Generates a permanent Device UID on first launch and persists it locally
/// so it survives app restarts. Format: DEVICE-XXXXXXXX (8 hex chars).
class DeviceIdService {
  static const String _prefsKey = 'signage_device_uid';

  static Future<String> getOrCreateDeviceId() async {
    final prefs = await SharedPreferences.getInstance();
    final existing = prefs.getString(_prefsKey);

    if (existing != null && existing.isNotEmpty) {
      return existing;
    }

    final newId = _generateDeviceId();
    await prefs.setString(_prefsKey, newId);
    return newId;
  }

  static String _generateDeviceId() {
    const chars = '0123456789ABCDEF';
    final rand = Random.secure();
    final suffix =
        List.generate(8, (_) => chars[rand.nextInt(chars.length)]).join();
    return 'DEVICE-$suffix';
  }
}
