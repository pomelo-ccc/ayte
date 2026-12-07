import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import 'claude_code/claude_path_setting.dart';

/// Shared settings for managing Ayte's built-in kernels (`settings.json`).
abstract final class KernelSettings {
  static const disabledKey = 'kernels.disabled';
  static const defaultKey = 'kernels.default';
  static const keepAliveKey = 'kernels.keepAlive';
  static const prewarmKey = 'kernels.prewarmOnStartup';
  static const extraArgsKey = 'kernels.extraArgs';
  static const antigravityUseAcpKey = 'kernels.antigravity.useAcp';
  static const antigravityMaxApiRetriesKey =
      'kernels.antigravity.maxApiRetries';
  static const antigravityBgIdleNudgeSecondsKey =
      'kernels.antigravity.bgIdleNudgeSeconds';
  static const defaultLastValue = 'last';

  /// Kernel IDs hidden from new-conversation selection. Historical sessions of
  /// disabled kernels remain visible in the sidebar.
  static Set<String> Function() disabled = () => const {};

  static bool isEnabled(String kernelId) => !disabled().contains(kernelId);

  /// Fixed default kernel ID for new conversations, or `null` when following
  /// the last selected kernel (`last`).
  static String? Function() defaultKernel = () => null;

  /// Whether idle kernel processes stay alive when switching away from a
  /// conversation view instead of calling `release()`.
  static bool Function() keepAlive = () => false;

  /// Whether Ayte proactively probes/warms kernels when launching.
  static bool Function() prewarmOnStartup = () => false;

  /// Extra CLI launch arguments keyed by kernel ID.
  static Map<String, String> Function() extraArgsMap = () => const {};

  static String rawExtraArgsFor(String kernelId) =>
      extraArgsMap()[kernelId] ?? '';

  static List<String> extraArgsFor(String kernelId) =>
      splitCliArgs(rawExtraArgsFor(kernelId));

  /// Whether Antigravity launches using experimental `agy acp --stdio`
  /// instead of `stream-json`.
  static bool Function() antigravityUseAcp = () => false;

  /// Optional override for `AGY_CLI_MODEL_API_MAX_RETRIES`, or `null` to use
  /// the `agy` CLI default.
  static int? Function() antigravityMaxApiRetries = () => null;

  /// Optional override for `AGY_CLI_BACKGROUND_TASK_IDLE_NUDGE_SECONDS`, or
  /// `null` to use the `agy` CLI default.
  static int? Function() antigravityBgIdleNudgeSeconds = () => null;

  /// Active UI language code (for example `'zh'` or `'en'`) supplied by app
  /// startup so kernels can align todo/step checklist language with the UI.
  static String? Function() uiLanguageCode = () => null;

  /// Returns configured Antigravity runtime resilience environment overrides
  /// (`AGY_CLI_MODEL_API_MAX_RETRIES`,
  /// `AGY_CLI_BACKGROUND_TASK_IDLE_NUDGE_SECONDS`), omitting defaults (`null`).
  static Map<String, String> antigravityEnvOverrides({
    int? maxApiRetries,
    int? bgIdleNudgeSeconds,
  }) {
    final retries = maxApiRetries ?? antigravityMaxApiRetries();
    final nudge = bgIdleNudgeSeconds ?? antigravityBgIdleNudgeSeconds();
    return {
      if (retries != null && retries >= 0)
        'AGY_CLI_MODEL_API_MAX_RETRIES': '$retries',
      if (nudge != null && nudge >= 0)
        'AGY_CLI_BACKGROUND_TASK_IDLE_NUDGE_SECONDS': '$nudge',
    };
  }

  /// Notifies listeners when kernel settings in `settings.json` change.
  static Listenable? changes;

