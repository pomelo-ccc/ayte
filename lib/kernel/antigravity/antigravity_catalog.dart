import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:bao_agent/bao_agent.dart' show AgentPaths;
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:path/path.dart' as p;

import '../../remote/remote_claude.dart';
import '../../remote/remote_location.dart';
import '../agent_kernel.dart';
import '../claude_code/claude_storage_io.dart' show ClaudeStorage;
import '../codebuddy/codebuddy_cli.dart';
import 'antigravity_cli.dart';
import 'antigravity_transport.dart';

/// Antigravity CLI (`agy`) session catalog:
/// - Claims `antigravity-cli`-authored `.jsonl` sessions from [claude] without
///   claiming `claude-code` or `codebuddy-cli` sessions.
/// - Discovers native `agy` sessions stored under
///   `~/.gemini/antigravity-cli/brain/*/` using `jetbox_summaries_proto.pb`
///   and `.system_generated/logs/transcript.jsonl`.
/// - Leaves unsynced native sessions with `SessionRecord.path == null` so
///   [ClaudeStorage.read] / [ClaudeStorage.readPage] invokes
///   [syncAntigravityTranscriptIfNeeded] lazily when opened.
class AntigravityCatalog implements SessionCatalog, MovesSessions {
  const AntigravityCatalog({
    this.claude = const ClaudeCatalog(),
    this.homeDir,
    this.paths,
  });

  final ClaudeCatalog claude;
  final String? homeDir;
  final AgentPaths? paths;

  static final RegExp _validIdPattern = RegExp(r'^[0-9a-zA-Z][0-9a-zA-Z_-]*$');
  static const int _maxHeaderBytes = 256 * 1024;
  static const int _maxHeaderLines = 40;
  static const int _maxTranscriptHeadBytes = 128 * 1024;
  static const int _maxTranscriptTailBytes = 32 * 1024;
  static const int _maxTranscriptLineBytes = 1024 * 1024;
  static const int _maxFullTranscriptBytes = 256 * 1024;
  static const int _maxTitleChars = 120;
  static const int _maxTimestampSeconds = 253402300799; // 9999-12-31T23:59:59Z

  static final RegExp _uriSchemeRegex = RegExp(r'^[a-zA-Z][a-zA-Z0-9+.-]+:');
  static final RegExp _userRequestRegex = RegExp(
    r'<USER_REQUEST>\s*([\s\S]*?)\s*</USER_REQUEST>',
  );
  static final RegExp _ignoredTagsRegex = RegExp(
    r'<(system-reminder|CONVERSATION_CONTEXT)>[\s\S]*?</\1>',
    caseSensitive: false,
  );

  String get _resolvedHome {
    if (homeDir != null && homeDir!.isNotEmpty) return homeDir!;
    if (paths != null && paths!.home.isNotEmpty) return paths!.home;
    return AgentPaths.from(Platform.environment).home;
  }

  String get _antigravityRoot =>
      p.join(_resolvedHome, '.gemini', 'antigravity-cli');

  ClaudeCatalog get _effectiveClaude {
    if (paths != null &&
        claude.local.configDir == null &&
        claude.local.cacheFile == null) {
      return ClaudeCatalog(local: ClaudeStorage(configDir: paths!.configDir));
    }
    return claude;
  }

  static bool isValidSessionId(String id) => _validIdPattern.hasMatch(id);

  /// Inspects up to the first 40 non-empty lines (max 256 KB) of a `.jsonl`
  /// session file to infer whether it was authored by `antigravity-cli`,
  /// `codebuddy-cli`, or `claude-code`. Returns `null` when undetermined or
  /// unreadable.
  static String? inferJsonlKernelId(String path) {
    if (path.isEmpty) return null;
    final normalizedPath = path.replaceAll('\\', '/');
    if (normalizedPath.contains('/.codebuddy/projects/')) {
      return codebuddyBuiltinProviderId;
    }
    RandomAccessFile? raf;
    try {
      final file = File(path);
      if (!file.existsSync()) return null;
      raf = file.openSync();
      final bytes = raf.readSync(_maxHeaderBytes);
      if (bytes.isEmpty) return null;
      final text = utf8.decode(bytes, allowMalformed: true);
      final lines = const LineSplitter().convert(text);
      var sawOtherModel = false;
      var inspected = 0;
      for (final rawLine in lines) {
        final line = rawLine.trim();
        if (line.isEmpty) continue;
        inspected++;
        if (inspected > _maxHeaderLines) break;
        Map<String, Object?>? decoded;
        try {
          final parsed = jsonDecode(line);
          if (parsed is Map) decoded = parsed.cast<String, Object?>();
        } on Object {
          continue;
        }
        if (decoded == null) continue;
        if (decoded.containsKey('__codebuddyLocal')) {
          return codebuddyBuiltinProviderId;
        }
        final uuid = decoded['uuid'];
        if (uuid is String && uuid.startsWith('agy-')) {
          return antigravityBuiltinProviderId;
        }
        final message = decoded['message'];
        final providerData = decoded['providerData'];
        final rawModel =
            (message is Map ? message['model'] : null) ??
            (providerData is Map
                ? (providerData['model'] ?? providerData['requestModelId'])
                : null) ??
            decoded['model'];
        if (rawModel is String) {
          final model = rawModel.trim();
          if (model.isNotEmpty &&
              model != '<synthetic>' &&
              model != 'default') {
            if (AntigravityModels.isAntigravityModel(model)) {
              return antigravityBuiltinProviderId;
            }
            if (CodeBuddyModels.isCodeBuddyModel(model)) {
              return codebuddyBuiltinProviderId;
            }
            sawOtherModel = true;
          }
        }
      }
      return sawOtherModel ? 'claude-code' : null;
    } on Object {
      return null;
    } finally {
      try {
        raf?.closeSync();
      } on Object {
        // Ignore close failure.
      }
    }
  }

