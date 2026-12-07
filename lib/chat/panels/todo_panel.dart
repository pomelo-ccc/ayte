import 'package:flutter/material.dart';

import '../../ide/ide_hover.dart';
import '../../l10n/l10n.dart';
import '../../theme/app_theme.dart';
import '../../theme/codicons.dart';
import '../../theme/wb_motion.dart';
import '../../theme/workbench_theme.dart' show themeColors;
import '../widgets/hover_builder.dart';
import '../widgets/tool_call_row.dart'
    show TodoChecklist, TodoItem, todoPanelSurfaceColor;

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

    return AnimatedContainer(
      key: const ValueKey('todo-panel'),
      duration: WbMotion.durationFast,
      curve: WbMotion.standard,
      margin: const EdgeInsets.symmetric(horizontal: 10),
      clipBehavior: Clip.antiAlias,
      decoration: ShapeDecoration(
        color: todoPanelSurfaceColor(),
        shape: RoundedSuperellipseBorder(
          borderRadius: BorderRadius.circular(12),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          _buildHeader(
            context,
            title: l10n.todoCount(done, items.length),
            summary: summary,
            allDone: allDone,
          ),
          if (_open)
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 196),
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(14, 2, 14, 12),
                child: TodoChecklist(todos: items, compact: true),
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
    required bool allDone,
  }) {
    final l10n = context.l10n;
    final sep = title.lastIndexOf(' ');
    final label = sep > 0 ? title.substring(0, sep) : title;
    final fraction = sep > 0 ? title.substring(sep) : '';
    final collapsedSummary = !_open && summary.isNotEmpty;
    return HoverBuilder(
      cursor: SystemMouseCursors.click,
      builder: (context, hovered) => GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => setState(() => _open = !_open),
        child: AnimatedContainer(
          duration: WbMotion.durationInstant,
          color: hovered
              ? AppColors.bubbleHover.withValues(alpha: 0.4)
              : Colors.transparent,
          padding: EdgeInsets.fromLTRB(14, _open ? 10 : 9, 10, _open ? 8 : 9),
          child: SizedBox(
            height: 22,
            child: Row(
              children: [
                Text.rich(
                  TextSpan(
                    children: [
                      TextSpan(
                        text: label,
                        style: TextStyle(
                          color: AppColors.textPrimary,
                          fontSize: 13,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                      if (fraction.isNotEmpty)
                        TextSpan(
                          text: fraction,
                          style: TextStyle(
                            color: AppColors.textMuted,
                            fontSize: 13,
                            fontWeight: FontWeight.w400,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                    ],
                  ),
                ),
                if (collapsedSummary) ...[
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 7),
                    child: Text(
                      '·',
                      style: TextStyle(
                        color: AppColors.textFaint,
                        fontSize: 12.5,
                      ),
                    ),
                  ),
                  Expanded(
                    child: Text(
                      summary,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: allDone
                            ? themeColors['charts.green']
                            : AppColors.textMuted,
                        fontSize: 12.5,
                      ),
                    ),
                  ),
                ] else
                  const Spacer(),
                const SizedBox(width: 4),
                AnimatedRotation(
                  turns: _open ? 0.25 : 0,
                  duration: WbMotion.durationChevron,
                  curve: WbMotion.collapseIcon,
                  child: Icon(
                    Icons.keyboard_arrow_right_rounded,
                    size: 16,
                    color: hovered ? AppColors.text : AppColors.textMuted,
                  ),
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
                            width: 22,
                            height: 22,
                            alignment: Alignment.center,
                            decoration: BoxDecoration(
                              color: hovered ? AppColors.bubbleHover : null,
                              borderRadius: BorderRadius.circular(6),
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
      ),
    );
  }
}
