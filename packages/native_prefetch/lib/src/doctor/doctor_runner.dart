import 'dart:io';

import 'doctor_models.dart';

/// Static configuration auditor for Flutter apps integrating `native_prefetch`.
///
/// Validates the normative setup requirements from `docs/SPEC.md` §10.3:
/// 1. Matching iOS App Group & Keychain Access Group IDs across Runner & NSE.
/// 2. `BGTaskSchedulerPermittedIdentifiers` in `ios/Runner/Info.plist`.
/// 3. `NativePrefetchCore` linked in NSE and zero `Flutter.framework` in NSE.
/// 4. `AndroidManifest.xml` receiver permission (`c2dm.permission.SEND`),
///    Mode A/B/C coexistence, and `WorkManager` setup.
class NativePrefetchDoctor {
  const NativePrefetchDoctor();

  /// Runs all static checks against [projectDir].
  DoctorReport run(Directory projectDir) {
    final List<DoctorCheckResult> checks = <DoctorCheckResult>[
      _checkIosEntitlements(projectDir),
      _checkIosInfoPlist(projectDir),
      _checkIosNseLinking(projectDir),
      _checkAndroidManifest(projectDir),
    ];

    return DoctorReport(
      projectPath: projectDir.path,
      checks: checks,
    );
  }

