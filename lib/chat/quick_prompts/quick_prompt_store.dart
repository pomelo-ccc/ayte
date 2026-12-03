import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../../platform/data_dir.dart';

/// Where a quick prompt is stored and visible.
enum QuickPromptScope { project, global }

/// A reusable quick-ask prompt button / template.
@immutable
class QuickPromptItem {
  const QuickPromptItem({
    required this.id,
    required this.label,
    required this.prompt,
    this.category = '',
    this.autoSend = false,
    this.pinned = true,
    this.scope = QuickPromptScope.global,
  });

  final String id;

  /// Short label displayed on the chip / suggestion row.
  final String label;

  /// Prompt body. May contain `{{cursor}}` to place the caret after insertion.
  final String prompt;

  /// Optional grouping tag (e.g. `排查`, `提推`, `问题单`).
  final String category;

  /// When true, a single click sends immediately; otherwise fills composer.
  final bool autoSend;

  /// When true, shown in the compact bar above the composer.
  final bool pinned;

  final QuickPromptScope scope;

  QuickPromptItem copyWith({
    String? id,
    String? label,
    String? prompt,
    String? category,
    bool? autoSend,
    bool? pinned,
    QuickPromptScope? scope,
  }) => QuickPromptItem(
    id: id ?? this.id,
    label: label ?? this.label,
    prompt: prompt ?? this.prompt,
    category: category ?? this.category,
    autoSend: autoSend ?? this.autoSend,
    pinned: pinned ?? this.pinned,
    scope: scope ?? this.scope,
  );

  Map<String, Object?> toJson() => {
    'id': id,
    'label': label,
    'prompt': prompt,
    if (category.isNotEmpty) 'category': category,
    'autoSend': autoSend,
    'pinned': pinned,
  };

  static QuickPromptItem? fromJson(
    Object? raw, {
    required QuickPromptScope scope,
    int fallbackIndex = 0,
  }) {
    if (raw is! Map) return null;
    final label = '${raw['label'] ?? ''}'.trim();
    final prompt = '${raw['prompt'] ?? ''}'.trim();
    if (label.isEmpty || prompt.isEmpty) return null;
    final idRaw = '${raw['id'] ?? ''}'.trim();
    return QuickPromptItem(
      id: idRaw.isNotEmpty ? idRaw : '${scope.name}-$fallbackIndex',
      label: label,
      prompt: prompt,
      category: '${raw['category'] ?? ''}'.trim(),
      autoSend: raw['autoSend'] == true,
      pinned: raw['pinned'] != false,
      scope: scope,
    );
  }
}

/// Expands a quick-prompt template containing an optional `{{cursor}}` marker.
abstract final class QuickPromptTemplate {
  static const cursorMarker = '{{cursor}}';

  static ({String text, int caretOffset}) resolve(String template) {
    final idx = template.indexOf(cursorMarker);
    if (idx < 0) {
      return (text: template, caretOffset: template.length);
    }
    final cleaned = template.replaceAll(cursorMarker, '');
    return (text: cleaned, caretOffset: idx.clamp(0, cleaned.length));
  }
}

/// Loads, caches, and persists global and project-scoped quick prompts.
///
/// Global prompts live under `<DataDir>/User/quick-prompts.json`.
/// Project prompts live under `<project>/.agents/quick-prompts.json` (discovered
/// up to 2 ancestor directories from the session root so sub-workspaces share
/// cleanly without leaking into unrelated projects).
class QuickPromptStore extends ChangeNotifier {
  QuickPromptStore({
    String? globalFilePath,
    String? uiStateFilePath,
  }) : _globalFilePathOverride = globalFilePath,
       _uiStateFilePathOverride = uiStateFilePath {
    _loadUiState();
    _loadGlobal();
  }

  static final QuickPromptStore instance = QuickPromptStore();

  final String? _globalFilePathOverride;
  final String? _uiStateFilePathOverride;

  List<QuickPromptItem> _globalPrompts = const [];
  final Map<String, ({String? filePath, List<QuickPromptItem> items})>
  _projectCache = {};

  bool _barVisible = true;
  bool get barVisible => _barVisible;

