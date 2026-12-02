import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../../models/model_provider.dart' show formatTokens;
import '../../settings/user_settings.dart' show GlobalStorage;
import '../claude_code/claude_code_transport.dart';
import '../claude_code/claude_environment.dart';
import '../claude_code/claude_path_setting.dart';
import 'antigravity_account_models.dart' show AntigravityModelQuota;

/// Built-in provider id for Antigravity CLI (`agy`) in Settings → Models
/// and the session model picker.
const antigravityBuiltinProviderId = 'antigravity-cli';

/// Settings → General → Antigravity CLI: custom executable path
/// (`antigravity.path` in settings.json).
abstract final class AntigravityPathSetting {
  static const settingKey = 'antigravity.path';

  static String? parse(Object? value) => switch (value) {
    final String path when path.trim().isNotEmpty => path.trim(),
    _ => null,
  };

  /// The path set now: main.dart reads it from settings.json.
  static String? Function() current = () => null;
}

/// Custom Planner & Executor overrides for Antigravity `Orchestrator`
/// (`agy` v1.5.14+ `--settings={"orchestrator":{"planner":...,"executor":...}}`).
class AntigravityOrchestratorConfig {
  const AntigravityOrchestratorConfig({this.planner, this.executor});

  /// Exact `agy` model label (e.g. `Gemini 4 Neon (High)`, `Claude Opus 5.5 (High)`).
  final String? planner;

  /// Exact `agy` model label (e.g. `Gemini 4 Hydrogen (Medium)`, `Claude Sonnet 5.5 (High)`).
  final String? executor;

  bool get isCustom =>
      (planner != null && planner!.isNotEmpty) ||
      (executor != null && executor!.isNotEmpty);

  /// Normalized `--settings` payload using exact `agy` model labels (`agy` 1.5.20
  /// matches `orchestrator.planner` and `orchestrator.executor` by label).
  Map<String, String> toCliJson() => {
    'planner': ?AntigravityModels.resolveOrchestratorCliLabel(planner),
    'executor': ?AntigravityModels.resolveOrchestratorCliLabel(executor),
  };

  /// Value persisted to `settings.json`, or `null` when both roles use defaults.
  Map<String, Object?>? toSettingJson() {
    final map = toCliJson();
    return map.isEmpty ? null : map;
  }

  AntigravityOrchestratorConfig copyWith({
    Object? planner = _unset,
    Object? executor = _unset,
  }) => AntigravityOrchestratorConfig(
    planner: identical(planner, _unset) ? this.planner : planner as String?,
    executor: identical(executor, _unset) ? this.executor : executor as String?,
  );

  static const Object _unset = Object();

  @override
  bool operator ==(Object other) =>
      other is AntigravityOrchestratorConfig &&
      other.planner == planner &&
      other.executor == executor;

  @override
  int get hashCode => Object.hash(planner, executor);
}

/// Settings → Models → Antigravity Orchestrator (`antigravity.orchestrator` in
/// settings.json).
abstract final class AntigravityOrchestratorSetting {
  static const settingKey = 'antigravity.orchestrator';

  static AntigravityOrchestratorConfig parse(Object? value) {
    if (value is! Map) return const AntigravityOrchestratorConfig();
    String? clean(Object? raw) => switch (raw) {
      final String s when s.trim().isNotEmpty =>
        AntigravityModels.resolveOrchestratorCliLabel(s.trim()) ?? s.trim(),
      _ => null,
    };
    return AntigravityOrchestratorConfig(
      planner: clean(value['planner']),
      executor: clean(value['executor']),
    );
  }

  /// The Orchestrator override set now: `main.dart` reads it from settings.json.
  static AntigravityOrchestratorConfig Function() current = () =>
      const AntigravityOrchestratorConfig();

  /// Persists [config] to settings.json: `main.dart` wires this.
  static Future<void> Function(AntigravityOrchestratorConfig config) save =
      (_) async {};

  /// Notifies listeners when `settings.json` updates.
  static Listenable? changes;
}

/// Canonical reasoning effort tiers supported by `agy --effort`.
const antigravityEffortOrder = ['low', 'medium', 'high', 'xhigh', 'max'];

/// Native preset context window choices defined by `agy` (`ParsePresetContextWindow`).
const antigravityPresetContextChoices = <int, String>{
  256000: '256K',
  512000: '512K',
  900000: '900K',
};

/// A deduplicated model family offered by Antigravity CLI (`agy`).
class AntigravityModel {
  const AntigravityModel({
    required this.id,
    required this.label,
    this.cliModelId,
    this.description = '',
    this.effortLevels = const [],
    this.defaultEffort,
    this.variantLabels = const {},
    this.contextOptions = const [256000],
    this.defaultContext = 256000,
    this.maxContextTokens,
    this.maxOutputTokens,
    this.supportsPresetContextWindow = false,
  });

  /// Canonical family id (e.g. `gemini-4-carbon`, `claude-opus-5-5`).
  final String id;

  /// Actual `--model` flag value passed to `agy` (`id` by default, or an
  /// explicit single-tier id such as `gpt-oss-120b-medium`).
  final String? cliModelId;

  /// Clean display name without `(Low)` / `(Medium)` / `(High)` suffix.
  final String label;

  /// Short capability summary shown in descriptions.
  final String description;

  /// Supported `--effort` levels when 2+ levels are available.
  final List<String> effortLevels;

  /// Default effort level when [effortLevels] is non-empty.
  final String? defaultEffort;

  /// Exact `agy` display labels per effort level (e.g. `{'xhigh': 'Gemini 4 Neon (XHigh)'}`),
  /// populated from live `agy --output-format json models`.
  final Map<String, String> variantLabels;

  /// Exact `agy` label for [effort] (used by `--settings={"orchestrator":...}`).
  String variantLabelFor(String effort) {
    final normalized = effort.trim().toLowerCase();
    return variantLabels[normalized] ??
        '$label (${AntigravityModels.effortDisplayName(normalized)})';
  }

  /// Selectable context window / auto-compact capacities (in tokens).
  final List<int> contextOptions;

