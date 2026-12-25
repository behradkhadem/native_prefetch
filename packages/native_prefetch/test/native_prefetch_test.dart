import 'package:flutter_test/flutter_test.dart';
import 'package:native_prefetch/native_prefetch.dart';
import 'package:native_prefetch/native_prefetch_method_channel.dart';
import 'package:native_prefetch/native_prefetch_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';

class MockNativePrefetchPlatform
    with MockPlatformInterfaceMixin
    implements NativePrefetchPlatform {
  @override
  Future<String?> getPlatformVersion() => Future<String?>.value('42');
}

void main() {
  final NativePrefetchPlatform initialPlatform = NativePrefetchPlatform.instance;

  test('$MethodChannelNativePrefetch is the default instance', () {
    expect(initialPlatform, isInstanceOf<MethodChannelNativePrefetch>());
  });

  test('getPlatformVersion delegates to platform interface', () async {
    final NativePrefetch plugin = NativePrefetch();
    final MockNativePrefetchPlatform fakePlatform = MockNativePrefetchPlatform();
    NativePrefetchPlatform.instance = fakePlatform;

    expect(await plugin.getPlatformVersion(), '42');
  });

  test('NPF1 format constants match specification', () {
    expect(NpfFormat.magicBytes, <int>[0x4E, 0x50, 0x46, 0x31]);
    expect(NpfFormat.flagBodyEncryptedAes256Gcm, 0x0001);
    expect(NpfFormat.maxMetadataBytes, 65536);
    expect(NpfFormat.gcmNonceBytes, 12);
    expect(NpfFormat.gcmTagBytes, 16);
  });

  test('PrefetchEndpoint constructors preserve method and trigger kind', () {
    final PrefetchEndpoint scheduled = PrefetchEndpoint.scheduled(
      id: 'home_feed',
      url: 'https://api.example.com/v1/feed',
      interval: const Duration(hours: 2),
      ttl: const Duration(hours: 6),
    );
    final PrefetchEndpoint pushPost = PrefetchEndpoint.onPushPost(
      id: 'graphql_inbox',
      urlTemplate: 'https://api.example.com/graphql',
      bodyTemplate: const <String, Object?>{'query': '{ viewer { id } }'},
      ttl: const Duration(minutes: 15),
    );

    expect(scheduled.method, PrefetchHttpMethod.get);
    expect(scheduled.trigger, PrefetchTriggerKind.scheduled);
    expect(pushPost.method, PrefetchHttpMethod.post);
    expect(pushPost.trigger, PrefetchTriggerKind.onPush);
  });
}