  String get globalFilePath =>
      _globalFilePathOverride ??
      p.join(DataDirectory.current.userDir, 'quick-prompts.json');

  String get _uiStateFilePath =>
      _uiStateFilePathOverride ??
      p.join(DataDirectory.current.stateDir, 'quick-prompts-ui.json');

  List<QuickPromptItem> get globalPrompts => List.unmodifiable(_globalPrompts);

  /// Returns all prompts visible for [projectRoot]: project prompts first,
  /// followed by global prompts whose label is not already defined by the
  /// project (avoiding duplicate chips like two "先分析原因" entries).
  List<QuickPromptItem> promptsFor(String? projectRoot) {
    final project = projectPromptsFor(projectRoot);
    final projectLabels = {
      for (final item in project) item.label.trim().toLowerCase(),
    };
    return [
      ...project,
      for (final item in _globalPrompts)
        if (!projectLabels.contains(item.label.trim().toLowerCase())) item,
    ];
  }

  /// Returns every prompt across project and global scopes without hiding
  /// overridden global items (used in the management dialog).
  List<QuickPromptItem> allPromptsFor(String? projectRoot) => [
    ...projectPromptsFor(projectRoot),
    ..._globalPrompts,
  ];

  /// Returns only pinned prompts for the compact bar above the composer.
  List<QuickPromptItem> pinnedFor(String? projectRoot) => [
    for (final item in promptsFor(projectRoot))
      if (item.pinned) item,
  ];

  List<QuickPromptItem> projectPromptsFor(String? projectRoot) {
    if (projectRoot == null || projectRoot.trim().isEmpty) return const [];
    final key = p.normalize(projectRoot);
    final cached = _projectCache[key];
    if (cached != null) return cached.items;
    final loaded = _loadProjectFile(key);
    _projectCache[key] = loaded;
    return loaded.items;
  }

  /// Resolves the active `.agents/quick-prompts.json` path for [projectRoot],
  /// preferring an existing ancestor file or defaulting inside [projectRoot].
  String? projectFilePathFor(String? projectRoot) {
    if (projectRoot == null || projectRoot.trim().isEmpty) return null;
    final key = p.normalize(projectRoot);
    final cached = _projectCache[key] ?? _loadProjectFile(key);
    _projectCache[key] = cached;
    return cached.filePath ?? p.join(key, '.agents', 'quick-prompts.json');
  }

  void reloadProject(String? projectRoot) {
    if (projectRoot == null || projectRoot.trim().isEmpty) return;
    final key = p.normalize(projectRoot);
    _projectCache[key] = _loadProjectFile(key);
    notifyListeners();
  }

  void setBarVisible(bool visible) {
    if (_barVisible == visible) return;
    _barVisible = visible;
    _saveUiState();
    notifyListeners();
  }

  void toggleBarVisible() => setBarVisible(!_barVisible);

  void upsert(QuickPromptItem item, {String? projectRoot}) {
    if (item.scope == QuickPromptScope.project) {
      final path = projectFilePathFor(projectRoot);
      if (path == null) return;
      final key = p.normalize(projectRoot!);
      final list = [...projectPromptsFor(key)];
      final idx = list.indexWhere((e) => e.id == item.id);
      if (idx >= 0) {
        list[idx] = item;
      } else {
        list.add(item);
      }
      _writeList(path, list);
      _projectCache[key] = (filePath: path, items: list);
      notifyListeners();
      return;
    }

    final list = [..._globalPrompts];
    final idx = list.indexWhere((e) => e.id == item.id);
    if (idx >= 0) {
      list[idx] = item;
    } else {
      list.add(item);
    }
    _globalPrompts = list;
    _writeList(globalFilePath, list);
    notifyListeners();
  }

  void remove(
    String id, {
    required QuickPromptScope scope,
    String? projectRoot,
  }) {
    if (scope == QuickPromptScope.project) {
      final path = projectFilePathFor(projectRoot);
      if (path == null) return;
      final key = p.normalize(projectRoot!);
      final list = [
        for (final e in projectPromptsFor(key))
          if (e.id != id) e,
      ];
      _writeList(path, list);
      _projectCache[key] = (filePath: path, items: list);
      notifyListeners();
      return;
    }

    _globalPrompts = [
      for (final e in _globalPrompts)
        if (e.id != id) e,
    ];
    _writeList(globalFilePath, _globalPrompts);
    notifyListeners();
  }