  DoctorCheckResult _checkIosEntitlements(Directory projectDir) {
    final Directory iosDir = Directory('${projectDir.path}/ios');
    if (!iosDir.existsSync()) {
      return const DoctorCheckResult(
        id: 'ios_entitlements',
        title: 'iOS App Group & Keychain Entitlements',
        severity: DoctorSeverity.skipped,
        message: 'No ios/ directory found; skipping iOS entitlements check.',
      );
    }

    final List<File> entitlements = _findFiles(
      iosDir,
      (File f) => f.path.toLowerCase().endsWith('.entitlements'),
    );

    if (entitlements.isEmpty) {
      return const DoctorCheckResult(
        id: 'ios_entitlements',
        title: 'iOS App Group & Keychain Entitlements',
        severity: DoctorSeverity.fail,
        message: 'No .entitlements files found under ios/.',
        remediation:
            'Add App Group and Keychain Access Group entitlements to both '
            'Runner and your Notification Service Extension target.',
      );
    }

    final List<File> runnerFiles = <File>[];
    final List<File> nseFiles = <File>[];
    for (final File file in entitlements) {
      final String normalized = file.path.replaceAll('\\', '/').toLowerCase();
      if (normalized.contains('/runner/')) {
        runnerFiles.add(file);
      } else {
        nseFiles.add(file);
      }
    }

    if (runnerFiles.isEmpty) {
      return const DoctorCheckResult(
        id: 'ios_entitlements',
        title: 'iOS App Group & Keychain Entitlements',
        severity: DoctorSeverity.fail,
        message: 'No Runner .entitlements file found under ios/Runner/.',
        remediation:
            'Enable App Groups and Keychain Sharing on the Runner target.',
      );
    }

    final Set<String> runnerGroups = <String>{};
    final Set<String> runnerKeychain = <String>{};
    for (final File f in runnerFiles) {
      final String content = f.readAsStringSync();
      runnerGroups.addAll(
        _extractPlistArray(content, 'com.apple.security.application-groups'),
      );
      runnerKeychain.addAll(
        _extractPlistArray(content, 'keychain-access-groups'),
      );
    }

    if (runnerGroups.isEmpty) {
      return const DoctorCheckResult(
        id: 'ios_entitlements',
        title: 'iOS App Group & Keychain Entitlements',
        severity: DoctorSeverity.fail,
        message:
            'Runner entitlements missing com.apple.security.application-groups.',
        remediation:
            'Add your App Group ID (e.g. group.com.example.app) to Runner '
            'entitlements.',
      );
    }

    if (nseFiles.isEmpty) {
      return DoctorCheckResult(
        id: 'ios_entitlements',
        title: 'iOS App Group & Keychain Entitlements',
        severity: DoctorSeverity.warning,
        message:
            'Runner App Group(s) found (${runnerGroups.join(', ')}), but no '
            'Notification Service Extension .entitlements file was detected.',
        remediation:
            'If using iOS NSE prefetching, add a matching .entitlements file '
            'to your NSE target with the same App Group & Keychain group.',
      );
    }

    final Set<String> nseGroups = <String>{};
    final Set<String> nseKeychain = <String>{};
    for (final File f in nseFiles) {
      final String content = f.readAsStringSync();
      nseGroups.addAll(
        _extractPlistArray(content, 'com.apple.security.application-groups'),
      );
      nseKeychain.addAll(
        _extractPlistArray(content, 'keychain-access-groups'),
      );
    }

    final Set<String> sharedGroups = runnerGroups.intersection(nseGroups);
    if (sharedGroups.isEmpty) {
      return DoctorCheckResult(
        id: 'ios_entitlements',
        title: 'iOS App Group & Keychain Entitlements',
        severity: DoctorSeverity.fail,
        message:
            'App Group mismatch between Runner (${runnerGroups.join(', ')}) '
            'and NSE (${nseGroups.isEmpty ? 'none' : nseGroups.join(', ')}).',
        remediation:
            'Configure the exact same com.apple.security.application-groups ID '
            'in both Runner and NSE .entitlements.',
      );
    }

    final Set<String> sharedKeychain = runnerKeychain.intersection(nseKeychain);
    if (runnerKeychain.isNotEmpty || nseKeychain.isNotEmpty) {
      if (sharedKeychain.isEmpty) {
        return DoctorCheckResult(
          id: 'ios_entitlements',
          title: 'iOS App Group & Keychain Entitlements',
          severity: DoctorSeverity.fail,
          message:
              'Keychain Access Group mismatch between Runner '
              '(${runnerKeychain.isEmpty ? 'none' : runnerKeychain.join(', ')}) '
              'and NSE '
              '(${nseKeychain.isEmpty ? 'none' : nseKeychain.join(', ')}).',
          remediation:
              'Configure the exact same keychain-access-groups entry in both '
              'Runner and NSE .entitlements.',
        );
      }
      return DoctorCheckResult(
        id: 'ios_entitlements',
        title: 'iOS App Group & Keychain Entitlements',
        severity: DoctorSeverity.pass,
        message:
            'Shared App Group (${sharedGroups.join(', ')}) and Keychain Access '
            'Group (${sharedKeychain.join(', ')}) match across Runner and NSE.',
      );
    }

    return DoctorCheckResult(
      id: 'ios_entitlements',
      title: 'iOS App Group & Keychain Entitlements',
      severity: DoctorSeverity.warning,
      message:
          'Shared App Group (${sharedGroups.join(', ')}) matches, but '
          'keychain-access-groups is not configured.',
      remediation:
          'Add keychain-access-groups to both Runner and NSE .entitlements if '
          'using encryptBodiesAtRest or shared auth tokens.',
    );
  }