  static Future<void> Function(Set<String> ids) saveDisabled = (_) async {};
  static Future<void> Function(String? kernelId) saveDefault = (_) async {};
  static Future<void> Function(bool value) saveKeepAlive = (_) async {};
  static Future<void> Function(bool value) savePrewarm = (_) async {};
  static Future<void> Function(String kernelId, String rawArgs) saveExtraArgs =
      (_, _) async {};
  static Future<void> Function(bool value) saveAntigravityUseAcp =
      (_) async {};
  static Future<void> Function(int? value) saveAntigravityMaxApiRetries =
      (_) async {};
  static Future<void> Function(int? value) saveAntigravityBgIdleNudgeSeconds =
      (_) async {};

  static Set<String> parseDisabled(Object? raw) {
    if (raw is! List) return const {};
    return {
      for (final item in raw)
        if (item is String && item.trim().isNotEmpty) item.trim(),
    };
  }

  static List<String>? toDisabledJson(Set<String> ids) {
    final cleaned = [
      for (final id in ids)
        if (id.trim().isNotEmpty) id.trim(),
    ]..sort();
    return cleaned.isEmpty ? null : cleaned;
  }

  static String? parseDefaultKernel(Object? raw) {
    if (raw is! String) return null;
    final trimmed = raw.trim();
    if (trimmed.isEmpty || trimmed == defaultLastValue) return null;
    return trimmed;
  }

  static String? toDefaultJson(String? kernelId) {
    final trimmed = kernelId?.trim();
    if (trimmed == null || trimmed.isEmpty || trimmed == defaultLastValue) {
      return null;
    }
    return trimmed;
  }

  static bool parseBool(Object? raw, {bool fallback = false}) =>
      raw is bool ? raw : fallback;

  /// Parses an optional non-negative integer setting (accepting `int`, exact
  /// integral `num`, or integer strings), returning `null` when absent,
  /// malformed, or outside `[min, max]`.
  static int? parseOptionalInt(Object? raw, {int min = 0, int? max}) {
    final int? parsed;
    switch (raw) {
      case final int v:
        parsed = v;
      case final num v when v == v.toInt():
        parsed = v.toInt();
      case final String s:
        final trimmed = s.trim();
        parsed = trimmed.isEmpty ? null : int.tryParse(trimmed);
      default:
        parsed = null;
    }
    if (parsed == null || parsed < min || (max != null && parsed > max)) {
      return null;
    }
    return parsed;
  }

  static int? toOptionalIntJson(int? value, {int min = 0, int? max}) {
    if (value == null || value < min || (max != null && value > max)) {
      return null;
    }
    return value;
  }

  static Map<String, String> parseExtraArgsMap(Object? raw) {
    if (raw is! Map) return const {};
    final out = <String, String>{};
    for (final entry in raw.entries) {
      final key = entry.key;
      final value = entry.value;
      if (key is String && value is String) {
        final k = key.trim();
        final v = value.trim();
        if (k.isNotEmpty && v.isNotEmpty) {
          out[k] = v;
        }
      }
    }
    return out;
  }

  static Map<String, String>? toExtraArgsJson(Map<String, String> map) {
    final cleaned = <String, String>{};
    for (final entry in map.entries) {
      final k = entry.key.trim();
      final v = entry.value.trim();
      if (k.isNotEmpty && v.isNotEmpty) {
        cleaned[k] = v;
      }
    }
    return cleaned.isEmpty ? null : cleaned;
  }

