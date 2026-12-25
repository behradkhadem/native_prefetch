/// In-app debug inspector widget for live `.npf` cache and diagnostics.
library;

import 'package:flutter/material.dart';

/// Modal bottom sheet widget displaying live `.npf` cache entries, recent
/// PII-redacted native logs, and per-host backoff state.
///
/// Full interactive inspection UI is scheduled for Phase 4.
class NativePrefetchInspectorSheet extends StatelessWidget {
  const NativePrefetchInspectorSheet({super.key});

  @override
  Widget build(BuildContext context) {
    return const SafeArea(
      child: Padding(
        padding: EdgeInsets.all(16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text(
              'Native Prefetch Inspector',
              style: TextStyle(fontSize: 18, fontWeight: FontWeight.w600),
            ),
            SizedBox(height: 8),
            Text('Inspector telemetry view will be populated in Phase 4.'),
          ],
        ),
      ),
    );
  }
}
