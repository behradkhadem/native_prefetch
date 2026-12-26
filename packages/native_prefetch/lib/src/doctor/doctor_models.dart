import 'dart:convert';

/// Severity of a single `native_prefetch:doctor` check.
enum DoctorSeverity {
  pass,
  warning,
  fail,
  skipped,
}

/// Result of an individual `native_prefetch:doctor` audit check.
class DoctorCheckResult {
  const DoctorCheckResult({
    required this.id,
    required this.title,
    required this.severity,
    required this.message,
    this.remediation,
  });

  final String id;
  final String title;
  final DoctorSeverity severity;
  final String message;
  final String? remediation;

  Map<String, Object?> toJson() => <String, Object?>{
        'id': id,
        'title': title,
        'severity': severity.name,
        'message': message,
        if (remediation != null) 'remediation': remediation,
      };
}

/// Complete audit report produced by `NativePrefetchDoctor`.
class DoctorReport {
  const DoctorReport({
    required this.projectPath,
    required this.checks,
  });

  final String projectPath;
  final List<DoctorCheckResult> checks;

  bool get hasFailures =>
      checks.any((DoctorCheckResult c) => c.severity == DoctorSeverity.fail);

  bool get hasWarnings =>
      checks.any((DoctorCheckResult c) => c.severity == DoctorSeverity.warning);

  int get exitCode => hasFailures ? 1 : 0;

  Map<String, Object?> toJson() => <String, Object?>{
        'projectPath': projectPath,
        'status': hasFailures ? 'fail' : (hasWarnings ? 'warning' : 'pass'),
        'checks': checks.map((DoctorCheckResult c) => c.toJson()).toList(),
      };

  String toJsonString({bool pretty = true}) {
    if (pretty) {
      return const JsonEncoder.withIndent('  ').convert(toJson());
    }
    return jsonEncode(toJson());
  }

  String formatHumanReadable() {
    final StringBuffer buffer = StringBuffer()
      ..writeln('native_prefetch doctor (v1.0.0)')
      ..writeln('Project: $projectPath')
      ..writeln('');

    for (final DoctorCheckResult check in checks) {
      final String badge = switch (check.severity) {
        DoctorSeverity.pass => '[PASS]',
        DoctorSeverity.warning => '[WARN]',
        DoctorSeverity.fail => '[FAIL]',
        DoctorSeverity.skipped => '[SKIP]',
      };
      buffer.writeln('$badge ${check.title} (${check.id})');
      buffer.writeln('       ${check.message}');
      if (check.remediation != null) {
        buffer.writeln('       Fix: ${check.remediation}');
      }
    }

    buffer.writeln('');
    if (hasFailures) {
      buffer.writeln('Doctor found configuration errors that must be fixed.');
    } else if (hasWarnings) {
      buffer.writeln('Doctor passed with warnings.');
    } else {
      buffer.writeln('All native_prefetch checks passed.');
    }
    return buffer.toString();
  }
}