  /// Default context window / auto-compact capacity (in tokens).
  final int defaultContext;

  /// Model's upstream maximum context window reported by `fetchAvailableModels`
  /// (e.g. `1048576` for Gemini 4, `1000000` for Claude 5.5, `131072` for
  /// GPT-OSS 120B).
  final int? maxContextTokens;

  /// Model's upstream maximum output tokens reported by `fetchAvailableModels`.
  final int? maxOutputTokens;

  /// Whether `agy` natively switches this model's server preset window via
  /// `--settings={"contextWindow":"256K"|"512K"|"900K"}` (`offersContextWindow`).
  final bool supportsPresetContextWindow;

  String get effectiveCliModel => cliModelId ?? id;

  /// Resolves [candidate] to a valid option in [contextOptions], snapping
  /// legacy values (such as `200000` or `400000`) to the closest `agy` option.
  int resolveContextWindow(int? candidate) {
    if (contextOptions.isEmpty) return defaultContext;
    if (candidate == null || candidate <= 0) return defaultContext;
    if (contextOptions.contains(candidate)) return candidate;
    var best = contextOptions.first;
    var bestDiff = (candidate - best).abs();
    for (final option in contextOptions.skip(1)) {
      final diff = (candidate - option).abs();
      if (diff < bestDiff || (diff == bestDiff && option > best)) {
        best = option;
        bestDiff = diff;
      }
    }
    return best;
  }

  /// Menu label for a selectable context window option (`baseLabel` is e.g.
  /// `256K`, `512K`, `900K`, or `1M`).
  String contextOptionLabel(String baseLabel, int tokens) {
    if (contextOptions.length == 1) return '$baseLabel（官方固定）';
    return baseLabel;
  }

  /// Human-readable description for a selectable context window option.
  String contextOptionDescription(int tokens) {
    if (supportsPresetContextWindow) {
      return switch (tokens) {
        256000 => '默认窗口 · 1x 配额倍率',
        512000 => '扩展窗口 · 1.3x 配额倍率',
        900000 => '超长窗口 · 1.8x 配额倍率',
        1000000 => '1M 完整上下文（自动按模型上限对齐）',
        _ => tokens == defaultContext ? '默认窗口' : '扩展上下文窗口',
      };
    }
    if (tokens == defaultContext) {
      if (maxContextTokens != null && maxContextTokens! >= 1000000) {
        return '默认自动压缩阈值 · 模型上限 1M';
      }
      return '默认完整窗口';
    }
    if (tokens >= 1000000) {
      return '1M 完整上下文（自动按模型上限对齐）';
    }
    if (tokens > defaultContext) {
      return '${formatTokens(tokens)} 自动压缩阈值';
    }
    return switch (tokens) {
      64000 => '64K 自动压缩阈值',
      128000 => '128K 自动压缩阈值',
      256000 => '256K 自动压缩阈值',
      512000 => '512K 自动压缩阈值',
      900000 => '900K 自动压缩阈值',
      _ => '提前自动压缩，降低长对话延迟',
    };
  }
}

/// Built-in fallback and dynamically queried model families of Antigravity CLI
/// (`agy`). Live models are fetched from `agy --output-format json models`,
/// cached in [cache], and enriched with real `maxTokens`/`maxOutputTokens`
/// metadata from `fetchAvailableModels`.
abstract final class AntigravityModels {
  static const List<AntigravityModel> defaults = [
    AntigravityModel(
      id: 'gemini-4-neon',
      label: 'Gemini 4 Neon',
      description: '1M context · Frontier reasoning & coding',
      effortLevels: ['low', 'medium', 'high', 'xhigh'],
      defaultEffort: 'high',
      contextOptions: [256000, 512000, 1000000],
      defaultContext: 256000,
      maxContextTokens: 1048576,
      maxOutputTokens: 262144,
    ),
    AntigravityModel(
      id: 'gemini-4-carbon',
      label: 'Gemini 4 Carbon',
      description: '1M context · Frontier deep reasoning',
      effortLevels: ['low', 'medium', 'high'],
      defaultEffort: 'medium',
      contextOptions: [256000, 512000, 1000000],
      defaultContext: 256000,
      maxContextTokens: 1048576,
      maxOutputTokens: 262144,
    ),
    AntigravityModel(
      id: 'gemini-4-argon',
      label: 'Gemini 4 Argon',
      description: '1M context · Frontier reasoning & coding',
      effortLevels: ['low', 'medium', 'high'],
      defaultEffort: 'high',
      contextOptions: [256000, 512000, 900000, 1000000],
      defaultContext: 256000,
      maxContextTokens: 1048576,
      maxOutputTokens: 65536,
      supportsPresetContextWindow: true,
    ),
    AntigravityModel(
      id: 'gemini-4-hydrogen',
      label: 'Gemini 4 Hydrogen',
      description: '1M context · High-speed agentic engine',
      effortLevels: ['low', 'medium', 'high', 'xhigh'],
      defaultEffort: 'medium',
      contextOptions: [256000, 512000, 1000000],
      defaultContext: 256000,
      maxContextTokens: 1048576,
      maxOutputTokens: 262144,
    ),
    AntigravityModel(
      id: 'gemini-pro-orchestrator-neon',
      label: 'Orchestrator (Neon)',
      description: '1M context · Neon planner + Hydrogen executor',
      contextOptions: [256000, 512000, 1000000],
      defaultContext: 256000,
      maxContextTokens: 1048576,
      maxOutputTokens: 262144,
    ),
    AntigravityModel(
      id: 'gemini-pro-orchestrator',
      label: 'Orchestrator (Carbon)',
      description: '1M context · Carbon planner + Hydrogen executor',
      contextOptions: [256000, 512000, 1000000],
      defaultContext: 256000,
      maxContextTokens: 1048576,
      maxOutputTokens: 262144,
    ),
    AntigravityModel(
      id: 'gemini-pro-orchestrator-argon',
      label: 'Orchestrator (Argon)',
      description: '1M context · Argon planner + Hydrogen executor',
      contextOptions: [256000, 512000, 1000000],
      defaultContext: 256000,
      maxContextTokens: 1048576,
      maxOutputTokens: 262144,
    ),
    AntigravityModel(
      id: 'gemini-3.8-flash',
      label: 'Gemini 3.8 Flash',
      description: '1M context · Low-latency coding & sub-tasks',
      effortLevels: ['low', 'medium', 'high'],
      defaultEffort: 'high',
      contextOptions: [256000, 512000, 1000000],
      defaultContext: 256000,
      maxContextTokens: 1048576,
      maxOutputTokens: 65536,
    ),
    AntigravityModel(
      id: 'claude-opus-5-5',
      label: 'Claude Opus 5.5',
      description: '1M context · Anthropic flagship reasoning',
      effortLevels: ['low', 'medium', 'high'],
      defaultEffort: 'medium',
      contextOptions: [256000, 512000, 1000000],
      defaultContext: 256000,
      maxContextTokens: 1000000,
      maxOutputTokens: 128000,
    ),
    AntigravityModel(
      id: 'claude-sonnet-5-5',
      label: 'Claude Sonnet 5.5',
      description: '1M context · Balanced Anthropic coding model',
      effortLevels: ['low', 'medium', 'high'],
      defaultEffort: 'medium',
      contextOptions: [256000, 512000, 1000000],
      defaultContext: 256000,
      maxContextTokens: 1000000,
      maxOutputTokens: 128000,
    ),
    AntigravityModel(
      id: 'gpt-oss-120b',
      cliModelId: 'gpt-oss-120b-medium',
      label: 'GPT-OSS 120B',
      description: '128K context · Open-weight reasoning model',
      contextOptions: [128000],
      defaultContext: 128000,
      maxContextTokens: 131072,
      maxOutputTokens: 32768,
    ),
  ];

