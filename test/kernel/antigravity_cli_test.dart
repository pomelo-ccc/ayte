import 'dart:io';

import 'package:baocode/kernel/antigravity/antigravity_cli.dart';
import 'package:baocode/kernel/claude_code/claude_code_transport.dart';
import 'package:baocode/kernel/claude_code/claude_environment.dart';
import 'package:baocode/kernel/claude_code/claude_path_setting.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory temp;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('ayte-agy-cli-test-');
    LocalAntigravity.resetForTesting();
    LocalAntigravity.includeSystemDirsForTesting = false;
    AntigravityPathSetting.current = () => null;
    ClaudeEnvironment.use({
      'HOME': temp.path,
      'USERPROFILE': temp.path,
      'PATH': '',
    });
  });

  tearDown(() async {
    LocalAntigravity.resetForTesting();
    AntigravityPathSetting.current = () => null;
    ClaudeEnvironment.use(null);
    if (temp.existsSync()) {
      await temp.delete(recursive: true);
    }
  });

  String writeFakeAgy(String relativePath, String scriptBody) {
    final file = File(p.join(temp.path, relativePath));
    file.parent.createSync(recursive: true);
    file.writeAsStringSync(scriptBody);
    if (!Platform.isWindows) {
      Process.runSync('chmod', ['+x', file.path]);
    }
    return file.path;
  }

  group('AntigravityVersion', () {
    test('parses valid semver strings and rejects malformed versions', () {
      expect(AntigravityVersion.tryParse('1.5.25')?.toString(), '1.5.25');
      expect(
        AntigravityVersion.tryParse('agy v1.5.25-rc.2+build9')?.toString(),
        '1.5.25-rc.2',
      );
      expect(
        AntigravityVersion.tryParse('agy version 1.5.15 (abc123)')?.patch,
        15,
      );

      expect(AntigravityVersion.tryParse(null), isNull);
      expect(AntigravityVersion.tryParse('   '), isNull);
      expect(AntigravityVersion.tryParse('unknown'), isNull);
      expect(AntigravityVersion.tryParse('1.5'), isNull);
      expect(AntigravityVersion.tryParse('1.2.3.4'), isNull);
    });

    test('compares semver precedence accurately including pre-releases', () {
      final v1515 = AntigravityVersion.tryParse('1.5.15')!;
      final v1525 = AntigravityVersion.tryParse('1.5.25')!;
      final rc2 = AntigravityVersion.tryParse('1.5.25-rc.2')!;
      final rc10 = AntigravityVersion.tryParse('1.5.25-rc.10')!;
      final numPre = AntigravityVersion.tryParse('1.5.25-1')!;
      final buildA = AntigravityVersion.tryParse('1.5.25+build.a')!;
      final buildB = AntigravityVersion.tryParse('1.5.25+build.b')!;

      expect(v1525 > v1515, isTrue);
      expect(v1515 < v1525, isTrue);
      expect(v1525 > rc10, isTrue);
      expect(rc10 > rc2, isTrue);
      expect(numPre < rc2, isTrue);
      expect(buildA == buildB, isTrue);
      expect(AntigravityVersion.compareRaw('1.5.25', '1.5.15'), 1);
      expect(AntigravityVersion.compareRaw('1.5.25', 'nope'), isNull);
    });
  });

  group('LocalAntigravity multi-installation detection & preference', () {
    test(
      'prefers newest binary across PATH and standard directories and flags shadowed stale copy',
      () async {
        final exeName = Platform.isWindows ? 'agy.exe' : 'agy';
        final geminiBin = p.join('.gemini', 'bin', exeName);
        final localBin = p.join('.local', 'bin', exeName);
        final appBundleBin = p.join('.antigravity', 'antigravity', 'bin', exeName);

        final legacyPath = writeFakeAgy(geminiBin, '#!/bin/sh\necho "1.5.15"\n');
        final newestPath = writeFakeAgy(localBin, '#!/bin/sh\necho "1.5.25"\n');
        final bundlePath = writeFakeAgy(
          appBundleBin,
          '#!/bin/sh\necho "1.5.20"\n',
        );

        final env = {
          'HOME': temp.path,
          'USERPROFILE': temp.path,
          // Put stale ~/.gemini/bin ahead of ~/.local/bin in PATH.
          'PATH': [
            p.dirname(legacyPath),
            p.dirname(newestPath),
          ].join(Platform.isWindows ? ';' : ':'),
        };
        ClaudeEnvironment.use(env);

        final report = await LocalAntigravity.detectInstallations(
          environment: env,
          versionProbe: (exe, _) async => switch (exe) {
            _ when exe == legacyPath => '1.5.15',
            _ when exe == newestPath => '1.5.25',
            _ when exe == bundlePath => '1.5.20',
            _ => null,
          },
        );

        expect(report.configuredPathMissing, isFalse);
        expect(report.selected?.path, newestPath);
        expect(report.selected?.rawVersion, '1.5.25');
        expect(report.hasDuplicates, isTrue);
        expect(
          report.duplicateInstallations.map((d) => d.path).toList(),
          containsAll([legacyPath, bundlePath]),
        );

        final legacyEntry = report.installations.firstWhere(
          (i) => i.path == legacyPath,
        );
        expect(legacyEntry.shadowsSelected, isTrue);
        expect(legacyEntry.inPath, isTrue);
        expect(report.staleInstallations, contains(legacyEntry));

        if (!Platform.isWindows) {
          final located = await LocalAntigravity.locate();
          expect(located.executable, newestPath);
          final status = await LocalAntigravity.status();
          expect(status, isA<LocalClaudeFound>());
          final found = status! as LocalClaudeFound;
          expect(found.path, newestPath);
          expect(found.version, '1.5.25');
        }
      },
    );

    test('deduplicates symlinks pointing to the same physical binary', () async {
      if (Platform.isWindows) return;

      final target = writeFakeAgy(
        '.local/bin/agy',
        '#!/bin/sh\necho "1.5.25"\n',
      );
      final pathBinDir = Directory(p.join(temp.path, 'path_bin'))
        ..createSync(recursive: true);
      final symlinkPath = p.join(pathBinDir.path, 'agy');
      Link(symlinkPath).createSync(target);

      final env = {'HOME': temp.path, 'PATH': pathBinDir.path};
      final report = await LocalAntigravity.detectInstallations(
        environment: env,
        versionProbe: (exe, _) async => '1.5.25',
      );

      expect(report.installations, hasLength(1));
      expect(report.hasDuplicates, isFalse);
      expect(report.selected?.path, symlinkPath);
      expect(report.selected?.inPath, isTrue);
    });

    test(
      'respects explicit AntigravityPathSetting custom override even when newer candidates exist',
      () async {
        final exeName = Platform.isWindows ? 'agy.exe' : 'agy';
        final localPath = writeFakeAgy(
          p.join('.local', 'bin', exeName),
          '#!/bin/sh\necho "1.5.25"\n',
        );
        final customPath = writeFakeAgy(
          p.join('custom', exeName),
          '#!/bin/sh\necho "1.5.10"\n',
        );

        AntigravityPathSetting.current = () => customPath;
        final env = {'HOME': temp.path, 'USERPROFILE': temp.path, 'PATH': ''};
        ClaudeEnvironment.use(env);

        final report = await LocalAntigravity.detectInstallations(
          environment: env,
          versionProbe: (exe, _) async =>
              exe == customPath ? '1.5.10' : '1.5.25',
        );

        expect(report.selected?.path, customPath);
        expect(report.selected?.isCustom, isTrue);
        expect(report.duplicateInstallations.map((d) => d.path), [localPath]);

        final status = await LocalAntigravity.status();
        expect(status, isA<LocalClaudeFound>());
        expect((status! as LocalClaudeFound).path, customPath);

        final located = await LocalAntigravity.locate();
        expect(located.executable, customPath);

        // Missing custom path fails rather than falling back to standard binaries.
        final missingCustom = p.join(temp.path, 'missing', 'agy');
        AntigravityPathSetting.current = () => missingCustom;
        expect(await LocalAntigravity.status(), isA<LocalClaudeFailed>());
        await expectLater(
          LocalAntigravity.locate(),
          throwsA(isA<ClaudeUnavailable>()),
        );
      },
    );

    test(
      'prefers parseable version over unreadable candidate and falls back to priority order on ties',
      () async {
        final exeName = Platform.isWindows ? 'agy.exe' : 'agy';
        final brokenPath = writeFakeAgy(p.join('.gemini', 'bin', exeName), '');
        final workingPath = writeFakeAgy(
          p.join('.local', 'bin', exeName),
          '#!/bin/sh\necho "1.5.25"\n',
        );

        final env = {'HOME': temp.path, 'USERPROFILE': temp.path, 'PATH': ''};
        final report = await LocalAntigravity.detectInstallations(
          environment: env,
          versionProbe: (exe, _) async => exe == workingPath ? '1.5.25' : null,
        );
        expect(report.selected?.path, workingPath);
        expect(report.duplicateInstallations.map((d) => d.path), [brokenPath]);

        // When neither candidate reports a parseable version, priority order holds.
        final tieReport = await LocalAntigravity.detectInstallations(
          environment: env,
          versionProbe: (_, _) async => null,
        );
        expect(tieReport.selected?.path, workingPath);
      },
    );
  });

  group('LocalAntigravity.updateCli', () {
    test(
      'runs <exe> update without shell invocation and refreshes version & status',
      () async {
        if (Platform.isWindows) return;

        final versionFile = File(p.join(temp.path, 'agy_version.txt'))
          ..writeAsStringSync('1.5.15');
        final argsLog = File(p.join(temp.path, 'agy_args.log'));

        // Include spaces & shell metacharacters in parent directory name to
        // ensure direct Process.run without shell interpolation works safely.
        final trickyExe = writeFakeAgy(
          'dir with spaces & test/.local/bin/agy',
          '''#!/bin/sh
if [ "\$1" = "--version" ]; then
  IFS= read -r ver < "${versionFile.path}" || true
  printf '%s\\n' "\$ver"
  exit 0
fi
if [ "\$1" = "update" ]; then
  printf '%s\\n' "\$@" >> "${argsLog.path}"
  printf '1.5.25\\n' > "${versionFile.path}"
  printf 'Updated agy to 1.5.25\\n'
  exit 0
fi
exit 0
''',
        );

        AntigravityPathSetting.current = () => trickyExe;
        final result = await LocalAntigravity.updateCli();

        expect(result.success, isTrue);
        expect(result.executable, trickyExe);
        expect(result.previousVersion, '1.5.15');
        expect(result.updatedVersion, '1.5.25');
        expect(result.versionChanged, isTrue);
        expect(result.stdout, contains('Updated agy to 1.5.25'));
        expect(argsLog.readAsStringSync().trim(), 'update');
        expect(result.status, isA<LocalClaudeFound>());
        expect((result.status! as LocalClaudeFound).version, '1.5.25');
      },
    );

    test('throws ClaudeUnavailable with details when update exits non-zero', () async {
      if (Platform.isWindows) return;

      final exe = writeFakeAgy(
        '.local/bin/agy',
        '''#!/bin/sh
if [ "\$1" = "--version" ]; then
  echo "1.5.25"
  exit 0
fi
if [ "\$1" = "update" ]; then
  echo "network error" >&2
  exit 2
fi
''',
      );

      ClaudeEnvironment.use({'HOME': temp.path, 'PATH': p.dirname(exe)});
      await expectLater(
        LocalAntigravity.updateCli(),
        throwsA(
          isA<ClaudeUnavailable>().having(
            (e) => e.detail,
            'detail',
            contains('network error'),
          ),
        ),
      );
    });

    test('throws ClaudeUnavailable when agy binary is missing', () async {
      await expectLater(
        LocalAntigravity.updateCli(),
        throwsA(isA<ClaudeUnavailable>()),
      );
    });
  });
}
