import 'package:flutter/material.dart';

import '../../ide/ide_hover.dart';
import '../../l10n/l10n.dart';
import '../../theme/app_theme.dart';
import '../../theme/codicons.dart';
import '../../theme/wb_motion.dart';
import '../../theme/workbench_theme.dart' show themeColors;
import '../widgets/hover_builder.dart';
import '../widgets/tool_call_row.dart'
    show TodoChecklist, TodoItem, TodoProgressBar;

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

    final dark = themeColors.dark;
    final done = items.where((t) => t.status == 'completed').length;
    final allDone = done == items.length;
    final active = items.where((t) => t.status == 'in_progress').firstOrNull;
    final summary = active?.content ?? (allDone ? l10n.todoAllDone : '');
    final progress = done / items.length;

    final iconColor = allDone
        ? themeColors['charts.green']
        : active != null
        ? themeColors['charts.blue']
        : AppColors.textMuted;

    final cardSurface = dark
        ? Color.lerp(AppColors.bubbleFill, Colors.white, 0.022)!
        : Color.alphaBlend(
            Colors.white.withValues(alpha: 0.72),
            AppColors.bubbleFill,
          );
    final baseBorder = AppColors.bubbleBorder();
    final borderColor = allDone
        ? Color.lerp(
            baseBorder,
            themeColors['charts.green'],
            dark ? 0.36 : 0.28,
          )!
        : (widget.working && active != null)
        ? Color.lerp(
            baseBorder,
            themeColors['charts.blue'],
            dark ? 0.34 : 0.24,
          )!
        : baseBorder;

    return AnimatedContainer(
      key: const ValueKey('todo-panel'),
      duration: WbMotion.durationFast,
      curve: WbMotion.standard,
      margin: const EdgeInsets.symmetric(horizontal: 10),
      clipBehavior: Clip.antiAlias,
      decoration: ShapeDecoration(
        color: cardSurface,
        shape: RoundedSuperellipseBorder(
          borderRadius: BorderRadius.circular(12),
          side: BorderSide(color: borderColor, width: 1.0),
        ),
        shadows: [
          BoxShadow(
            color: dark
                ? const Color.fromRGBO(0, 0, 0, 0.16)
                : const Color.fromRGBO(60, 40, 20, 0.035),
            blurRadius: 10,
            offset: const Offset(0, 2),
          ),
        ],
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
            dark: dark,
          ),
          Padding(
            padding: EdgeInsets.fromLTRB(10, 0, 10, _open ? 6 : 7),
            child: TodoProgressBar(
              progress: progress,
              completed: allDone,
              height: 2.5,
            ),
          ),
          if (_open)
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 192),
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(6, 0, 6, 7),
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
    required Color iconColor,
    required bool allDone,
    required bool dark,
  }) {
    final l10n = context.l10n;
    return HoverBuilder(
      cursor: SystemMouseCursors.click,
      builder: (context, hovered) => GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => setState(() => _open = !_open),
        child: AnimatedContainer(
          duration: WbMotion.durationInstant,
          color: hovered
              ? AppColors.bubbleHover.withValues(alpha: 0.45)
              : Colors.transparent,
          padding: const EdgeInsets.fromLTRB(10, 7, 8, 6),
          child: Row(
            children: [
              Container(
                width: 20,
                height: 20,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: iconColor.withValues(alpha: dark ? 0.16 : 0.11),
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Icon(
                  allDone
                      ? Icons.check_circle_rounded
                      : Icons.checklist_rounded,
                  size: 13.5,
                  color: iconColor,
                ),
              ),
              const SizedBox(width: 8),
              Text(
                title,
                style: TextStyle(
                  color: AppColors.textPrimary,
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
              if (summary.isNotEmpty) ...[
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 6),
                  child: Text(
                    '·',
                    style: TextStyle(
                      color: AppColors.textFaint,
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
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
                      fontSize: 12,
                      fontWeight: allDone ? FontWeight.w500 : FontWeight.w400,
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
                  Icons.chevron_right_rounded,
                  size: 16,
                  color: AppColors.textMuted,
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
    );
  }
}
