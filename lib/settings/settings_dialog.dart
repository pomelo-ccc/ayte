import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../base/mouse_navigation.dart';
import '../base/smooth_scroll.dart';
import '../browser/embedded/embedded_browser_controller.dart';
import '../channel/channel_setup.dart' show ChannelSetup;
import '../ide/ide_color_theme_picker.dart' show ideSelectColorThemeCommandId;
import '../keybindings/default_keybindings.dart' show openKeybindingsCommandId;
import '../keybindings/key_chord.dart';
import '../keybindings/keybinding_service.dart';
import '../l10n/l10n.dart';
import '../workspace/title_bar_double_click.dart';
import '../workspace/window_controls.dart';
import '../workspace/window_header/window_header.dart' show WindowHeader;
import '../theme/codicons.dart';
import '../theme/app_theme.dart';
import '../theme/wb_motion.dart';
import '../ide/ide_back_button.dart';
import '../ide/ide_modern_ui.dart' show IdeModernUI;
import '../sidebar/sidebar.dart' show SidebarIconButton;
import '../theme/workbench_theme.dart' show themeColors;
import '../workspace/islands.dart' show Islands;
import 'pages/settings_widgets.dart' show SettingsColors;
import '../theme/svg_icons.dart';

/// The settings dialog's pages.
enum SettingsSection {
  general,
  appearance,
  models,
  kernels,
  antigravityAccounts,
  codebuddyAccounts,
  usage,
  network,
  ssh,
  mobile,
  browser,
  computerUse,
  notifications,
  voice,
  stash,
  accounts,
  customize,
  language,
  keyboard,
  updates,
  about,
  dataDirectory,
}

/// The headings the dialog's pages are listed under, in order.
enum SettingsCategory {
  preferences([
    SettingsSection.general,
    SettingsSection.appearance,
    SettingsSection.language,
    SettingsSection.keyboard,
  ]),
  ai([
    SettingsSection.models,
    SettingsSection.kernels,
    SettingsSection.antigravityAccounts,
    SettingsSection.codebuddyAccounts,
    SettingsSection.usage,
  ]),
  capabilities([
    SettingsSection.browser,
    SettingsSection.computerUse,
    SettingsSection.voice,
    SettingsSection.notifications,
    SettingsSection.stash,
  ]),
  connections([
    SettingsSection.network,
    SettingsSection.ssh,
    SettingsSection.mobile,
    SettingsSection.accounts,
    SettingsSection.customize,
  ]),
  system([
    SettingsSection.updates,
    SettingsSection.about,
    SettingsSection.dataDirectory,
  ]);

  const SettingsCategory(this.sections);

  final List<SettingsSection> sections;

  /// Returns the category containing [section].
  static SettingsCategory of(SettingsSection section) {
    for (final category in values) {
      if (category.sections.contains(section)) return category;
    }
    return SettingsCategory.preferences;
  }
}

/// Opens the settings dialog on a section, for what is under it (the
/// model picker's Manage Models…): the window's workbench.
class SettingsOpener extends InheritedWidget {
  const SettingsOpener({super.key, required this.open, required super.child});

  final void Function(SettingsSection section) open;

  static void Function(SettingsSection section)? maybeOf(
    BuildContext context,
  ) => context.getInheritedWidgetOfExactType<SettingsOpener>()?.open;

  // Read when used, not built with.
  @override
  bool updateShouldNotify(SettingsOpener oldWidget) => false;
}

/// Builds a section's page.
typedef SettingsPageBuilder = Widget Function(
  BuildContext context,
  SettingsSection section,
);

/// Builds what the dialog says above every page (a store grown large):
/// [open] goes to a section.
typedef SettingsNoticeBuilder = Widget Function(
  BuildContext context,
  void Function(SettingsSection section) open,
);