  /// Lazily converts an unsynced native `agy` session into a `.jsonl` file
  /// using [syncAntigravityTranscriptIfNeeded].
  String? ensureSynced(SessionRecord session) =>
      session.path ??
      syncAntigravityTranscriptIfNeeded(
        cwd: session.cwd,
        sessionId: session.id,
        paths: paths ?? _defaultPaths(),
      );

  AgentPaths _defaultPaths() {
    final home = _resolvedHome;
    final config = paths?.configDir ?? claude.local.configDir;
    if (home.isEmpty) {
      return AgentPaths.from(Platform.environment, configDir: config);
    }
    return AgentPaths(
      home: home,
      configDir: config ?? p.join(home, '.ayte'),
    );
  }

  static final Map<String, Future<List<ProjectRecord>>> _scanning = {};
  static final Map<String, Future<List<ProjectRecord>>> _scanNext = {};
  static final Map<String, _AntigravityCatalogCache> _caches = {};

  /// Clears cached session metadata summaries (intended for tests).
  @visibleForTesting
  static void clearCacheForTesting() => _caches.clear();

  @override
  Future<List<ProjectRecord>> projects() async {
    final root = _antigravityRoot;
    Future<List<ProjectRecord>> scan() async {
      final claudeProjects = await _effectiveClaude.projects();
      final priorCache = _caches[root];
      final result = await Isolate.run(
        () => _scanLocal(
          root: root,
          claudeProjects: claudeProjects,
          priorCache: priorCache,
        ),
      );
      _caches[root] = result.cache;
      return result.projects;
    }

    Future<List<ProjectRecord>> start() =>
        _scanning[root] = scan().whenComplete(() {
          _scanning.remove(root);
        });

    final running = _scanning[root];
    if (running == null) return start();
    return _scanNext[root] ??= running.then<void>((_) {}, onError: (_) {}).then((
      _,
    ) {
      _scanNext.remove(root);
      return start();
    });
  }

