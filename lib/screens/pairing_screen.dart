import 'dart:async';
import 'package:flutter/material.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../services/api_service.dart';
import 'player_screen.dart';

class PairingScreen extends StatefulWidget {
  final String deviceUid;

  const PairingScreen({super.key, required this.deviceUid});

  @override
  State<PairingScreen> createState() => _PairingScreenState();
}

class _PairingScreenState extends State<PairingScreen> {
  String? _pairingToken;
  String _statusText = 'Preparing device...';
  Timer? _pollTimer;
  bool _loading = true;
  bool _hasError = false;

  @override
  void initState() {
    super.initState();
    _initialize();
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    super.dispose();
  }

  Future<void> _initialize() async {
    try {
      final result = await StbApiService.registerDevice(widget.deviceUid);
      setState(() {
        _pairingToken = result['pairing_token'] as String?;
        _statusText = 'Waiting for mobile pairing...';
        _loading = false;
        _hasError = false;
      });
      _startPolling();
    } catch (e) {
      setState(() {
        _loading = false;
        _hasError = true;
        _statusText = 'Connection unavailable. Retrying...';
      });
      // Retry registration - keeps the demo resilient if the backend
      // isn't up yet when the STB boots.
      Future.delayed(const Duration(seconds: 5), _initialize);
    }
  }

  void _startPolling() {
    _pollTimer?.cancel();
    _pollTimer = Timer.periodic(const Duration(seconds: 4), (_) => _checkStatus());
  }

  Future<void> _checkStatus() async {
    try {
      final result = await StbApiService.getStatus(widget.deviceUid);
      final paired = result['paired'] == true;

      if (paired) {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setBool('signage_is_paired', true);
        _pollTimer?.cancel();
        setState(() => _statusText = 'Device Paired Successfully');
        await Future.delayed(const Duration(seconds: 1));
        if (!mounted) return;
        Navigator.of(context).pushReplacement(
          MaterialPageRoute(
            builder: (_) => PlayerScreen(deviceUid: widget.deviceUid),
          ),
        );
      }
    } catch (_) {}
  }

  Future<void> _refreshQr() async {
    try {
      final result = await StbApiService.getPairingInfo(widget.deviceUid);
      setState(() {
        _pairingToken = result['pairing_token'] as String?;
        _statusText = 'Waiting for mobile pairing...';
      });
    } catch (_) {
      setState(() => _statusText = 'Connection unavailable. Retrying...');
    }
  }

  String get _qrData =>
      'signage://pair?device=${widget.deviceUid}&token=${_pairingToken ?? ''}';

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFF0F1120),
      body: SafeArea(
        child: Center(
          child: _loading
              ? const CircularProgressIndicator(color: Colors.white)
              : SingleChildScrollView(
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      const Text(
                        'DIGITAL SIGNAGE',
                        style: TextStyle(
                          color: Colors.white,
                          fontSize: 28,
                          fontWeight: FontWeight.bold,
                          letterSpacing: 3,
                        ),
                      ),
                      const SizedBox(height: 12),
                      const Text(
                        'Scan this QR code using the mobile application',
                        style: TextStyle(color: Colors.white70, fontSize: 16),
                      ),
                      const SizedBox(height: 32),
                      Container(
                        padding: const EdgeInsets.all(20),
                        decoration: BoxDecoration(
                          color: Colors.white,
                          borderRadius: BorderRadius.circular(16),
                        ),
                        child: _pairingToken == null
                            ? const SizedBox(
                                width: 220,
                                height: 220,
                                child: Center(child: CircularProgressIndicator()),
                              )
                            : QrImageView(
                                data: _qrData,
                                size: 220,
                                backgroundColor: Colors.white,
                              ),
                      ),
                      const SizedBox(height: 32),
                      const Text('Device ID',
                          style: TextStyle(color: Colors.white54, fontSize: 14)),
                      const SizedBox(height: 6),
                      Text(
                        widget.deviceUid,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 24,
                          fontWeight: FontWeight.w600,
                          letterSpacing: 1.5,
                        ),
                      ),
                      const SizedBox(height: 28),
                      Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          if (!_hasError)
                            const SizedBox(
                              width: 14,
                              height: 14,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: Colors.tealAccent,
                              ),
                            ),
                          if (!_hasError) const SizedBox(width: 10),
                          Text(
                            _statusText,
                            style: TextStyle(
                              color: _hasError ? Colors.orangeAccent : Colors.tealAccent,
                              fontSize: 16,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 24),
                      TextButton(
                        onPressed: _refreshQr,
                        child: const Text('Refresh QR code',
                            style: TextStyle(color: Colors.white38)),
                      ),
                    ],
                  ),
                ),
        ),
      ),
    );
  }
}
