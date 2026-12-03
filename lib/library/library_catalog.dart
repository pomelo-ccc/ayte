import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'document_preview_service.dart';

/// Logical grouping shown in the Library catalog rail.
enum LibrarySection { knowledge, session, workspace }

/// Category filter tabs shown in the Library catalog header.
enum LibraryCategory { all, knowledge, doc, office, image }

/// Sort order for entries within each Library section.
enum LibrarySortMode { recent, name, size }

/// Metadata for a single file surfaced in Ayte's Library view.
class LibraryEntry {
  const LibraryEntry({
    required this.path,
    required this.name,
    required this.displayPath,
    required this.kind,
    required this.section,
    required this.modified,
    required this.sizeBytes,
    this.title,
    this.badge,
  });

  final String path;
  final String name;
  final String displayPath;
  final LibraryDocKind kind;
  final LibrarySection section;
  final DateTime modified;
  final int sizeBytes;

  /// Optional human-friendly title (e.g. first Markdown H1 heading).
  final String? title;

  /// Optional short badge label (e.g. `知识库`, `规范`, `本会话`).
  final String? badge;

  String get primaryTitle => (title != null && title!.isNotEmpty) ? title! : name;

  bool get isKnowledge => section == LibrarySection.knowledge;
  bool get fromSession => section == LibrarySection.session;

  bool matchesCategory(LibraryCategory category) => switch (category) {
    LibraryCategory.all => true,
    LibraryCategory.knowledge => isKnowledge,
    LibraryCategory.office => kind.isOfficeOrPdf,
    LibraryCategory.image => kind == LibraryDocKind.image,
    LibraryCategory.doc =>
      kind == LibraryDocKind.markdown ||
          kind == LibraryDocKind.html ||
          kind == LibraryDocKind.data,
  };

  bool matchesQuery(String normalizedQuery) {
    if (normalizedQuery.isEmpty) return true;
    return name.toLowerCase().contains(normalizedQuery) ||
        displayPath.toLowerCase().contains(normalizedQuery) ||
        (title?.toLowerCase().contains(normalizedQuery) ?? false) ||
        (badge?.toLowerCase().contains(normalizedQuery) ?? false);
  }
}

/// Discovers knowledge-base docs, workspace rules, session artifacts, and
/// previewable documents/media for [LibraryView].
abstract final class LibraryCatalogScanner {
  static const _ignoredDirs = {
    'node_modules',
    'build',
    '.dart_tool',
    'dist',
    'target',
    '.git',
    '.angular',
    '.cache',
    '.pnpm-store',
    'Pods',
  };

  static const _ruleFileNames = {'AGENTS.md', 'GEMINI.md', 'CLAUDE.md'};

  static Future<List<LibraryEntry>> scan({
    required String? root,
    required Iterable<String> sessionFilePaths,
    bool isZh = true,
  }) async {
    final seen = <String>{};
    final items = <LibraryEntry>[];

    // 1. Knowledge base & rule docs (root + up to 2 parent workspace levels).
    if (root != null && Directory(root).existsSync()) {
      await _scanKnowledgeAndRules(
        root: root,
        seen: seen,
        out: items,
        isZh: isZh,
      );
    }

    // 2. Files touched by the active session.
    for (final rawPath in sessionFilePaths) {
      final normalized = p.normalize(rawPath);
      final file = File(normalized);
      if (!seen.add(normalized) || !file.existsSync()) continue;
      final kind = LibraryDocKind.fromPath(normalized);
      final stat = file.statSync();
      final title = kind == LibraryDocKind.markdown
          ? await _readMarkdownTitle(file)
          : null;
      items.add(
        LibraryEntry(
          path: normalized,
          name: p.basename(normalized),
          displayPath: _relativeDisplay(normalized, root),
          kind: kind,
          section: LibrarySection.session,
          modified: stat.modified,
          sizeBytes: stat.size,
          title: title,
          badge: isZh ? '本会话' : 'Session',
        ),
      );
    }

    // 3. General workspace scan (bounded depth) for docs/Office/PDF/images.
    if (root != null && Directory(root).existsSync()) {
      await _walkWorkspace(
        dir: Directory(root),
        root: root,
        depth: 0,
        seen: seen,
        out: items,
      );
    }

    return sortEntries(items, LibrarySortMode.recent);
  }