  void togglePin(QuickPromptItem item, {String? projectRoot}) {
    upsert(item.copyWith(pinned: !item.pinned), projectRoot: projectRoot);
  }

  void _loadUiState() {
    try {
      final file = File(_uiStateFilePath);
      if (!file.existsSync()) return;
      final raw = jsonDecode(file.readAsStringSync());
      if (raw is Map && raw['barVisible'] is bool) {
        _barVisible = raw['barVisible'] as bool;
      }
    } on Object {
      // Fall back to default visible state.
    }
  }

  void _saveUiState() {
    try {
      final file = File(_uiStateFilePath);
      file.parent.createSync(recursive: true);
      file.writeAsStringSync(jsonEncode({'barVisible': _barVisible}));
    } on Object {
      // Ignore write failures in read-only environments.
    }
  }

  void _loadGlobal() {
    final file = File(globalFilePath);
    if (!file.existsSync()) {
      _globalPrompts = _defaultGlobalPrompts();
      return;
    }
    _globalPrompts = _readList(file, scope: QuickPromptScope.global);
  }

  ({String? filePath, List<QuickPromptItem> items}) _loadProjectFile(
    String normalizedRoot,
  ) {
    var dir = normalizedRoot;
    for (var i = 0; i < 3; i++) {
      final candidate = File(p.join(dir, '.agents', 'quick-prompts.json'));
      if (candidate.existsSync()) {
        return (
          filePath: candidate.path,
          items: _readList(candidate, scope: QuickPromptScope.project),
        );
      }
      final parent = p.dirname(dir);
      if (parent == dir) break;
      dir = parent;
    }
    return (filePath: null, items: const []);
  }

  static List<QuickPromptItem> _readList(
    File file, {
    required QuickPromptScope scope,
  }) {
    try {
      final decoded = jsonDecode(file.readAsStringSync());
      final rawList = decoded is List
          ? decoded
          : (decoded is Map && decoded['prompts'] is List)
          ? decoded['prompts'] as List
          : const [];
      final out = <QuickPromptItem>[];
      for (var i = 0; i < rawList.length; i++) {
        final item = QuickPromptItem.fromJson(
          rawList[i],
          scope: scope,
          fallbackIndex: i,
        );
        if (item != null) out.add(item);
      }
      return out;
    } on Object {
      return const [];
    }
  }

  static void _writeList(String path, List<QuickPromptItem> items) {
    try {
      final file = File(path);
      file.parent.createSync(recursive: true);
      const encoder = JsonEncoder.withIndent('  ');
      file.writeAsStringSync(
        '${encoder.convert({'prompts': [for (final i in items) i.toJson()]})}\n',
      );
    } on Object {
      // Ignore write failures.
    }
  }

  static List<QuickPromptItem> _defaultGlobalPrompts() => const [
    QuickPromptItem(
      id: 'global-analyze',
      label: '先分析原因',
      prompt: '先只分析根因和影响范围，不要改代码，给我几个可行方案对比。{{cursor}}',
      category: '排查',
      autoSend: false,
      pinned: true,
      scope: QuickPromptScope.global,
    ),
    QuickPromptItem(
      id: 'global-html-preview',
      label: '临时HTML看方案',
      prompt: '先生成一个自包含的临时 HTML 展示 2~3 套视觉/交互方案给我看，确认后再改源码。{{cursor}}',
      category: '设计',
      autoSend: false,
      pinned: true,
      scope: QuickPromptScope.global,
    ),
    QuickPromptItem(
      id: 'global-review-diff',
      label: '检查改动准备提交',
      prompt: '帮我检查当前 git diff、边界情况与相关测试，确认无误后再准备提交。',
      category: '提推',
      autoSend: true,
      pinned: false,
      scope: QuickPromptScope.global,
    ),
  ];
}
