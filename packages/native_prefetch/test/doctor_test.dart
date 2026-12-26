import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:native_prefetch/src/doctor/doctor_models.dart';
import 'package:native_prefetch/src/doctor/doctor_runner.dart';

void main() {
  late Directory tempDir;
  const NativePrefetchDoctor doctor = NativePrefetchDoctor();

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('npf_doctor_test_');
  });

  tearDown(() {
    if (tempDir.existsSync()) {
      tempDir.deleteSync(recursive: true);
    }
  });

  void writeFile(String relativePath, String content) {
    final File file = File('${tempDir.path}/$relativePath');
    file.parent.createSync(recursive: true);
    file.writeAsStringSync(content);
  }

  void createValidProject() {
    writeFile(
      'ios/Runner/Runner.entitlements',
      '''
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0">
<dict>
  <key>com.apple.security.application-groups</key>
  <array>
    <string>group.com.example.app</string>
  </array>
  <key>keychain-access-groups</key>
  <array>
    <string>\$(AppIdentifierPrefix)com.example.app.shared</string>
  </array>
</dict>
</plist>
''',
    );
    writeFile(
      'ios/PrefetchNSE/PrefetchNSE.entitlements',
      '''
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0">
<dict>
  <key>com.apple.security.application-groups</key>
  <array>
    <string>group.com.example.app</string>
  </array>
  <key>keychain-access-groups</key>
  <array>
    <string>\$(AppIdentifierPrefix)com.example.app.shared</string>
  </array>
</dict>
</plist>
''',
    );
    writeFile(
      'ios/Runner/Info.plist',
      '''
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0">
<dict>
  <key>BGTaskSchedulerPermittedIdentifiers</key>
  <array>
    <string>dev.nativeprefetch.refresh</string>
  </array>
  <key>UIBackgroundModes</key>
  <array>
    <string>fetch</string>
    <string>remote-notification</string>
  </array>
</dict>
</plist>
''',
    );
    writeFile(
      'ios/PrefetchNSE/NotificationService.swift',
      '''
import NativePrefetchCore
import UserNotifications

final class NotificationService: PrefetchNotificationServiceExtension {
  override var appGroupId: String { "group.com.example.app" }
}
''',
    );
    writeFile(
      'ios/Podfile',
      '''
target 'Runner' do
  flutter_install_all_ios_pods File.dirname(File.realpath(__FILE__))
end

target 'PrefetchNSE' do
  pod 'NativePrefetchCore', :path => '../native/NativePrefetchCore'
end
''',
    );
    writeFile(
      'android/app/src/main/AndroidManifest.xml',
      '''
<manifest xmlns:android="http://schemas.android.com/apk/res/android"
    xmlns:tools="http://schemas.android.com/tools">
  <application>
    <meta-data
        android:name="native_prefetch.forward_foreground_to_flutterfire"
        android:value="true" />
    <receiver
        android:name="io.flutter.plugins.firebase.messaging.FlutterFirebaseMessagingReceiver"
        tools:node="remove" />
    <receiver
        android:name="dev.nativeprefetch.native_prefetch.NativePrefetchFcmReceiver"
        android:exported="true"
        android:permission="com.google.android.c2dm.permission.SEND" />
  </application>
</manifest>
''',
    );
  }

  test('valid iOS + Android Mode A project passes all checks', () {
    createValidProject();

    final DoctorReport report = doctor.run(tempDir);
    expect(report.hasFailures, isFalse);
    expect(report.hasWarnings, isFalse);
    expect(report.exitCode, 0);
    expect(
      report.checks.every((DoctorCheckResult c) => c.severity == DoctorSeverity.pass),
      isTrue,
    );

    final Map<String, dynamic> decoded =
        jsonDecode(report.toJsonString()) as Map<String, dynamic>;
    expect(decoded['status'], 'pass');
    expect((decoded['checks'] as List<dynamic>).length, 4);
  });

  test('fails on mismatched App Group between Runner and NSE', () {
    createValidProject();
    writeFile(
      'ios/PrefetchNSE/PrefetchNSE.entitlements',
      '''
<plist version="1.0">
<dict>
  <key>com.apple.security.application-groups</key>
  <array>
    <string>group.com.example.other</string>
  </array>
</dict>
</plist>
''',
    );

    final DoctorReport report = doctor.run(tempDir);
    expect(report.hasFailures, isTrue);
    expect(report.exitCode, 1);
    final DoctorCheckResult entCheck = report.checks
        .firstWhere((DoctorCheckResult c) => c.id == 'ios_entitlements');
    expect(entCheck.severity, DoctorSeverity.fail);
    expect(entCheck.message, contains('mismatch'));
  });

  test('fails when BGTaskSchedulerPermittedIdentifiers is missing', () {
    createValidProject();
    writeFile(
      'ios/Runner/Info.plist',
      '<plist version="1.0"><dict></dict></plist>',
    );

    final DoctorReport report = doctor.run(tempDir);
    final DoctorCheckResult plistCheck = report.checks
        .firstWhere((DoctorCheckResult c) => c.id == 'ios_info_plist');
    expect(plistCheck.severity, DoctorSeverity.fail);
  });

  test('fails when Flutter is imported in NSE or linked in Podfile NSE target',
      () {
    createValidProject();
    writeFile(
      'ios/PrefetchNSE/NotificationService.swift',
      '''
import Flutter
import NativePrefetchCore
import UserNotifications

final class NotificationService: UNNotificationServiceExtension {}
''',
    );

    final DoctorReport report = doctor.run(tempDir);
    final DoctorCheckResult nseCheck = report.checks
        .firstWhere((DoctorCheckResult c) => c.id == 'ios_nse_linking');
    expect(nseCheck.severity, DoctorSeverity.fail);
    expect(nseCheck.message, contains('import Flutter'));
  });

  test('fails when NativePrefetchFcmReceiver lacks c2dm.permission.SEND', () {
    createValidProject();
    writeFile(
      'android/app/src/main/AndroidManifest.xml',
      '''
<manifest xmlns:android="http://schemas.android.com/apk/res/android">
  <application>
    <receiver
        android:name="dev.nativeprefetch.native_prefetch.NativePrefetchFcmReceiver"
        android:exported="true" />
  </application>
</manifest>
''',
    );

    final DoctorReport report = doctor.run(tempDir);
    final DoctorCheckResult androidCheck = report.checks
        .firstWhere((DoctorCheckResult c) => c.id == 'android_manifest');
    expect(androidCheck.severity, DoctorSeverity.fail);
    expect(androidCheck.message, contains('c2dm.permission.SEND'));
  });
}