  static ({List<ProjectRecord> projects, _AntigravityCatalogCache cache})
  _scanLocal({
    required String root,
    required List<ProjectRecord> claudeProjects,
    _AntigravityCatalogCache? priorCache,
  }) {
    final dirExistsCache = <String, bool>{};
    bool dirExists(String path) =>
        path.isNotEmpty && (dirExistsCache[path] ??= _safeDirExists(path));

    final (pbEntries, nextPbCache) = _readSummaryProtoCached(
      File(p.join(root, 'jetbox_summaries_proto.pb')),
      priorCache?.pb,
    );

    final nextCache = _AntigravityCatalogCache(pb: nextPbCache);
    final byId = <String, SessionRecord>{};
    for (final project in claudeProjects) {
      for (final session in project.sessions) {
        if (!_isAntigravityJsonl(
          session,
          root,
          pbEntries,
          priorJsonlCache: priorCache?.jsonlKernel,
          nextJsonlCache: nextCache.jsonlKernel,
        )) {
          continue;
        }
        final existing = byId[session.id];
        if (existing == null || session.updatedAt.isAfter(existing.updatedAt)) {
          byId[session.id] = SessionRecord(
            id: session.id,
            title: session.title,
            updatedAt: session.updatedAt,
            cwd: _normalizePath(session.cwd),
            path: session.path,
          );
        }
      }
    }

    final brainDir = Directory(p.join(root, 'brain'));
    if (brainDir.existsSync()) {
      List<FileSystemEntity> entries;
      try {
        entries = brainDir.listSync(followLinks: false);
      } on Object {
        entries = const [];
      }
      for (final entity in entries) {
        if (entity is! Directory &&
            !(entity is Link &&
                FileSystemEntity.typeSync(entity.path) ==
                    FileSystemEntityType.directory)) {
          continue;
        }
        final id = p.basename(entity.path);
        if (!isValidSessionId(id)) continue;

        final transcriptFile = File(
          p.join(entity.path, '.system_generated', 'logs', 'transcript.jsonl'),
        );
        final FileStat transcriptStat;
        try {
          transcriptStat = transcriptFile.statSync();
        } on Object {
          continue;
        }
        if (transcriptStat.type == FileSystemEntityType.notFound ||
            transcriptStat.size <= 0) {
          continue;
        }
        final tSize = transcriptStat.size;
        final tMtimeUs = transcriptStat.modified.microsecondsSinceEpoch;

        final metaFile = File(p.join(entity.path, 'metadata.json'));
        int mSize = -1;
        int mMtimeUs = -1;
        try {
          final metaStat = metaFile.statSync();
          if (metaStat.type != FileSystemEntityType.notFound) {
            mSize = metaStat.size;
            mMtimeUs = metaStat.modified.microsecondsSinceEpoch;
          }
        } on Object {
          // Treat unreadable metadata.json as absent.
        }

        final cachedBrain = priorCache?.brain[id];
        final _BrainSummaryCache brainEntry;
        if (cachedBrain != null &&
            cachedBrain.transcriptSize == tSize &&
            cachedBrain.transcriptModifiedUs == tMtimeUs &&
            cachedBrain.metaSize == mSize &&
            cachedBrain.metaModifiedUs == mMtimeUs) {
          brainEntry = cachedBrain;
        } else {
          final parsed = _parseTranscriptSummary(transcriptFile);
          final metaCwd = mSize > 0 ? _readMetadataCwd(metaFile) : null;
          brainEntry = _BrainSummaryCache(
            transcriptSize: tSize,
            transcriptModifiedUs: tMtimeUs,
            metaSize: mSize,
            metaModifiedUs: mMtimeUs,
            title: parsed.title,
            metaCwd: metaCwd,
            transcriptCwd: parsed.cwd,
            updatedAtUs: parsed.updatedAt?.microsecondsSinceEpoch,
            skipUnsynced: parsed.skipUnsynced,
          );
        }
        nextCache.brain[id] = brainEntry;

        final pb = pbEntries[id];
        final existing = byId[id];

        // Skip Ayte-bridged shadow sessions (which duplicate an existing Ayte
        // `.jsonl` session under a different UUID and would resurrect archived
        // sessions), deleted Ayte sessions left behind in `brain/`, and `agy`
        // subagent/workflow worker child sessions.
        if (existing == null && brainEntry.skipUnsynced) {
          continue;
        }

        final promptTitle = brainEntry.title;
        final pbTitle = _cleanTitle(pb?.title);
        if (existing == null &&
            pbTitle != null &&
            pbTitle.startsWith('System instruction: ')) {
          continue;
        }
        final resolvedTitle = (promptTitle != null && promptTitle.isNotEmpty)
            ? promptTitle
            : pbTitle;

        // Skip subagent-only sessions that have neither a user prompt nor a
        // clean summary title (unless already claimed as a .jsonl session).
        if (existing == null &&
            (resolvedTitle == null || resolvedTitle.isEmpty)) {
          continue;
        }

        final cwd = _resolveCwd(
          pbCwds: pb?.candidateCwds,
          existingCwd: existing?.cwd,
          metaCwd: brainEntry.metaCwd,
          transcriptCwd: brainEntry.transcriptCwd,
          dirExists: dirExists,
        );
        if (cwd == null || cwd.isEmpty) continue;
        if (existing == null && _isEphemeralTempCwd(cwd)) continue;
        if (!dirExists(cwd)) continue;

        final parsedUpdatedAt = brainEntry.updatedAtUs != null
            ? DateTime.fromMicrosecondsSinceEpoch(brainEntry.updatedAtUs!)
            : null;
        var updatedAt = parsedUpdatedAt ?? pb?.updatedAt ?? transcriptStat.modified;
        if (pb?.updatedAt case final pbAt? when pbAt.isAfter(updatedAt)) {
          updatedAt = pbAt;
        }

        if (existing != null) {
          final mergedTitle = existing.title.isNotEmpty
              ? existing.title
              : (resolvedTitle ?? '');
          final mergedUpdatedAt = updatedAt.isAfter(existing.updatedAt)
              ? updatedAt
              : existing.updatedAt;
          byId[id] = SessionRecord(
            id: id,
            title: mergedTitle,
            updatedAt: mergedUpdatedAt,
            cwd: existing.cwd.isNotEmpty ? existing.cwd : cwd,
            path: existing.path,
          );
        } else {
          byId[id] = SessionRecord(
            id: id,
            title: resolvedTitle!,
            updatedAt: updatedAt,
            cwd: cwd,
            path: null,
          );
        }
      }
    }

    final grouped = <String, List<SessionRecord>>{};
    final displayCwd = <String, String>{};
    for (final session in byId.values) {
      final normCwd = _normalizePath(session.cwd);
      final key = _cwdKey(normCwd);
      displayCwd.putIfAbsent(key, () => normCwd);
      final canonicalCwd = displayCwd[key]!;
      final normalizedSession = session.cwd == canonicalCwd
          ? session
          : SessionRecord(
              id: session.id,
              title: session.title,
              updatedAt: session.updatedAt,
              cwd: canonicalCwd,
              path: session.path,
            );
      (grouped[key] ??= []).add(normalizedSession);
    }

    final projects = <ProjectRecord>[
      for (final entry in grouped.entries)
        ProjectRecord(
          path: displayCwd[entry.key]!,
          sessions: entry.value
            ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt)),
        ),
    ];
    projects.sort((a, b) => b.updatedAt!.compareTo(a.updatedAt!));
    return (projects: projects, cache: nextCache);
  }

  @override
  Future<List<SessionRecord>> sessionsIn(String cwd) async {
    if (RemoteLocation.isRemote(cwd)) {
      return _effectiveClaude.sessionsIn(cwd);
    }
    final all = await projects();
    for (final project in all) {
      if (p.equals(project.path, cwd)) return project.sessions;
    }
    return const [];
  }

  @override
  Future<void> delete(String id) async {
    if (!isValidSessionId(id)) {
      throw ArgumentError.value(id, 'id', 'not a session id');
    }
    await _effectiveClaude.delete(id);
    final root = _antigravityRoot;
    final doomed = <FileSystemEntity>[
      Directory(p.join(root, 'brain', id)),
      for (final ext in const ['.db', '.db-wal', '.db-shm', '.pb'])
        File(p.join(root, 'conversations', '$id$ext')),
    ];
    for (final entity in doomed) {
      try {
        if (entity.existsSync()) {
          entity.deleteSync(recursive: true);
        }
      } on Object {
        // Ignore locked/missing files during best-effort cleanup.
      }
    }
  }

  @override
  Future<int> moveSessions(String from, String to) async {
    if (RemoteLocation.isRemote(from) || RemoteLocation.isRemote(to)) {
      throw UnsupportedError('Sessions are only moved on this machine');
    }
    final normFrom = _normalizePath(from);
    final normTo = _normalizePath(to);
    if (normFrom.isEmpty ||
        normTo.isEmpty ||
        _cwdKey(normFrom) == _cwdKey(normTo)) {
      return 0;
    }
    var moved = await _effectiveClaude.moveSessions(normFrom, normTo);

    final root = _antigravityRoot;
    final brainDir = Directory(p.join(root, 'brain'));
    if (!brainDir.existsSync()) return moved;

    List<FileSystemEntity> entries;
    try {
      entries = brainDir.listSync(followLinks: false);
    } on Object {
      return moved;
    }

    final pbEntries = _readSummaryProto(
      File(p.join(root, 'jetbox_summaries_proto.pb')),
    );
    final effectivePaths = paths ?? _defaultPaths();
    final fromKey = _cwdKey(normFrom);

    for (final entity in entries) {
      if (entity is! Directory &&
          !(entity is Link &&
              FileSystemEntity.typeSync(entity.path) ==
                  FileSystemEntityType.directory)) {
        continue;
      }
      final id = p.basename(entity.path);
      if (!isValidSessionId(id)) continue;
      if (effectivePaths.findSession(id) != null) continue;

      final transcriptFile = File(
        p.join(entity.path, '.system_generated', 'logs', 'transcript.jsonl'),
      );
      if (!transcriptFile.existsSync()) continue;
      try {
        if (transcriptFile.lengthSync() <= 0) continue;
      } on Object {
        continue;
      }

      final parsed = _parseTranscriptSummary(transcriptFile);
      if (parsed.skipUnsynced) continue;
      final pb = pbEntries[id];
      final promptTitle = parsed.title;
      final pbTitle = _cleanTitle(pb?.title);
      if ((promptTitle == null || promptTitle.isEmpty) &&
          (pbTitle == null || pbTitle.isEmpty)) {
        continue;
      }

      var matchesFrom = false;
      for (final raw in <String?>[
        ...?pb?.candidateCwds,
        _readMetadataCwd(File(p.join(entity.path, 'metadata.json'))),
        parsed.cwd,
      ]) {
        if (raw == null || raw.trim().isEmpty) continue;
        final converted = _workspaceUriToPath(raw);
        if (converted == null || converted.isEmpty) continue;
        final norm = _normalizePath(converted);
        if (_cwdKey(norm) == fromKey) {
          matchesFrom = true;
          break;
        }
        if (_safeDirExists(norm)) {
          break;
        }
      }
      if (!matchesFrom) continue;

      final synced = syncAntigravityTranscriptIfNeeded(
        cwd: normTo,
        sessionId: id,
        paths: effectivePaths,
      );
      if (synced != null) {
        moved++;
      }
    }
    return moved;
  }

  static bool _isAntigravityJsonl(
    SessionRecord session,
    String root,
    Map<String, _SummaryProtoEntry> pbEntries, {
    Map<String, _JsonlKernelCache>? priorJsonlCache,
    Map<String, _JsonlKernelCache>? nextJsonlCache,
  }) {
    final id = session.id;
    if (isValidSessionId(id)) {
      final brainTranscript = File(
        p.join(root, 'brain', id, '.system_generated', 'logs', 'transcript.jsonl'),
      );
      if (brainTranscript.existsSync()) return true;
      final convDb = File(p.join(root, 'conversations', '$id.db'));
      if (convDb.existsSync()) return true;
      final convPb = File(p.join(root, 'conversations', '$id.pb'));
      if (convPb.existsSync()) return true;
      if (pbEntries.containsKey(id)) return true;
    }
    if (session.path case final path?) {
      if (priorJsonlCache == null || nextJsonlCache == null) {
        return inferJsonlKernelId(path) == antigravityBuiltinProviderId;
      }
      final FileStat stat;
      try {
        stat = File(path).statSync();
      } on Object {
        return false;
      }
      if (stat.type == FileSystemEntityType.notFound) return false;
      final size = stat.size;
      final modifiedUs = stat.modified.microsecondsSinceEpoch;
      final cached = priorJsonlCache[path];
      final String? kernelId;
      if (cached != null &&
          cached.size == size &&
          cached.modifiedUs == modifiedUs) {
        kernelId = cached.kernelId;
      } else {
        kernelId = inferJsonlKernelId(path);
      }
      nextJsonlCache[path] = _JsonlKernelCache(
        size: size,
        modifiedUs: modifiedUs,
        kernelId: kernelId,
      );
      return kernelId == antigravityBuiltinProviderId;
    }
    return false;
  }

  static String? _resolveCwd({
    required List<String>? pbCwds,
    required String? existingCwd,
    required String? metaCwd,
    required String? transcriptCwd,
    required bool Function(String path) dirExists,
  }) {
    final candidates = <String?>[
      existingCwd,
      ...?pbCwds,
      metaCwd,
      transcriptCwd,
    ];
    for (final raw in candidates) {
      if (raw == null || raw.trim().isEmpty) continue;
      final converted = _workspaceUriToPath(raw);
      if (converted == null || converted.isEmpty) continue;
      final norm = _normalizePath(converted);
      if (dirExists(norm)) {
        return norm;
      }
    }
    return null;
  }

  static bool _safeDirExists(String path) {
    if (path.isEmpty) return false;
    try {
      return Directory(path).existsSync();
    } on Object {
      return false;
    }
  }

  static String? _readMetadataCwd(File file) {
    if (!file.existsSync()) return null;
    try {
      final decoded = jsonDecode(file.readAsStringSync());
      if (decoded is! Map) return null;
      for (final key in const ['cwd', 'workspace', 'workspaceUri']) {
        final value = decoded[key];
        if (value is String && value.trim().isNotEmpty) return value.trim();
      }
    } on Object {
      // Ignore malformed metadata.json.
    }
    return null;
  }

  static String _normalizePath(String path) {
    final trimmed = path.trim();
    if (trimmed.isEmpty) return '';
    return p.normalize(trimmed);
  }

  static String _cwdKey(String normalizedPath) =>
      Platform.isWindows ? normalizedPath.toLowerCase() : normalizedPath;

  static String? _workspaceUriToPath(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return null;
    if (trimmed.contains('://') || _uriSchemeRegex.hasMatch(trimmed)) {
      final uri = Uri.tryParse(trimmed);
      if (uri == null || uri.scheme != 'file') return null;
      try {
        final path = uri.toFilePath(windows: Platform.isWindows);
        return path.isEmpty ? null : path;
      } on Object {
        return null;
      }
    }
    return trimmed;
  }

  static String? _cleanTitle(String? raw) {
    if (raw == null) return null;
    final trimmed = raw.trim();
    if (trimmed.isEmpty || trimmed.startsWith('<')) return null;
    final singleLine = trimmed.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (singleLine.isEmpty) return null;
    return _truncateTitle(singleLine);
  }

  static String? _extractUserInputTitle(String raw) {
    if (raw.isEmpty) return null;
    var text = raw.replaceAll(_ignoredTagsRegex, '');
    final match = _userRequestRegex.firstMatch(text);
    if (match != null) {
      text = match.group(1)!;
    }
    for (final line in const LineSplitter().convert(text)) {
      final trimmed = line.trim();
      if (trimmed.isEmpty) continue;
      if (trimmed == '<USER_REQUEST>' || trimmed == '</USER_REQUEST>') {
        continue;
      }
      final collapsed = trimmed.replaceAll(RegExp(r'\s+'), ' ').trim();
      if (collapsed.isNotEmpty) return _truncateTitle(collapsed);
    }
    return null;
  }

  static String _truncateTitle(String text) {
    if (text.length <= _maxTitleChars) return text;
    var cut = _maxTitleChars;
    final prev = text.codeUnitAt(cut - 1);
    if (prev >= 0xD800 && prev <= 0xDBFF) {
      cut--;
    }
    return '${text.substring(0, cut)}…';
  }

  static final RegExp _macSystemTempDirRegex = RegExp(
    r'^(/private)?/var/folders/[^/]+/[^/]+/T/?$',
  );
  static final RegExp _winTempDirRegex = RegExp(
    r'^[A-Za-z]:[/\\]Users[/\\][^/\\]+[/\\]AppData[/\\]Local[/\\]Temp([/\\].*)?$',
    caseSensitive: false,
  );

  static bool _isEphemeralTempCwd(String path) {
    final norm = path.trim().replaceAll('\\', '/');
    return _macSystemTempDirRegex.hasMatch(norm) ||
        _winTempDirRegex.hasMatch(path.trim());
  }

  static bool _isShadowOrSubagentUserInput(String raw) {
    if (raw.isEmpty) return false;
    // 1. Ayte-bridged shadow conversation created when an existing Ayte
    //    session (tracked under a different UUID in `~/.ayte/projects/*.jsonl`)
    //    switches to Antigravity CLI. Listing it would duplicate the primary
    //    session and resurrect archived sessions as unarchived.
    if (raw.contains(
      'Previous turns in this session before switching to Antigravity CLI:',
    )) {
      return true;
    }
    // 2. Ayte/BaoCode-originated session whose `.jsonl` no longer exists in
    //    `~/.ayte/projects/` (e.g. deleted before `AntigravityCatalog.delete`
    //    also cleaned `brain/`).
    if (raw.contains('Reply suggestions are on:') ||
        raw.contains('Reply suggestions still on:')) {
      return true;
    }
    // 3. `agy` subagent / `run_workflow` worker child session.
    if (raw.contains(
      'When you are done, call the finish tool with your result.',
    )) {
      return true;
    }
    // 4. Ayte/BaoCode one-shot helper calls routed through `agy --print`
    //    (auto-titling, prompt polish, commit message, voice correction, etc.).
    //    While running, `brain/<id>` exists briefly on disk and may be seen by
    //    a concurrent `Workspace.refresh()`.
    final stripped = raw
        .replaceAll(_ignoredTagsRegex, '')
        .replaceAll('<USER_REQUEST>', '')
        .replaceAll('</USER_REQUEST>', '')
        .trimLeft();
    if (stripped.startsWith('System instruction: ') ||
        raw.contains(
          'You title conversations between a user and a coding agent.',
        )) {
      return true;
    }
    return false;
  }

  static ({String? title, String? cwd, DateTime? updatedAt, bool skipUnsynced})
  _parseTranscriptSummary(File file) {
    String? title;
    String? cwd;
    DateTime? updatedAt;
    var sawUserInput = false;
    var skipUnsynced = false;

    void inspectLine(String rawLine, {required bool lookForTitle}) {
      final line = rawLine.trim();
      if (line.isEmpty) return;
      Map<String, Object?>? step;
      try {
        final parsed = jsonDecode(line);
        if (parsed is Map) step = parsed.cast<String, Object?>();
      } on Object {
        return;
      }
      if (step == null) return;

      if (cwd == null) {
        final rawCwd = step['cwd'];
        if (rawCwd is String && rawCwd.trim().isNotEmpty) {
          cwd = rawCwd.trim();
        }
      }

      if (lookForTitle &&
          (!sawUserInput || title == null) &&
          step['type'] == 'USER_INPUT') {
        final content = step['content'];
        String? rawText;
        if (content is String) {
          rawText = content;
        } else if (content is List) {
          final textParts = [
            for (final block in content)
              if (block is Map && block['text'] is String)
                block['text'] as String,
          ].join('\n');
          if (textParts.isNotEmpty) {
            rawText = textParts;
          }
        }
        if (rawText != null) {
          if (!sawUserInput) {
            sawUserInput = true;
            if (_isShadowOrSubagentUserInput(rawText)) {
              skipUnsynced = true;
            }
          }
          title ??= _extractUserInputTitle(rawText);
        }
      }

      final createdAt = step['created_at'];
      if (createdAt is String && createdAt.isNotEmpty) {
        final dt = DateTime.tryParse(createdAt);
        if (dt != null && (updatedAt == null || dt.isAfter(updatedAt!))) {
          updatedAt = dt;
        }
      }
    }

    try {
      final length = file.lengthSync();
      if (length <= _maxFullTranscriptBytes) {
        final bytes = file.readAsBytesSync();
        for (final line in const LineSplitter().convert(
          utf8.decode(bytes, allowMalformed: true),
        )) {
          inspectLine(line, lookForTitle: true);
        }
      } else {
        final raf = file.openSync();
        try {
          final headBytes = raf.readSync(_maxTranscriptHeadBytes);
          for (final line in const LineSplitter().convert(
            utf8.decode(headBytes, allowMalformed: true),
          )) {
            inspectLine(line, lookForTitle: true);
          }
          final tailOffset = math.max(0, length - _maxTranscriptTailBytes);
          var atBoundary = tailOffset == 0;
          if (!atBoundary) {
            raf.setPositionSync(tailOffset - 1);
            atBoundary = raf.readByteSync() == 0x0A;
          }
          raf.setPositionSync(tailOffset);
          final tailBytes = raf.readSync(length - tailOffset);
          if (atBoundary) {
            for (final line in const LineSplitter().convert(
              utf8.decode(tailBytes, allowMalformed: true),
            )) {
              inspectLine(line, lookForTitle: false);
            }
          } else {
            final firstNl = tailBytes.indexOf(0x0A);
            final hasAfterNl =
                firstNl >= 0 && _hasNonWhitespace(tailBytes, firstNl + 1);
            if (hasAfterNl) {
              final slice = Uint8List.sublistView(tailBytes, firstNl + 1);
              for (final line in const LineSplitter().convert(
                utf8.decode(slice, allowMalformed: true),
              )) {
                inspectLine(line, lookForTitle: false);
              }
            } else {
              final lineStart = _findLineStartBackward(
                raf,
                tailOffset,
                minOffset: math.max(0, length - _maxTranscriptLineBytes),
              );
              if (lineStart != null) {
                raf.setPositionSync(lineStart);
                final fullTail = raf.readSync(length - lineStart);
                for (final line in const LineSplitter().convert(
                  utf8.decode(fullTail, allowMalformed: true),
                )) {
                  inspectLine(line, lookForTitle: false);
                }
              }
            }
          }
        } finally {
          raf.closeSync();
        }
      }
    } on Object {
      // Return whatever partial metadata was decoded safely.
    }

    return (
      title: title,
      cwd: cwd,
      updatedAt: updatedAt,
      skipUnsynced: skipUnsynced,
    );
  }

  static bool _hasNonWhitespace(Uint8List bytes, int start) {
    for (var i = start; i < bytes.length; i++) {
      final b = bytes[i];
      if (b != 0x20 && b != 0x09 && b != 0x0D && b != 0x0A) {
        return true;
      }
    }
    return false;
  }

  static int? _findLineStartBackward(
    RandomAccessFile raf,
    int beforeOffset, {
    required int minOffset,
  }) {
    var pos = beforeOffset;
    while (pos > minOffset) {
      final chunkStart = math.max(minOffset, pos - _maxTranscriptTailBytes);
      final chunkLen = pos - chunkStart;
      raf.setPositionSync(chunkStart);
      final chunk = raf.readSync(chunkLen);
      for (var i = chunk.length - 1; i >= 0; i--) {
        if (chunk[i] == 0x0A) {
          return chunkStart + i + 1;
        }
      }
      pos = chunkStart;
    }
    return minOffset == 0 ? 0 : null;
  }

  /// Pure-Dart protobuf wire reader for `jetbox_summaries_proto.pb`.
  ///
  /// Wire schema:
  /// - Top field 1 (len-delimited): entry message
  ///   - Field 1 (string): conversation_id
  ///   - Field 2 (len-delimited): Summary message
  ///     - Field 1 (string): title
  ///     - Field 3 (len-delimited): google.protobuf.Timestamp (field 1: seconds)
  ///     - Field 9 (len-delimited): Workspace message (field 1: workspaceUri)
  static (Map<String, _SummaryProtoEntry>, _ProtoSummaryCache?)
  _readSummaryProtoCached(File file, _ProtoSummaryCache? prior) {
    final FileStat stat;
    try {
      stat = file.statSync();
    } on Object {
      return (const {}, null);
    }
    if (stat.type == FileSystemEntityType.notFound) {
      return (const {}, null);
    }
    final size = stat.size;
    final modifiedUs = stat.modified.microsecondsSinceEpoch;
    if (prior != null && prior.size == size && prior.modifiedUs == modifiedUs) {
      return (prior.entries, prior);
    }
    final entries = _readSummaryProto(file);
    return (
      entries,
      _ProtoSummaryCache(
        size: size,
        modifiedUs: modifiedUs,
        entries: entries,
      ),
    );
  }

  static Map<String, _SummaryProtoEntry> _readSummaryProto(File file) {
    if (!file.existsSync()) return const {};
    Uint8List bytes;
    try {
      bytes = file.readAsBytesSync();
    } on Object {
      return const {};
    }
    final result = <String, _SummaryProtoEntry>{};
    for (final field in _readProtoFields(bytes, 0, bytes.length)) {
      if (field.fieldNumber == 1 && field.bytes != null) {
        final entry = _parseProtoEntry(field.bytes!);
        if (entry != null) {
          result[entry.id] = entry;
        }
      }
    }
    return result;
  }

  static _SummaryProtoEntry? _parseProtoEntry(Uint8List bytes) {
    String? id;
    String? title;
    DateTime? updatedAt;
    final candidateCwds = <String>[];

    for (final field in _readProtoFields(bytes, 0, bytes.length)) {
      if (field.fieldNumber == 1 && field.bytes != null) {
        id = utf8.decode(field.bytes!, allowMalformed: true).trim();
      } else if (field.fieldNumber == 2 && field.bytes != null) {
        for (final sumField in _readProtoFields(
          field.bytes!,
          0,
          field.bytes!.length,
        )) {
          if (sumField.fieldNumber == 1 && sumField.bytes != null) {
            title = utf8.decode(sumField.bytes!, allowMalformed: true);
          } else if (sumField.fieldNumber == 3 && sumField.bytes != null) {
            updatedAt = _parseTimestamp(sumField.bytes!);
          } else if (sumField.fieldNumber == 9 && sumField.bytes != null) {
            for (final wsField in _readProtoFields(
              sumField.bytes!,
              0,
              sumField.bytes!.length,
            )) {
              if (wsField.fieldNumber == 1 && wsField.bytes != null) {
                final uri = utf8
                    .decode(wsField.bytes!, allowMalformed: true)
                    .trim();
                final parsed = _workspaceUriToPath(uri);
                if (parsed != null && parsed.isNotEmpty) {
                  candidateCwds.add(parsed);
                }
              }
            }
          }
        }
      }
    }
    if (id == null || id.isEmpty) return null;
    return _SummaryProtoEntry(
      id: id,
      title: title,
      updatedAt: updatedAt,
      candidateCwds: candidateCwds,
    );
  }

  static DateTime? _parseTimestamp(Uint8List bytes) {
    int? seconds;
    var nanos = 0;
    for (final field in _readProtoFields(bytes, 0, bytes.length)) {
      if (field.fieldNumber == 1 && field.varint != null) {
        seconds = field.varint!;
      } else if (field.fieldNumber == 2 && field.varint != null) {
        nanos = field.varint!;
      }
    }
    if (seconds == null || seconds <= 0 || seconds > _maxTimestampSeconds) {
      return null;
    }
    final safeNanos = (nanos >= 0 && nanos < 1000000000) ? nanos : 0;
    final micros = seconds * 1000000 + (safeNanos ~/ 1000);
    return DateTime.fromMicrosecondsSinceEpoch(micros, isUtc: true).toLocal();
  }

  static Iterable<({int fieldNumber, int? varint, Uint8List? bytes})>
  _readProtoFields(Uint8List data, int start, int end) sync* {
    var pos = start;
    while (pos < end) {
      final tagRes = _readVarint(data, pos, end);
      if (tagRes == null) break;
      final (tag, afterTag) = tagRes;
      pos = afterTag;
      final wireType = tag & 0x07;
      final fieldNumber = tag >>> 3;
      if (fieldNumber == 0) break;

      switch (wireType) {
        case 0:
          final valRes = _readVarint(data, pos, end);
          if (valRes == null) return;
          final (val, nextPos) = valRes;
          pos = nextPos;
          yield (fieldNumber: fieldNumber, varint: val, bytes: null);
        case 1:
          if (end - pos < 8) return;
          pos += 8;
        case 2:
          final lenRes = _readVarint(data, pos, end);
          if (lenRes == null) return;
          final (len, afterLen) = lenRes;
          if (len < 0 || len > end - afterLen) return;
          final slice = Uint8List.sublistView(data, afterLen, afterLen + len);
          pos = afterLen + len;
          yield (fieldNumber: fieldNumber, varint: null, bytes: slice);
        case 3 || 4:
          // Deprecated group wire types: stop safely.
          return;
        case 5:
          if (end - pos < 4) return;
          pos += 4;
        default:
          return;
      }
    }
  }

  static (int, int)? _readVarint(Uint8List data, int start, int end) {
    var result = 0;
    var shift = 0;
    var pos = start;
    while (pos < end && shift < 64) {
      final byte = data[pos++];
      result |= (byte & 0x7f) << shift;
      if ((byte & 0x80) == 0) {
        return (result, pos);
      }
      shift += 7;
    }
    return null;
  }
}