  static List<LibraryEntry> sortEntries(
    List<LibraryEntry> source,
    LibrarySortMode mode,
  ) {
    final copy = [...source];
    copy.sort((a, b) {
      final sec = a.section.index.compareTo(b.section.index);
      if (sec != 0) return sec;
      // Within knowledge section, keep KB docs before rule files and README first.
      if (a.section == LibrarySection.knowledge) {
        final aIsKb = a.path.contains('${p.separator}kb${p.separator}');
        final bIsKb = b.path.contains('${p.separator}kb${p.separator}');
        if (aIsKb != bIsKb) return aIsKb ? -1 : 1;
        if (aIsKb && bIsKb) {
          final aReadme = a.name.toLowerCase() == 'readme.md';
          final bReadme = b.name.toLowerCase() == 'readme.md';
          if (aReadme != bReadme) return aReadme ? -1 : 1;
        }
      }
      return switch (mode) {
        LibrarySortMode.recent => b.modified.compareTo(a.modified),
        LibrarySortMode.name => a.primaryTitle.toLowerCase().compareTo(
          b.primaryTitle.toLowerCase(),
        ),
        LibrarySortMode.size => b.sizeBytes.compareTo(a.sizeBytes),
      };
    });
    return copy;
  }

  static Future<void> _scanKnowledgeAndRules({
    required String root,
    required Set<String> seen,
    required List<LibraryEntry> out,
    required bool isZh,
  }) async {
    final ancestors = <String>[];
    var cur = p.normalize(root);
    for (var i = 0; i < 3; i++) {
      ancestors.add(cur);
      final parent = p.dirname(cur);
      if (parent == cur) break;
      cur = parent;
    }

    Future<void> addKnowledgeFile(File file, String badge) async {
      final normalized = p.normalize(file.path);
      if (!seen.add(normalized) || !file.existsSync()) return;
      final kind = LibraryDocKind.fromPath(normalized);
      if (kind == LibraryDocKind.other) return;
      final stat = file.statSync();
      final title = kind == LibraryDocKind.markdown
          ? await _readMarkdownTitle(file)
          : null;
      out.add(
        LibraryEntry(
          path: normalized,
          name: p.basename(normalized),
          displayPath: _relativeDisplay(normalized, root),
          kind: kind,
          section: LibrarySection.knowledge,
          modified: stat.modified,
          sizeBytes: stat.size,
          title: title,
          badge: badge,
        ),
      );
    }

    // Dedicated knowledge-base folders in root and ancestor workspace folders.
    for (final dirPath in ancestors) {
      for (final rel in const ['docs/kb', 'kb', '.agents/kb']) {
        final kbDir = Directory(p.join(dirPath, rel));
        if (!kbDir.existsSync()) continue;
        try {
          for (final entity in kbDir.listSync(followLinks: false)) {
            if (entity is File &&
                LibraryDocKind.fromPath(entity.path) ==
                    LibraryDocKind.markdown) {
              await addKnowledgeFile(entity, isZh ? '知识库' : 'KB');
            }
          }
        } on Object {
          // Ignore unreadable directories.
        }
      }
    }

    // Rule files in root, parent workspace, and direct child sub-repos.
    for (var i = 0; i < ancestors.length && i < 2; i++) {
      final base = ancestors[i];
      for (final ruleName in _ruleFileNames) {
        final file = File(p.join(base, ruleName));
        if (file.existsSync()) {
          await addKnowledgeFile(
            file,
            i == 0
                ? (isZh ? '项目规范' : 'Rules')
                : (isZh ? '上级规范' : 'Parent Rules'),
          );
        }
      }
    }

    // Direct child repo AGENTS.md / docs/*.md inside root.
    try {
      for (final entity in Directory(root).listSync(followLinks: false)) {
        if (entity is! Directory) continue;
        final name = p.basename(entity.path);
        if (name.startsWith('.') || _ignoredDirs.contains(name)) continue;
        if (name == 'docs') {
          for (final doc in entity.listSync(followLinks: false)) {
            if (doc is File &&
                LibraryDocKind.fromPath(doc.path) == LibraryDocKind.markdown) {
              await addKnowledgeFile(doc, isZh ? '项目文档' : 'Doc');
            }
          }
          continue;
        }
        for (final ruleName in _ruleFileNames) {
          final file = File(p.join(entity.path, ruleName));
          if (file.existsSync()) {
            await addKnowledgeFile(file, isZh ? '子仓规范' : 'Sub-repo');
          }
        }
      }
    } on Object {
      // Ignore permission errors.
    }
  }