  static const cacheKey = 'antigravity.models';

  static List<AntigravityModel> _current = defaults;
  static final ValueNotifier<List<AntigravityModel>> _notifier =
      ValueNotifier<List<AntigravityModel>>(defaults);
  static GlobalStorage? _cache;
  static List<Map<String, String>>? _lastRawModels;
  static final Map<String, ({int? maxTokens, int? maxOutputTokens})>
  _liveMetadata = {};
  static bool _hasFetchedLive = false;

  static List<AntigravityModel> get current => _current;

  /// Emits whenever the dynamic Antigravity model list or metadata changes
  /// (e.g. after `agy models` finishes, on account switch, or after quota
  /// metadata updates).
  static ValueListenable<List<AntigravityModel>> get changes => _notifier;

  /// Whether a live `agy --output-format json models` response has been applied
  /// in this process.
  static bool get hasFetchedLive => _hasFetchedLive;

  /// Persistent storage backing the last dynamically fetched `agy models` list
  /// so restarts show the user's real models immediately before live refresh.
  static GlobalStorage? get cache => _cache;
  static set cache(GlobalStorage? storage) {
    _cache = storage;
    if (storage == null || _hasFetchedLive) return;
    final cached = _decodeRawModels(storage.get<List<Object?>>(cacheKey));
    if (cached.isNotEmpty) {
      _lastRawModels = cached;
      _rebuildFromRaw(cached);
    }
  }

  @visibleForTesting
  static void resetForTesting() {
    _cache = null;
    _lastRawModels = null;
    _liveMetadata.clear();
    _hasFetchedLive = false;
    _setCurrent(defaults);
  }

  /// Legacy / Enterprise-only Antigravity family IDs recognized for historical
  /// transcript attribution even when omitted from consumer `agy models`.
  static const Set<String> _knownLegacyFamilyIds = {
    'gemini-3.7-flash',
    'gemini-3.6-flash',
    'gemini-3.1-pro',
  };

  static final RegExp _effortIdSuffix = RegExp(
    r'-(low|medium|high|xhigh|max)$',
    caseSensitive: false,
  );
  static final RegExp _effortLabelSuffix = RegExp(
    r'\s*\((Low|Medium|High|XHigh|Max)\)$',
    caseSensitive: false,
  );

  /// Strips `@antigravity-cli/` prefix if present.
  static String stripPrefix(String? model) {
    if (model == null || model.isEmpty) return '';
    const prefix = '@$antigravityBuiltinProviderId/';
    return model.startsWith(prefix) ? model.substring(prefix.length) : model;
  }

  /// Splits a raw variant ID like `gemini-4-carbon-high` into
  /// `(familyId: 'gemini-4-carbon', effort: 'high')`.
  static ({String familyId, String? effort}) splitVariantId(String rawId) {
    final trimmed = stripPrefix(rawId).trim();
    final match = _effortIdSuffix.firstMatch(trimmed);
    if (match == null) return (familyId: trimmed, effort: null);
    return (
      familyId: trimmed.substring(0, match.start),
      effort: match.group(1)!.toLowerCase(),
    );
  }

  static AntigravityModel? _lookupIn(
    List<AntigravityModel> models,
    String bare,
  ) {
    for (final m in models) {
      if (m.id == bare || m.effectiveCliModel == bare) return m;
    }
    final (:familyId, effort: _) = splitVariantId(bare);
    for (final m in models) {
      if (m.id == familyId) return m;
    }
    return null;
  }

  /// Looks up the [AntigravityModel] family matching [model] in [current]
  /// (accepts `@antigravity-cli/<id>`, family IDs like `gemini-4-carbon`, and
  /// legacy variant IDs like `gemini-4-carbon-medium`).
  static AntigravityModel? of(String? model) {
    if (model == null || model.isEmpty) return null;
    final prefixed = model.startsWith('@$antigravityBuiltinProviderId/');
    final bare = stripPrefix(model);
    if (bare.isEmpty) return null;
    if (bare == 'default') return prefixed ? _current.first : null;
    return _lookupIn(_current, bare);
  }

  static AntigravityModel? _defaultOf(String? model) {
    if (model == null || model.isEmpty) return null;
    final bare = stripPrefix(model);
    if (bare.isEmpty || bare == 'default') return null;
    return _lookupIn(defaults, bare);
  }

