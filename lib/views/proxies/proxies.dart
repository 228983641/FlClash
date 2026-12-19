import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/providers.dart';
import 'package:fl_clash/providers/smart_anchor.dart';
import 'package:fl_clash/smart_anchor/services/route_recovery_policy.dart';
import 'package:fl_clash/ui/icons/icons.dart';
import 'package:fl_clash/views/proxies/list.dart';
import 'package:fl_clash/widgets/widgets.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'route_policy_ui.dart';
import 'tab.dart';

class ProxiesView extends ConsumerStatefulWidget {
  const ProxiesView({super.key, this.picker = false});

  /// Leaves the bar only its search and delay test, for picking a proxy from a
  /// sheet.
  final bool picker;

  @override
  ConsumerState<ProxiesView> createState() => _ProxiesViewState();
}

class _ProxiesViewState extends ConsumerState<ProxiesView> {
  final GlobalKey<ProxiesTabViewState> _proxiesTabKey = GlobalKey();

  // The same instance on every build, so the bar changing with the current
  // group or its delay test leaves the page alone.
  late final _tabView = ProxiesTabView(key: _proxiesTabKey);
  bool _isTab = false;

  void _updateStyle(
    ProxiesStyleProps Function(ProxiesStyleProps state) update,
  ) {
    ref.read(proxiesStyleSettingProvider.notifier).update(update);
  }

  List<PopupMenuItem> _buildMenuItems(
    BuildContext context,
    ProxiesStyleProps style,
    IconButtonData? delayAction,
  ) {
    final appLocalizations = context.appLocalizations;
    return [
      if (delayAction != null)
        PopupMenuItem(
          glyph: delayAction.glyph,
          label: appLocalizations.delayTest,
          onPressed: delayAction.isLoading ? null : delayAction.onPressed,
        ),
      _optionsMenuItem(
        glyph: AppGlyphs.appsList,
        label: appLocalizations.style,
        section: const PopupMenuSection(),
        options: ProxiesType.values,
        value: style.type,
        textOf: (type) => type.label,
        onSelected: (type) =>
            _updateStyle((state) => state.copyWith(type: type)),
      ),
      _optionsMenuItem(
        glyph: AppGlyphs.dashboard,
        label: appLocalizations.layout,
        options: ProxiesLayout.values,
        value: style.layout,
        textOf: (layout) => switch (layout) {
          ProxiesLayout.tight => appLocalizations.tight,
          ProxiesLayout.standard => appLocalizations.standard,
          ProxiesLayout.loose => appLocalizations.loose,
        },
        onSelected: (layout) =>
            _updateStyle((state) => state.copyWith(layout: layout)),
      ),
      _optionsMenuItem(
        glyph: AppGlyphs.textSize,
        label: appLocalizations.size,
        options: ProxyCardType.values,
        value: style.cardType,
        textOf: (type) => type.label,
        onSelected: (type) =>
            _updateStyle((state) => state.copyWith(cardType: type)),
      ),
      if (style.type == ProxiesType.list)
        _optionsMenuItem(
          glyph: AppGlyphs.iconTile,
          label: appLocalizations.iconStyle,
          options: ProxiesIconStyle.values,
          value: style.iconStyle,
          textOf: (iconStyle) => switch (iconStyle) {
            ProxiesIconStyle.filled => appLocalizations.iconStyleFilled,
            ProxiesIconStyle.plain => appLocalizations.iconStylePlain,
            ProxiesIconStyle.hidden => appLocalizations.iconStyleHidden,
          },
          onSelected: (iconStyle) =>
              _updateStyle((state) => state.copyWith(iconStyle: iconStyle)),
        ),
      PopupMenuItem(
        glyph: AppGlyphs.eyeOff,
        label: appLocalizations.hideTimeoutProxies,
        checked: style.hideTimeoutProxies,
        section: const PopupMenuSection(),
        onPressed: () => _updateStyle(
          (state) =>
              state.copyWith(hideTimeoutProxies: !state.hideTimeoutProxies),
        ),
      ),
    ];
  }

  IconButtonData? _buildDelayAction() {
    if (!_isTab) {
      return null;
    }
    final isDelayTesting = ref.watch(currentGroupDelayTestingProvider);
    return IconButtonData(
      glyph: AppGlyphs.bolt,
      onPressed: () {
        _proxiesTabKey.currentState?.delayTestCurrentGroup();
      },
      tooltip: context.appLocalizations.delayTest,
      isLoading: isDelayTesting,
    );
  }