/// Opens the settings, the same in the chat and the IDE: a modal dialog,
/// its pages listed at the left, [section] shown first. Completes when it
/// closes.
Future<void> showSettingsDialog(
  BuildContext context, {
  SettingsSection section = SettingsSection.general,
  required SettingsPageBuilder pageBuilder,
  SettingsNoticeBuilder? noticeBuilder,
}) => showGeneralDialog<void>(
  context: context,
  barrierLabel: 'Dismiss',
  barrierColor: const Color(0x00000000),
  transitionDuration: WbMotion.durationFast,
  transitionBuilder: (context, animation, _, child) {
    final curved = CurvedAnimation(
      parent: animation,
      curve: WbMotion.emphasized,
      reverseCurve: WbMotion.accelerate,
    );
    return FadeTransition(
      opacity: curved,
      child: ScaleTransition(
        scale: Tween<double>(begin: 0.985, end: 1.0).animate(curved),
        child: child,
      ),
    );
  },
  pageBuilder: (context, _, _) => SettingsDialog(
    section: section,
    pageBuilder: pageBuilder,
    noticeBuilder: noticeBuilder,
  ),
);

/// What [showSettingsDialog] shows, over the whole window: the pages
/// listed at the left under Back and a search of them, as Cursor's
/// settings; the page shown at the right, in a column of its own width.
///
/// The list is as the window's sidebar: dragged wider or narrower by its
/// border, hidden (⌘B or its button), and a drawer over the page in a
/// narrow window.
class SettingsDialog extends StatefulWidget {
  const SettingsDialog({
    super.key,
    this.section = SettingsSection.general,
    required this.pageBuilder,
    this.noticeBuilder,
  });

  final SettingsSection section;
  final SettingsPageBuilder pageBuilder;
  final SettingsNoticeBuilder? noticeBuilder;

  /// The pages' list: at first, and the least and most it is dragged to.
  static const navWidth = 240.0;
  static const minNavWidth = 180.0;
  static const maxNavWidth = 400.0;

  /// Below this width the list becomes a drawer, as the window's sidebar.
  static const narrowWidth = 720.0;

  /// The least the docked list leaves the page.
  static const minPageWidth = 360.0;

  @override
  State<SettingsDialog> createState() => SettingsDialogState();
}

class SettingsDialogState extends State<SettingsDialog> {
  static const _toggleCommand = 'workbench.action.toggleSidebarVisibility';

  /// The list's border: a line at the left of a strip this wide, which
  /// takes the resize drag.
  static const _handleWidth = 5.0;

  /// The list's width, docked state, and collapsed categories, kept from one
  /// opening of the dialog to the next, as the window keeps its sidebar's.
  static double _keptWidth = SettingsDialog.navWidth;
  static bool _keptDocked = true;
  static final Set<SettingsCategory> _keptCollapsed = {};

  @visibleForTesting
  static void resetLayout() {
    _keptWidth = SettingsDialog.navWidth;
    _keptDocked = true;
    _keptCollapsed.clear();
  }

  late SettingsSection _section = widget.section;

  SettingsSection get section => _section;

  /// Shows [section]'s page and ensures its category is expanded.
  void show(SettingsSection section) => setState(() {
    _section = section;
    _keptCollapsed.remove(SettingsCategory.of(section));
  });

  /// The width set by dragging, shown as [_shownWidth]. A drag sets it
  /// without building the dialog again (see the window's sidebar).
  final ValueNotifier<double> _width = ValueNotifier(_keptWidth);

  /// Of the dialog, from the last layout.
  double _windowWidth = double.infinity;

  /// Docked, the list leaves the page its least; as a drawer, a strip of
  /// the window beside it.
  double get _maxWidth => math.min(
    SettingsDialog.maxNavWidth,
    _windowWidth - (_narrow ? 20 : SettingsDialog.minPageWidth),
  );

  double get _minWidth => math.min(SettingsDialog.minNavWidth, _maxWidth);

  double get _shownWidth => _width.value.clamp(_minWidth, _maxWidth);

  bool _dragging = false;

  /// Pointer and list width when the resize drag began.
  ({double x, double width})? _dragOrigin;

  /// Shown beside the page (wide window).
  bool _docked = _keptDocked;

  /// Shown over the page (narrow window). A closed drawer is not built,
  /// once it has slid out.
  bool _drawerOpen = false;
  bool _drawerClosing = false;
  bool _narrow = false;

  /// Whether the list shows.
  @visibleForTesting
  bool get navShown => _narrow ? _drawerOpen : _docked;

  /// Toggle Sidebar, for the list.
  void _toggle() {
    setState(() {
      if (_narrow) {
        _drawerClosing = _drawerOpen;
        _drawerOpen = !_drawerOpen;
      } else {
        _docked = _keptDocked = !_docked;
      }
    });
  }