  /// Preferred lightweight Antigravity model for auxiliary / AI actions turns
  /// (`gemini-4-hydrogen` on `agy` 1.5.20+, falling back to `gemini-3.8-flash`
  /// on Enterprise-only lists, then the first offered model).
  static AntigravityModel get preferredFastModel =>
      of('gemini-4-hydrogen') ?? of('gemini-3.8-flash') ?? _current.first;

  /// Resolves an auxiliary / fast-action model ref, automatically migrating
  /// unavailable legacy `gemini-3.8-flash*` refs to [preferredFastModel]
  /// (`gemini-4-hydrogen` with `low` effort on consumer `agy` 1.5.20 accounts).
  static ({AntigravityModel model, String? effort}) resolveFastModel(
    String? requested,
  ) {
    if (requested != null && requested.trim().isNotEmpty) {
      final parsed = parseVariant(requested);
      if (parsed != null) {
        final eff =
            parsed.effort ??
            (parsed.model.effortLevels.contains('low')
                ? 'low'
                : parsed.model.defaultEffort);
        return (model: parsed.model, effort: eff);
      }
      final bare = stripPrefix(requested).trim();
      final (:familyId, :effort) = splitVariantId(bare);
      if (familyId != 'gemini-3.8-flash' &&
          familyId != 'gemini-4-hydrogen' &&
          bare != 'default') {
        final known = _defaultOf(requested);
        if (known != null) {
          final eff =
              (effort != null && known.effortLevels.contains(effort))
              ? effort
              : (known.effortLevels.contains('low')
                    ? 'low'
                    : known.defaultEffort);
          return (model: known, effort: eff);
        }
        return (
          model: AntigravityModel(
            id: familyId,
            cliModelId: bare,
            label: familyId,
          ),
          effort: null,
        );
      }
    }
    final fast = preferredFastModel;
    final eff = fast.effortLevels.contains('low') ? 'low' : fast.defaultEffort;
    return (model: fast, effort: eff);
  }

  /// Resolves [model] into its canonical [AntigravityModel] and any explicit
  /// effort suffix carried by a legacy variant string.
  static ({AntigravityModel model, String? effort})? parseVariant(
    String? model,
  ) {
    final found = of(model);
    if (found == null) return null;
    final (:familyId, :effort) = splitVariantId(stripPrefix(model ?? ''));
    final validEffort =
        effort != null && found.effortLevels.contains(effort) ? effort : null;
    return (model: found, effort: validEffort);
  }

  /// Whether [model] is an `@antigravity-cli/<id>` reference or a known
  /// Antigravity CLI model/variant ID (including Enterprise/historical models
  /// not offered on consumer accounts).
  static bool isAntigravityModel(String? model) {
    if (model == null || model.isEmpty) return false;
    if (model.startsWith('@$antigravityBuiltinProviderId/')) return true;
    if (of(model) != null || _defaultOf(model) != null) return true;
    final (:familyId, effort: _) = splitVariantId(model);
    return _knownLegacyFamilyIds.contains(familyId.toLowerCase());
  }

  /// Canonical bare family ID (e.g. `gemini-4-carbon`) for UI selection state.
  static String bareModelId(String? model) {
    final found = of(model) ?? _defaultOf(model);
    if (found != null) return found.id;
    final bare = stripPrefix(model);
    if (bare.isEmpty || bare == 'default') return _current.first.id;
    return splitVariantId(bare).familyId;
  }

  /// CLI `--model` argument to pass to `agy`.
  static String cliModelIdOf(String? model) {
    final found = of(model);
    if (found != null) return found.effectiveCliModel;
    final bare = stripPrefix(model);
    if (bare.isEmpty || bare == 'default') return _current.first.effectiveCliModel;
    return bare;
  }

  /// Display label for [modelId].
  static String labelOf(String modelId) {
    return of(modelId)?.label ??
        _defaultOf(modelId)?.label ??
        bareModelId(modelId);
  }

  /// Canonical display label for a reasoning effort level in `agy` model names.
  static String effortDisplayName(String effort) => switch (effort.toLowerCase()) {
    'low' => 'Low',
    'medium' => 'Medium',
    'high' => 'High',
    'xhigh' => 'XHigh',
    'max' => 'Max',
    final other => other,
  };

  /// Official eligible planner model family IDs for `Orchestrator` on consumer
  /// plans (`agy` 1.5.14+).
  static const List<String> orchestratorPlannerFamilyIds = [
    'gemini-4-neon',
    'gemini-4-carbon',
    'claude-opus-5-5',
  ];

  /// Official eligible executor model family IDs for `Orchestrator` on consumer
  /// plans (`agy` 1.5.14+).
  static const List<String> orchestratorExecutorFamilyIds = [
    'gemini-4-hydrogen',
    'gemini-4-neon',
    'claude-sonnet-5-5',
  ];

  /// Whether [model] is an Antigravity `Orchestrator` model.
  static bool isOrchestratorModel(String? model) {
    final bare = stripPrefix(model).trim().toLowerCase();
    return bare.startsWith('gemini-pro-orchestrator');
  }

  /// Whether the active account offers at least one `Orchestrator` model.
  static bool get hasOrchestrator =>
      _current.any((m) => isOrchestratorModel(m.id));

  /// Eligible planner models offered by the current account.
  static List<AntigravityModel> get orchestratorPlannerModels => [
    for (final id in orchestratorPlannerFamilyIds) ?of(id),
  ];

  /// Eligible executor models offered by the current account.
  static List<AntigravityModel> get orchestratorExecutorModels => [
    for (final id in orchestratorExecutorFamilyIds) ?of(id),
  ];

