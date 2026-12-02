import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';

import '../../ide/ide_hover.dart';
import '../../l10n/l10n.dart';
import '../../theme/app_theme.dart';
import '../../theme/codicons.dart';
import '../../theme/workbench_theme.dart' show themeColors;
import '../widgets/hover_builder.dart';
import '../widgets/tool_call_row.dart'
    show TodoItem, todoDoingIcon, todoDoneIcon, todoOpenIcon;

/// Latest todo/step checklist docked above the composer, updating in place as
/// the agent progresses (`update_steps` / `TodoWrite`) instead of stacking
/// multiple expanded cards in the conversation history.
class TodoPanel extends StatefulWidget {
  const TodoPanel({
    super.key,
    required this.items,
    this.working = false,
    this.onDismiss,
  });

  final List<TodoItem> items;

  /// Whether the session is actively streaming a turn.
  final bool working;

  /// Dismisses this checklist until a newer checklist update arrives.
  final VoidCallback? onDismiss;

  @override
  State<TodoPanel> createState() => _TodoPanelState();
}

class _TodoPanelState extends State<TodoPanel> {
  bool _open = true;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final items = widget.items;
    if (items.isEmpty) return const SizedBox.shrink();

    final done = items.where((t) => t.status == 'completed').length;
    final allDone = done == items.length;
    final active = items.where((t) => t.status == 'in_progress').firstOrNull;
    final summary = active?.content ?? (allDone ? l10n.todoAllDone : '');

    final iconColor = allDone
        ? themeColors['charts.green']
        : active != null
        ? themeColors['charts.blue']
        : AppColors.textMuted;

    return Container(
      key: const ValueKey('todo-panel'),
      margin: const EdgeInsets.symmetric(horizontal: 10),
      decoration: BoxDecoration(
        color: AppColors.bubbleFill,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: AppColors.bubbleBorder()),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          _buildHeader(
            context,
            title: l10n.todoCount(done, items.length),
            summary: summary,
            iconColor: iconColor,
            allDone: allDone,
          ),
          if (_open)
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 176),
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(10, 0, 10, 8),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (final (i, todo) in items.indexed) ...[
                      if (i > 0) const SizedBox(height: 5),
                      _TodoRow(todo: todo),
                    ],
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildHeader(
    BuildContext context, {
    required String title,
    required String summary,
    required Color iconColor,
    required bool allDone,
  }) {
    final l10n = context.l10n;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () => setState(() => _open = !_open),
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        child: Padding(
          padding: EdgeInsets.fromLTRB(10, 6, 6, _open ? 5 : 6),
          child: Row(
            children: [
              Icon(
                allDone ? Icons.check_circle_rounded : Icons.checklist_rounded,
                size: 14,
                color: iconColor,
              ),
              const SizedBox(width: 7),
              Text(
                title,
                style: TextStyle(
                  color: AppColors.text,
                  fontSize: 12,
                  fontWeight: FontWeight.w500,
                ),
              ),
              if (summary.isNotEmpty) ...[
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    summary,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: AppColors.textMuted,
                      fontSize: 12,
                    ),
                  ),
                ),
              ] else
                const Spacer(),
              const SizedBox(width: 4),
              Icon(
                _open
                    ? Icons.keyboard_arrow_down_rounded
                    : Icons.keyboard_arrow_right_rounded,
                size: 16,
                color: AppColors.textMuted,
              ),
              if (widget.onDismiss case final dismiss?) ...[
                const SizedBox(width: 2),
                IdeHover(
                  message: l10n.goalDismiss,
                  child: HoverBuilder(
                    cursor: SystemMouseCursors.click,
                    builder: (context, hovered) => Semantics(
                      button: true,
                      label: l10n.goalDismiss,
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: dismiss,
                        child: Container(
                          padding: const EdgeInsets.all(3),
                          decoration: BoxDecoration(
                            color: hovered ? AppColors.bubbleHover : null,
                            borderRadius: BorderRadius.circular(4),
                          ),
                          child: Icon(
                            Codicons.close,
                            size: 12,
                            color: hovered
                                ? AppColors.text
                                : AppColors.textMuted,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _TodoRow extends StatelessWidget {
  const _TodoRow({required this.todo});

  final TodoItem todo;

  @override
  Widget build(BuildContext context) {
    final done = todo.status == 'completed';
    final doing = todo.status == 'in_progress';
    final (icon, color) = switch (todo.status) {
      'completed' => (todoDoneIcon, themeColors['charts.green']),
      'in_progress' => (todoDoingIcon, themeColors['charts.blue']),
      _ => (todoOpenIcon, AppColors.textMuted),
    };
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: 3),
          child: SvgPicture.asset(
            icon,
            width: 13.5,
            height: 13.5,
            colorFilter: ColorFilter.mode(color, BlendMode.srcIn),
          ),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            todo.content,
            style: TextStyle(
              color: done
                  ? AppColors.textFaint
                  : (doing ? AppColors.textPrimary : AppColors.text),
              fontSize: 12.5,
              fontWeight: doing ? FontWeight.w500 : FontWeight.w400,
              height: 1.45,
              decoration: done ? TextDecoration.lineThrough : null,
              decorationColor: AppColors.textFaint,
            ),
          ),
        ),
      ],
    );
  }
}