  void _closeDrawer() {
    if (!_drawerOpen) return;
    setState(() {
      _drawerOpen = false;
      _drawerClosing = true;
    });
  }

  static IconData icon(SettingsSection section) => switch (section) {
    SettingsSection.general => Codicons.settingsGear,
    SettingsSection.appearance => Codicons.symbolColor,
    SettingsSection.models =>
      ChannelSetup.channelBuild ? Codicons.person : Codicons.sparkle,
    SettingsSection.kernels => Codicons.chip,
    SettingsSection.antigravityAccounts => Codicons.account,
    SettingsSection.codebuddyAccounts => Codicons.account,
    SettingsSection.usage => SvgIcons.usage,
    SettingsSection.network => Codicons.radioTower,
    SettingsSection.ssh => Codicons.remote,
    SettingsSection.mobile => Codicons.deviceMobile,
    SettingsSection.browser => Codicons.globe,
    SettingsSection.computerUse => Codicons.vm,
    SettingsSection.notifications => Codicons.bell,
    SettingsSection.voice => Codicons.mic,
    SettingsSection.stash => Codicons.note,
    SettingsSection.accounts => Codicons.sourceControl,
    SettingsSection.customize => Codicons.plug,
    SettingsSection.language => Codicons.globe,
    SettingsSection.keyboard => Codicons.keyboard,
    SettingsSection.updates => Codicons.cloudDownload,
    SettingsSection.about => Codicons.info,
    SettingsSection.dataDirectory => Codicons.folder,
  };

  static String categoryLabel(BuildContext context, SettingsCategory category) {
    final l10n = context.l10n;
    final isZh = Localizations.localeOf(context).languageCode == 'zh';
    return switch (category) {
      SettingsCategory.preferences => l10n.settingsGroupPreferences,
      SettingsCategory.ai => isZh ? '模型与账号' : 'Models & Accounts',
      SettingsCategory.capabilities => isZh ? '能力与交互' : 'Capabilities',
      SettingsCategory.connections => isZh ? '连接与扩展' : 'Connections',
      SettingsCategory.system => isZh ? '系统' : 'System',
    };
  }

  static String label(BuildContext context, SettingsSection section) {
    final l10n = context.l10n;
    final isZh = Localizations.localeOf(context).languageCode == 'zh';
    return switch (section) {
      SettingsSection.general => l10n.settingsSectionGeneral,
      SettingsSection.appearance => l10n.settingsSectionAppearance,
      SettingsSection.models =>
        ChannelSetup.channelBuild
            ? l10n.channelAccountTitle
            : l10n.settingsSectionModels,
      SettingsSection.kernels => l10n.settingsSectionKernels,
      SettingsSection.antigravityAccounts =>
        isZh ? 'Antigravity 账号' : 'Antigravity Accounts',
      SettingsSection.codebuddyAccounts =>
        isZh ? 'CodeBuddy 账号' : 'CodeBuddy Accounts',
      SettingsSection.usage => l10n.settingsSectionUsage,
      SettingsSection.network => l10n.settingsSectionNetwork,
      SettingsSection.ssh => l10n.settingsSectionSsh,
      SettingsSection.mobile => l10n.settingsSectionMobile,
      SettingsSection.browser => l10n.settingsSectionBrowser,
      SettingsSection.computerUse => isZh ? '电脑操作' : 'Computer Use',
      SettingsSection.notifications => l10n.settingsSectionNotifications,
      SettingsSection.voice => isZh ? '语音' : 'Voice',
      SettingsSection.stash => l10n.settingsSectionStash,
      SettingsSection.accounts => isZh ? 'Git 账户' : 'Git Accounts',
      SettingsSection.customize => l10n.settingsSectionCustomize,
      SettingsSection.language => l10n.settingsSectionLanguage,
      SettingsSection.keyboard => l10n.settingsSectionKeyboard,
      SettingsSection.updates => l10n.settingsSectionUpdates,
      SettingsSection.about => l10n.settingsSectionAbout,
      SettingsSection.dataDirectory => l10n.settingsSectionDataDirectory,
    };
  }