  /// Normalizes a planner or executor selection (either an exact `agy` label
  /// like `Gemini 4 Carbon (Low)` or a slug like `gemini-4-carbon-low`) into
  /// the exact `agy` label required by `--settings={"orchestrator":...}`.
  static String? resolveOrchestratorCliLabel(String? raw) {
    final trimmed = raw?.trim() ?? '';
    if (trimmed.isEmpty) return null;
    final bare = stripPrefix(trimmed).trim();
    // Already an exact label like "Gemini 4 Carbon (Low)" or "Claude Opus 5.5 (High)".
    if (_effortLabelSuffix.hasMatch(bare)) {
      final base = bare.replaceFirst(_effortLabelSuffix, '').trim();
      final match = _effortLabelSuffix.firstMatch(bare)!;
      final effort = match.group(1)!.toLowerCase();
      for (final pool in [_current, defaults]) {
        for (final m in pool) {
          if (m.label.toLowerCase() == base.toLowerCase()) {
            return m.variantLabelFor(effort);
          }
        }
      }
      return bare;
    }
    // Slug form like "gemini-4-carbon-low" or "gemini-4-neon".
    final (:familyId, :effort) = splitVariantId(bare);
    final found = of(familyId) ?? _defaultOf(familyId);
    if (found != null) {
      if (effort != null) return found.variantLabelFor(effort);
      if (found.effortLevels.contains('high')) {
        return found.variantLabelFor('high');
      }
      if (found.defaultEffort case final def?) {
        return found.variantLabelFor(def);
      }
      return found.label;
    }
    return bare;
  }

  /// Returns the canonical `agy` `--settings` `contextWindow` string (`"256K"`,
  /// `"512K"`, or `"900K"`) when [tokens] matches a preset window.
  static String? presetContextWindowName(int tokens) =>
      antigravityPresetContextChoices[tokens];

  /// Context window presets inferred for a dynamically discovered model family.
  ///
  /// Both Antigravity IDE (`R.base === "Gemini 4 Argon"`) and `agy` CLI
  /// (`backend.ContextWindowSelectable = ["Gemini 4 Argon"]`) only expose
  /// selectable `256K / 512K / 900K` windows on `Gemini 4 Argon`; all other
  /// families use Cortex's fixed `256K` (`256,000`) checkpoint limit (`128K`
  /// for `gpt-oss-*`).
  /// Context window presets derived dynamically from live `fetchAvailableModels`
  /// metadata (`maxTokens` / `maxOutputTokens`) when available, falling back to
  /// `agy` 1.5.20 family defaults (`1M` for Gemini 4 / Claude 5.5, `128K` for
  /// `gpt-oss-*`).
  static ({
    List<int> options,
    int defaultContext,
    int? maxContextTokens,
    int? maxOutputTokens,
    String summary,
    bool supportsPreset,
  })
  _contextProfileFor(
    String familyId, {
    int? liveMaxTokens,
    int? liveMaxOutputTokens,
  }) {
    final lower = familyId.toLowerCase();
    final isArgon = lower == 'gemini-4-argon';
    final isGptOss = lower.startsWith('gpt-oss');
    final isClaude = lower.startsWith('claude-');

    final maxTokens = (liveMaxTokens != null && liveMaxTokens > 0)
        ? liveMaxTokens
        : isGptOss
        ? 131072
        : isClaude
        ? 1000000
        : 1048576;
    final maxOut = (liveMaxOutputTokens != null && liveMaxOutputTokens > 0)
        ? liveMaxOutputTokens
        : isGptOss
        ? 32768
        : isClaude
        ? 128000
        : (isArgon || lower.contains('flash'))
        ? 65536
        : 262144;

    final providerTag = isGptOss
        ? 'Open-weight model'
        : isClaude
        ? 'Anthropic coding model'
        : 'Google Antigravity';

    if (isArgon) {
      final options = maxTokens >= 1000000
          ? const [256000, 512000, 900000, 1000000]
          : const [256000, 512000, 900000];
      final capLabel = maxTokens >= 1000000 ? '1M' : formatTokens(maxTokens);
      return (
        options: options,
        defaultContext: 256000,
        maxContextTokens: maxTokens,
        maxOutputTokens: maxOut,
        summary: '$capLabel context · $providerTag',
        supportsPreset: true,
      );
    }

    if (maxTokens >= 1000000) {
      return (
        options: const [256000, 512000, 1000000],
        defaultContext: 256000,
        maxContextTokens: maxTokens,
        maxOutputTokens: maxOut,
        summary: '1M context · $providerTag',
        supportsPreset: false,
      );
    }

    if (maxTokens >= 512000) {
      return (
        options: const [256000, 512000],
        defaultContext: 256000,
        maxContextTokens: maxTokens,
        maxOutputTokens: maxOut,
        summary: '${formatTokens(maxTokens)} context · $providerTag',
        supportsPreset: false,
      );
    }

    if (maxTokens >= 200000) {
      final cap = maxTokens == 262144 ? 256000 : maxTokens;
      return (
        options: [cap],
        defaultContext: cap,
        maxContextTokens: maxTokens,
        maxOutputTokens: maxOut,
        summary: '${formatTokens(cap)} context · $providerTag',
        supportsPreset: false,
      );
    }

    final smallCap = (maxTokens == 131072 || maxTokens == 128000)
        ? 128000
        : maxTokens;
    return (
      options: [smallCap],
      defaultContext: smallCap,
      maxContextTokens: maxTokens,
      maxOutputTokens: maxOut,
      summary: '${formatTokens(smallCap)} context · $providerTag',
      supportsPreset: false,
    );
  }

  static List<Map<String, String>> _decodeRawModels(Object? raw) {
    if (raw is! List) return const [];
    final items = <Map<String, String>>[];
    for (final item in raw) {
      if (item is! Map || item['id'] is! String) continue;
      final id = (item['id'] as String).trim();
      if (id.isEmpty) continue;
      final label = ((item['label'] as String?) ?? id).trim();
      items.add({'id': id, 'label': label});
    }
    return items;
  }

  static String _signature(List<AntigravityModel> models) => jsonEncode([
    for (final m in models)
      [
        m.id,
        m.cliModelId,
        m.label,
        m.description,
        m.effortLevels,
        m.defaultEffort,
        m.contextOptions,
        m.defaultContext,
        m.maxContextTokens,
        m.maxOutputTokens,
        m.supportsPresetContextWindow,
      ],
  ]);

