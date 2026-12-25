import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'native_prefetch_platform_interface.dart';

/// An implementation of [NativePrefetchPlatform] that uses method channels.
class MethodChannelNativePrefetch extends NativePrefetchPlatform {
  /// The method channel used to interact with the native platform.
  @visibleForTesting
  final methodChannel = const MethodChannel('native_prefetch');

  @override
  Future<String?> getPlatformVersion() async {
    final version = await methodChannel.invokeMethod<String>(
      'getPlatformVersion',
    );
    return version;
  }
}