class _SummaryProtoEntry {
  const _SummaryProtoEntry({
    required this.id,
    this.title,
    this.updatedAt,
    this.candidateCwds = const [],
  });

  final String id;
  final String? title;
  final DateTime? updatedAt;
  final List<String> candidateCwds;
}

class _ProtoSummaryCache {
  const _ProtoSummaryCache({
    required this.size,
    required this.modifiedUs,
    required this.entries,
  });

  final int size;
  final int modifiedUs;
  final Map<String, _SummaryProtoEntry> entries;
}

class _BrainSummaryCache {
  const _BrainSummaryCache({
    required this.transcriptSize,
    required this.transcriptModifiedUs,
    required this.metaSize,
    required this.metaModifiedUs,
    required this.title,
    required this.metaCwd,
    required this.transcriptCwd,
    required this.updatedAtUs,
    required this.skipUnsynced,
  });

  final int transcriptSize;
  final int transcriptModifiedUs;
  final int metaSize;
  final int metaModifiedUs;
  final String? title;
  final String? metaCwd;
  final String? transcriptCwd;
  final int? updatedAtUs;
  final bool skipUnsynced;
}

class _JsonlKernelCache {
  const _JsonlKernelCache({
    required this.size,
    required this.modifiedUs,
    required this.kernelId,
  });

  final int size;
  final int modifiedUs;
  final String? kernelId;
}

class _AntigravityCatalogCache {
  _AntigravityCatalogCache({this.pb});

  final _ProtoSummaryCache? pb;
  final Map<String, _BrainSummaryCache> brain = {};
  final Map<String, _JsonlKernelCache> jsonlKernel = {};
}