  String _nodeTypeLabel(BuildContext context) =>
      context.appLocalizations.localeName.startsWith('zh')
      ? '节点类型'
      : 'Node type';

  Future<void> _showRouteType(
    BuildContext context,
    RouteTypePreference selected,
  ) {
    final zh = context.appLocalizations.localeName.startsWith('zh');
    return showSheet(
      context: context,
      builder: (sheetContext) => Scaffold(
        title: _nodeTypeLabel(sheetContext),
        body: ListView(
          padding: EdgeInsetsDirectional.fromSTEB(
            16,
            sheetContext.contentTopPadding,
            16,
            16 + sheetContext.bottomInset,
          ),
          children: [
            generateSection(
              title: zh ? '当前配置的筛选' : 'Filter for this profile',
              items: [
                for (final value in RouteTypePreference.values)
                  DecorationListItem(
                    title: Text(routeTypePreferenceLabel(value, zh: zh)),
                    trailing: value == selected
                        ? const GlyphIcon(AppGlyphs.check)
                        : null,
                    onPressed: () {
                      if (!context.mounted) return;
                      ref
                          .read(smartAnchorProvider.notifier)
                          .setRouteTypePreference(value);
                      Navigator.of(sheetContext).pop();
                    },
                  ),
              ],
              footer: zh
                  ? '推荐顺序用于后续故障恢复，筛选不会切断当前连接。'
                  : 'Recommendation order applies to future recovery. Filtering does not change the current route.',
            ),
          ],
        ),
      ),
    );
  }

  void _onSearch(String value) {
    ref.read(queryProvider(QueryTag.proxies).notifier).value = value;
  }

  @override
  void initState() {
    super.initState();
    ref.listenManual(
      proxiesStyleSettingProvider.select(
        (state) => state.type == ProxiesType.tab,
      ),
      (prev, next) {
        if (prev != next) {
          setState(() {
            _isTab = next;
          });
        }
      },
      fireImmediately: true,
    );
  }

  @override
  Widget build(BuildContext context) {
    final style = ref.watch(proxiesStyleSettingProvider);
    final profileId = ref.watch(currentProfileIdProvider);
    final routeType = ref.watch(
      smartAnchorProvider.select(
        (input) => input.routeTypePreferenceFor(profileId),
      ),
    );
    final isLoading = ref.watch(loadingProvider(LoadingTag.proxies));
    final isInit = ref.watch(initProvider);
    final isUnlisted =
        !isInit &&
        ref.watch(
          currentGroupsStateProvider.select((state) => state.value.isEmpty),
        );
    final picker = widget.picker;
    final delayAction = _buildDelayAction();
    final primaryAction = picker
        ? delayAction
        : IconButtonData(
            glyph: AppGlyphs.filter,
            tooltip: _nodeTypeLabel(context),
            onPressed: () => _showRouteType(context, routeType),
          );
    return Scaffold(
      isLoading: isLoading || !isInit,
      resizeToAvoidBottomInset: false,
      primaryAction: primaryAction,
      searchActions: [?delayAction],
      iconActions: [
        if (_isTab && !picker)
          IconButtonData(
            glyph: AppGlyphs.locate,
            onPressed: () {
              _proxiesTabKey.currentState?.scrollToGroupSelected();
            },
            tooltip: context.appLocalizations.scrollToSelected,
          ),
      ],
      menuItems: picker
          ? const []
          : _buildMenuItems(context, style, delayAction),
      title: context.appLocalizations.proxies,
      searchState: AppBarSearchState(onSearch: _onSearch),
      body: switch (style.type) {
        _ when isUnlisted => const SizedBox.shrink(),
        ProxiesType.tab => _tabView,
        ProxiesType.list => const ProxiesListView(),
      },
    );
  }
}

PopupMenuItem _optionsMenuItem<T>({
  required Glyph glyph,
  required String label,
  required List<T> options,
  required T value,
  required String Function(T option) textOf,
  required ValueSetter<T> onSelected,
  PopupMenuSection? section,
}) {
  return PopupMenuItem(
    glyph: glyph,
    label: label,
    section: section,
    subItems: [
      for (final option in options)
        PopupMenuItem(
          label: textOf(option),
          checked: option == value,
          onPressed: () => onSelected(option),
        ),
    ],
  );
}