  static void _setCurrent(List<AntigravityModel> next) {
    final immutable = List<AntigravityModel>.unmodifiable(next);
    if (_signature(_current) == _signature(immutable)) return;
    _current = immutable;
    _notifier.value = immutable;
  }

  /// Enriches dynamic Antigravity model capabilities (`maxContextTokens`,
  /// `maxOutputTokens`, and selectable `contextOptions`) using live
  /// `fetchAvailableModels` metadata from [AntigravityQuotaFetcher].
  static void updateMetadataFromQuotas(Iterable<AntigravityModelQuota> quotas) {
    final nextMeta = <String, ({int? maxTokens, int? maxOutputTokens})>{};
    final fromDisabled = <String>{};

    for (final q in quotas) {
      final rawName = q.name.trim();
      if (rawName.isEmpty) continue;
      if ((q.maxTokens == null || q.maxTokens! <= 0) &&
          (q.maxOutputTokens == null || q.maxOutputTokens! <= 0)) {
        continue;
      }
      final isDisabled = rawName.endsWith('-disabled');
      final cleanName = isDisabled
          ? rawName.substring(0, rawName.length - '-disabled'.length)
          : rawName;
      final (:familyId, effort: _) = splitVariantId(cleanName);
      if (familyId.isEmpty) continue;
      final key = familyId.toLowerCase();
      if (isDisabled && nextMeta.containsKey(key) && !fromDisabled.contains(key)) {
        continue;
      }
      nextMeta[key] = (
        maxTokens: q.maxTokens,
        maxOutputTokens: q.maxOutputTokens,
      );
      if (isDisabled) {
        fromDisabled.add(key);
      } else {
        fromDisabled.remove(key);
      }
    }

    if (nextMeta.isEmpty) return;

    var changed = false;
    for (final MapEntry(:key, :value) in nextMeta.entries) {
      if (_liveMetadata[key] != value) {
        _liveMetadata[key] = value;
        changed = true;
      }
    }
    if (!changed) return;

    if (_lastRawModels case final raw? when raw.isNotEmpty) {
      _rebuildFromRaw(raw);
    } else {
      _rebuildDefaultsWithLiveMetadata();
    }
  }

  static void _rebuildDefaultsWithLiveMetadata() {
    final rebuilt = <AntigravityModel>[];
    for (final preset in defaults) {
      final meta = _liveMetadata[preset.id.toLowerCase()];
      if (meta == null) {
        rebuilt.add(preset);
        continue;
      }
      final profile = _contextProfileFor(
        preset.id,
        liveMaxTokens: meta.maxTokens,
        liveMaxOutputTokens: meta.maxOutputTokens,
      );
      rebuilt.add(
        AntigravityModel(
          id: preset.id,
          cliModelId: preset.cliModelId,
          label: preset.label,
          description: _describeWithContext(preset.description, profile),
          effortLevels: preset.effortLevels,
          defaultEffort: preset.defaultEffort,
          contextOptions: profile.options,
          defaultContext: profile.defaultContext,
          maxContextTokens: profile.maxContextTokens,
          maxOutputTokens: profile.maxOutputTokens,
          supportsPresetContextWindow: profile.supportsPreset,
        ),
      );
    }
    _setCurrent(rebuilt);
  }

  static String _describeWithContext(
    String? presetDescription,
    ({
      List<int> options,
      int defaultContext,
      int? maxContextTokens,
      int? maxOutputTokens,
      String summary,
      bool supportsPreset,
    })
    profile,
  ) {
    if (presetDescription == null || presetDescription.isEmpty) {
      return profile.summary;
    }
    final dot = presetDescription.indexOf(' · ');
    if (dot <= 0) return presetDescription;
    final capTokens = profile.maxContextTokens ?? profile.options.last;
    final capLabel = capTokens >= 1000000
        ? '1M'
        : formatTokens(profile.options.last);
    return '$capLabel context${presetDescription.substring(dot)}';
  }

  /// Updates the cached model list from `agy --output-format json models`,
  /// collapsing `(Low)` / `(Medium)` / `(High)` / `(XHigh)` / `(Max)` rows
  /// into clean model families with structured effort & context options.
  static void updateFromJson(Object? decoded) {
    if (decoded is! Map) return;
    final command = decoded['command'];
    if (command is! Map) return;
    final data = command['data'];
    if (data is! Map) return;
    final rawModels = _decodeRawModels(data['models']);
    if (rawModels.isEmpty) return;

    _hasFetchedLive = true;
    _lastRawModels = rawModels;
    _rebuildFromRaw(rawModels);

    final storage = _cache;
    if (storage != null) {
      final prev = _decodeRawModels(storage.get<List<Object?>>(cacheKey));
      if (jsonEncode(prev) != jsonEncode(rawModels)) {
        unawaited(
          storage
              .set(cacheKey, rawModels)
              .catchError(
                (Object error) => debugPrint('$cacheKey not kept: $error'),
              ),
        );
      }
    }
  }