  DoctorCheckResult _checkIosInfoPlist(Directory projectDir) {
    final Directory iosDir = Directory('${projectDir.path}/ios');
    if (!iosDir.existsSync()) {
      return const DoctorCheckResult(
        id: 'ios_info_plist',
        title: 'iOS Info.plist Background Task Setup',
        severity: DoctorSeverity.skipped,
        message: 'No ios/ directory found; skipping iOS Info.plist check.',
      );
    }

    final File infoPlist = File('${iosDir.path}/Runner/Info.plist');
    if (!infoPlist.existsSync()) {
      return const DoctorCheckResult(
        id: 'ios_info_plist',
        title: 'iOS Info.plist Background Task Setup',
        severity: DoctorSeverity.fail,
        message: 'ios/Runner/Info.plist not found.',
        remediation: 'Ensure ios/Runner/Info.plist exists in your Flutter app.',
      );
    }

    final String content = infoPlist.readAsStringSync();
    final List<String> taskIds =
        _extractPlistArray(content, 'BGTaskSchedulerPermittedIdentifiers');
    if (taskIds.isEmpty) {
      return const DoctorCheckResult(
        id: 'ios_info_plist',
        title: 'iOS Info.plist Background Task Setup',
        severity: DoctorSeverity.fail,
        message:
            'BGTaskSchedulerPermittedIdentifiers is missing or empty in '
            'ios/Runner/Info.plist.',
        remediation:
            'Add BGTaskSchedulerPermittedIdentifiers with your periodic '
            'prefetch task identifier (e.g. dev.nativeprefetch.refresh).',
      );
    }

    final List<String> bgModes =
        _extractPlistArray(content, 'UIBackgroundModes');
    final bool hasFetch = bgModes.contains('fetch');
    final bool hasRemote = bgModes.contains('remote-notification');
    if (!hasFetch && !hasRemote) {
      return DoctorCheckResult(
        id: 'ios_info_plist',
        title: 'iOS Info.plist Background Task Setup',
        severity: DoctorSeverity.warning,
        message:
            'BGTaskSchedulerPermittedIdentifiers configured '
            '(${taskIds.join(', ')}), but UIBackgroundModes does not include '
            'fetch or remote-notification.',
        remediation:
            'Add fetch and/or remote-notification to UIBackgroundModes in '
            'ios/Runner/Info.plist.',
      );
    }

    return DoctorCheckResult(
      id: 'ios_info_plist',
      title: 'iOS Info.plist Background Task Setup',
      severity: DoctorSeverity.pass,
      message:
          'BGTaskSchedulerPermittedIdentifiers (${taskIds.join(', ')}) and '
          'UIBackgroundModes (${bgModes.join(', ')}) are configured.',
    );
  }

