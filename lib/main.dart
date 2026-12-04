import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'firebase_options.dart';
import 'services/device_id_service.dart';
import 'services/api_service.dart';
import 'services/storage_service.dart';
import 'screens/pairing_screen.dart';
import 'screens/player_screen.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  
  try {
    await Firebase.initializeApp(options: DefaultFirebaseOptions.currentPlatform);
    if (FirebaseAuth.instance.currentUser == null) {
      await FirebaseAuth.instance.signInAnonymously();
    }
  } catch (e, stack) {
    debugPrint('Firebase initialization failed: $e\n$stack');
  }

  runApp(const SignageStbApp());
}

class SignageStbApp extends StatelessWidget {
  const SignageStbApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Digital Signage - STB',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        brightness: Brightness.dark,
        useMaterial3: true,
        colorSchemeSeed: Colors.indigo,
      ),
      home: const StbBootstrapScreen(),
    );
  }
}

/// Resolves the permanent Device UID, then decides whether to show the
/// pairing screen or jump straight to the player (if already paired and
/// there's local content, for fast offline restarts).
class StbBootstrapScreen extends StatefulWidget {
  const StbBootstrapScreen({super.key});

  @override
  State<StbBootstrapScreen> createState() => _StbBootstrapScreenState();
}

class _StbBootstrapScreenState extends State<StbBootstrapScreen> {
  @override
  void initState() {
    super.initState();
    SystemChrome.setPreferredOrientations(DeviceOrientation.values);
    _bootstrap();
  }

  Future<void> _bootstrap() async {
    final deviceUid = await DeviceIdService.getOrCreateDeviceId();
    final prefs = await SharedPreferences.getInstance();

    // Check pairing status with Firebase
    bool isPaired = false;
    try {
      final status = await StbApiService.getStatus(deviceUid);
      isPaired = status['paired'] == true;
      await prefs.setBool('signage_is_paired', isPaired);
    } catch (_) {
      // Offline fallback: when device powers on and network is still connecting,
      // jump straight to the player if device was previously paired or has local content
      final wasPaired = prefs.getBool('signage_is_paired') ?? false;
      final local = await StorageService.getLocalPlaylist();
      isPaired = wasPaired || local.isNotEmpty;
    }

    if (!mounted) return;

    Navigator.of(context).pushReplacement(
      MaterialPageRoute(
        builder: (_) => isPaired
            ? PlayerScreen(deviceUid: deviceUid)
            : PairingScreen(deviceUid: deviceUid),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return const Scaffold(
      backgroundColor: Color(0xFF0F1120),
      body: Center(child: CircularProgressIndicator(color: Colors.white)),
    );
  }
}
