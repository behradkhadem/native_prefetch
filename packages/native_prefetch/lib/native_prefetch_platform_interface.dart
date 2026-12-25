import 'package:plugin_platform_interface/plugin_platform_interface.dart';

import 'native_prefetch_method_channel.dart';

abstract class NativePrefetchPlatform extends PlatformInterface {
  /// Constructs a NativePrefetchPlatform.
  NativePrefetchPlatform() : super(token: _token);

  static final Object _token = Object();

  static NativePrefetchPlatform _instance = MethodChannelNativePrefetch();

  /// The default instance of [NativePrefetchPlatform] to use.
  ///
  /// Defaults to [MethodChannelNativePrefetch].
  static NativePrefetchPlatform get instance => _instance;

  /// Platform-specific implementations should set this with their own
  /// platform-specific class that extends [NativePrefetchPlatform] when
  /// they register themselves.
  static set instance(NativePrefetchPlatform instance) {
    PlatformInterface.verifyToken(instance, _token);
    _instance = instance;
  }

  Future<String?> getPlatformVersion() {
    throw UnimplementedError('platformVersion() has not been implemented.');
  }
}
