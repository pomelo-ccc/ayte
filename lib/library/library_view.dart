import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../browser/embedded/embedded_browser_controller.dart';
import '../chat/chat_session.dart';
import '../chat/widgets/hover_builder.dart';
import '../chat/widgets/markdown_view.dart';
import '../ide/ide_button.dart';
import '../ide/ide_hover.dart';
import '../ide/ide_input.dart';
import '../theme/app_theme.dart';
import '../theme/codicons.dart';
import '../theme/workbench_theme.dart' show themeColors;
import '../workspace/editor_launcher.dart' show openExternal;
import 'document_preview_service.dart';
import 'library_catalog.dart';

/// Library studio that aggregates workspace knowledge-base docs, rules,
/// session artifacts, Office files, PDFs, images, and structured data with
/// responsive master-detail reading, rendered Markdown, and one-click chat
/// citation.
class LibraryView extends StatefulWidget {
  const LibraryView({
    super.key,
    required this.session,
    this.onReferenceInChat,
  });

  final ChatSession session;

  /// Called when the user clicks "Reference in chat" on a document.
  final ValueChanged<String>? onReferenceInChat;

  @override
  State<LibraryView> createState() => _LibraryViewState();
}

class _LibraryViewState extends State<LibraryView> {
  static const _splitBreakpoint = 740.0;
  static const _railWidth = 328.0;

  final _searchCtrl = TextEditingController();
  final _imageTransform = TransformationController();

  List<LibraryEntry> _entries = const [];
  LibraryCategory _category = LibraryCategory.all;
  LibrarySortMode _sortMode = LibrarySortMode.recent;
  LibraryEntry? _selected;
  DocumentPreviewResult? _preview;
  bool _scanning = false;
  bool _initialized = false;
  bool _isZh = true;
  bool _loadingPreview = false;
  bool _markdownRawMode = false;
  int _selectedSheet = 0;
  bool _copiedPath = false;
  Timer? _copyResetTimer;

  @override
  void initState() {
    super.initState();
    _searchCtrl.addListener(() => setState(() {}));
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _isZh = Localizations.maybeLocaleOf(context)?.languageCode == 'zh';
    if (!_initialized) {
      _initialized = true;
      _scanning = true;
      unawaited(_scan(autoSelectFirst: true, markScanning: false));
    }
  }

