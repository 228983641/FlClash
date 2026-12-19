import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/core/service_probe.dart';
import 'package:fl_clash/providers/service_status.dart';
import 'package:fl_clash/ui/icons/icons.dart';
import 'package:fl_clash/views/dashboard/layout.dart';
import 'package:fl_clash/views/dashboard/style.dart';
import 'package:fl_clash/widgets/widgets.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'card.dart';
import 'service_status_badge.dart';
import 'service_status_sheet.dart';

class ServiceStatusCard extends ConsumerStatefulWidget {
  const ServiceStatusCard({super.key, this.columns = 2});

  final int columns;

  @override
  ConsumerState<ServiceStatusCard> createState() => _ServiceStatusCardState();
}

class _ServiceStatusCardState extends ConsumerState<ServiceStatusCard> {
  late final ServiceStatus _services;
  Set<ServiceTarget> _shown = const {};
  Set<ServiceTarget> _watched = const {};
  int? _shownCount;
  var _syncScheduled = false;

  @override
  void initState() {
    super.initState();
    _services = ref.read(serviceStatusProvider.notifier);
  }

  @override
  void dispose() {
    for (final target in _watched) {
      _services.unwatch(target);
    }
    super.dispose();
  }

  void _syncShown(Set<ServiceTarget> shown, int count) {
    if (setEquals(shown, _shown) && count == _shownCount) return;
    _shown = shown;
    _shownCount = count;
    if (_syncScheduled) return;
    _syncScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _syncScheduled = false;
      if (!mounted) return;
      ref.read(shownServiceCountProvider.notifier).value = _shownCount!;
      final shown = _shown;
      for (final target in shown.difference(_watched)) {
        _services.watch(target);
      }
      for (final target in _watched.difference(shown)) {
        _services.unwatch(target);
      }
      _watched = shown;
    });
  }

  @override
  Widget build(BuildContext context) {
    final density = DashboardDensityScope.of(context);
    final mobile = !density.isDesktop;
    final appLocalizations = context.appLocalizations;
    // Both layouts show the first four in the configured order.
    const shownCount = 4;
    final stacked = widget.columns == 1;
    final enabled = ref.watch(enabledServiceTargetsProvider);
    final shown = enabled.take(shownCount).toList();
    _syncShown(shown.toSet(), shownCount);
    final state = ref.watch(serviceStatusProvider);
    final allStatuses = [
      for (final target in enabled)
        ServiceStatusEntry(target, state.entryOf(target)),
    ];
    final services = allStatuses.take(shownCount).toList();
    // A result already measured from Details still contributes to the
    // verdict, even when there is no open slot for its tile on the card.
    final problems = allStatuses.where((service) => service.abnormal).length;
    final verdict = problems > 0
        ? DashboardChip(
            label: appLocalizations.serviceAbnormalCount(problems),
            tone: DashboardChipTone.warn,
          )
        : allStatuses.isNotEmpty &&
              allStatuses.every((service) => service.check != null)
        ? DashboardChip(
            label: appLocalizations.serviceAllAvailable,
            tone: DashboardChipTone.ok,
          )
        : null;
    Future<void> openSheet() => showServiceStatusSheet(context);
    final scale = DashboardDensityScope.scaleOf(context);
    final grid = _ServiceGrid(
      services: services,
      columns: widget.columns,
      fill: !mobile,
      cellHeight:
          (mobile
              ? 44
              : density.isCompact
              ? 40
              : 46) *
          scale,
      gap: density.isCompact ? 6 : 8,
    );
    return DashboardCard(
      semanticLabel: appLocalizations.serviceStatus,
      onTap: mobile ? openSheet : null,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: mobile ? MainAxisSize.min : MainAxisSize.max,
        children: [
          DashboardCardHeader(
            glyph: AppGlyphs.radar,
            title: appLocalizations.serviceStatus,
            chevron: mobile,
            trailing: [
              if (!stacked) ?verdict,
              if (stacked && problems > 0)
                Tooltip(
                  message: appLocalizations.serviceAbnormalCount(problems),
                  child: DashboardChip(
                    label: '$problems',
                    tone: DashboardChipTone.warn,
                  ),
                ),
              if (!mobile)
                Transform.translate(
                  offset: const Offset(8, 0),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (!stacked)
                        _CheckAllButton(
                          loading: shown.any(state.isLoading),
                          onPressed: () => _services.refresh(shown),
                        ),
                      DashboardIconButton(
                        glyph: AppGlyphs.chevronForward,
                        tooltip: appLocalizations.serviceStatus,
                        onPressed: openSheet,
                      ),
                    ],
                  ),
                ),
            ],
          ),
          if (mobile || !stacked) ...[
            if (mobile) const SizedBox(height: 12) else const Spacer(),
            grid,
          ] else
            Expanded(
              child: LayoutBuilder(
                builder: (context, constraints) {
                  final gap = 3 * scale;
                  final rowCount = services.length;
                  final gaps = rowCount > 1 ? (rowCount - 1) * gap : 0.0;
                  final available = rowCount == 0
                      ? 0.0
                      : (constraints.maxHeight - gaps) / rowCount;
                  // Four readable rows fit the normal fixed-height layout.
                  // At extreme zoom keep minimum readable rows and scroll.
                  final height = available
                      .clamp(24 * scale, 46 * scale)
                      .toDouble();
                  return SingleChildScrollView(
                    primary: false,
                    child: _ServiceGrid(
                      services: services,
                      columns: 1,
                      fill: false,
                      cellHeight: height,
                      gap: gap,
                      concise: true,
                    ),
                  );
                },
              ),
            ),
        ],
      ),
    );
  }
}

