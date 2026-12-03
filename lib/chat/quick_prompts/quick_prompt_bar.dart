import 'package:flutter/material.dart';

import '../../ide/ide_button.dart';
import '../../ide/ide_hover.dart';
import '../../ide/ide_input.dart';
import '../../theme/app_theme.dart';
import '../../theme/codicons.dart';
import '../../theme/workbench_theme.dart' show themeColors;
import '../widgets/hover_builder.dart';
import 'quick_prompt_store.dart';

/// Compact horizontal quick-ask chips bar docked above the composer.
///
/// Project prompts (from `.agents/quick-prompts.json`) appear first with a
/// subtle accent indicator, followed by pinned global prompts.
class QuickPromptBar extends StatelessWidget {
  const QuickPromptBar({
    super.key,
    required this.store,
    required this.projectRoot,
    required this.canSend,
    required this.onFill,
    required this.onSend,
    required this.onManage,
  });

  final QuickPromptStore store;
  final String? projectRoot;
  final bool canSend;
  final void Function(String text, int caretOffset) onFill;
  final ValueChanged<String> onSend;
  final VoidCallback onManage;

  @override
  Widget build(BuildContext context) {
    final isZh = Localizations.localeOf(context).languageCode == 'zh';
    return ListenableBuilder(
      listenable: store,
      builder: (context, _) {
        if (!store.barVisible) return const SizedBox.shrink();
        final pinned = store.pinnedFor(projectRoot);
        return Padding(
          key: const ValueKey('quick-prompt-bar'),
          padding: const EdgeInsets.fromLTRB(10, 0, 10, 4),
          child: SizedBox(
            height: 28,
            child: Row(
              children: [
                IdeHover(
                  message: isZh
                      ? '快捷发问（输入框键入 ;; 也可快速搜索）'
                      : 'Quick Ask (or type ;; in composer)',
                  position: IdeHoverPosition.above,
                  child: Padding(
                    padding: const EdgeInsets.only(right: 6),
                    child: Icon(
                      Codicons.zap,
                      size: 13,
                      color: AppColors.accent,
                    ),
                  ),
                ),
                Expanded(
                  child: pinned.isEmpty
                      ? Align(
                          alignment: Alignment.centerLeft,
                          child: GestureDetector(
                            onTap: onManage,
                            child: MouseRegion(
                              cursor: SystemMouseCursors.click,
                              child: Text(
                                isZh ? '添加你的高频快捷发问...' : 'Add quick prompts...',
                                style: TextStyle(
                                  fontSize: 11.5,
                                  color: AppColors.textFaint,
                                ),
                              ),
                            ),
                          ),
                        )
                      : ListView.separated(
                          scrollDirection: Axis.horizontal,
                          itemCount: pinned.length,
                          separatorBuilder: (_, _) => const SizedBox(width: 5),
                          itemBuilder: (context, index) {
                            final item = pinned[index];
                            return _QuickPromptPill(
                              item: item,
                              isZh: isZh,
                              canSend: canSend,
                              onTap: () {
                                final resolved = QuickPromptTemplate.resolve(
                                  item.prompt,
                                );
                                if (item.autoSend && canSend) {
                                  onSend(resolved.text);
                                } else {
                                  onFill(resolved.text, resolved.caretOffset);
                                }
                              },
                              onDoubleTap: () {
                                final resolved = QuickPromptTemplate.resolve(
                                  item.prompt,
                                );
                                if (canSend) {
                                  onSend(resolved.text);
                                } else {
                                  onFill(resolved.text, resolved.caretOffset);
                                }
                              },
                              onSecondaryTap: () {
                                final resolved = QuickPromptTemplate.resolve(
                                  item.prompt,
                                );
                                onFill(resolved.text, resolved.caretOffset);
                              },
                            );
                          },
                        ),
                ),
                const SizedBox(width: 6),
                IdeHover(
                  message: isZh ? '管理快捷发问' : 'Manage Quick Prompts',
                  position: IdeHoverPosition.above,
                  child: HoverBuilder(
                    builder: (context, hovered) => GestureDetector(
                      key: const ValueKey('quick-prompt-manage-btn'),
                      behavior: HitTestBehavior.opaque,
                      onTap: onManage,
                      child: MouseRegion(
                        cursor: SystemMouseCursors.click,
                        child: Container(
                          width: 24,
                          height: 24,
                          alignment: Alignment.center,
                          decoration: BoxDecoration(
                            color: hovered
                                ? AppColors.bubbleHover
                                : AppColors.bubbleFill,
                            borderRadius: BorderRadius.circular(6),
                            border: Border.all(color: AppColors.bubbleBorder()),
                          ),
                          child: Icon(
                            Codicons.settingsGear,
                            size: 12.5,
                            color: AppColors.textMuted,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

class _QuickPromptPill extends StatelessWidget {
  const _QuickPromptPill({
    required this.item,
    required this.isZh,
    required this.canSend,
    required this.onTap,
    required this.onDoubleTap,
    required this.onSecondaryTap,
  });

  final QuickPromptItem item;
  final bool isZh;
  final bool canSend;
  final VoidCallback onTap;
  final VoidCallback onDoubleTap;
  final VoidCallback onSecondaryTap;

  @override
  Widget build(BuildContext context) {
    final isProject = item.scope == QuickPromptScope.project;
    final preview = item.prompt.replaceAll(QuickPromptTemplate.cursorMarker, '▌');
    final hint = item.autoSend
        ? (isZh ? '单击直发 · 右键填入编辑' : 'Click to send · Right-click to edit')
        : (isZh ? '单击填入编辑 · 双击直接发送' : 'Click to fill · Double-click to send');
    return IdeHover(
      message: '$preview\n$hint',
      position: IdeHoverPosition.above,
      child: HoverBuilder(
        builder: (context, hovered) => GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          onDoubleTap: onDoubleTap,
          onSecondaryTap: onSecondaryTap,
          child: MouseRegion(
            cursor: SystemMouseCursors.click,
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 110),
              padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3),
              decoration: BoxDecoration(
                color: hovered
                    ? AppColors.bubbleHover
                    : isProject
                    ? AppColors.accent.withValues(alpha: 0.08)
                    : AppColors.bubbleFill,
                borderRadius: BorderRadius.circular(13),
                border: Border.all(
                  color: hovered
                      ? AppColors.accent.withValues(alpha: 0.45)
                      : isProject
                      ? AppColors.accent.withValues(alpha: 0.24)
                      : AppColors.bubbleBorder(),
                ),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    item.autoSend ? Codicons.zap : Codicons.edit,
                    size: 10.5,
                    color: item.autoSend
                        ? AppColors.accent
                        : AppColors.textMuted,
                  ),
                  const SizedBox(width: 4),
                  Text(
                    item.label,
                    style: TextStyle(
                      fontSize: 11.8,
                      fontWeight: FontWeight.w500,
                      color: AppColors.text,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Opens the modal dialog to browse, create, edit, pin, and delete project or
/// global quick prompts.
Future<void> showQuickPromptManagerDialog(
  BuildContext context, {
  required QuickPromptStore store,
  String? projectRoot,
}) {
  return showGeneralDialog<void>(
    context: context,
    barrierDismissible: true,
    barrierLabel: 'Dismiss',
    barrierColor: const Color(0x80000000),
    transitionDuration: const Duration(milliseconds: 120),
    pageBuilder: (context, _, _) => _QuickPromptManagerDialog(
      store: store,
      projectRoot: projectRoot,
    ),
  );
}

class _QuickPromptManagerDialog extends StatefulWidget {
  const _QuickPromptManagerDialog({
    required this.store,
    this.projectRoot,
  });

  final QuickPromptStore store;
  final String? projectRoot;

  @override
  State<_QuickPromptManagerDialog> createState() =>
      _QuickPromptManagerDialogState();
}

class _QuickPromptManagerDialogState extends State<_QuickPromptManagerDialog> {
  final _searchCtrl = TextEditingController();
  final _labelCtrl = TextEditingController();
  final _categoryCtrl = TextEditingController();
  final _promptCtrl = TextEditingController();

  String _scopeFilter = 'all'; // all | project | global
  bool _editing = false;
  String? _editingId;
  QuickPromptScope _editScope = QuickPromptScope.project;
  bool _editAutoSend = false;
  bool _editPinned = true;

  bool get _hasProject =>
      widget.projectRoot != null && widget.projectRoot!.trim().isNotEmpty;

  @override
  void initState() {
    super.initState();
    _editScope = _hasProject
        ? QuickPromptScope.project
        : QuickPromptScope.global;
    _searchCtrl.addListener(() => setState(() {}));
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    _labelCtrl.dispose();
    _categoryCtrl.dispose();
    _promptCtrl.dispose();
    super.dispose();
  }

  void _startNew() {
    setState(() {
      _editing = true;
      _editingId = null;
      _labelCtrl.clear();
      _categoryCtrl.clear();
      _promptCtrl.clear();
      _editScope = _hasProject
          ? QuickPromptScope.project
          : QuickPromptScope.global;
      _editAutoSend = false;
      _editPinned = true;
    });
  }

  void _startEdit(QuickPromptItem item) {
    setState(() {
      _editing = true;
      _editingId = item.id;
      _labelCtrl.text = item.label;
      _categoryCtrl.text = item.category;
      _promptCtrl.text = item.prompt;
      _editScope = item.scope;
      _editAutoSend = item.autoSend;
      _editPinned = item.pinned;
    });
  }

  void _saveEdit() {
    final label = _labelCtrl.text.trim();
    final prompt = _promptCtrl.text.trim();
    if (label.isEmpty || prompt.isEmpty) return;
    final id = _editingId ?? 'qp-${DateTime.now().microsecondsSinceEpoch}';
    widget.store.upsert(
      QuickPromptItem(
        id: id,
        label: label,
        prompt: prompt,
        category: _categoryCtrl.text.trim(),
        autoSend: _editAutoSend,
        pinned: _editPinned,
        scope: _editScope,
      ),
      projectRoot: widget.projectRoot,
    );
    setState(() => _editing = false);
  }

  @override
  Widget build(BuildContext context) {
    final isZh = Localizations.localeOf(context).languageCode == 'zh';
    final colors = themeColors;

    return Center(
      child: Material(
        color: Colors.transparent,
        child: Container(
          width: 640,
          constraints: const BoxConstraints(maxHeight: 580),
          decoration: BoxDecoration(
            color: AppColors.surfaceRaised,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: AppColors.bubbleBorder()),
            boxShadow: [
              BoxShadow(
                color: colors['widget.shadow'],
                blurRadius: 32,
                offset: const Offset(0, 12),
              ),
            ],
          ),
          clipBehavior: Clip.antiAlias,
          child: ListenableBuilder(
            listenable: widget.store,
            builder: (context, _) {
              final all = widget.store.promptsFor(widget.projectRoot);
              final q = _searchCtrl.text.trim().toLowerCase();
              final filtered = [
                for (final item in all)
                  if ((_scopeFilter == 'all' ||
                          (_scopeFilter == 'project' &&
                              item.scope == QuickPromptScope.project) ||
                          (_scopeFilter == 'global' &&
                              item.scope == QuickPromptScope.global)) &&
                      (q.isEmpty ||
                          item.label.toLowerCase().contains(q) ||
                          item.prompt.toLowerCase().contains(q) ||
                          item.category.toLowerCase().contains(q)))
                    item,
              ];

              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Container(
                    padding: const EdgeInsets.fromLTRB(16, 12, 12, 12),
                    decoration: BoxDecoration(
                      border: Border(
                        bottom: BorderSide(color: AppColors.partBorder),
                      ),
                    ),
                    child: Row(
                      children: [
                        Icon(Codicons.zap, size: 16, color: AppColors.accent),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                isZh ? '快捷发问管理' : 'Manage Quick Prompts',
                                style: TextStyle(
                                  fontSize: 14,
                                  fontWeight: FontWeight.w600,
                                  color: AppColors.text,
                                ),
                              ),
                              Text(
                                isZh
                                    ? '项目配置保存在 .agents/quick-prompts.json，输入框键入 ;; 也可快速呼出'
                                    : 'Project prompts live in .agents/quick-prompts.json; type ;; in composer',
                                style: TextStyle(
                                  fontSize: 11,
                                  color: AppColors.textMuted,
                                ),
                              ),
                            ],
                          ),
                        ),
                        if (!_editing)
                          IdeButton(
                            label: isZh ? '新建快捷发问' : 'New Prompt',
                            icon: Codicons.add,
                            radius: 6,
                            onPressed: _startNew,
                          ),
                        const SizedBox(width: 6),
                        GestureDetector(
                          onTap: () => Navigator.of(context).pop(),
                          child: MouseRegion(
                            cursor: SystemMouseCursors.click,
                            child: Padding(
                              padding: const EdgeInsets.all(4),
                              child: Icon(
                                Codicons.close,
                                size: 15,
                                color: AppColors.textMuted,
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (_editing)
                    Expanded(child: _buildEditorForm(isZh))
                  else ...[
                    Padding(
                      padding: const EdgeInsets.fromLTRB(14, 10, 14, 8),
                      child: Row(
                        children: [
                          Expanded(
                            child: IdeInputBox(
                              controller: _searchCtrl,
                              placeholder: isZh
                                  ? '按标题、分类或内容搜索...'
                                  : 'Search label, category, prompt...',
                            ),
                          ),
                          const SizedBox(width: 10),
                          for (final tab in [
                            ('all', isZh ? '全部' : 'All'),
                            if (_hasProject)
                              ('project', isZh ? '当前项目' : 'Project'),
                            ('global', isZh ? '全局' : 'Global'),
                          ])
                            Padding(
                              padding: const EdgeInsets.only(left: 4),
                              child: GestureDetector(
                                onTap: () =>
                                    setState(() => _scopeFilter = tab.$1),
                                child: MouseRegion(
                                  cursor: SystemMouseCursors.click,
                                  child: Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 9,
                                      vertical: 4,
                                    ),
                                    decoration: BoxDecoration(
                                      color: _scopeFilter == tab.$1
                                          ? AppColors.accent.withValues(
                                              alpha: 0.16,
                                            )
                                          : AppColors.bubbleFill,
                                      borderRadius: BorderRadius.circular(6),
                                      border: Border.all(
                                        color: _scopeFilter == tab.$1
                                            ? AppColors.accent.withValues(
                                                alpha: 0.45,
                                              )
                                            : AppColors.bubbleBorder(),
                                      ),
                                    ),
                                    child: Text(
                                      tab.$2,
                                      style: TextStyle(
                                        fontSize: 11.5,
                                        fontWeight: _scopeFilter == tab.$1
                                            ? FontWeight.w600
                                            : FontWeight.w400,
                                        color: AppColors.text,
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                    Expanded(
                      child: filtered.isEmpty
                          ? Center(
                              child: Text(
                                isZh ? '暂无匹配的快捷发问' : 'No matching prompts',
                                style: TextStyle(
                                  fontSize: 12.5,
                                  color: AppColors.textMuted,
                                ),
                              ),
                            )
                          : ListView.separated(
                              padding: const EdgeInsets.fromLTRB(
                                14,
                                4,
                                14,
                                14,
                              ),
                              itemCount: filtered.length,
                              separatorBuilder: (_, _) =>
                                  const SizedBox(height: 6),
                              itemBuilder: (context, index) =>
                                  _buildRow(filtered[index], isZh),
                            ),
                    ),
                  ],
                ],
              );
            },
          ),
        ),
      ),
    );
  }

  Widget _buildRow(QuickPromptItem item, bool isZh) {
    final isProject = item.scope == QuickPromptScope.project;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: AppColors.bubbleFill,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: AppColors.bubbleBorder()),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Text(
                      item.label,
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: AppColors.text,
                      ),
                    ),
                    const SizedBox(width: 6),
                    _TagPill(
                      label: isProject
                          ? (isZh ? '项目' : 'Project')
                          : (isZh ? '全局' : 'Global'),
                      color: isProject ? AppColors.accent : AppColors.textMuted,
                    ),
                    if (item.category.isNotEmpty) ...[
                      const SizedBox(width: 4),
                      _TagPill(
                        label: item.category,
                        color: AppColors.textMuted,
                      ),
                    ],
                    const SizedBox(width: 4),
                    _TagPill(
                      label: item.autoSend
                          ? (isZh ? '一键直发' : 'Auto-send')
                          : (isZh ? '模板填入' : 'Template'),
                      color: item.autoSend
                          ? const Color(0xFF3FB950)
                          : const Color(0xFF58A6FF),
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                Text(
                  item.prompt,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11.8,
                    height: 1.45,
                    color: AppColors.textMuted,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              _MiniIconBtn(
                icon: item.pinned ? Codicons.pinned : Codicons.pin,
                color: item.pinned ? AppColors.accent : AppColors.textFaint,
                tooltip: item.pinned
                    ? (isZh ? '取消置顶到快捷栏' : 'Unpin from bar')
                    : (isZh ? '置顶到快捷栏' : 'Pin to bar'),
                onTap: () => widget.store.togglePin(
                  item,
                  projectRoot: widget.projectRoot,
                ),
              ),
              _MiniIconBtn(
                icon: Codicons.edit,
                color: AppColors.textMuted,
                tooltip: isZh ? '编辑' : 'Edit',
                onTap: () => _startEdit(item),
              ),
              _MiniIconBtn(
                icon: Codicons.trash,
                color: const Color(0xFFE5534B),
                tooltip: isZh ? '删除' : 'Delete',
                onTap: () => widget.store.remove(
                  item.id,
                  scope: item.scope,
                  projectRoot: widget.projectRoot,
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildEditorForm(bool isZh) {
    return SingleChildScrollView(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                flex: 2,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      isZh ? '短标题（按钮文案）' : 'Short Label',
                      style: TextStyle(
                        fontSize: 11.5,
                        color: AppColors.textMuted,
                      ),
                    ),
                    const SizedBox(height: 4),
                    IdeInputBox(
                      controller: _labelCtrl,
                      placeholder: isZh ? '例如：干净提推 / 先分析原因' : 'e.g. Clean Ship',
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      isZh ? '分类（可选）' : 'Category',
                      style: TextStyle(
                        fontSize: 11.5,
                        color: AppColors.textMuted,
                      ),
                    ),
                    const SizedBox(height: 4),
                    IdeInputBox(
                      controller: _categoryCtrl,
                      placeholder: isZh ? '排查 / 提推 / 问题单' : 'Triage / Ship',
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Text(
            isZh
                ? '发问内容（可用 {{cursor}} 指定填入后的光标位置）'
                : 'Prompt text (use {{cursor}} to position caret on insert)',
            style: TextStyle(fontSize: 11.5, color: AppColors.textMuted),
          ),
          const SizedBox(height: 4),
          IdeInputBox(
            controller: _promptCtrl,
            minLines: 4,
            maxLines: 7,
            placeholder: isZh
                ? '例如：在 69 环境帮我构造一条可测数据验证「{{cursor}}」并给出链接。'
                : 'Prompt content...',
          ),
          const SizedBox(height: 14),
          Wrap(
            spacing: 12,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              if (_hasProject)
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      isZh ? '作用域：' : 'Scope: ',
                      style: TextStyle(
                        fontSize: 12,
                        color: AppColors.textMuted,
                      ),
                    ),
                    ChoiceChip(
                      label: Text(isZh ? '当前项目' : 'Project'),
                      selected: _editScope == QuickPromptScope.project,
                      onSelected: (_) => setState(
                        () => _editScope = QuickPromptScope.project,
                      ),
                    ),
                    const SizedBox(width: 6),
                    ChoiceChip(
                      label: Text(isZh ? '全局' : 'Global'),
                      selected: _editScope == QuickPromptScope.global,
                      onSelected: (_) => setState(
                        () => _editScope = QuickPromptScope.global,
                      ),
                    ),
                  ],
                ),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Checkbox(
                    value: _editAutoSend,
                    onChanged: (v) => setState(() => _editAutoSend = v ?? false),
                  ),
                  Text(
                    isZh ? '单击直接发送' : 'Send on click',
                    style: TextStyle(fontSize: 12, color: AppColors.text),
                  ),
                ],
              ),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Checkbox(
                    value: _editPinned,
                    onChanged: (v) => setState(() => _editPinned = v ?? true),
                  ),
                  Text(
                    isZh ? '置顶到快捷栏' : 'Pin to bar',
                    style: TextStyle(fontSize: 12, color: AppColors.text),
                  ),
                ],
              ),
            ],
          ),
          const SizedBox(height: 18),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              IdeButton(
                label: isZh ? '取消' : 'Cancel',
                secondary: true,
                onPressed: () => setState(() => _editing = false),
              ),
              const SizedBox(width: 8),
              IdeButton(
                label: isZh ? '保存' : 'Save',
                icon: Codicons.check,
                onPressed: _saveEdit,
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _TagPill extends StatelessWidget {
  const _TagPill({required this.label, required this.color});

  final String label;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.13),
        borderRadius: BorderRadius.circular(4),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 10,
          fontWeight: FontWeight.w500,
          color: color,
        ),
      ),
    );
  }
}

class _MiniIconBtn extends StatelessWidget {
  const _MiniIconBtn({
    required this.icon,
    required this.color,
    required this.tooltip,
    required this.onTap,
  });

  final IconData icon;
  final Color color;
  final String tooltip;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return IdeHover(
      message: tooltip,
      child: HoverBuilder(
        builder: (context, hovered) => GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          child: MouseRegion(
            cursor: SystemMouseCursors.click,
            child: Container(
              width: 24,
              height: 24,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: hovered ? AppColors.bubbleHover : Colors.transparent,
                borderRadius: BorderRadius.circular(5),
              ),
              child: Icon(icon, size: 13, color: color),
            ),
          ),
        ),
      ),
    );
  }
}