  /// Splits a shell-style argument string into tokens, respecting single and
  /// double quotes as well as backslash escapes outside single quotes.
  static List<String> splitCliArgs(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return const [];
    final args = <String>[];
    final current = StringBuffer();
    var inSingle = false;
    var inDouble = false;
    var escaping = false;
    var hasToken = false;

    for (var i = 0; i < trimmed.length; i++) {
      final ch = trimmed[i];
      if (escaping) {
        current.write(ch);
        escaping = false;
        hasToken = true;
        continue;
      }
      if (ch == r'\' && !inSingle) {
        escaping = true;
        hasToken = true;
        continue;
      }
      if (ch == "'" && !inDouble) {
        inSingle = !inSingle;
        hasToken = true;
        continue;
      }
      if (ch == '"' && !inSingle) {
        inDouble = !inDouble;
        hasToken = true;
        continue;
      }
      if (!inSingle && !inDouble && ch.trim().isEmpty) {
        if (hasToken) {
          args.add(current.toString());
          current.clear();
          hasToken = false;
        }
        continue;
      }
      current.write(ch);
      hasToken = true;
    }
    if (escaping) current.write(r'\');
    if (hasToken) args.add(current.toString());
    return args;
  }
}

/// Shared executable path, environment, and version probing helpers for local
/// CLI kernels.
abstract final class KernelCliProbe {
  static String? lookupEnvVar(
    Map<String, String> env,
    String name, {
    bool? forceWindows,
  }) {
    final win = forceWindows ?? Platform.isWindows;
    if (env[name] case final v? when v.isNotEmpty) return v;
    if (win) {
      final lower = name.toLowerCase();
      for (final entry in env.entries) {
        if (entry.key.toLowerCase() == lower && entry.value.isNotEmpty) {
          return entry.value;
        }
      }
      for (final entry in env.entries) {
        if (entry.key.toLowerCase() == lower) {
          return entry.value;
        }
      }
    } else if (env.containsKey(name)) {
      return env[name];
    }
    return null;
  }

  static String resolveHome(Map<String, String> env, {bool? forceWindows}) {
    final win = forceWindows ?? Platform.isWindows;
    final baseHome = lookupEnvVar(env, 'HOME', forceWindows: win);
    if (baseHome != null && baseHome.isNotEmpty) return baseHome;
    final baseUserProfile = lookupEnvVar(
      env,
      'USERPROFILE',
      forceWindows: win,
    );
    if (baseUserProfile != null && baseUserProfile.isNotEmpty) {
      return baseUserProfile;
    }
    if (baseHome != null || baseUserProfile != null) {
      return '';
    }
    final hostHome = lookupEnvVar(
      Platform.environment,
      'HOME',
      forceWindows: win,
    );
    if (hostHome != null && hostHome.isNotEmpty) return hostHome;
    return lookupEnvVar(
          Platform.environment,
          'USERPROFILE',
          forceWindows: win,
        ) ??
        '';
  }