  static void _rebuildFromRaw(List<Map<String, String>> rawModels) {
    final groups = <String, _FamilyBuilder>{};
    final order = <String>[];

    for (final item in rawModels) {
      final rawId = (item['id'] ?? '').trim();
      if (rawId.isEmpty) continue;
      final rawLabel = (item['label'] ?? rawId).trim();

      final (:familyId, :effort) = splitVariantId(rawId);
      final cleanLabel = effort != null
          ? rawLabel.replaceFirst(_effortLabelSuffix, '').trim()
          : rawLabel;

      final builder = groups.putIfAbsent(familyId, () {
        order.add(familyId);
        return _FamilyBuilder(familyId: familyId, label: cleanLabel);
      });
      builder.rawVariantIds.add(rawId);
      if (effort != null) {
        if (!builder.efforts.contains(effort)) {
          builder.efforts.add(effort);
        }
        if (rawLabel.isNotEmpty) {
          builder.variantLabels[effort] = rawLabel;
        }
      }
    }

    if (order.isEmpty) return;

    final byDefaultId = {for (final m in defaults) m.id: m};
    final parsed = <AntigravityModel>[];

    for (final familyId in order) {
      final b = groups[familyId]!;
      final sortedEfforts = [
        for (final level in antigravityEffortOrder)
          if (b.efforts.contains(level)) level,
      ];
      final preset = byDefaultId[familyId];
      final liveMeta = _liveMetadata[familyId.toLowerCase()];
      final profile = _contextProfileFor(
        familyId,
        liveMaxTokens: liveMeta?.maxTokens ?? preset?.maxContextTokens,
        liveMaxOutputTokens:
            liveMeta?.maxOutputTokens ?? preset?.maxOutputTokens,
      );
      final multiEffort = sortedEfforts.length > 1;
      final defaultEffort = multiEffort
          ? (preset?.defaultEffort != null &&
                    sortedEfforts.contains(preset!.defaultEffort)
                ? preset.defaultEffort
                : sortedEfforts.contains('medium')
                ? 'medium'
                : sortedEfforts.contains('high')
                ? 'high'
                : sortedEfforts.first)
          : null;

      parsed.add(
        AntigravityModel(
          id: familyId,
          cliModelId: multiEffort ? null : b.rawVariantIds.first,
          label: b.label.isNotEmpty ? b.label : (preset?.label ?? familyId),
          description: _describeWithContext(preset?.description, profile),
          effortLevels: multiEffort ? sortedEfforts : const [],
          defaultEffort: defaultEffort,
          variantLabels: Map<String, String>.unmodifiable(b.variantLabels),
          contextOptions: profile.options,
          defaultContext: profile.defaultContext,
          maxContextTokens: profile.maxContextTokens,
          maxOutputTokens: profile.maxOutputTokens,
          supportsPresetContextWindow: profile.supportsPreset,
        ),
      );
    }

    if (parsed.isNotEmpty) {
      _setCurrent(parsed);
    }
  }
}

class _FamilyBuilder {
  _FamilyBuilder({required this.familyId, required this.label});

  final String familyId;
  final String label;
  final List<String> rawVariantIds = [];
  final List<String> efforts = [];
  final Map<String, String> variantLabels = {};
}

/// Locates and inspects the Antigravity CLI (`agy`) on this machine.
abstract final class LocalAntigravity {
  static bool? _installed;
  static Map<String, String>? _shellEnv;
  static Future<void>? _refreshInFlight;
  static bool _refreshPendingFollowUp = false;

