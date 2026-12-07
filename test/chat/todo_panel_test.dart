import 'package:baocode/chat/chat_models.dart';
import 'package:baocode/chat/chat_screen.dart';
import 'package:baocode/chat/chat_session.dart';
import 'package:baocode/chat/composer/composer.dart';
import 'package:baocode/chat/panels/todo_panel.dart';
import 'package:baocode/chat/widgets/chat_item_view.dart' show defaultExpanded;
import 'package:baocode/chat/widgets/tool_call_row.dart'
    show
        TodoChecklist,
        TodoItem,
        ToolCallRow,
        todoDoingIcon,
        todoDoneIcon,
        todoOpenIcon,
        todoPanelSurfaceColor;
import 'package:baocode/theme/app_theme.dart';
import 'package:baocode/theme/workbench_theme.dart';
import 'package:baocode/kernel/agent_kernel.dart';
import 'package:baocode/kernel/kernel_event.dart';
import 'package:baocode/kernel/kernel_types.dart';
import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:flutter_test/flutter_test.dart';

class _ScriptedKernel with KernelEventSource implements AgentKernel {
  _ScriptedKernel(this.descriptor);

  @override
  final KernelDescriptor descriptor;

  @override
  KernelHealth get health => KernelHealth.ready;

  @override
  String? get sessionId => null;

  String? lastTurnId;

  @override
  void send(KernelTurn turn) {
    lastTurnId = turn.id;
    emit(TurnStarted(nextSeq, turn.id));
    emit(ItemUpserted(nextSeq, 'u-${turn.id}', UserMessageItem(text: turn.text)));
  }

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

  void emitTodo(
    String id,
    List<Map<String, String>> todos, {
    bool failed = false,
  }) {
    final active = todos
        .where((t) => t['status'] == 'in_progress')
        .firstOrNull?['content'];
    emit(
      ItemUpserted(
        nextSeq,
        id,
        ToolCallItem(
          kind: ToolKind.todo,
          tool: 'TodoWrite',
          input: {'todos': todos},
          target: active ?? '',
          status: failed ? ToolStatus.failed : ToolStatus.succeeded,
        ),
      ),
    );
  }

  void finishTurn({bool interrupted = false}) {
    final turnId = lastTurnId!;
    emit(TurnEnded(nextSeq, turnId, interrupted: interrupted));
  }
}