  static String expandHome(
    String path,
    Map<String, String> env, {
    bool? forceWindows,
  }) {
    if (path == '~' || path.startsWith('~/') || path.startsWith(r'~\')) {
      final home = resolveHome(env, forceWindows: forceWindows);
      return '$home${path.substring(1)}';
    }
    return path;
  }

  static Future<String?> probeVersion(
    String executable,
    Map<String, String> env, {
    List<String> args = const ['--version'],
    bool throughShell = false,
    bool includeParentEnvironment = false,
    Duration timeout = const Duration(seconds: 6),
  }) async {
    try {
      final result = await Process.run(
        executable,
        args,
        environment: env,
        includeParentEnvironment: includeParentEnvironment,
        runInShell: throughShell,
      ).timeout(timeout);
      if (result.exitCode == 0) {
        final out = '${result.stdout}'.trim();
        if (out.isNotEmpty) {
          return const LineSplitter()
              .convert(out)
              .map((l) => l.trim())
              .where((l) => l.isNotEmpty)
              .firstOrNull;
        }
      }
    } on Object {
      // Ignore version probe errors.
    }
    return null;
  }

  static Future<LocalClaudeStatus> probeStatus({
    required String? configuredPath,
    required Map<String, String> env,
    required String? Function(Map<String, String> env) autoFind,
    Future<({String executable, List<String> args, bool throughShell})>?
    Function(String candidate, Map<String, String> env)?
    resolveVersionCommand,
    bool includeParentEnvironment = false,
    void Function(String executable, Map<String, String> env)? onFound,
  }) async {
    Future<LocalClaudeFound> buildFound(String exe) async {
      final cmd = resolveVersionCommand == null
          ? null
          : await resolveVersionCommand(exe, env);
      final version = await probeVersion(
        cmd?.executable ?? exe,
        env,
        args: cmd?.args ?? const ['--version'],
        throughShell:
            cmd?.throughShell ??
            (Platform.isWindows &&
                const {
                  '.cmd',
                  '.bat',
                }.contains(p.extension(exe).toLowerCase())),
        includeParentEnvironment: includeParentEnvironment,
      );
      onFound?.call(exe, env);
      return LocalClaudeFound(exe, version);
    }

    if (configuredPath != null && configuredPath.isNotEmpty) {
      final expanded = expandHome(configuredPath, env);
      if (!File(expanded).existsSync()) {
        return LocalClaudeFailed('找不到可执行文件：$expanded');
      }
      return buildFound(expanded);
    }
    final exe = autoFind(env);
    if (exe == null) {
      return const LocalClaudeMissing();
    }
    return buildFound(exe);
  }

  /// Resolves the local configuration / session directory for [kernelId].
  static String? defaultDataDirectory(
    String kernelId, [
    Map<String, String>? environment,
  ]) {
    final env = environment ?? Platform.environment;
    final win = Platform.isWindows;
    final join = win ? p.windows.join : p.posix.join;
    final home = resolveHome(env, forceWindows: win);

    switch (kernelId) {
      case 'antigravity-cli':
        if (home.isEmpty) return null;
        return join(home, '.gemini', 'antigravity-cli');
      case 'codebuddy-cli':
        if (home.isEmpty) return null;
        return join(home, '.codebuddy');
      case 'claude-code':
        final customData = lookupEnvVar(
          env,
          'BAOCODE_CLAUDE_DATA_PATH',
          forceWindows: win,
        );
        if (customData != null && customData.isNotEmpty) return customData;
        final claudeConfig = lookupEnvVar(
          env,
          'CLAUDE_CONFIG_DIR',
          forceWindows: win,
        );
        if (claudeConfig != null && claudeConfig.isNotEmpty) {
          return claudeConfig;
        }
        if (home.isEmpty) return null;
        return join(home, '.claude');
      case 'codex':
        final codexHome = lookupEnvVar(env, 'CODEX_HOME', forceWindows: win);
        if (codexHome != null && codexHome.isNotEmpty) return codexHome;
        if (home.isEmpty) return null;
        return join(home, '.codex');
      default:
        return null;
    }
  }
}

typedef KernelProcessCounter = int Function();
typedef KernelProcessStopper = Future<void> Function();

/// Live runtime registry tracking active child transports/processes per
/// built-in kernel ID.
class KernelRuntime extends ChangeNotifier {
  KernelRuntime._();

  static final instance = KernelRuntime._();

  final Map<
    String,
    ({KernelProcessCounter count, KernelProcessStopper stopAll})
  >
  _handlers = {};

  void register(
    String kernelId, {
    required KernelProcessCounter activeCount,
    required KernelProcessStopper stopAll,
  }) {
    _handlers[kernelId] = (count: activeCount, stopAll: stopAll);
  }

  void notifyChanged() {
    notifyListeners();
  }

  int activeCount(String kernelId) => _handlers[kernelId]?.count() ?? 0;

  int get totalActiveCount => _handlers.values.fold<int>(
    0,
    (sum, handler) => sum + handler.count(),
  );

  Future<void> stopKernel(String kernelId) async {
    final handler = _handlers[kernelId];
    if (handler == null) return;
    await handler.stopAll();
    notifyChanged();
  }

  Future<void> stopAll() async {
    await Future.wait([
      for (final handler in _handlers.values) handler.stopAll(),
    ]);
    notifyChanged();
  }
}
