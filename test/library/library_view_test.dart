import 'dart:io';

import 'package:baocode/chat/chat_session.dart';
import 'package:baocode/kernel/agent_kernel.dart';
import 'package:baocode/kernel/kernel_types.dart';
import 'package:baocode/l10n/app_localizations.dart';
import 'package:baocode/library/library_catalog.dart';
import 'package:baocode/library/library_view.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

class _NoopKernel with KernelEventSource implements AgentKernel {
  _NoopKernel(this.descriptor);

  @override
  final KernelDescriptor descriptor;

  @override
  KernelHealth get health => KernelHealth.ready;

  @override
  String? get sessionId => null;

  @override
  void send(KernelTurn turn) {}

  @override
  void answer(String requestId, InteractionAnswer answer) {}

  @override
  void cancel() {}

  @override
  void restart() {}

  @override
  void prepare() {}

  @override
  void release() {}

  @override
  void dispose() => closeEvents();

  @override
  Future<void> get stopped => Future<void>.value();
}

void main() {
  group('LibraryCatalogScanner', () {
    late Directory tempRoot;
    late Directory workspace;

    setUp(() {
      tempRoot = Directory.systemTemp.createTempSync('ayte-library-test-');
      final kbDir = Directory(p.join(tempRoot.path, 'docs', 'kb'))
        ..createSync(recursive: true);
      File(p.join(kbDir.path, 'README.md')).writeAsStringSync(
        '# PLM 前端业务与工程资料库\n\n索引正文\n',
      );
      File(p.join(kbDir.path, 'theme-and-layout.md')).writeAsStringSync(
        '# 主题、岛屿式布局与样式架构\n\n主题 token 说明\n',
      );
      File(p.join(tempRoot.path, 'AGENTS.md')).writeAsStringSync(
        '# 工作区布局与核心铁律\n\n铁律内容\n',
      );

      workspace = Directory(p.join(tempRoot.path, 'angular21'))
        ..createSync(recursive: true);
      File(p.join(workspace.path, 'AGENTS.md')).writeAsStringSync(
        '# angular21 运行规范\n',
      );
      File(p.join(workspace.path, 'report.json')).writeAsStringSync(
        '{"ok": true}\n',
      );
    });

    tearDown(() {
      if (tempRoot.existsSync()) tempRoot.deleteSync(recursive: true);
    });

    test(
      'discovers ancestor docs/kb markdown docs, rules, and extracts H1 titles',
      () async {
        final entries = await LibraryCatalogScanner.scan(
          root: workspace.path,
          sessionFilePaths: const [],
          isZh: true,
        );

        final kbEntries = entries.where((e) => e.isKnowledge).toList();
        expect(kbEntries.length, 4);
        // README comes first in KB ordering.
        expect(kbEntries.first.name, 'README.md');
        expect(kbEntries.first.primaryTitle, 'PLM 前端业务与工程资料库');
        expect(kbEntries.first.badge, '知识库');
        expect(
          kbEntries.any((e) => e.primaryTitle == '主题、岛屿式布局与样式架构'),
          isTrue,
        );
        expect(
          entries.any(
            (e) => e.name == 'report.json' && e.section == LibrarySection.workspace,
          ),
          isTrue,
        );
      },
    );
  });

  group('LibraryView widget', () {
    late Directory tempRoot;
    late Directory workspace;

    setUp(() {
      tempRoot = Directory.systemTemp.createTempSync('ayte-library-ui-');
      final kbDir = Directory(p.join(tempRoot.path, 'docs', 'kb'))
        ..createSync(recursive: true);
      File(p.join(kbDir.path, 'guide.md')).writeAsStringSync(
        '# 样式排查指南\n\n优先使用 `--dpp-color-canvas` 语义变量。\n',
      );
      workspace = Directory(p.join(tempRoot.path, 'angular21'))
        ..createSync(recursive: true);
    });

    tearDown(() {
      if (tempRoot.existsSync()) tempRoot.deleteSync(recursive: true);
    });

    testWidgets(
      'renders split studio layout, shows rendered markdown, toggles source, and cites file in chat',
      (tester) async {
        late final KernelDescriptor descriptor;
        descriptor = KernelDescriptor(
          id: 'noop',
          label: 'Noop',
          icon: Icons.bolt_rounded,
          description: 'Noop',
          create: (_) => _NoopKernel(descriptor),
        );
        final session = ChatSession(
          kernel: descriptor,
          kernels: [descriptor],
          kernelContext: KernelContext(cwd: workspace.path),
          historyCount: 0,
        );
        addTearDown(session.dispose);

        String? referencedPath;
        tester.view.physicalSize = const Size(1280, 800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        await tester.pumpWidget(
          MaterialApp(
            locale: const Locale('zh'),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(
              body: SizedBox(
                width: 1080,
                height: 700,
                child: LibraryView(
                  session: session,
                  onReferenceInChat: (path) => referencedPath = path,
                ),
              ),
            ),
          ),
        );
        // Pump until async directory scan & markdown preview complete.
        for (var i = 0; i < 10; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 30)),
          );
          await tester.pump();
          if (find.text('源码').evaluate().isNotEmpty &&
              find.byType(CircularProgressIndicator).evaluate().isEmpty) {
            break;
          }
        }

        // Auto-selected KB doc appears in both catalog rail and preview header.
        expect(find.text('样式排查指南'), findsWidgets);
        expect(find.text('知识沉淀'), findsOneWidget);
        expect(find.text('引用到对话'), findsOneWidget);

        // Toggle to raw Markdown source mode.
        await tester.tap(find.text('源码'));
        await tester.pump();
        expect(
          find.textContaining('# 样式排查指南'),
          findsOneWidget,
        );

        // Click "引用到对话" triggers callback with full document path.
        await tester.tap(find.text('引用到对话'));
        await tester.pump();
        expect(referencedPath, endsWith(p.join('docs', 'kb', 'guide.md')));
      },
    );
  });
}