void main() {
  group('TodoPanel widget', () {
    Future<void> pumpPanel(
      WidgetTester tester,
      List<TodoItem> items, {
      bool working = true,
      VoidCallback? onDismiss,
    }) => tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Align(
            alignment: Alignment.bottomCenter,
            child: SizedBox(
              width: 600,
              child: TodoPanel(
                items: items,
                working: working,
                onDismiss: onDismiss,
              ),
            ),
          ),
        ),
      ),
    );

    testWidgets(
      'shows latest checklist open by default, toggles collapse, and dismisses',
      (tester) async {
        var dismissed = 0;
        await pumpPanel(
          tester,
          const [
            (content: 'Trigger Jenkins build', status: 'completed'),
            (content: 'Wait for release', status: 'in_progress'),
            (content: 'Sync version commit', status: 'pending'),
          ],
          onDismiss: () => dismissed++,
        );

        expect(find.byKey(const ValueKey('todo-panel')), findsOneWidget);
        expect(find.text('Todos 1/3'), findsOneWidget);
        expect(find.text('Trigger Jenkins build'), findsOneWidget);
        expect(find.text('Wait for release'), findsOneWidget);
        expect(find.text('Sync version commit'), findsOneWidget);
        expect(
          [
            for (final svg in tester.widgetList<SvgPicture>(
              find.byType(SvgPicture),
            ))
              (svg.bytesLoader as SvgAssetLoader).assetName,
          ],
          [todoDoneIcon, todoDoingIcon, todoOpenIcon],
        );

        // Tapping header collapses body to a compact 40px single-line bar.
        await tester.tap(find.text('Todos 1/3'));
        await tester.pump();
        expect(find.text('Trigger Jenkins build'), findsNothing);
        expect(find.text('Sync version commit'), findsNothing);
        expect(find.text('Wait for release'), findsOneWidget);
        expect(
          tester.getSize(find.byKey(const ValueKey('todo-panel'))).height,
          40.0,
        );

        // Tapping again expands it back.
        await tester.tap(find.text('Todos 1/3'));
        await tester.pump();
        expect(find.text('Trigger Jenkins build'), findsOneWidget);

        // Dismiss icon triggers onDismiss.
        await tester.tap(find.bySemanticsLabel('Dismiss'));
        await tester.pump();
        expect(dismissed, 1);
      },
    );

    testWidgets(
      'renders borderless theme-adaptive surface without shadows, collapses to All done, and fits narrow widths without overflow',
      (tester) async {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SizedBox(
                width: 260,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    TodoPanel(
                      items: const [
                        (content: 'Verify artifacts', status: 'completed'),
                        (content: 'Push git tag', status: 'completed'),
                      ],
                      working: true,
                    ),
                    const SizedBox(height: 12),
                    ToolCallRow(
                      kind: ToolKind.todo,
                      tool: 'TodoWrite',
                      input: const {
                        'todos': [
                          {'content': 'Step A', 'status': 'completed'},
                          {'content': 'Step B', 'status': 'in_progress'},
                        ],
                      },
                      target: 'Step B',
                      expanded: true,
                      onToggle: () {},
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        expect(find.byType(TodoChecklist), findsNWidgets(2));
        expect(find.text('Todos 2/2'), findsOneWidget);
        expect(find.text('All done'), findsNothing);

        final container = tester.widget<AnimatedContainer>(
          find.byKey(const ValueKey('todo-panel')),
        );
        final decoration = container.decoration! as ShapeDecoration;
        expect(decoration.shadows, isNull);
        expect(decoration.color, todoPanelSurfaceColor());
        final shape = decoration.shape as RoundedSuperellipseBorder;
        expect(shape.side, BorderSide.none);

        await tester.tap(find.text('Todos 2/2'));
        await tester.pumpAndSettle();
        expect(find.text('All done'), findsOneWidget);
        expect(
          tester.getSize(find.byKey(const ValueKey('todo-panel'))).height,
          40.0,
        );

        final darkFill = Color.alphaBlend(
          AppColors.text.withValues(alpha: themeColors.dark ? 0.055 : 0.042),
          AppColors.code,
        );
        expect(todoPanelSurfaceColor(), darkFill);
      },
    );
  });

  group('ChatSession.activeTodos & inline collapse', () {
    test(
      'inline TodoWrite rows default to collapsed so history never duplicates the docked panel',
      () {
        expect(
          defaultExpanded(
            const ToolCallItem(
              kind: ToolKind.todo,
              tool: 'TodoWrite',
              input: {
                'todos': [
                  {'content': 'Step 1', 'status': 'in_progress'},
                ],
              },
              target: 'Step 1',
            ),
          ),
          isFalse,
        );
      },
    );

    test(
      'tracks latest turn checklist in place, handles dismiss, auto-hides when all done, and resets on next turn',
      () async {
        late _ScriptedKernel kernel;
        late final KernelDescriptor descriptor;
        descriptor = KernelDescriptor(
          id: 'scripted',
          label: 'Scripted',
          icon: Icons.bolt_rounded,
          description: 'Test kernel',
          create: (_) => kernel = _ScriptedKernel(descriptor),
        );
        final session = ChatSession(
          kernel: descriptor,
          kernels: [descriptor],
          kernelContext: const KernelContext(cwd: '/tmp'),
          historyCount: 0,
        );
        addTearDown(session.dispose);

        expect(session.activeTodos, isNull);

        session.send(const ComposerMessage(text: 'Release hotfix'));
        await Future<void>.delayed(Duration.zero);

        // First update_steps (0/3).
        kernel.emitTodo('todo-1', const [
          {'content': 'Trigger Jenkins', 'status': 'in_progress'},
          {'content': 'Wait build', 'status': 'pending'},
          {'content': 'Sync commit', 'status': 'pending'},
        ]);
        await Future<void>.delayed(Duration.zero);

        expect(session.activeTodos, isNotNull);
        expect(session.activeTodos!.id, 'todo-1');
        expect(session.activeTodos!.working, isTrue);
        expect(session.activeTodos!.items.first.status, 'in_progress');

        // Second update_steps (1/3) replaces docked checklist in place.
        kernel.emitTodo('todo-2', const [
          {'content': 'Trigger Jenkins', 'status': 'completed'},
          {'content': 'Wait build', 'status': 'in_progress'},
          {'content': 'Sync commit', 'status': 'pending'},
        ]);
        await Future<void>.delayed(Duration.zero);

        expect(session.activeTodos!.id, 'todo-2');
        expect(session.activeTodos!.items[0].status, 'completed');
        expect(session.activeTodos!.items[1].status, 'in_progress');

        // Failed todo call does not wipe the last valid checklist.
        kernel.emitTodo('todo-err', const [
          {'content': 'Bad', 'status': 'pending'},
        ], failed: true);
        await Future<void>.delayed(Duration.zero);
        expect(session.activeTodos!.id, 'todo-2');

        // User dismisses current checklist; a newer update brings it back.
        session.dismissTodos();
        expect(session.activeTodos, isNull);

        kernel.emitTodo('todo-3', const [
          {'content': 'Trigger Jenkins', 'status': 'completed'},
          {'content': 'Wait build', 'status': 'completed'},
          {'content': 'Sync commit', 'status': 'in_progress'},
        ]);
        await Future<void>.delayed(Duration.zero);
        expect(session.activeTodos!.id, 'todo-3');

        // Turn interrupted with unfinished items keeps checklist docked.
        kernel.finishTurn(interrupted: true);
        await Future<void>.delayed(Duration.zero);
        expect(session.activeTodos, isNotNull);
        expect(session.activeTodos!.working, isFalse);

        // New user prompt starts a fresh turn and clears prior turn's checklist.
        session.send(const ComposerMessage(text: 'Continue'));
        await Future<void>.delayed(Duration.zero);
        expect(session.activeTodos, isNull);

        // Marking all items done keeps panel visible while streaming, then
        // auto-hides once the turn completes.
        kernel.emitTodo('todo-4', const [
          {'content': 'Trigger Jenkins', 'status': 'completed'},
          {'content': 'Wait build', 'status': 'completed'},
          {'content': 'Sync commit', 'status': 'completed'},
        ]);
        await Future<void>.delayed(Duration.zero);
        expect(session.activeTodos, isNotNull);

        kernel.finishTurn();
        await Future<void>.delayed(Duration.zero);
        expect(session.activeTodos, isNull);
      },
    );

    testWidgets(
      'ChatScreen docks a single live TodoPanel above ChatComposer and updates in place across multiple TodoWrite calls',
      (tester) async {
        tester.view.physicalSize = const Size(1200, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        late _ScriptedKernel kernel;
        late final KernelDescriptor descriptor;
        descriptor = KernelDescriptor(
          id: 'scripted',
          label: 'Scripted',
          icon: Icons.bolt_rounded,
          description: 'Test kernel',
          create: (_) => kernel = _ScriptedKernel(descriptor),
        );
        final session = ChatSession(
          kernel: descriptor,
          kernels: [descriptor],
          kernelContext: const KernelContext(cwd: '/tmp'),
          historyCount: 0,
        );
        addTearDown(session.dispose);

        await tester.pumpWidget(
          MaterialApp(home: ChatScreen(session: session)),
        );
        await tester.pump();

        expect(find.byType(TodoPanel), findsNothing);

        session.send(const ComposerMessage(text: 'Deploy release'));
        kernel.emitTodo('t1', const [
          {'content': 'Trigger Jenkins', 'status': 'in_progress'},
          {'content': 'Wait build', 'status': 'pending'},
          {'content': 'Sync commit', 'status': 'pending'},
        ]);
        kernel.emitTodo('t2', const [
          {'content': 'Trigger Jenkins', 'status': 'completed'},
          {'content': 'Wait build', 'status': 'in_progress'},
          {'content': 'Sync commit', 'status': 'pending'},
        ]);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        // Exactly one TodoPanel docked above ChatComposer, showing latest 1/3.
        expect(find.byType(TodoPanel), findsOneWidget);
        expect(
          find.descendant(
            of: find.byType(TodoPanel),
            matching: find.text('Todos 1/3'),
          ),
          findsOneWidget,
        );
        final panelRect = tester.getRect(find.byType(TodoPanel));
        final composerRect = tester.getRect(find.byType(ChatComposer));
        expect(panelRect.bottom, lessThanOrEqualTo(composerRect.top));

        // Inline TodoWrite rows stay collapsed: "Sync commit" only appears once
        // (inside the docked TodoPanel, not duplicated in the history stream).
        expect(find.text('Sync commit'), findsOneWidget);

        // Finishing all steps and ending the turn auto-hides the docked panel.
        kernel.emitTodo('t3', const [
          {'content': 'Trigger Jenkins', 'status': 'completed'},
          {'content': 'Wait build', 'status': 'completed'},
          {'content': 'Sync commit', 'status': 'completed'},
        ]);
        kernel.finishTurn();
        await tester.pump();
        expect(find.byType(TodoPanel), findsNothing);
      },
    );
  });
}