  /// Words a section is also found by in the search, beyond its name.
  static String keywords(BuildContext context, SettingsSection section) =>
      switch (section) {
        SettingsSection.appearance => context.l10n.settingsAppearanceKeywords,
        SettingsSection.usage => context.l10n.ustatKeywords,
        SettingsSection.network => context.l10n.settingsNetworkKeywords,
        SettingsSection.ssh => context.l10n.settingsSshKeywords,
        SettingsSection.mobile => context.l10n.settingsMobileKeywords,
        SettingsSection.browser => context.l10n.settingsBrowserKeywords,
        SettingsSection.computerUse =>
          'computer use desktop window screen cua driver accessibility 电脑操作 桌面 窗口 共享 辅助功能 屏幕录制 快捷键',
        SettingsSection.voice =>
          'voice speech microphone mic stt tts whisper audio dictation 语音 麦克风 语音输入 语音播报 朗读 听写 语速 音色',
        SettingsSection.customize => context.l10n.settingsCustomizeKeywords,
        SettingsSection.kernels => context.l10n.settingsKernelsKeywords,
        SettingsSection.antigravityAccounts =>
          'google antigravity account oauth quota 配额 切号 账号管理',
        SettingsSection.codebuddyAccounts =>
          'tencent codebuddy cbc account oauth quota credits 腾讯 账号 积分 配额 切号 账号管理',
        SettingsSection.accounts => context.l10n.settingsAccountsKeywords,
        _ => '',
      };

  /// The pages the window's commands show while the dialog is up, by
  /// their keybindings: Preferences: Color Theme (⌘K ⌘T) the color theme's,
  /// Open Keyboard Shortcuts (⌘K ⌘S) the keybindings'. (The window's own
  /// keys stop at the dialog.) Toggle Sidebar (⌘B) hides or shows the
  /// list.
  static const _commandSections = {
    ideSelectColorThemeCommandId: SettingsSection.appearance,
    openKeybindingsCommandId: SettingsSection.keyboard,
  };

