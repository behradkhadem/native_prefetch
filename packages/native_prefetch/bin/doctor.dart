import 'dart:io';

import 'package:native_prefetch/src/doctor/doctor_models.dart';
import 'package:native_prefetch/src/doctor/doctor_runner.dart';

/// CLI setup validator (`dart run native_prefetch:doctor`).
///
/// Usage:
///   dart run native_prefetch:doctor [--project <path>] [--json] [--help]
void main(List<String> args) {
  String projectPath = Directory.current.path;
  bool jsonOutput = false;

  for (int i = 0; i < args.length; i++) {
    final String arg = args[i];
    if (arg == '--help' || arg == '-h') {
      stdout.writeln('Usage: dart run native_prefetch:doctor [options]');
      stdout.writeln('');
      stdout.writeln('Options:');
      stdout.writeln(
        '  --project <path>  Path to Flutter project root (default: current directory)',
      );
      stdout.writeln('  --json            Output report as JSON');
      stdout.writeln('  -h, --help        Show this help message');
      return;
    } else if (arg == '--json') {
      jsonOutput = true;
    } else if (arg == '--project' && i + 1 < args.length) {
      projectPath = args[++i];
    } else if (arg.startsWith('--project=')) {
      projectPath = arg.substring('--project='.length);
    } else {
      stderr.writeln('Unknown argument: $arg');
      stderr.writeln('Run with --help for usage.');
      exitCode = 2;
      return;
    }
  }

  final Directory projectDir = Directory(projectPath);
  if (!projectDir.existsSync()) {
    stderr.writeln('Project directory does not exist: $projectPath');
    exitCode = 2;
    return;
  }

  const NativePrefetchDoctor doctor = NativePrefetchDoctor();
  final DoctorReport report = doctor.run(projectDir);

  if (jsonOutput) {
    stdout.writeln(report.toJsonString());
  } else {
    stdout.write(report.formatHumanReadable());
  }
  exitCode = report.exitCode;
}
