import 'dart:io';

import 'package:baocode/chat/chat_screen.dart';
import 'package:baocode/chat/chat_session.dart';
import 'package:baocode/chat/composer/composer_picker.dart';
import 'package:baocode/kernel/claude_code/claude_core_setting.dart';
import 'package:baocode/kernel/claude_code/claude_path_setting.dart';
import 'package:baocode/kernel/kernel_settings.dart';
import 'package:baocode/kernel/mock/mock_kernels.dart';
import 'package:baocode/l10n/l10n.dart';
import 'package:baocode/settings/pages/kernels_page.dart';
import 'package:baocode/settings/pages/settings_widgets.dart';
import 'package:baocode/settings/settings_dialog.dart';
import 'package:baocode/settings/user_settings.dart';
import 'package:baocode/theme/app_theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory temp;
  late UserSettings settings;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('ayte-kernels-page-');
    settings = UserSettings(p.join(temp.path, 'settings.json'));
    await settings.load();
  });

  tearDown(() async {
    settings.dispose();
    if (temp.existsSync()) {
      await temp.delete(recursive: true);
    }
  });

  Future<void> settleUntil(WidgetTester tester, bool Function() done) async {
    for (var i = 0; i < 150; i++) {
      if (done()) {
        await tester.pumpAndSettle();
        return;
      }
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump();
    }
    fail('Timed out waiting for settings update');
  }

  Widget wrap(
    Widget child, {
    Locale locale = const Locale('en'),
    void Function(SettingsSection)? onOpenSection,
  }) => MaterialApp(
    locale: locale,
    supportedLocales: AppLocalizations.supportedLocales,
    localizationsDelegates: const [
      AppLocalizations.delegate,
      GlobalMaterialLocalizations.delegate,
      GlobalWidgetsLocalizations.delegate,
      GlobalCupertinoLocalizations.delegate,
    ],
    home: Scaffold(
      body: SettingsOpener(
        open: onOpenSection ?? (_) {},
        child: child,
      ),
    ),
  );

  testWidgets(
    'KernelsSettingsPage displays all 4 kernels, updates startup toggles, paths, extra args, and supports browse/reveal/install',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1100, 1200));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final existingDir = Directory(p.join(temp.path, 'agy-data'))
        ..createSync();
      final missingDir = p.join(temp.path, 'codex-data');
      final openedPaths = <String>[];
      var codebuddyInstalled = false;
      var probeCalls = 0;

      await tester.pumpWidget(
        wrap(
          KernelsSettingsPage(
            settings: settings,
            statusProbe: (kernelId) async {
              probeCalls++;
              return switch (kernelId) {
                'antigravity-cli' => const LocalClaudeFound(
                  '/usr/local/bin/agy',
                  '1.5.20',
                ),
                'codebuddy-cli' => codebuddyInstalled
                    ? const LocalClaudeFound('/usr/local/bin/codebuddy', '3.1.0')
                    : const LocalClaudeMissing(),
                'claude-code' => const LocalClaudeFound(
                  '/usr/local/bin/claude',
                  '2.0.5',
                ),
                'codex' => const LocalClaudeFailed(
                  '找不到可执行文件：/bad/codex',
                ),
                _ => const LocalClaudeMissing(),
              };
            },
            dataDirLookup: (kernelId) async =>
                kernelId == 'antigravity-cli' ? existingDir.path : missingDir,
            pickExecutable: () async => '/custom/bin/codex-custom',
            revealPath: (path) async => openedPaths.add(path),
            installCodeBuddy: () async {
              codebuddyInstalled = true;
            },
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Header and all 4 built-in kernels are present.
      expect(find.text('Kernels'), findsOneWidget);
      expect(find.text('Antigravity'), findsOneWidget);
      expect(find.text('CodeBuddy'), findsOneWidget);
      expect(find.text('Claude Code'), findsOneWidget);
      expect(find.text('Codex'), findsOneWidget);
      expect(probeCalls, 4);

      // Startup switches persist into UserSettings.
      await tester.tap(find.text('Probe & Pre-warm on Startup'));
      await settleUntil(tester, () => settings[KernelSettings.prewarmKey] == true);
      expect(settings[KernelSettings.prewarmKey], isTrue);

      await tester.tap(find.text('Keep Idle Processes Alive'));
      await settleUntil(tester, () => settings[KernelSettings.keepAliveKey] == true);
      expect(settings[KernelSettings.keepAliveKey], isTrue);

      // Default kernel dropdown changes to Codex.
      await tester.tap(find.text('Remember Last Used'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Codex').last);
      await settleUntil(tester, () => settings[KernelSettings.defaultKey] == 'codex');
      expect(settings[KernelSettings.defaultKey], 'codex');

      // Core mode switch changes ayte.core.
      await tester.tap(find.text('Built-in').first);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Antigravity CLI').last);
      await settleUntil(
        tester,
        () => settings[ClaudeCore.settingKey] == 'antigravity',
      );
      expect(settings[ClaudeCore.settingKey], 'antigravity');

      // Disabling Codex clears pinned default back to Remember Last Used.
      final codexSwitch = find.bySemanticsLabel('Codex Enable in New Chats');
      await tester.scrollUntilVisible(
        codexSwitch,
        250,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      await tester.tap(codexSwitch);
      await settleUntil(
        tester,
        () =>
            settings[KernelSettings.disabledKey] is List &&
            settings[KernelSettings.defaultKey] == null,
      );
      expect(settings[KernelSettings.disabledKey], ['codex']);
      expect(settings[KernelSettings.defaultKey], isNull);

      // Browse button writes custom codex.path and Reset to Auto clears it.
      final browseButtons = find.text('Browse…');
      await tester.scrollUntilVisible(
        browseButtons.last,
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      await tester.tap(browseButtons.last);
      await settleUntil(
        tester,
        () => settings['codex.path'] == '/custom/bin/codex-custom',
      );
      expect(settings['codex.path'], '/custom/bin/codex-custom');

      await tester.tap(find.text('Reset to Auto').first);
      await settleUntil(tester, () => settings['codex.path'] == null);
      expect(settings['codex.path'], isNull);

      // Reveal opens existing Antigravity directory and binary.
      final openFolderButtons = find.text('Open Folder');
      await tester.scrollUntilVisible(
        openFolderButtons.first,
        -250,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      await tester.tap(openFolderButtons.first);
      await tester.pumpAndSettle();
      expect(openedPaths, contains(existingDir.path));

      // CodeBuddy Install button runs installer and refreshes status.
      final installBtn = find.text('Install CLI');
      await tester.scrollUntilVisible(
        installBtn,
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      await tester.tap(installBtn);
      await tester.pumpAndSettle();
      expect(codebuddyInstalled, isTrue);
      expect(find.textContaining('3.1.0'), findsWidgets);

      // Extra launch args field saves under kernels.extraArgs.
      final argsField = find.bySemanticsLabel(
        'Claude Code Extra Launch Arguments',
      );
      await tester.scrollUntilVisible(
        argsField,
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      await tester.enterText(
        find.descendant(of: argsField, matching: find.byType(TextField)),
        '--verbose --debug',
      );
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await settleUntil(
        tester,
        () => settings[KernelSettings.extraArgsKey] is Map,
      );
      expect(settings[KernelSettings.extraArgsKey], {
        'claude-code': '--verbose --debug',
      });
    },
  );

  testWidgets(
    'KernelsSettingsPage prevents disabling the last enabled kernel and renders Chinese localization',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1100, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.runAsync(() async {
        await settings.update(KernelSettings.disabledKey, [
          'codebuddy-cli',
          'claude-code',
          'codex',
        ]);
      });

      await tester.pumpWidget(
        wrap(
          KernelsSettingsPage(
            settings: settings,
            statusProbe: (_) async => const LocalClaudeMissing(),
            dataDirLookup: (_) async => null,
          ),
          locale: const Locale('zh'),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('内核'), findsOneWidget);
      expect(find.text('基础执行核心'), findsOneWidget);
      expect(find.text('新对话默认启动内核'), findsOneWidget);
      expect(find.text('记住上次选择'), findsOneWidget);

      final agyLabel = find.text('Antigravity');
      await tester.scrollUntilVisible(
        agyLabel,
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();

      final agySwitch = find.byType(SettingsSwitch).first;
      expect(tester.widget<SettingsSwitch>(agySwitch).enabled, isFalse);
      await tester.tap(agySwitch);
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pumpAndSettle();
      expect(
        KernelSettings.parseDisabled(settings[KernelSettings.disabledKey]),
        {'codebuddy-cli', 'claude-code', 'codex'},
      );
    },
  );

  testWidgets('SettingsDialog lists Kernels under Models & Accounts, matches search, and handles Stop / Accounts actions', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(1000, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    var agyCount = 1;
    var codexCount = 2;
    KernelRuntime.instance.register(
      'antigravity-cli',
      activeCount: () => agyCount,
      stopAll: () async {
        agyCount = 0;
      },
    );
    KernelRuntime.instance.register(
      'codex',
      activeCount: () => codexCount,
      stopAll: () async {
        codexCount = 0;
      },
    );

    final openedSections = <SettingsSection>[];
    await tester.pumpWidget(
      wrap(
        SettingsDialog(
          section: SettingsSection.kernels,
          pageBuilder: (context, section) => SettingsOpener(
            open: openedSections.add,
            child: KernelsSettingsPage(
              settings: settings,
              statusProbe: (_) async => const LocalClaudeMissing(),
              dataDirLookup: (_) async => null,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Kernels'), findsWidgets);
    expect(find.text('Startup & Runtime'), findsOneWidget);
    expect(
      find.text('3 kernel process(es) currently running in background'),
      findsOneWidget,
    );

    // Search for "prewarm" filters nav items to Kernels.
    await tester.enterText(find.byType(TextField).first, 'prewarm');
    await tester.pump();
    expect(find.text('General'), findsNothing);
    expect(find.text('Kernels'), findsWidgets);

    // Clear search and fold "Models & Accounts" nav group -> displays item count badge.
    await tester.enterText(find.byType(TextField).first, '');
    await tester.pump();
    await tester.tap(find.text('Models & Accounts'));
    await tester.pumpAndSettle();
    expect(find.text('5'), findsOneWidget);
    await tester.tap(find.text('Models & Accounts'));
    await tester.pumpAndSettle();

    final pageScrollable = find
        .descendant(
          of: find.byType(KernelsSettingsPage),
          matching: find.byType(Scrollable),
        )
        .first;

    // Folding a kernel card hides its detail rows and tapping again expands it.
    expect(find.text('4/4'), findsOneWidget);
    await tester.scrollUntilVisible(
      find.text('Antigravity'),
      200,
      scrollable: pageScrollable,
    );
    await tester.pumpAndSettle();
    final agyFieldBefore = find.bySemanticsLabel('Antigravity Executable Location');
    expect(agyFieldBefore, findsOneWidget);
    await tester.tap(find.text('Antigravity'));
    await tester.pumpAndSettle();
    expect(agyFieldBefore, findsNothing);
    await tester.tap(find.text('Antigravity'));
    await tester.pumpAndSettle();
    expect(agyFieldBefore, findsOneWidget);

    // Accounts button jumps to Antigravity Accounts section.
    await tester.tap(find.text('Accounts…').first);
    await tester.pumpAndSettle();
    expect(openedSections, [SettingsSection.antigravityAccounts]);

    // Stop All stops active processes and updates UI.
    await tester.scrollUntilVisible(
      find.text('Stop All'),
      -200,
      scrollable: pageScrollable,
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Stop All'));
    await tester.pumpAndSettle();
    expect(agyCount, 0);
    expect(codexCount, 0);
    expect(find.text('All kernels are currently idle'), findsOneWidget);
  });

  testWidgets('Composer kernel picker includes Manage Kernels… footer opening SettingsSection.kernels', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(1200, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final openedSections = <SettingsSection>[];
    final session = ChatSession(
      kernel: MockKernels.claudeCode,
      kernels: MockKernels.all,
      historyCount: 0,
    );
    addTearDown(session.dispose);

    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(),
        locale: const Locale('en'),
        supportedLocales: AppLocalizations.supportedLocales,
        localizationsDelegates: const [
          AppLocalizations.delegate,
          GlobalMaterialLocalizations.delegate,
          GlobalWidgetsLocalizations.delegate,
          GlobalCupertinoLocalizations.delegate,
        ],
        home: SettingsOpener(
          open: openedSections.add,
          child: ChatScreen(session: session),
        ),
      ),
    );
    await tester.pump();

    final kernelPicker = find.ancestor(
      of: find.text('Claude Code'),
      matching: find.byType(ComposerPicker),
    );
    expect(kernelPicker, findsOneWidget);

    await tester.tap(kernelPicker);
    await tester.pumpAndSettle();

    expect(find.text('Manage Kernels…'), findsOneWidget);
    await tester.tap(find.text('Manage Kernels…'));
    await tester.pumpAndSettle();

    expect(openedSections, [SettingsSection.kernels]);
  });
}