  static String? _lookupEnvVar(
    Map<String, String> env,
    String name, {
    required bool win,
  }) {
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

  static String _resolveHome(
    Map<String, String> env, {
    required bool win,
  }) {
    final baseHome = _lookupEnvVar(env, 'HOME', win: win);
    if (baseHome != null && baseHome.isNotEmpty) return baseHome;
    final baseUserProfile = _lookupEnvVar(env, 'USERPROFILE', win: win);
    if (baseUserProfile != null && baseUserProfile.isNotEmpty) {
      return baseUserProfile;
    }
    if (baseHome != null || baseUserProfile != null) {
      return '';
    }
    final hostHome = _lookupEnvVar(Platform.environment, 'HOME', win: win);
    if (hostHome != null && hostHome.isNotEmpty) return hostHome;
    return _lookupEnvVar(Platform.environment, 'USERPROFILE', win: win) ?? '';
  }

  static String _readPathVar(
    Map<String, String> env, {
    required bool win,
  }) =>
      _lookupEnvVar(env, 'PATH', win: win) ??
      _lookupEnvVar(Platform.environment, 'PATH', win: win) ??
      '';

  static String _expandHome(String path, Map<String, String> env) {
    if (path == '~' || path.startsWith('~/') || path.startsWith(r'~\')) {
      final home = _resolveHome(env, win: Platform.isWindows);
      return '$home${path.substring(1)}';
    }
    return path;
  }

  @visibleForTesting
  static List<String> candidatesForTesting(
    Map<String, String> env, {
    bool? forceWindows,
    bool? forceMacOS,
    bool? forceLinux,
  }) => _candidates(
    env,
    forceWindows: forceWindows,
    forceMacOS: forceMacOS,
    forceLinux: forceLinux,
  );

  @visibleForTesting
  static String? findExecutableForTesting(
    Map<String, String> env, {
    bool? forceWindows,
  }) => _findExecutable(env, forceWindows: forceWindows);

  /// Candidate binary locations for `agy`, in priority order (explicit `PATH`
  /// entries first, followed by standard installation directories).
  static List<String> _candidates(
    Map<String, String> env, {
    bool? forceWindows,
    bool? forceMacOS,
    bool? forceLinux,
  }) {
    final win = forceWindows ?? Platform.isWindows;
    final mac = forceMacOS ?? (!win && Platform.isMacOS);
    final linux = forceLinux ?? (!win && !mac && Platform.isLinux);
    final home = _resolveHome(env, win: win);
    final exe = win ? 'agy.exe' : 'agy';
    final paths = <String>[];
    final seen = <String>{};
    void addCandidate(String candidate) {
      final key = win ? candidate.toLowerCase() : candidate;
      if (seen.add(key)) {
        paths.add(candidate);
      }
    }

    final pathVar = _readPathVar(env, win: win);
    final sep = win ? ';' : ':';
    for (final dir in pathVar.split(sep)) {
      final trimmed = dir.trim();
      if (trimmed.isEmpty) continue;
      addCandidate(win ? p.windows.join(trimmed, exe) : p.join(trimmed, exe));
    }

    if (home.isNotEmpty) {
      final join = win ? p.windows.join : p.join;
      // Official `agy` installer puts the binary in `~/.local/bin/agy`; check
      // it before the legacy `~/.gemini/bin/agy` location so newer installs win.
      addCandidate(join(home, '.local', 'bin', exe));
      addCandidate(join(home, '.gemini', 'bin', exe));
      addCandidate(join(home, '.antigravity', 'antigravity', 'bin', exe));
    }
    if (mac) {
      addCandidate('/Applications/Gemini.app/Contents/Helpers/agy');
      addCandidate('/Applications/Antigravity.app/Contents/Resources/app/bin/agy');
      addCandidate('/opt/homebrew/bin/agy');
      addCandidate('/usr/local/bin/agy');
    }
    if (linux) {
      addCandidate('/usr/local/bin/agy');
      addCandidate('/usr/bin/agy');
    }
    return paths;
  }

  static String? _findExecutable(
    Map<String, String> env, {
    bool? forceWindows,
  }) {
    final configured = AntigravityPathSetting.current();
    if (configured != null) {
      final expanded = _expandHome(configured, env);
      return File(expanded).existsSync() ? expanded : null;
    }
    for (final candidate in _candidates(env, forceWindows: forceWindows)) {
      if (File(candidate).existsSync()) return candidate;
    }
    return null;
  }

  /// Whether `agy` is installed on this machine.
  static bool installed() {
    if (kIsWeb) return false;
    final configured = AntigravityPathSetting.current();
    if (configured != null) {
      final env = _shellEnv ?? Platform.environment;
      return File(_expandHome(configured, env)).existsSync();
    }
    return _installed ??=
        _findExecutable(_shellEnv ?? Platform.environment) != null;
  }

  /// Looks for `agy` on the user's login shell PATH and refreshes its models.
  static Future<void> lookForInstall() async {
    if (kIsWeb) return;
    try {
      final env = await ClaudeEnvironment.of();
      _shellEnv = env;
      final exe = _findExecutable(env);
      _installed = exe != null;
      if (exe != null) {
        unawaited(_refreshModels(exe, env));
      }
    } on Object catch (error) {
      debugPrint('Antigravity CLI not looked for: $error');
    }
  }

  /// Refreshes [AntigravityModels.current] by running
  /// `agy --output-format json models`. When [force] is true and a refresh is
  /// already running (for example, right after switching Google accounts),
  /// schedules one follow-up refresh once the current probe completes.
  static Future<void> refreshModels({bool force = false}) async {
    if (kIsWeb) return;
    try {
      final env = _shellEnv ?? await ClaudeEnvironment.of();
      _shellEnv = env;
      final exe = _findExecutable(env);
      _installed = exe != null;
      if (exe == null) return;
      await _refreshModels(exe, env, force: force);
    } on Object {
      // Fall back to cached or default models.
    }
  }

  static Future<void> _refreshModels(
    String executable,
    Map<String, String> env, {
    bool force = false,
  }) {
    final inFlight = _refreshInFlight;
    if (inFlight != null) {
      if (force) _refreshPendingFollowUp = true;
      return inFlight;
    }
    final task = _refreshModelsLoop(executable, env);
    _refreshInFlight = task;
    task.whenComplete(() {
      if (identical(_refreshInFlight, task)) {
        _refreshInFlight = null;
      }
    });
    return task;
  }

  static Future<void> _refreshModelsLoop(
    String executable,
    Map<String, String> env,
  ) async {
    do {
      _refreshPendingFollowUp = false;
      await _refreshModelsImpl(executable, env);
    } while (_refreshPendingFollowUp);
  }

  static Future<void> _refreshModelsImpl(
    String executable,
    Map<String, String> env,
  ) async {
    try {
      final result = await Process.run(
        executable,
        const ['--output-format', 'json', 'models'],
        environment: env,
      ).timeout(const Duration(seconds: 15));
      if (result.exitCode == 0) {
        final stdout = '${result.stdout}'.trim();
        for (final line in const LineSplitter().convert(stdout)) {
          if (line.trim().startsWith('{')) {
            AntigravityModels.updateFromJson(jsonDecode(line));
          }
        }
      }
    } on Object {
      // Fall back to cached or default models.
    }
  }

  /// Status of `agy` on this machine for Settings → General.
  static Future<LocalClaudeStatus?> status() async {
    if (kIsWeb) return null;
    final env = await ClaudeEnvironment.of();
    _shellEnv = env;
    final configured = AntigravityPathSetting.current();
    if (configured != null) {
      final expanded = _expandHome(configured, env);
      if (!File(expanded).existsSync()) {
        _installed = false;
        return LocalClaudeFailed('找不到可执行文件：$expanded');
      }
      final version = await _versionOf(expanded, env);
      _installed = true;
      unawaited(_refreshModels(expanded, env));
      return LocalClaudeFound(expanded, version);
    }
    final exe = _findExecutable(env);
    if (exe == null) {
      _installed = false;
      return const LocalClaudeMissing();
    }
    _installed = true;
    final version = await _versionOf(exe, env);
    unawaited(_refreshModels(exe, env));
    return LocalClaudeFound(exe, version);
  }

  static Future<String?> _versionOf(
    String executable,
    Map<String, String> env,
  ) async {
    try {
      final result = await Process.run(
        executable,
        const ['--version'],
        environment: env,
      ).timeout(const Duration(seconds: 5));
      if (result.exitCode == 0) {
        final out = '${result.stdout}'.trim();
        if (out.isNotEmpty) return out.split('\n').first.trim();
      }
    } on Object {
      // Ignore version probe errors.
    }
    return null;
  }

  /// Locates the `agy` executable to launch a session, or throws
  /// [ClaudeUnavailable] if not found.
  static Future<({String executable, Map<String, String> environment})>
  locate() async {
    final env = await ClaudeEnvironment.of();
    _shellEnv = env;
    final configured = AntigravityPathSetting.current();
    if (configured != null) {
      final expanded = _expandHome(configured, env);
      if (!File(expanded).existsSync()) {
        throw ClaudeUnavailable(
          'Antigravity CLI (agy) 未找到',
          detail:
              '在路径 $expanded 未找到可执行文件。\n'
              '请在「设置 → 通用 → Antigravity CLI」中修正路径，或清空以自动查找。',
        );
      }
      return (executable: expanded, environment: env);
    }
    final exe = _findExecutable(env);
    if (exe == null) {
      throw const ClaudeUnavailable(
        '本机未找到 Antigravity CLI (agy)',
        detail:
            '请确认已安装 Antigravity (~/.local/bin/agy 或 ~/.gemini/bin/agy)，'
            '或在「设置 → 通用」中指定 agy 可执行文件路径。',
      );
    }
    return (executable: exe, environment: env);
  }
}