  static Future<void> _walkWorkspace({
    required Directory dir,
    required String root,
    required int depth,
    required Set<String> seen,
    required List<LibraryEntry> out,
  }) async {
    if (depth > 3 || out.length >= 240) return;
    try {
      for (final entity in dir.listSync(followLinks: false)) {
        if (out.length >= 240) return;
        final name = p.basename(entity.path);
        if (name.startsWith('.') || _ignoredDirs.contains(name)) continue;
        if (entity is Directory) {
          await _walkWorkspace(
            dir: entity,
            root: root,
            depth: depth + 1,
            seen: seen,
            out: out,
          );
        } else if (entity is File) {
          final normalized = p.normalize(entity.path);
          final kind = LibraryDocKind.fromPath(normalized);
          if (kind == LibraryDocKind.other) continue;
          if (!seen.add(normalized)) continue;
          final stat = entity.statSync();
          final title = kind == LibraryDocKind.markdown
              ? await _readMarkdownTitle(entity)
              : null;
          out.add(
            LibraryEntry(
              path: normalized,
              name: name,
              displayPath: _relativeDisplay(normalized, root),
              kind: kind,
              section: LibrarySection.workspace,
              modified: stat.modified,
              sizeBytes: stat.size,
              title: title,
            ),
          );
        }
      }
    } on Object {
      // Ignore permission errors.
    }
  }

  static String _relativeDisplay(String filePath, String? root) {
    if (root == null || root.isEmpty) return filePath;
    final normRoot = p.normalize(root);
    final rel = p.relative(filePath, from: normRoot);
    if (!rel.startsWith('..')) return rel;
    final parent = p.dirname(normRoot);
    final relParent = p.relative(filePath, from: parent);
    if (!relParent.startsWith('..')) {
      return '${p.basename(parent)}/$relParent';
    }
    return filePath;
  }

  static Future<String?> _readMarkdownTitle(File file) async {
    try {
      final raf = file.openSync();
      try {
        final bytes = raf.readSync(640);
        final text = utf8.decode(bytes, allowMalformed: true);
        for (final rawLine in text.split('\n')) {
          final line = rawLine.trim();
          if (line.startsWith('# ')) {
            final heading = line.substring(2).trim();
            if (heading.isNotEmpty) return heading;
          }
        }
      } finally {
        raf.closeSync();
      }
    } on Object {
      // Ignore unreadable files.
    }
    return null;
  }

  static String formatBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) {
      return '${(bytes / 1024).toStringAsFixed(bytes < 10240 ? 1 : 0)} KB';
    }
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }

  static String formatRelativeTime(DateTime time, {required bool isZh}) {
    final diff = DateTime.now().difference(time);
    if (diff.inSeconds < 60) return isZh ? '刚刚' : 'just now';
    if (diff.inMinutes < 60) {
      return isZh ? '${diff.inMinutes} 分钟前' : '${diff.inMinutes}m ago';
    }
    if (diff.inHours < 24) {
      return isZh ? '${diff.inHours} 小时前' : '${diff.inHours}h ago';
    }
    if (diff.inDays < 7) {
      return isZh ? '${diff.inDays} 天前' : '${diff.inDays}d ago';
    }
    final m = time.month.toString().padLeft(2, '0');
    final d = time.day.toString().padLeft(2, '0');
    return '$m-$d';
  }
}
