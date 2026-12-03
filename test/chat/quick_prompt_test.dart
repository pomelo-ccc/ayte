import 'dart:convert';
import 'dart:io';

import 'package:baocode/chat/quick_prompts/quick_prompt_bar.dart';
import 'package:baocode/chat/quick_prompts/quick_prompt_store.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  group('QuickPromptTemplate & QuickPromptStore', () {
    late Directory tempDir;
    late Directory projectDir;
    late Directory subRepoDir;
    late QuickPromptStore store;

    setUp(() {
      tempDir = Directory.systemTemp.createTempSync('ayte-qp-test-');
      projectDir = Directory(p.join(tempDir.path, 'angular21'))
        ..createSync(recursive: true);
      subRepoDir = Directory(p.join(projectDir.path, 'pdm'))
        ..createSync(recursive: true);

      final agentsDir = Directory(p.join(projectDir.path, '.agents'))
        ..createSync(recursive: true);
      File(p.join(agentsDir.path, 'quick-prompts.json')).writeAsStringSync(
        jsonEncode({
          'prompts': [
            {
              'id': 'p1',
              'label': '干净提推',
              'category': '提推',
              'autoSend': true,
              'pinned': true,
              'prompt': '按 worktree 规范提交推送。',
            },
            {
              'id': 'p2',
              'label': '69造数给链接',
              'category': '验证',
              'autoSend': false,
              'pinned': true,
              'prompt': '在 69 造数验证「{{cursor}}」并给链接。',
            },
          ],
        }),
      );

      store = QuickPromptStore(
        globalFilePath: p.join(tempDir.path, 'global-qp.json'),
        uiStateFilePath: p.join(tempDir.path, 'ui-state.json'),
      );
    });

    tearDown(() {
      if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
    });

    test('QuickPromptTemplate.resolve strips {{cursor}} and computes caret offset', () {
      final res = QuickPromptTemplate.resolve('验证「{{cursor}}」是否正常');
      expect(res.text, '验证「」是否正常');
      expect(res.caretOffset, 3);

      final plain = QuickPromptTemplate.resolve('直接发送');
      expect(plain.text, '直接发送');
      expect(plain.caretOffset, 4);
    });

    test('loads ancestor project prompts, overrides duplicate global labels, and keeps unrelated project clean', () {
      final subPrompts = store.projectPromptsFor(subRepoDir.path);
      expect(subPrompts.map((e) => e.label), ['干净提推', '69造数给链接']);

      // Add a project prompt with same label as default global "先分析原因".
      store.upsert(
        const QuickPromptItem(
          id: 'p-analyze',
          label: '先分析原因',
          prompt: 'PLM 专用分析模板',
          pinned: true,
          scope: QuickPromptScope.project,
        ),
        projectRoot: projectDir.path,
      );
      final combined = store.promptsFor(projectDir.path);
      final analyzeItems = combined.where((e) => e.label == '先分析原因').toList();
      expect(analyzeItems.length, 1);
      expect(analyzeItems.first.scope, QuickPromptScope.project);

      final personalDir = Directory(p.join(tempDir.path, 'personal-app'))
        ..createSync(recursive: true);
      expect(store.projectPromptsFor(personalDir.path), isEmpty);
    });

    test('persists upsert, togglePin, remove, and bar visibility', () {
      store.upsert(
        const QuickPromptItem(
          id: 'p3',
          label: '改开发已确认',
          prompt: '状态改为开发已确认。',
          autoSend: true,
          pinned: true,
          scope: QuickPromptScope.project,
        ),
        projectRoot: projectDir.path,
      );
      expect(
        store.projectPromptsFor(projectDir.path).any((e) => e.id == 'p3'),
        isTrue,
      );

      final added = store
          .projectPromptsFor(projectDir.path)
          .firstWhere((e) => e.id == 'p3');
      store.togglePin(added, projectRoot: projectDir.path);
      expect(
        store.pinnedFor(projectDir.path).any((e) => e.id == 'p3'),
        isFalse,
      );

      store.remove(
        'p3',
        scope: QuickPromptScope.project,
        projectRoot: projectDir.path,
      );
      expect(
        store.projectPromptsFor(projectDir.path).any((e) => e.id == 'p3'),
        isFalse,
      );

      store.setBarVisible(false);
      final reloaded = QuickPromptStore(
        globalFilePath: p.join(tempDir.path, 'global-qp.json'),
        uiStateFilePath: p.join(tempDir.path, 'ui-state.json'),
      );
      expect(reloaded.barVisible, isFalse);
    });
  });

  group('QuickPromptBar widget', () {
    late Directory tempDir;
    late QuickPromptStore store;

    setUp(() {
      tempDir = Directory.systemTemp.createTempSync('ayte-qp-ui-');
      final agentsDir = Directory(p.join(tempDir.path, '.agents'))
        ..createSync(recursive: true);
      File(p.join(agentsDir.path, 'quick-prompts.json')).writeAsStringSync(
        jsonEncode({
          'prompts': [
            {
              'id': 'ship',
              'label': '干净提推',
              'autoSend': true,
              'pinned': true,
              'prompt': '提交推送吧',
            },
            {
              'id': 'seed',
              'label': '69造数',
              'autoSend': false,
              'pinned': true,
              'prompt': '验证「{{cursor}}」给链接',
            },
          ],
        }),
      );
      store = QuickPromptStore(
        globalFilePath: p.join(tempDir.path, 'global.json'),
        uiStateFilePath: p.join(tempDir.path, 'ui.json'),
      );
    });

    tearDown(() {
      if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
    });

    testWidgets(
      'autoSend chip sends on click, template chip fills with caret, right-click edits autoSend',
      (tester) async {
        final sent = <String>[];
        final filled = <(String, int)>[];
        var manageOpened = 0;

        await tester.pumpWidget(
          MaterialApp(
            locale: const Locale('zh'),
            home: Scaffold(
              body: Align(
                alignment: Alignment.bottomCenter,
                child: SizedBox(
                  width: 720,
                  child: QuickPromptBar(
                    store: store,
                    projectRoot: tempDir.path,
                    canSend: true,
                    onFill: (text, caret) => filled.add((text, caret)),
                    onSend: sent.add,
                    onManage: () => manageOpened++,
                  ),
                ),
              ),
            ),
          ),
        );

        expect(find.byKey(const ValueKey('quick-prompt-bar')), findsOneWidget);
        expect(find.text('干净提推'), findsOneWidget);
        expect(find.text('69造数'), findsOneWidget);

        // Single click on autoSend sends directly.
        await tester.tap(find.text('干净提推'));
        await tester.pump(const Duration(milliseconds: 350));
        expect(sent, ['提交推送吧']);

        // Single click on template fills composer at {{cursor}} offset.
        await tester.tap(find.text('69造数'));
        await tester.pump(const Duration(milliseconds: 350));
        expect(filled, [('验证「」给链接', 3)]);

        // Right-click on autoSend chip fills for editing instead of sending.
        await tester.tap(find.text('干净提推'), buttons: kSecondaryButton);
        await tester.pump();
        expect(filled.last, ('提交推送吧', 5));

        // Manage button fires callback.
        await tester.tap(find.byKey(const ValueKey('quick-prompt-manage-btn')));
        await tester.pump();
        expect(manageOpened, 1);

        // Hiding bar collapses it.
        store.setBarVisible(false);
        await tester.pump();
        expect(find.byKey(const ValueKey('quick-prompt-bar')), findsNothing);
      },
    );
  });
}