  /// The chords of a sequence typed so far (⌘K of ⌘K ⌘T).
  List<KeyChord>? _pendingChords;

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    // A modifier alone (⌘ of ⌘T) leaves a sequence as it is.
    if (event is KeyUpEvent || KeyChord.fromEvent(event) == null) {
      return KeyEventResult.ignored;
    }
    final pending = _pendingChords;
    _pendingChords = null;
    final result = KeybindingService.instance.resolveEvent(
      event,
      pending: pending ?? const [],
      context: (key) => null,
      canRun: (item) =>
          item.command == _toggleCommand ||
          _commandSections.containsKey(item.command),
    );
    switch (result) {
      case KeybindingFound(command: _toggleCommand):
        _toggle();
        return KeyEventResult.handled;
      case KeybindingFound(:final command):
        show(_commandSections[command]!);
        return KeyEventResult.handled;
      case MoreChordsNeeded(:final chords):
        _pendingChords = chords;
        return KeyEventResult.handled;
      case NoKeybinding():
        // A second key that completes nothing is swallowed, as upstream.
        return pending == null
            ? KeyEventResult.ignored
            : KeyEventResult.handled;
    }
  }

  final TextEditingController _search = TextEditingController();

  @override
  void initState() {
    super.initState();
    _keptCollapsed.remove(SettingsCategory.of(_section));
    EmbeddedBrowserController.instance.pushOverlay();
    _search.addListener(() => setState(() {}));
  }

  @override
  void dispose() {
    EmbeddedBrowserController.instance.popOverlay();
    _search.dispose();
    _width.dispose();
    super.dispose();
  }

  void _close() => Navigator.of(context).maybePop();

  /// Escape closes the drawer first, then the dialog.
  void _escape() => _drawerOpen ? _closeDrawer() : _close();

  @override
  Widget build(BuildContext context) {
    // On Windows the window's own header stays above it.
    final top = WindowControls.drawsHeader ? AppMetrics.headerHeight : 0.0;
    return CallbackShortcuts(
      bindings: {const SingleActivator(LogicalKeyboardKey.escape): _escape},
      child: FocusScope(
        autofocus: true,
        onKeyEvent: _onKey,
        child: LayoutBuilder(
          builder: (context, constraints) {
            _windowWidth = constraints.maxWidth;
            final narrow = _windowWidth < SettingsDialog.narrowWidth;
            if (narrow != _narrow) {
              _narrow = narrow;
              // Crossing the breakpoint never leaves a drawer open.
              _drawerOpen = false;
              _drawerClosing = false;
            }
            final dialog = Padding(
              padding: EdgeInsets.only(top: top),
              // The mouse's back button: as its Back, where a page in it
              // (a provider's) does not go back first.
              child: MouseNavigation(
                onBack: () {
                  _close();
                  return true;
                },
                child: Material(
                  color: AppColors.code,
                  child: narrow ? _buildNarrow() : _buildWide(),
                ),
              ),
            );
            // On Windows the list's toggle is in the header, where the
            // sidebar's was: the header leaves it room (see
            // WindowHeader.settingsShown), rather than the page a row.
            if (!WindowControls.drawsHeader || !(narrow || !_docked)) {
              return dialog;
            }
            return Stack(
              fit: StackFit.expand,
              children: [
                dialog,
                Positioned(
                  left: WindowHeader.settingsToggleLeft,
                  top: 0,
                  height: top,
                  child: Center(
                    child: Material(
                      type: MaterialType.transparency,
                      child: _listToggle(),
                    ),
                  ),
                ),
              ],
            );
          },
        ),
      ),
    );
  }

  /// The list's toggle, as the window's sidebar's: the icon shows whether
  /// it is open.
  Widget _listToggle() => SidebarIconButton(
    icon: navShown ? Codicons.layoutSidebarLeft : Codicons.layoutSidebarLeftOff,
    tooltip: navShown
        ? context.l10n.windowHideSidebar
        : context.l10n.windowShowSidebar,
    size: WindowHeader.settingsToggleSize,
    command: _toggleCommand,
    onTap: _toggle,
  );

  /// The page, under a row of the title bar's height: room for the window
  /// to be dragged by, and the list's toggle while it is hidden. Under
  /// Windows' header, no row: the toggle is in the header.
  Widget _buildPage({required bool showToggle}) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (!WindowControls.drawsHeader)
          TitleBarDoubleClick(
            child: SizedBox(
              height: AppMetrics.titleBarHeight,
              child: showToggle
                  ? Padding(
                      padding: EdgeInsets.only(
                        left: AppMetrics.trafficLightsWidth + 8,
                      ),
                      child: Align(
                        alignment: Alignment.centerLeft,
                        child: _listToggle(),
                      ),
                    )
                  : null,
            ),
          ),
        if (widget.noticeBuilder case final notice?)
          notice(context, (section) => setState(() => _section = section)),
        Expanded(
          child: KeyedSubtree(
            key: ValueKey(_section),
            child: widget.pageBuilder(context, _section),
          ),
        ),
      ],
    );
  }

  /// The list on the side bar's color, the page on the editor's, as the
  /// IDE's side bar beside its editor.
  Widget _buildList() =>
      ColoredBox(color: AppColors.background, child: _nav(context));

  /// The list docked beside the page.
  Widget _buildWide() {
    // Built once for the widths a drag goes through (see [_width]).
    final list = _buildList();
    final page = _buildPage(showToggle: !_docked);
    final row = ValueListenableBuilder(
      valueListenable: _width,
      builder: (context, _, _) => Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          AnimatedContainer(
            duration: _dragging
                ? Duration.zero
                : WbMotion.panelDuration(open: _docked),
            curve: WbMotion.panelCurve(open: _docked),
            width: _docked ? _shownWidth : 0,
            child: ClipRect(
              child: OverflowBox(
                alignment: Alignment.centerRight,
                minWidth: _shownWidth,
                maxWidth: _shownWidth,
                child: list,
              ),
            ),
          ),
          // The handle over the page's edge, its line alone beside it.
          Expanded(
            child: Stack(
              fit: StackFit.expand,
              children: [
                Positioned.fill(left: _docked ? 1 : 0, child: page),
                if (_docked)
                  Positioned(
                    left: 0,
                    top: 0,
                    bottom: 0,
                    child: _buildResizeHandle(),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
    return Stack(
      fit: StackFit.expand,
      children: [row, if (_dragging) _resizeCursorLayer],
    );
  }

  /// The list as a drawer over the page.
  Widget _buildNarrow() {
    return Stack(
      fit: StackFit.expand,
      children: [
        Positioned.fill(child: _buildPage(showToggle: true)),
        // Scrim: a click outside closes the drawer.
        Positioned.fill(
          child: IgnorePointer(
            ignoring: !_drawerOpen,
            child: GestureDetector(
              onTap: _closeDrawer,
              child: AnimatedOpacity(
                opacity: _drawerOpen ? 1 : 0,
                duration: WbMotion.panelDuration(open: _drawerOpen),
                curve: WbMotion.panelCurve(open: _drawerOpen),
                child: const ColoredBox(color: Color(0x66000000)),
              ),
            ),
          ),
        ),
        // Only the slide animates; the width follows the drag or the window
        // at once.
        ValueListenableBuilder(
          valueListenable: _width,
          builder: (context, _, list) => TweenAnimationBuilder<double>(
            tween: Tween(end: _drawerOpen ? 1 : 0),
            duration: WbMotion.panelDuration(open: _drawerOpen),
            curve: _drawerOpen ? WbMotion.emphasized : WbMotion.accelerate,
            onEnd: () {
              if (_drawerClosing) setState(() => _drawerClosing = false);
            },
            builder: (context, shown, child) => Positioned(
              top: 0,
              bottom: 0,
              left: -(_shownWidth + _handleWidth + 24) * (1 - shown),
              width: _shownWidth + _handleWidth,
              child: child!,
            ),
            child: list == null
                ? const SizedBox.shrink()
                : Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      SizedBox(width: _shownWidth, child: list),
                      _buildResizeHandle(),
                    ],
                  ),
          ),
          // Built once for the widths a drag goes through (see [_width]).
          child: _drawerOpen || _drawerClosing
              ? DecoratedBox(
                  decoration: BoxDecoration(
                    boxShadow: [
                      BoxShadow(
                        color: themeColors['widget.shadow'],
                        blurRadius: 24,
                      ),
                    ],
                  ),
                  child: _buildList(),
                )
              : null,
        ),
        if (_dragging) _resizeCursorLayer,
      ],
    );
  }

  /// While resizing, the pointer may be far from the border: the resize
  /// cursor everywhere, and no hover effects under it.
  static const _resizeCursorLayer = MouseRegion(
    cursor: SystemMouseCursors.resizeColumn,
  );

  void _endDrag() {
    _keptWidth = _shownWidth;
    setState(() {
      _dragging = false;
      _dragOrigin = null;
    });
  }

  /// The border between the list and the page, draggable to resize.
  Widget _buildResizeHandle() {
    return MouseRegion(
      cursor: SystemMouseCursors.resizeColumn,
      child: GestureDetector(
        // Its clicks stay its own (not the drawer's scrim, under it).
        behavior: HitTestBehavior.opaque,
        // From the press, so the border stays under the pointer.
        dragStartBehavior: DragStartBehavior.down,
        onHorizontalDragStart: (details) => setState(() {
          _dragging = true;
          _dragOrigin = (x: details.globalPosition.dx, width: _shownWidth);
        }),
        // Where the pointer is relative to where it was pressed: past the
        // min or max the border waits there.
        onHorizontalDragUpdate: (details) {
          final origin = _dragOrigin!;
          _width.value = (origin.width + details.globalPosition.dx - origin.x)
              .clamp(_minWidth, _maxWidth);
        },
        onHorizontalDragEnd: (_) => _endDrag(),
        onHorizontalDragCancel: _endDrag,
        // At rest the border line; dragged, as thick as the IDE's sashes.
        child: Container(
          width: _handleWidth,
          alignment: Alignment.centerLeft,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 100),
            width: _dragging ? IdeModernUI.gap : 1,
            color: _dragging ? IdeModernUI.sashHover : AppColors.partBorder,
          ),
        ),
      ),
    );
  }

  /// The sections whose name, keywords, or category heading match the search.
  bool _matches(SettingsCategory category, SettingsSection section) {
    final query = _search.text.trim().toLowerCase();
    return query.isEmpty ||
        label(context, section).toLowerCase().contains(query) ||
        section.name.toLowerCase().contains(query) ||
        keywords(context, section).toLowerCase().contains(query) ||
        categoryLabel(context, category).toLowerCase().contains(query);
  }

  void _toggleCategory(SettingsCategory category) => setState(() {
    if (!_keptCollapsed.remove(category)) {
      _keptCollapsed.add(category);
    }
  });

  Widget _nav(BuildContext context) {
    final l10n = context.l10n;
    final colors = themeColors;
    final searching = _search.text.trim().isNotEmpty;
    final groups = [
      for (final category in SettingsCategory.values)
        (
          category: category,
          sections: [
            for (final section in category.sections)
              if (_matches(category, section)) section,
          ],
        ),
    ].where((g) => g.sections.isNotEmpty).toList();
    final hide = SidebarIconButton(
      icon: Codicons.layoutSidebarLeft,
      tooltip: l10n.windowHideSidebar,
      command: _toggleCommand,
      onTap: _toggle,
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Under the traffic lights, the hide button on the right, as the
        // window's sidebar has it; under Windows' header, beside Back.
        if (!WindowControls.drawsHeader)
          TitleBarDoubleClick(
            child: SizedBox(
              height: AppMetrics.titleBarHeight,
              child: Row(
                children: [const Spacer(), hide, const SizedBox(width: 6)],
              ),
            ),
          ),
        Padding(
          padding: const EdgeInsets.fromLTRB(8, 6, 8, 0),
          child: Row(
            children: [
              Expanded(
                child: IdeBackButton(
                  label: l10n.settingsBack,
                  onTap: _close,
                  expand: true,
                ),
              ),
              if (WindowControls.drawsHeader) ...[
                const SizedBox(width: 4),
                hide,
              ],
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(8, 6, 8, 10),
          child: SizedBox(
            height: 29,
            child: TextField(
              controller: _search,
              style: TextStyle(
                color: SettingsColors.textPrimary,
                fontSize: 12.5,
              ),
              cursorColor: SettingsColors.textPrimary,
              cursorHeight: 14,
              decoration: InputDecoration(
                isDense: true,
                hintText: l10n.settingsSearch,
                hintStyle: TextStyle(
                  color: colors['input.placeholderForeground'],
                  fontSize: 12.5,
                ),
                prefixIcon: Icon(
                  Codicons.search,
                  size: 13.5,
                  color: SettingsColors.iconTertiary,
                ),
                prefixIconConstraints: const BoxConstraints(minWidth: 30),
                contentPadding: const EdgeInsets.symmetric(vertical: 7),
                filled: true,
                fillColor: SettingsColors.hover,
                enabledBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(Islands.rowRadius),
                  borderSide: BorderSide(
                    color: SettingsColors.stroke,
                    width: 0.75,
                  ),
                ),
                focusedBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(Islands.rowRadius),
                  borderSide: BorderSide(
                    color: colors['focusBorder'],
                    width: 1,
                  ),
                ),
              ),
            ),
          ),
        ),
        Expanded(
          child: SmoothScrolling(
            builder: (context, controller) => SingleChildScrollView(
              controller: controller,
              padding: const EdgeInsets.fromLTRB(8, 0, 8, 10),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (final (index, group) in groups.indexed) ...[
                    if (index > 0) const SizedBox(height: 10),
                    _NavGroupHeader(
                      label: categoryLabel(context, group.category),
                      count: group.sections.length,
                      hasSelected: group.sections.contains(_section),
                      collapsed:
                          !searching && _keptCollapsed.contains(group.category),
                      collapsible: !searching,
                      onToggle: () => _toggleCategory(group.category),
                    ),
                    if (searching || !_keptCollapsed.contains(group.category))
                      Container(
                        margin: const EdgeInsets.only(top: 3),
                        padding: const EdgeInsets.all(3),
                        decoration: BoxDecoration(
                          color: (themeColors.dark ? Colors.white : Colors.black)
                              .withValues(alpha: themeColors.dark ? 0.025 : 0.02),
                          borderRadius: BorderRadius.circular(9),
                          border: Border.all(
                            color: SettingsColors.stroke.withValues(alpha: 0.7),
                            width: 0.75,
                          ),
                        ),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            for (final (itemIndex, section)
                                in group.sections.indexed) ...[
                              if (itemIndex > 0) const SizedBox(height: 1),
                              _NavItem(
                                icon: icon(section),
                                label: label(context, section),
                                selected: section == _section,
                                onTap: () {
                                  show(section);
                                  _closeDrawer();
                                },
                              ),
                            ],
                          ],
                        ),
                      ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _NavGroupHeader extends StatefulWidget {
  const _NavGroupHeader({
    required this.label,
    required this.count,
    required this.hasSelected,
    required this.collapsed,
    required this.collapsible,
    required this.onToggle,
  });

  final String label;
  final int count;
  final bool hasSelected;
  final bool collapsed;
  final bool collapsible;
  final VoidCallback onToggle;

  @override
  State<_NavGroupHeader> createState() => _NavGroupHeaderState();
}

class _NavGroupHeaderState extends State<_NavGroupHeader> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final active = _hover && widget.collapsible;
    final header = Container(
      height: 24,
      padding: const EdgeInsets.symmetric(horizontal: 8),
      decoration: BoxDecoration(
        color: active ? SettingsColors.hover : Colors.transparent,
        borderRadius: BorderRadius.circular(6),
      ),
      child: Row(
        children: [
          if (widget.collapsible) ...[
            Icon(
              widget.collapsed ? Codicons.chevronRight : Codicons.chevronDown,
              size: 11,
              color: active || widget.collapsed
                  ? SettingsColors.textSecondary
                  : SettingsColors.iconTertiary.withValues(alpha: 0.75),
            ),
            const SizedBox(width: 5),
          ],
          Expanded(
            child: Text(
              widget.label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: active
                    ? SettingsColors.textPrimary
                    : SettingsColors.textTertiary,
                fontSize: 11.5,
                fontWeight: FontWeight.w600,
                letterSpacing: 0.25,
                height: 1.2,
              ),
            ),
          ),
          if (widget.collapsed) ...[
            if (widget.hasSelected) ...[
              Container(
                width: 5,
                height: 5,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: AppColors.claude.withValues(alpha: 0.9),
                ),
              ),
              const SizedBox(width: 5),
            ],
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 5.5, vertical: 1),
              decoration: BoxDecoration(
                color: SettingsColors.hover,
                borderRadius: BorderRadius.circular(6),
                border: Border.all(
                  color: SettingsColors.stroke.withValues(alpha: 0.7),
                  width: 0.75,
                ),
              ),
              child: Text(
                '${widget.count}',
                style: TextStyle(
                  color: SettingsColors.textTertiary,
                  fontSize: 10,
                  fontWeight: FontWeight.w500,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ),
          ],
        ],
      ),
    );
    return MouseRegion(
      cursor: widget.collapsible
          ? SystemMouseCursors.click
          : SystemMouseCursors.basic,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.collapsible ? widget.onToggle : null,
        child: header,
      ),
    );
  }
}

class _NavItem extends StatefulWidget {
  const _NavItem({
    required this.icon,
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  State<_NavItem> createState() => _NavItemState();
}

class _NavItemState extends State<_NavItem> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final selected = widget.selected;
    final dark = themeColors.dark;
    final activeBg = (dark ? Colors.white : Colors.black).withValues(
      alpha: dark ? 0.08 : 0.055,
    );
    return Semantics(
      button: true,
      selected: selected,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: widget.onTap,
          child: Stack(
            children: [
              Container(
                height: 28,
                padding: const EdgeInsets.symmetric(horizontal: 8),
                decoration: BoxDecoration(
                  color: selected
                      ? activeBg
                      : (_hover ? SettingsColors.hover : null),
                  borderRadius: BorderRadius.circular(6),
                  border: selected
                      ? Border.all(
                          color: SettingsColors.stroke.withValues(alpha: 0.65),
                          width: 0.75,
                        )
                      : null,
                ),
                child: Row(
                  children: [
                    AppIcon(
                      widget.icon,
                      size: 14.5,
                      color: selected
                          ? AppColors.claude.withValues(alpha: 0.95)
                          : (_hover
                                ? SettingsColors.textSecondary
                                : SettingsColors.iconTertiary),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        widget.label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: selected
                              ? SettingsColors.textPrimary
                              : (_hover
                                    ? SettingsColors.textPrimary
                                    : SettingsColors.textSecondary),
                          fontSize: 12.8,
                          fontWeight: selected
                              ? FontWeight.w600
                              : FontWeight.normal,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              if (selected)
                Positioned(
                  left: 2.5,
                  top: 6,
                  bottom: 6,
                  width: 2.5,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: AppColors.claude.withValues(alpha: 0.9),
                      borderRadius: BorderRadius.circular(1.5),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