  DoctorCheckResult _checkIosNseLinking(Directory projectDir) {
    final Directory iosDir = Directory('${projectDir.path}/ios');
    if (!iosDir.existsSync()) {
      return const DoctorCheckResult(
        id: 'ios_nse_linking',
        title: 'iOS NSE NativePrefetchCore Linking & Zero Flutter.framework',
        severity: DoctorSeverity.skipped,
        message: 'No ios/ directory found; skipping iOS NSE linking check.',
      );
    }

    final List<File> swiftFiles = _findFiles(
      iosDir,
      (File f) => f.path.toLowerCase().endsWith('.swift'),
    );

    final List<File> nseSwiftFiles = <File>[];
    for (final File f in swiftFiles) {
      final String normalized = f.path.replaceAll('\\', '/').toLowerCase();
      if (normalized.contains('/runner/') ||
          normalized.contains('/pods/') ||
          normalized.contains('/.symlinks/')) {
        continue;
      }
      final String source = f.readAsStringSync();
      if (source.contains('UNNotificationServiceExtension') ||
          source.contains('PrefetchNotificationServiceExtension') ||
          source.contains('NativePrefetchExtension')) {
        nseSwiftFiles.add(f);
      }
    }

    // Check for forbidden Flutter imports inside NSE Swift files.
    for (final File f in nseSwiftFiles) {
      final String source = f.readAsStringSync();
      if (RegExp(r'\bimport\s+Flutter\b').hasMatch(source)) {
        return DoctorCheckResult(
          id: 'ios_nse_linking',
          title: 'iOS NSE NativePrefetchCore Linking & Zero Flutter.framework',
          severity: DoctorSeverity.fail,
          message:
              'Forbidden `import Flutter` found in NSE source: ${f.path}.',
          remediation:
              'Remove Flutter imports from the Notification Service Extension '
              'and import only NativePrefetchCore to stay under the 24 MB '
              'Jetsam limit.',
        );
      }
    }

    // Check Podfile for NSE target linking NativePrefetchCore and not Flutter.
    final File podfile = File('${iosDir.path}/Podfile');
    bool podfileLinksCore = false;
    if (podfile.existsSync()) {
      final String podContent = podfile.readAsStringSync();
      if (podContent.contains('NativePrefetchCore')) {
        podfileLinksCore = true;
      }
      // Detect if a non-Runner target block calls flutter_install_all_ios_pods.
      final RegExp targetRegex = RegExp(
        r"""target\s+['"]([^'"]+)['"]\s+do([\s\S]*?)end""",
        multiLine: true,
      );
      for (final RegExpMatch match in targetRegex.allMatches(podContent)) {
        final String targetName = match.group(1) ?? '';
        final String body = match.group(2) ?? '';
        if (targetName != 'Runner' &&
            !targetName.endsWith('Tests') &&
            (body.contains('flutter_install_all_ios_pods') ||
                body.contains('Flutter.framework'))) {
          return DoctorCheckResult(
            id: 'ios_nse_linking',
            title: 'iOS NSE NativePrefetchCore Linking & Zero Flutter.framework',
            severity: DoctorSeverity.fail,
            message:
                'Non-Runner target "$targetName" in ios/Podfile links Flutter '
                'pods/framework.',
            remediation:
                'Link only `pod \'NativePrefetchCore\'` (or SwiftPM '
                'NativePrefetchCore) in "$targetName" — never Flutter.',
          );
        }
      }
    }

    // Check project.pbxproj for NativePrefetchCore SwiftPM / CocoaPods ref.
    final File pbxproj =
        File('${iosDir.path}/Runner.xcodeproj/project.pbxproj');
    bool pbxLinksCore = false;
    if (pbxproj.existsSync()) {
      final String pbxContent = pbxproj.readAsStringSync();
      pbxLinksCore = pbxContent.contains('NativePrefetchCore');
    }

    if (nseSwiftFiles.isEmpty && !podfileLinksCore && !pbxLinksCore) {
      return const DoctorCheckResult(
        id: 'ios_nse_linking',
        title: 'iOS NSE NativePrefetchCore Linking & Zero Flutter.framework',
        severity: DoctorSeverity.warning,
        message:
            'No iOS Notification Service Extension target detected in ios/.',
        remediation:
            'Add a Notification Service Extension linking NativePrefetchCore '
            '(via SwiftPM or CocoaPods) to enable iOS push prefetching.',
      );
    }

    if (!podfileLinksCore && !pbxLinksCore) {
      return const DoctorCheckResult(
        id: 'ios_nse_linking',
        title: 'iOS NSE NativePrefetchCore Linking & Zero Flutter.framework',
        severity: DoctorSeverity.fail,
        message:
            'NSE Swift files detected, but NativePrefetchCore is not linked in '
            'ios/Podfile or project.pbxproj.',
        remediation:
            'Add NativePrefetchCore via SwiftPM or `pod \'NativePrefetchCore\'` '
            'to your NSE target.',
      );
    }

    return const DoctorCheckResult(
      id: 'ios_nse_linking',
      title: 'iOS NSE NativePrefetchCore Linking & Zero Flutter.framework',
      severity: DoctorSeverity.pass,
      message:
          'NativePrefetchCore is linked for NSE with zero Flutter.framework '
          'references.',
    );
  }

