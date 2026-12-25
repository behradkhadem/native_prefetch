import 'package:flutter/material.dart';
import 'package:native_prefetch/native_prefetch.dart';

void main() {
  runApp(const MyApp());
}

class MyApp extends StatefulWidget {
  const MyApp({super.key});

  @override
  State<MyApp> createState() => _MyAppState();
}

class _MyAppState extends State<MyApp> {
  late final CanonicalizedRequest _sampleKey;

  @override
  void initState() {
    super.initState();
    _sampleKey = RequestCanonicalizer.canonicalize(
      method: 'GET',
      url: 'https://api.example.com/v1/feed?b=2&a=1',
    );
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      home: Scaffold(
        appBar: AppBar(title: const Text('native_prefetch example')),
        body: Center(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Text(
              'Attached: ${NativePrefetch.isAttached}\n'
              'Sample key: ${_sampleKey.cacheKey}',
              textAlign: TextAlign.center,
            ),
          ),
        ),
      ),
    );
  }
}
