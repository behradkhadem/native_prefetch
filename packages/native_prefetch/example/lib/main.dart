import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:native_prefetch/native_prefetch.dart';

void main() {
  runApp(const NativePrefetchExampleApp());
}

class NativePrefetchExampleApp extends StatelessWidget {
  const NativePrefetchExampleApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'native_prefetch Example',
      theme: ThemeData(
        colorSchemeSeed: Colors.indigo,
        useMaterial3: true,
      ),
      home: const _HomePage(),
    );
  }
}

class _HomePage extends StatefulWidget {
  const _HomePage();

  @override
  State<_HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<_HomePage> {
  late final CanonicalizedRequest _sampleKey;
  String _status = 'Not attached';
  int? _attachLatencyUs;

  @override
  void initState() {
    super.initState();
    _sampleKey = RequestCanonicalizer.canonicalize(
      method: 'GET',
      url: 'https://api.example.com/v1/feed?b=2&a=1',
    );
  }

  Future<void> _attachAndConfigure() async {
    final Stopwatch sw = Stopwatch()..start();
    try {
      await NativePrefetch.attach(
        iosAppGroupId: 'group.dev.nativeprefetch.example',
        encryptBodiesAtRest: true,
      );
      sw.stop();
      setState(() {
        _attachLatencyUs = sw.elapsedMicroseconds;
        _status = 'Attached (${(sw.elapsedMicroseconds / 1000.0).toStringAsFixed(2)} ms)';
      });

      unawaited(
        NativePrefetch.configure(
          config: const NativePrefetchConfig(
            maxCacheSizeMb: 50,
            enableDebugLogs: true,
            encryptBodiesAtRest: true,
          ),
          endpoints: <PrefetchEndpoint>[
            PrefetchEndpoint.scheduled(
              id: 'home_feed',
              url: 'https://api.example.com/v1/feed',
              interval: const Duration(minutes: 15),
              ttl: const Duration(minutes: 30),
            ),
          ],
        ),
      );
    } catch (e) {
      sw.stop();
      setState(() {
        _status = 'Attach failed: $e';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('native_prefetch v1.0.0 Example')),
      body: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Card(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      'Status: $_status',
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                    if (_attachLatencyUs != null)
                      Text('Attach latency: $_attachLatencyUs us'),
                    const SizedBox(height: 8),
                    Text('Sample cache key:\n${_sampleKey.cacheKey}'),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 16),
            FilledButton.icon(
              onPressed: _attachAndConfigure,
              icon: const Icon(Icons.bolt),
              label: const Text('Run attach() + configure()'),
            ),
            const SizedBox(height: 12),
            OutlinedButton.icon(
              onPressed: () => NativePrefetchInspectorSheet.show(context),
              icon: const Icon(Icons.bug_report),
              label: const Text('Open NativePrefetchInspectorSheet'),
            ),
          ],
        ),
      ),
    );
  }
}
