import 'package:flutter/material.dart';

class StatusOverlay extends StatelessWidget {
  final String deviceUid;
  final String status;
  final String lastSync;

  const StatusOverlay({
    super.key,
    required this.deviceUid,
    required this.status,
    required this.lastSync,
  });

  @override
  Widget build(BuildContext context) {
    return Positioned(
      top: 24,
      left: 24,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
        decoration: BoxDecoration(
          color: const Color(0x8C000000),
          borderRadius: BorderRadius.circular(10),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text('Device: $deviceUid',
                style: const TextStyle(color: Colors.white, fontSize: 13)),
            Text('Status: $status',
                style: const TextStyle(color: Colors.white, fontSize: 13)),
            Text('Last Sync: $lastSync',
                style: const TextStyle(color: Colors.white, fontSize: 13)),
          ],
        ),
      ),
    );
  }
}