  DoctorCheckResult _checkAndroidManifest(Directory projectDir) {
    final Directory androidDir = Directory('${projectDir.path}/android');
    if (!androidDir.existsSync()) {
      return const DoctorCheckResult(
        id: 'android_manifest',
        title: 'Android Manifest FCM Permission & Coexistence',
        severity: DoctorSeverity.skipped,
        message:
            'No android/ directory found; skipping Android manifest check.',
      );
    }

    final File appManifest =
        File('${androidDir.path}/app/src/main/AndroidManifest.xml');
    final File libManifest =
        File('${androidDir.path}/src/main/AndroidManifest.xml');
    final File? manifest = appManifest.existsSync()
        ? appManifest
        : (libManifest.existsSync() ? libManifest : null);

    if (manifest == null) {
      return const DoctorCheckResult(
        id: 'android_manifest',
        title: 'Android Manifest FCM Permission & Coexistence',
        severity: DoctorSeverity.fail,
        message: 'AndroidManifest.xml not found under android/.',
        remediation:
            'Ensure android/app/src/main/AndroidManifest.xml exists.',
      );
    }

    final String content = manifest.readAsStringSync();

    // If NativePrefetchFcmReceiver is explicitly declared in this manifest,
    // verify it enforces com.google.android.c2dm.permission.SEND.
    final RegExp receiverBlockRegex = RegExp(
      r'<receiver\b[^>]*NativePrefetchFcmReceiver[^>]*>',
      dotAll: true,
    );
    final RegExpMatch? receiverMatch = receiverBlockRegex.firstMatch(content);
    if (receiverMatch != null) {
      final String receiverTag = receiverMatch.group(0) ?? '';
      if (!receiverTag.contains('com.google.android.c2dm.permission.SEND')) {
        return const DoctorCheckResult(
          id: 'android_manifest',
          title: 'Android Manifest FCM Permission & Coexistence',
          severity: DoctorSeverity.fail,
          message:
              'NativePrefetchFcmReceiver is missing '
              'android:permission="com.google.android.c2dm.permission.SEND".',
          remediation:
              'Add android:permission="com.google.android.c2dm.permission.SEND" '
              'to NativePrefetchFcmReceiver to prevent spoofed broadcasts.',
        );
      }
    }

    // Check WorkManager InitializationProvider removal pitfall.
    final bool removesWmInit = content.contains('WorkManagerInitializer') &&
        content.contains('tools:node="remove"');
    if (removesWmInit) {
      return const DoctorCheckResult(
        id: 'android_manifest',
        title: 'Android Manifest FCM Permission & Coexistence',
        severity: DoctorSeverity.warning,
        message:
            'AndroidManifest.xml removes WorkManagerInitializer. Ensure your '
            'Application class implements Configuration.Provider.',
        remediation:
            'Keep default WorkManagerInitializer or provide a custom '
            'WorkManager Configuration.Provider in Application.',
      );
    }

    // Detect Mode A (FlutterFirebaseMessagingReceiver removed) consistency.
    final bool removesFlutterFireReceiver =
        content.contains('FlutterFirebaseMessagingReceiver') &&
            content.contains('tools:node="remove"');
    final bool setsForwardMeta =
        content.contains('native_prefetch.forward_foreground_to_flutterfire');

    if (removesFlutterFireReceiver && !setsForwardMeta) {
      return const DoctorCheckResult(
        id: 'android_manifest',
        title: 'Android Manifest FCM Permission & Coexistence',
        severity: DoctorSeverity.warning,
        message:
            'Mode A detected (FlutterFirebaseMessagingReceiver removed), but '
            'meta-data `native_prefetch.forward_foreground_to_flutterfire` is '
            'not declared.',
        remediation:
            'Add <meta-data '
            'android:name="native_prefetch.forward_foreground_to_flutterfire" '
            'android:value="true" /> to forward foreground pushes to '
            'firebase_messaging.',
      );
    }

    final String modeLabel = removesFlutterFireReceiver
        ? 'Mode A (Zero-Engine Replacement)'
        : (receiverMatch != null
            ? 'Explicit Receiver Declaration'
            : 'Merged Plugin Receiver (Mode B/C)');

    return DoctorCheckResult(
      id: 'android_manifest',
      title: 'Android Manifest FCM Permission & Coexistence',
      severity: DoctorSeverity.pass,
      message: 'AndroidManifest.xml verified ($modeLabel).',
    );
  }

  List<File> _findFiles(Directory root, bool Function(File) predicate) {
    final List<File> results = <File>[];
    if (!root.existsSync()) {
      return results;
    }
    for (final FileSystemEntity entity
        in root.listSync(recursive: true, followLinks: false)) {
      if (entity is File && predicate(entity)) {
        results.add(entity);
      }
    }
    return results;
  }

  List<String> _extractPlistArray(String plistXml, String key) {
    final RegExp keyArrayRegex = RegExp(
      '<key>${RegExp.escape(key)}</key>\\s*<array>([\\s\\S]*?)</array>',
      multiLine: true,
    );
    final RegExpMatch? match = keyArrayRegex.firstMatch(plistXml);
    if (match == null) {
      return const <String>[];
    }
    final String arrayBody = match.group(1) ?? '';
    final RegExp stringRegex = RegExp(r'<string>([^<]+)</string>');
    return stringRegex
        .allMatches(arrayBody)
        .map((RegExpMatch m) => (m.group(1) ?? '').trim())
        .where((String s) => s.isNotEmpty)
        .toList();
  }
}