class _ServiceGrid extends StatelessWidget {
  const _ServiceGrid({
    required this.services,
    required this.columns,
    required this.fill,
    required this.cellHeight,
    required this.gap,
    this.concise = false,
  });

  final List<ServiceStatusEntry> services;
  final int columns;

  /// Holds two rows on a fixed-height card, a single row growing into tiles.
  final bool fill;
  final double cellHeight;
  final double gap;
  final bool concise;

  @override
  Widget build(BuildContext context) {
    if (fill && services.length <= columns) {
      return SizedBox(
        height: cellHeight * 2 + gap,
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: gap,
          children: [
            for (final service in services)
              Expanded(
                child: _ServiceCell(
                  service: service,
                  height: cellHeight,
                  tile: true,
                ),
              ),
          ],
        ),
      );
    }
    return Column(
      mainAxisSize: MainAxisSize.min,
      spacing: gap,
      children: [
        for (var start = 0; start < services.length; start += columns)
          Row(
            spacing: gap,
            children: [
              for (final service in services.skip(start).take(columns))
                Expanded(
                  child: _ServiceCell(
                    service: service,
                    height: cellHeight,
                    concise: concise,
                  ),
                ),
            ],
          ),
      ],
    );
  }
}

class _ServiceCell extends StatelessWidget {
  const _ServiceCell({
    required this.service,
    required this.height,
    this.tile = false,
    this.concise = false,
  });

  static const _inset = 7.0;

  // Lines the text up with the 12 a cell keeps clear at its end.
  static const _tileText = EdgeInsetsDirectional.fromSTEB(5, 0, 5, 3);

  final ServiceStatusEntry service;
  final double height;

  final bool tile;
  final bool concise;

  @override
  Widget build(BuildContext context) {
    final (label, color) = service.statusOf(context);
    final status = AppTextStyle.caption1
        .of(context, emphasized: true)
        .toTabular
        .copyWith(color: color);
    final badge = ServiceBadge(
      target: service.target,
      size: height - _inset * 2,
      radius: DashboardCorner.tab - _inset,
      color: DashboardColors.of(context).card,
      ink: context.colorScheme.onSurfaceVariant,
      dot: service.dotOf(context),
    );
    final text = ExcludeSemantics(
      child: service.loading
          ? SkeletonText(width: 44, style: status)
          : Text(
              label,
              maxLines: concise ? 1 : 2,
              overflow: TextOverflow.ellipsis,
              style: status,
            ),
    );
    return Semantics(
      label: service.target.label,
      value: label,
      liveRegion: true,
      child: Tooltip(
        message: '${service.target.label}\n$label',
        excludeFromSemantics: true,
        child: tile
            ? DashboardBlock(
                radius: DashboardCorner.tab,
                padding: const EdgeInsets.all(_inset),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    badge,
                    Padding(padding: _tileText, child: text),
                  ],
                ),
              )
            : SizedBox(
                height: height,
                child: DashboardBlock(
                  radius: DashboardCorner.tab,
                  padding: const EdgeInsetsDirectional.fromSTEB(
                    _inset,
                    0,
                    12,
                    0,
                  ),
                  child: Row(
                    spacing: 8,
                    children: [
                      badge,
                      if (concise)
                        Expanded(
                          flex: 3,
                          child: ExcludeSemantics(
                            child: Text(
                              service.target.label,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: DashboardText.label(context),
                            ),
                          ),
                        ),
                      Expanded(flex: concise ? 4 : 1, child: text),
                    ],
                  ),
                ),
              ),
      ),
    );
  }
}

class _CheckAllButton extends StatelessWidget {
  const _CheckAllButton({required this.loading, required this.onPressed});

  final bool loading;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    if (loading) {
      return const SizedBox.square(
        dimension: 32,
        child: Center(child: ActivityIndicator(size: 18)),
      );
    }
    return DashboardIconButton(
      glyph: AppGlyphs.bolt,
      tooltip: context.appLocalizations.serviceCheckAll,
      onPressed: onPressed,
    );
  }
}