  @override
  void didUpdateWidget(LibraryView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.session.root != widget.session.root) {
      unawaited(_scan(autoSelectFirst: true));
    }
  }

  @override
  void dispose() {
    _copyResetTimer?.cancel();
    _searchCtrl.dispose();
    _imageTransform.dispose();
    super.dispose();
  }

  Future<void> _scan({
    bool autoSelectFirst = false,
    bool markScanning = true,
  }) async {
    if (markScanning && mounted) setState(() => _scanning = true);
    final scanned = await LibraryCatalogScanner.scan(
      root: widget.session.root,
      sessionFilePaths: [for (final c in widget.session.fileChanges) c.path],
      isZh: _isZh,
    );
    if (!mounted) return;
    final sorted = LibraryCatalogScanner.sortEntries(scanned, _sortMode);
    setState(() {
      _entries = sorted;
      _scanning = false;
    });

    if (_selected != null) {
      final stillThere = sorted.where((e) => e.path == _selected!.path);
      if (stillThere.isNotEmpty) {
        _selected = stillThere.first;
      } else {
        setState(() {
          _selected = null;
          _preview = null;
        });
      }
    }

    if (autoSelectFirst && _selected == null && sorted.isNotEmpty) {
      final box = context.findRenderObject() as RenderBox?;
      final width = (box != null && box.hasSize) ? box.size.width : 1000.0;
      if (width >= _splitBreakpoint) {
        unawaited(_select(sorted.first));
      }
    }
  }

  void _setSort(LibrarySortMode mode) {
    if (_sortMode == mode) return;
    setState(() {
      _sortMode = mode;
      _entries = LibraryCatalogScanner.sortEntries(_entries, mode);
    });
  }

  Future<void> _select(LibraryEntry entry) async {
    _imageTransform.value = Matrix4.identity();
    setState(() {
      _selected = entry;
      _loadingPreview = true;
      _preview = null;
      _selectedSheet = 0;
      _markdownRawMode = false;
      _copiedPath = false;
    });
    final res = await DocumentPreviewService.loadPreview(entry.path);
    if (!mounted || _selected?.path != entry.path) return;
    setState(() {
      _preview = res;
      _loadingPreview = false;
    });
  }

  void _copyPath(String path) {
    unawaited(Clipboard.setData(ClipboardData(text: path)));
    _copyResetTimer?.cancel();
    setState(() => _copiedPath = true);
    _copyResetTimer = Timer(const Duration(seconds: 2), () {
      if (mounted) setState(() => _copiedPath = false);
    });
  }

  void _zoomImage(double factor) {
    final current = _imageTransform.value.getMaxScaleOnAxis();
    final next = (current * factor).clamp(0.4, 4.0);
    _imageTransform.value = Matrix4.diagonal3Values(next, next, 1.0);
    setState(() {});
  }

  List<LibraryEntry> get _filtered {
    final q = _searchCtrl.text.trim().toLowerCase();
    return [
      for (final e in _entries)
        if (e.matchesCategory(_category) && e.matchesQuery(q)) e,
    ];
  }

  int _countFor(LibraryCategory cat) =>
      _entries.where((e) => e.matchesCategory(cat)).length;

  @override
  Widget build(BuildContext context) {
    final isZh = Localizations.localeOf(context).languageCode == 'zh';
    return LayoutBuilder(
      builder: (context, constraints) {
        final wide = constraints.maxWidth >= _splitBreakpoint;
        if (wide) {
          return Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SizedBox(
                width: _railWidth,
                child: _buildCatalogRail(isZh: isZh, wide: true),
              ),
              Container(width: 1, color: AppColors.partBorder),
              Expanded(
                child: _selected != null
                    ? _buildPreviewPane(_selected!, isZh: isZh, showBack: false)
                    : _buildOverviewHero(isZh),
              ),
            ],
          );
        }
        return _selected != null
            ? _buildPreviewPane(_selected!, isZh: isZh, showBack: true)
            : _buildCatalogRail(isZh: isZh, wide: false);
      },
    );
  }

  // ---------------------------------------------------------------------------
  // Left Catalog Rail
  // ---------------------------------------------------------------------------

  Widget _buildCatalogRail({required bool isZh, required bool wide}) {
    final colors = themeColors;
    final list = _filtered;
    final hasQuery = _searchCtrl.text.trim().isNotEmpty;

    return ColoredBox(
      color: wide ? AppColors.background : AppColors.conversationSurface,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            padding: const EdgeInsets.fromLTRB(12, 12, 12, 10),
            decoration: BoxDecoration(
              border: Border(
                bottom: BorderSide(color: AppColors.partBorder),
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: IdeInputBox(
                        controller: _searchCtrl,
                        placeholder: isZh
                            ? '搜索知识库、规范、文档或路径...'
                            : 'Search KB, rules, docs, paths...',
                      ),
                    ),
                    if (hasQuery) ...[
                      const SizedBox(width: 4),
                      _IconActionButton(
                        icon: Codicons.close,
                        tooltip: isZh ? '清空搜索' : 'Clear search',
                        onTap: () => _searchCtrl.clear(),
                      ),
                    ],
                    const SizedBox(width: 4),
                    _IconActionButton(
                      icon: Codicons.refresh,
                      tooltip: isZh ? '重新扫描资料库' : 'Refresh library',
                      busy: _scanning,
                      onTap: () => unawaited(_scan()),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    for (final tab in [
                      (
                        LibraryCategory.all,
                        isZh ? '全部' : 'All',
                        Codicons.layers,
                      ),
                      (
                        LibraryCategory.knowledge,
                        isZh ? '知识沉淀' : 'Knowledge',
                        Codicons.book,
                      ),
                      (
                        LibraryCategory.doc,
                        isZh ? '文档/数据' : 'Docs',
                        Codicons.markdown,
                      ),
                      (
                        LibraryCategory.office,
                        'Office / PDF',
                        Codicons.filePdf,
                      ),
                      (
                        LibraryCategory.image,
                        isZh ? '图片' : 'Images',
                        Codicons.fileMedia,
                      ),
                    ])
                      _CategoryChip(
                        label: tab.$2,
                        icon: tab.$3,
                        count: _countFor(tab.$1),
                        selected: _category == tab.$1,
                        highlight: tab.$1 == LibraryCategory.knowledge,
                        onTap: () => setState(() => _category = tab.$1),
                      ),
                  ],
                ),
                const SizedBox(height: 9),
                Row(
                  children: [
                    Text(
                      isZh
                          ? '共 ${list.length} 项'
                          : '${list.length} item${list.length == 1 ? '' : 's'}',
                      style: TextStyle(
                        fontSize: 11,
                        color: AppColors.textMuted,
                      ),
                    ),
                    const Spacer(),
                    _SortPill(
                      mode: _sortMode,
                      isZh: isZh,
                      onChanged: _setSort,
                    ),
                  ],
                ),
              ],
            ),
          ),
          Expanded(
            child: _scanning && _entries.isEmpty
                ? Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        ),
                        const SizedBox(height: 10),
                        Text(
                          isZh ? '正在索引工作区资料库...' : 'Indexing workspace library...',
                          style: TextStyle(
                            fontSize: 12,
                            color: colors['descriptionForeground'],
                          ),
                        ),
                      ],
                    ),
                  )
                : list.isEmpty
                ? _buildEmptyList(isZh, hasQuery)
                : _buildGroupedList(list, isZh),
          ),
        ],
      ),
    );
  }

  Widget _buildEmptyList(bool isZh, bool hasQuery) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 44,
              height: 44,
              decoration: BoxDecoration(
                color: AppColors.bubbleFill,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: AppColors.bubbleBorder()),
              ),
              child: Icon(
                hasQuery ? Codicons.search : Codicons.library,
                size: 20,
                color: AppColors.textMuted,
              ),
            ),
            const SizedBox(height: 12),
            Text(
              hasQuery
                  ? (isZh ? '没有匹配的资料' : 'No matching items')
                  : (isZh ? '当前分类下暂无资料' : 'No items in this category'),
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w500,
                color: AppColors.text,
              ),
            ),
            const SizedBox(height: 4),
            Text(
              hasQuery
                  ? (isZh ? '试试其他关键词或切换分类筛选' : 'Try a different keyword or filter')
                  : (isZh
                        ? '支持自动发现 docs/kb、AGENTS.md 及文档媒体'
                        : 'Auto-discovers docs/kb, AGENTS.md, Office, PDF & media'),
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 11.5, color: AppColors.textMuted),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildGroupedList(List<LibraryEntry> items, bool isZh) {
    final rows = <_ListRow>[];
    LibrarySection? currentSection;
    final counts = <LibrarySection, int>{};
    for (final e in items) {
      counts[e.section] = (counts[e.section] ?? 0) + 1;
    }
    for (final e in items) {
      if (e.section != currentSection) {
        currentSection = e.section;
        rows.add(_ListRow.header(e.section, counts[e.section] ?? 0));
      }
      rows.add(_ListRow.entry(e));
    }

    return ListView.builder(
      padding: const EdgeInsets.fromLTRB(8, 8, 8, 16),
      itemCount: rows.length,
      itemBuilder: (context, index) {
        final row = rows[index];
        if (row.sectionHeader != null) {
          return _SectionHeading(
            section: row.sectionHeader!,
            count: row.count,
            isZh: isZh,
            topSpacing: index == 0 ? 2 : 12,
          );
        }
        final item = row.entry!;
        final selected = _selected?.path == item.path;
        return Padding(
          padding: const EdgeInsets.only(bottom: 3),
          child: _LibraryEntryTile(
            entry: item,
            selected: selected,
            isZh: isZh,
            onTap: () => unawaited(_select(item)),
            onReference: widget.onReferenceInChat == null
                ? null
                : () => widget.onReferenceInChat!(item.path),
          ),
        );
      },
    );
  }

  // ---------------------------------------------------------------------------
  // Right Preview / Overview Pane
  // ---------------------------------------------------------------------------

  Widget _buildOverviewHero(bool isZh) {
    final kbDocs = _entries.where((e) => e.isKnowledge).take(6).toList();
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 640),
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(32),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Container(
                    width: 40,
                    height: 40,
                    decoration: BoxDecoration(
                      color: AppColors.accent.withValues(alpha: 0.14),
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(
                        color: AppColors.accent.withValues(alpha: 0.28),
                      ),
                    ),
                    child: Icon(
                      Codicons.library,
                      size: 20,
                      color: AppColors.accent,
                    ),
                  ),
                  const SizedBox(width: 14),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          isZh ? '工作区资料库' : 'Workspace Library',
                          style: TextStyle(
                            fontSize: 18,
                            fontWeight: FontWeight.w600,
                            color: AppColors.text,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          isZh
                              ? '自动聚合业务知识沉淀、项目规范、会话产物与本地文档'
                              : 'Aggregates knowledge docs, workspace rules, artifacts & previews',
                          style: TextStyle(
                            fontSize: 12.5,
                            color: AppColors.textMuted,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 22),
              Row(
                children: [
                  Expanded(
                    child: _StatCard(
                      icon: Codicons.book,
                      color: AppColors.accent,
                      label: isZh ? '知识沉淀' : 'Knowledge',
                      value: '${_countFor(LibraryCategory.knowledge)}',
                      onTap: () =>
                          setState(() => _category = LibraryCategory.knowledge),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: _StatCard(
                      icon: Codicons.markdown,
                      color: const Color(0xFF58A6FF),
                      label: isZh ? '文档/数据' : 'Docs & Data',
                      value: '${_countFor(LibraryCategory.doc)}',
                      onTap: () =>
                          setState(() => _category = LibraryCategory.doc),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: _StatCard(
                      icon: Codicons.filePdf,
                      color: const Color(0xFFE5534B),
                      label: 'Office / PDF',
                      value: '${_countFor(LibraryCategory.office)}',
                      onTap: () =>
                          setState(() => _category = LibraryCategory.office),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: _StatCard(
                      icon: Codicons.fileMedia,
                      color: const Color(0xFFA371F7),
                      label: isZh ? '图片媒体' : 'Images',
                      value: '${_countFor(LibraryCategory.image)}',
                      onTap: () =>
                          setState(() => _category = LibraryCategory.image),
                    ),
                  ),
                ],
              ),
              if (kbDocs.isNotEmpty) ...[
                const SizedBox(height: 24),
                Text(
                  isZh ? '快速阅读 · 知识沉淀与规范' : 'Quick Access · Knowledge & Rules',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: AppColors.textMuted,
                  ),
                ),
                const SizedBox(height: 10),
                Wrap(
                  spacing: 10,
                  runSpacing: 10,
                  children: [
                    for (final doc in kbDocs)
                      SizedBox(
                        width: 280,
                        child: _QuickDocCard(
                          entry: doc,
                          isZh: isZh,
                          onTap: () => unawaited(_select(doc)),
                        ),
                      ),
                  ],
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildPreviewPane(
    LibraryEntry entry, {
    required bool isZh,
    required bool showBack,
  }) {
    final accentColor = _colorOf(entry.kind, isKnowledge: entry.isKnowledge);
    final isMarkdown = entry.kind == LibraryDocKind.markdown;

    return ColoredBox(
      color: AppColors.conversationSurface,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 10),
            decoration: BoxDecoration(
              color: AppColors.bubbleFill.withValues(alpha: 0.55),
              border: Border(
                bottom: BorderSide(color: AppColors.partBorder),
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    if (showBack) ...[
                      IdeButton(
                        label: isZh ? '返回' : 'Back',
                        icon: Codicons.arrowLeft,
                        secondary: true,
                        onPressed: () => setState(() {
                          _selected = null;
                          _preview = null;
                        }),
                      ),
                      const SizedBox(width: 10),
                    ],
                    Container(
                      width: 30,
                      height: 30,
                      decoration: BoxDecoration(
                        color: accentColor.withValues(alpha: 0.14),
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(
                          color: accentColor.withValues(alpha: 0.25),
                        ),
                      ),
                      child: Icon(
                        _iconOf(entry.kind, isKnowledge: entry.isKnowledge),
                        size: 15,
                        color: accentColor,
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Flexible(
                                child: Text(
                                  entry.primaryTitle,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 14,
                                    fontWeight: FontWeight.w600,
                                    color: AppColors.text,
                                  ),
                                ),
                              ),
                              if (entry.badge != null) ...[
                                const SizedBox(width: 8),
                                _MicroBadge(
                                  label: entry.badge!,
                                  color: entry.isKnowledge
                                      ? AppColors.accent
                                      : accentColor,
                                ),
                              ],
                            ],
                          ),
                          const SizedBox(height: 2),
                          Text(
                            '${entry.displayPath}  ·  ${LibraryCatalogScanner.formatBytes(entry.sizeBytes)}  ·  ${LibraryCatalogScanner.formatRelativeTime(entry.modified, isZh: isZh)}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11,
                              color: AppColors.textMuted,
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 10),
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      alignment: WrapAlignment.end,
                      children: [
                        if (isMarkdown)
                          _ToggleSegment(
                            leftLabel: isZh ? '阅读' : 'Read',
                            rightLabel: isZh ? '源码' : 'Source',
                            rightSelected: _markdownRawMode,
                            onChanged: (raw) =>
                                setState(() => _markdownRawMode = raw),
                          ),
                        if (widget.onReferenceInChat != null)
                          IdeButton(
                            label: isZh ? '引用到对话' : 'Cite in Chat',
                            icon: Codicons.commentDiscussion,
                            radius: 6,
                            onPressed: () =>
                                widget.onReferenceInChat!(entry.path),
                          ),
                        IdeButton(
                          label: _copiedPath
                              ? (isZh ? '已复制' : 'Copied')
                              : (isZh ? '复制路径' : 'Copy Path'),
                          icon: _copiedPath ? Codicons.check : Codicons.copy,
                          secondary: true,
                          radius: 6,
                          onPressed: () => _copyPath(entry.path),
                        ),
                        if (entry.kind == LibraryDocKind.pdf ||
                            entry.kind == LibraryDocKind.html)
                          IdeButton(
                            label: isZh ? '内置浏览器' : 'Browser',
                            icon: Codicons.globe,
                            secondary: true,
                            radius: 6,
                            onPressed: () =>
                                EmbeddedBrowserController.instance.openTab(
                                  Uri.file(entry.path).toString(),
                                ),
                          ),
                        IdeButton(
                          label: isZh ? '外部打开' : 'Open',
                          icon: Codicons.linkExternal,
                          secondary: true,
                          radius: 6,
                          onPressed: () => unawaited(openExternal(entry.path)),
                        ),
                      ],
                    ),
                  ],
                ),
              ],
            ),
          ),
          Expanded(
            child: _loadingPreview
                ? const Center(child: CircularProgressIndicator(strokeWidth: 2))
                : _buildPreviewContent(entry, _preview, isZh),
          ),
        ],
      ),
    );
  }

  Widget _buildPreviewContent(
    LibraryEntry entry,
    DocumentPreviewResult? res,
    bool isZh,
  ) {
    final colors = themeColors;
    if (res == null) return const SizedBox.shrink();
    if (res.error != null) {
      return Center(
        child: Container(
          margin: const EdgeInsets.all(24),
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(
            color: const Color(0xFFE5534B).withValues(alpha: 0.08),
            borderRadius: BorderRadius.circular(10),
            border: Border.all(
              color: const Color(0xFFE5534B).withValues(alpha: 0.3),
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(
                Codicons.warning,
                size: 16,
                color: Color(0xFFE5534B),
              ),
              const SizedBox(width: 10),
              Flexible(
                child: Text(
                  res.error!,
                  style: const TextStyle(
                    fontSize: 12.5,
                    color: Color(0xFFE5534B),
                  ),
                ),
              ),
            ],
          ),
        ),
      );
    }

    // 1. Rendered Markdown (default) or raw Markdown source.
    if (entry.kind == LibraryDocKind.markdown && !_markdownRawMode) {
      final body = res.text.trim();
      if (body.isEmpty) {
        return Center(
          child: Text(
            isZh ? '（空白文档）' : '(Empty document)',
            style: TextStyle(color: AppColors.textMuted, fontSize: 12.5),
          ),
        );
      }
      return SelectionArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.symmetric(horizontal: 32, vertical: 24),
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 820),
              child: MarkdownView(
                body,
                style: MarkdownView.baseStyle.copyWith(
                  fontSize: 13.5,
                  height: 1.65,
                ),
              ),
            ),
          ),
        ),
      );
    }

    // 2. Image Viewer with zoom controls.
    if (entry.kind == LibraryDocKind.image) {
      final zoomPct = (_imageTransform.value.getMaxScaleOnAxis() * 100).round();
      return Stack(
        children: [
          Positioned.fill(
            child: ColoredBox(
              color: AppColors.background.withValues(alpha: 0.5),
              child: InteractiveViewer(
                transformationController: _imageTransform,
                minScale: 0.4,
                maxScale: 4.0,
                child: Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(8),
                      child: Image.file(File(entry.path), fit: BoxFit.contain),
                    ),
                  ),
                ),
              ),
            ),
          ),
          Positioned(
            right: 16,
            bottom: 16,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
              decoration: BoxDecoration(
                color: AppColors.surfaceRaised,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: AppColors.bubbleBorder()),
                boxShadow: [
                  BoxShadow(
                    color: colors['widget.shadow'],
                    blurRadius: 12,
                    offset: const Offset(0, 4),
                  ),
                ],
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  _IconActionButton(
                    icon: Codicons.zoomOut,
                    tooltip: isZh ? '缩小' : 'Zoom out',
                    onTap: () => _zoomImage(0.8),
                  ),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 6),
                    child: Text(
                      '$zoomPct%',
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w500,
                        color: AppColors.text,
                      ),
                    ),
                  ),
                  _IconActionButton(
                    icon: Codicons.zoomIn,
                    tooltip: isZh ? '放大' : 'Zoom in',
                    onTap: () => _zoomImage(1.25),
                  ),
                  const SizedBox(width: 2),
                  _IconActionButton(
                    icon: Codicons.screenFull,
                    tooltip: isZh ? '重置缩放' : 'Reset zoom',
                    onTap: () {
                      _imageTransform.value = Matrix4.identity();
                      setState(() {});
                    },
                  ),
                ],
              ),
            ),
          ),
        ],
      );
    }

    // 3. Excel sheet table.
    if (entry.kind == LibraryDocKind.excel && res.sheets.isNotEmpty) {
      final idx = _selectedSheet.clamp(0, res.sheets.length - 1);
      final sheet = res.sheets[idx];
      final maxCols = sheet.rows.fold<int>(
        0,
        (m, r) => r.length > m ? r.length : m,
      );
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            decoration: BoxDecoration(
              border: Border(bottom: BorderSide(color: AppColors.partBorder)),
            ),
            child: Row(
              children: [
                Expanded(
                  child: Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: [
                      for (var i = 0; i < res.sheets.length; i++)
                        _CategoryChip(
                          label: res.sheets[i].name,
                          icon: Codicons.table,
                          count: res.sheets[i].rows.length,
                          selected: i == idx,
                          onTap: () => setState(() => _selectedSheet = i),
                        ),
                    ],
                  ),
                ),
                Text(
                  isZh
                      ? '${sheet.rows.length} 行 · $maxCols 列'
                      : '${sheet.rows.length} rows · $maxCols cols',
                  style: TextStyle(fontSize: 11.5, color: AppColors.textMuted),
                ),
              ],
            ),
          ),
          Expanded(
            child: maxCols == 0
                ? Center(
                    child: Text(
                      isZh ? '空工作表' : 'Empty sheet',
                      style: TextStyle(color: AppColors.textMuted),
                    ),
                  )
                : SingleChildScrollView(
                    padding: const EdgeInsets.all(16),
                    child: SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          border: Border.all(color: AppColors.partBorder),
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: ClipRRect(
                          borderRadius: BorderRadius.circular(8),
                          child: DataTable(
                            headingRowHeight: 34,
                            dataRowMinHeight: 28,
                            dataRowMaxHeight: 38,
                            headingRowColor: WidgetStatePropertyAll(
                              AppColors.bubbleFill,
                            ),
                            columns: [
                              for (var c = 0; c < maxCols; c++)
                                DataColumn(
                                  label: Text(
                                    sheet.rows.isNotEmpty &&
                                            c < sheet.rows.first.length
                                        ? sheet.rows.first[c]
                                        : 'Col ${c + 1}',
                                    style: TextStyle(
                                      fontSize: 12,
                                      fontWeight: FontWeight.w600,
                                      color: AppColors.text,
                                    ),
                                  ),
                                ),
                            ],
                            rows: [
                              for (final (rowIdx, r)
                                  in sheet.rows.skip(1).indexed)
                                DataRow(
                                  color: rowIdx.isOdd
                                      ? WidgetStatePropertyAll(
                                          AppColors.bubbleFill.withValues(
                                            alpha: 0.4,
                                          ),
                                        )
                                      : null,
                                  cells: [
                                    for (var c = 0; c < maxCols; c++)
                                      DataCell(
                                        Text(
                                          c < r.length ? r[c] : '',
                                          style: TextStyle(
                                            fontSize: 12,
                                            color: AppColors.text,
                                          ),
                                        ),
                                      ),
                                  ],
                                ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
          ),
        ],
      );
    }

    // 4. PowerPoint slide deck cards.
    if (entry.kind == LibraryDocKind.powerpoint && res.slides.isNotEmpty) {
      return ListView.separated(
        padding: const EdgeInsets.symmetric(horizontal: 28, vertical: 20),
        itemCount: res.slides.length,
        separatorBuilder: (_, _) => const SizedBox(height: 14),
        itemBuilder: (context, i) {
          final slide = res.slides[i];
          final headline = slide.lines.isNotEmpty ? slide.lines.first : '';
          final bodyLines = slide.lines.skip(1).toList();
          return Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 760),
              child: Container(
                width: double.infinity,
                padding: const EdgeInsets.all(18),
                decoration: BoxDecoration(
                  color: AppColors.bubbleFill,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: AppColors.bubbleBorder()),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        _MicroBadge(
                          label: isZh
                              ? '第 ${slide.index} 页'
                              : 'Slide ${slide.index}',
                          color: const Color(0xFFD29922),
                        ),
                        if (headline.isNotEmpty) ...[
                          const SizedBox(width: 10),
                          Expanded(
                            child: Text(
                              headline,
                              style: TextStyle(
                                fontSize: 14,
                                fontWeight: FontWeight.w600,
                                color: AppColors.text,
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                    if (bodyLines.isNotEmpty) ...[
                      const SizedBox(height: 10),
                      for (final line in bodyLines)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 5),
                          child: Text(
                            line,
                            style: TextStyle(
                              fontSize: 12.5,
                              height: 1.5,
                              color: AppColors.textMuted,
                            ),
                          ),
                        ),
                    ],
                  ],
                ),
              ),
            ),
          );
        },
      );
    }

    // 5. Monospace / plain text / PDF / HTML / raw Markdown source.
    final isCodeLike =
        entry.kind == LibraryDocKind.data ||
        entry.kind == LibraryDocKind.html ||
        (entry.kind == LibraryDocKind.markdown && _markdownRawMode);
    return SingleChildScrollView(
      padding: const EdgeInsets.symmetric(horizontal: 28, vertical: 20),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 860),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (entry.kind == LibraryDocKind.pdf) ...[
                Container(
                  margin: const EdgeInsets.only(bottom: 14),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 10,
                  ),
                  decoration: BoxDecoration(
                    color: AppColors.accent.withValues(alpha: 0.08),
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(
                      color: AppColors.accent.withValues(alpha: 0.25),
                    ),
                  ),
                  child: Row(
                    children: [
                      Icon(Codicons.info, size: 15, color: AppColors.accent),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          isZh
                              ? '下方为文本提取摘要；点击右上角「内置浏览器」可查看原生 PDF 排版。'
                              : 'Text excerpt below. Click "Browser" above for full native PDF rendering.',
                          style: TextStyle(fontSize: 12, color: AppColors.text),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
              Container(
                padding: const EdgeInsets.all(18),
                decoration: BoxDecoration(
                  color: isCodeLike
                      ? AppColors.bubbleFill.withValues(alpha: 0.7)
                      : Colors.transparent,
                  borderRadius: BorderRadius.circular(10),
                  border: isCodeLike
                      ? Border.all(color: AppColors.bubbleBorder())
                      : null,
                ),
                child: SelectableText(
                  res.text.isEmpty
                      ? (isZh ? '（无文本内容）' : '(No text content)')
                      : res.text,
                  style: TextStyle(
                    fontSize: isCodeLike ? 12 : 13,
                    height: 1.6,
                    fontFamily: isCodeLike ? AppFonts.mono : null,
                    color: colors['editor.foreground'],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  static IconData _iconOf(LibraryDocKind kind, {bool isKnowledge = false}) {
    if (isKnowledge && kind == LibraryDocKind.markdown) {
      return Codicons.book;
    }
    return switch (kind) {
      LibraryDocKind.pdf => Codicons.filePdf,
      LibraryDocKind.word => Codicons.fileText,
      LibraryDocKind.excel => Codicons.table,
      LibraryDocKind.powerpoint => Codicons.preview,
      LibraryDocKind.image => Codicons.fileMedia,
      LibraryDocKind.markdown => Codicons.markdown,
      LibraryDocKind.html => Codicons.globe,
      LibraryDocKind.data => Codicons.code,
      LibraryDocKind.other => Codicons.file,
    };
  }

  static Color _colorOf(LibraryDocKind kind, {bool isKnowledge = false}) {
    if (isKnowledge) {
      return themeColors.dark
          ? const Color(0xFFD4A36A)
          : const Color(0xFF8F6339);
    }
    return switch (kind) {
      LibraryDocKind.pdf => const Color(0xFFD6534C),
      LibraryDocKind.word => const Color(0xFF5A86B8),
      LibraryDocKind.excel => const Color(0xFF4B9462),
      LibraryDocKind.powerpoint => const Color(0xFFC28A38),
      LibraryDocKind.image => const Color(0xFF8E6EC8),
      LibraryDocKind.markdown => const Color(0xFF6E7781),
      LibraryDocKind.html => const Color(0xFF4C8F96),
      _ => const Color(0xFF8B949E),
    };
  }
}

// =============================================================================
// Sub-widgets
// =============================================================================

class _ListRow {
  const _ListRow.header(this.sectionHeader, this.count) : entry = null;
  const _ListRow.entry(this.entry) : sectionHeader = null, count = 0;

  final LibrarySection? sectionHeader;
  final int count;
  final LibraryEntry? entry;
}

class _SectionHeading extends StatelessWidget {
  const _SectionHeading({
    required this.section,
    required this.count,
    required this.isZh,
    this.topSpacing = 12,
  });

  final LibrarySection section;
  final int count;
  final bool isZh;
  final double topSpacing;

  @override
  Widget build(BuildContext context) {
    final (icon, label) = switch (section) {
      LibrarySection.knowledge => (
        Codicons.book,
        isZh ? '知识沉淀与规范' : 'KNOWLEDGE & RULES',
      ),
      LibrarySection.session => (
        Codicons.sparkle,
        isZh ? '本会话产出' : 'SESSION ARTIFACTS',
      ),
      LibrarySection.workspace => (
        Codicons.folder,
        isZh ? '工作区文档' : 'WORKSPACE FILES',
      ),
    };
    return Padding(
      padding: EdgeInsets.fromLTRB(8, topSpacing, 8, 6),
      child: Row(
        children: [
          Icon(icon, size: 12, color: AppColors.textMuted),
          const SizedBox(width: 6),
          Text(
            label,
            style: TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.w600,
              letterSpacing: 0.3,
              color: AppColors.textMuted,
            ),
          ),
          const SizedBox(width: 6),
          Text(
            '$count',
            style: TextStyle(
              fontSize: 10.5,
              color: AppColors.textFaint,
            ),
          ),
        ],
      ),
    );
  }
}

class _LibraryEntryTile extends StatelessWidget {
  const _LibraryEntryTile({
    required this.entry,
    required this.selected,
    required this.isZh,
    required this.onTap,
    this.onReference,
  });

  final LibraryEntry entry;
  final bool selected;
  final bool isZh;
  final VoidCallback onTap;
  final VoidCallback? onReference;

  @override
  Widget build(BuildContext context) {
    final dark = themeColors.dark;
    final accent = _LibraryViewState._colorOf(
      entry.kind,
      isKnowledge: entry.isKnowledge,
    );
    final selectedBg = dark
        ? Colors.white.withValues(alpha: 0.08)
        : Colors.white;
    final selectedBorder = dark
        ? const Color(0xFF44413B)
        : const Color(0xFFE2DDD3);
    final hoverBg = dark
        ? Colors.white.withValues(alpha: 0.045)
        : const Color(0xFF6B6356).withValues(alpha: 0.055);

    return HoverBuilder(
      builder: (context, hovered) {
        final bg = selected
            ? selectedBg
            : hovered
            ? hoverBg
            : Colors.transparent;
        final borderColor = selected ? selectedBorder : Colors.transparent;
        return GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          child: MouseRegion(
            cursor: SystemMouseCursors.click,
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 110),
              padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 8),
              decoration: BoxDecoration(
                color: bg,
                borderRadius: BorderRadius.circular(9),
                border: Border.all(color: borderColor),
                boxShadow: selected && !dark
                    ? const [
                        BoxShadow(
                          color: Color.fromRGBO(60, 40, 20, 0.04),
                          blurRadius: 6,
                          offset: Offset(0, 1),
                        ),
                      ]
                    : null,
              ),
              child: Row(
                children: [
                  Container(
                    width: 28,
                    height: 28,
                    decoration: BoxDecoration(
                      color: accent.withValues(alpha: selected ? 0.14 : 0.09),
                      borderRadius: BorderRadius.circular(7),
                    ),
                    child: Icon(
                      _LibraryViewState._iconOf(
                        entry.kind,
                        isKnowledge: entry.isKnowledge,
                      ),
                      size: 14,
                      color: accent,
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Expanded(
                              child: Text(
                                entry.primaryTitle,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 12.5,
                                  fontWeight: selected
                                      ? FontWeight.w500
                                      : FontWeight.w400,
                                  color: AppColors.text,
                                ),
                              ),
                            ),
                            if (entry.badge != null && !hovered) ...[
                              const SizedBox(width: 6),
                              _MicroBadge(
                                label: entry.badge!,
                                color: accent,
                              ),
                            ],
                          ],
                        ),
                        const SizedBox(height: 3),
                        Row(
                          children: [
                            Expanded(
                              child: Text(
                                entry.displayPath,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 10.8,
                                  color: AppColors.textMuted,
                                ),
                              ),
                            ),
                            const SizedBox(width: 6),
                            Text(
                              LibraryCatalogScanner.formatRelativeTime(
                                entry.modified,
                                isZh: isZh,
                              ),
                              style: TextStyle(
                                fontSize: 10.5,
                                color: AppColors.textFaint,
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                  if (hovered && onReference != null) ...[
                    const SizedBox(width: 4),
                    _IconActionButton(
                      icon: Codicons.commentDiscussion,
                      tooltip: isZh ? '引用到对话' : 'Cite in chat',
                      onTap: onReference!,
                    ),
                  ],
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

class _CategoryChip extends StatelessWidget {
  const _CategoryChip({
    required this.label,
    required this.icon,
    required this.count,
    required this.selected,
    required this.onTap,
    this.highlight = false,
  });

  final String label;
  final IconData icon;
  final int count;
  final bool selected;
  final bool highlight;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final dark = themeColors.dark;
    final restFill = dark
        ? Colors.white.withValues(alpha: 0.04)
        : const Color(0xFF6B6356).withValues(alpha: 0.055);
    final selectedFill = dark
        ? Colors.white.withValues(alpha: 0.11)
        : Colors.white;
    final selectedBorder = dark
        ? const Color(0xFF47433C)
        : const Color(0xFFDFD9CE);
    final kbTint = dark ? const Color(0xFFD4A36A) : const Color(0xFF8F6339);

    return HoverBuilder(
      builder: (context, hovered) => GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 110),
            padding: const EdgeInsets.symmetric(horizontal: 8.5, vertical: 4),
            decoration: BoxDecoration(
              color: selected
                  ? selectedFill
                  : hovered
                  ? (dark
                        ? Colors.white.withValues(alpha: 0.07)
                        : const Color(0xFF6B6356).withValues(alpha: 0.09))
                  : restFill,
              borderRadius: BorderRadius.circular(8),
              border: Border.all(
                color: selected ? selectedBorder : Colors.transparent,
              ),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  icon,
                  size: 11.5,
                  color: highlight
                      ? kbTint
                      : selected
                      ? AppColors.text
                      : AppColors.textMuted,
                ),
                const SizedBox(width: 4),
                Text(
                  label,
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: selected ? FontWeight.w500 : FontWeight.w400,
                    color: selected ? AppColors.text : AppColors.textMuted,
                  ),
                ),
                if (count > 0) ...[
                  const SizedBox(width: 4),
                  Text(
                    '$count',
                    style: TextStyle(
                      fontSize: 10.5,
                      color: selected ? AppColors.textMuted : AppColors.textFaint,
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

class _SortPill extends StatelessWidget {
  const _SortPill({
    required this.mode,
    required this.isZh,
    required this.onChanged,
  });

  final LibrarySortMode mode;
  final bool isZh;
  final ValueChanged<LibrarySortMode> onChanged;

  @override
  Widget build(BuildContext context) {
    String labelOf(LibrarySortMode m) => switch (m) {
      LibrarySortMode.recent => isZh ? '最新' : 'Recent',
      LibrarySortMode.name => isZh ? '名称' : 'Name',
      LibrarySortMode.size => isZh ? '大小' : 'Size',
    };
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        for (final m in LibrarySortMode.values)
          GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () => onChanged(m),
            child: MouseRegion(
              cursor: SystemMouseCursors.click,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
                child: Text(
                  labelOf(m),
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: m == mode ? FontWeight.w500 : FontWeight.w400,
                    color: m == mode ? AppColors.text : AppColors.textFaint,
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }
}

class _MicroBadge extends StatelessWidget {
  const _MicroBadge({required this.label, required this.color});

  final String label;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1.5),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.13),
        borderRadius: BorderRadius.circular(4),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 10,
          fontWeight: FontWeight.w600,
          color: color,
        ),
      ),
    );
  }
}

class _IconActionButton extends StatelessWidget {
  const _IconActionButton({
    required this.icon,
    required this.tooltip,
    required this.onTap,
    this.busy = false,
  });

  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;
  final bool busy;

  @override
  Widget build(BuildContext context) {
    return IdeHover(
      message: tooltip,
      child: HoverBuilder(
        builder: (context, hovered) => GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: busy ? null : onTap,
          child: MouseRegion(
            cursor: SystemMouseCursors.click,
            child: Container(
              width: 26,
              height: 26,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: hovered ? AppColors.bubbleHover : Colors.transparent,
                borderRadius: BorderRadius.circular(6),
              ),
              child: busy
                  ? const SizedBox(
                      width: 12,
                      height: 12,
                      child: CircularProgressIndicator(strokeWidth: 1.6),
                    )
                  : Icon(icon, size: 14, color: AppColors.textMuted),
            ),
          ),
        ),
      ),
    );
  }
}

class _ToggleSegment extends StatelessWidget {
  const _ToggleSegment({
    required this.leftLabel,
    required this.rightLabel,
    required this.rightSelected,
    required this.onChanged,
  });

  final String leftLabel;
  final String rightLabel;
  final bool rightSelected;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    final dark = themeColors.dark;
    Widget item(String label, bool active, VoidCallback tap) => GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: tap,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
          decoration: BoxDecoration(
            color: active
                ? (dark ? Colors.white.withValues(alpha: 0.11) : Colors.white)
                : Colors.transparent,
            borderRadius: BorderRadius.circular(5),
          ),
          child: Text(
            label,
            style: TextStyle(
              fontSize: 11.5,
              fontWeight: active ? FontWeight.w500 : FontWeight.w400,
              color: active ? AppColors.text : AppColors.textMuted,
            ),
          ),
        ),
      ),
    );

    return Container(
      padding: const EdgeInsets.all(2),
      decoration: BoxDecoration(
        color: dark
            ? Colors.white.withValues(alpha: 0.04)
            : const Color(0xFF6B6356).withValues(alpha: 0.06),
        borderRadius: BorderRadius.circular(7),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          item(leftLabel, !rightSelected, () => onChanged(false)),
          item(rightLabel, rightSelected, () => onChanged(true)),
        ],
      ),
    );
  }
}

class _StatCard extends StatelessWidget {
  const _StatCard({
    required this.icon,
    required this.color,
    required this.label,
    required this.value,
    required this.onTap,
  });

  final IconData icon;
  final Color color;
  final String label;
  final String value;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return HoverBuilder(
      builder: (context, hovered) => GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 120),
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: hovered ? AppColors.bubbleHover : AppColors.bubbleFill,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: AppColors.bubbleBorder()),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(icon, size: 15, color: color),
                const SizedBox(height: 8),
                Text(
                  value,
                  style: TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.w700,
                    color: AppColors.text,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 11, color: AppColors.textMuted),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _QuickDocCard extends StatelessWidget {
  const _QuickDocCard({
    required this.entry,
    required this.isZh,
    required this.onTap,
  });

  final LibraryEntry entry;
  final bool isZh;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return HoverBuilder(
      builder: (context, hovered) => GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 120),
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: hovered ? AppColors.bubbleHover : AppColors.bubbleFill,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(
                color: hovered
                    ? AppColors.accent.withValues(alpha: 0.4)
                    : AppColors.bubbleBorder(),
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(Codicons.book, size: 13, color: AppColors.accent),
                    const SizedBox(width: 6),
                    if (entry.badge != null)
                      _MicroBadge(label: entry.badge!, color: AppColors.accent),
                    const Spacer(),
                    Text(
                      LibraryCatalogScanner.formatBytes(entry.sizeBytes),
                      style: TextStyle(
                        fontSize: 10.5,
                        color: AppColors.textFaint,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Text(
                  entry.primaryTitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: AppColors.text,
                  ),
                ),
                const SizedBox(height: 3),
                Text(
                  entry.displayPath,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 11, color: AppColors.textMuted),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
