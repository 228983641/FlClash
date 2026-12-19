import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/smart_anchor.dart';
import 'package:fl_clash/smart_anchor/models/service_toggle_config.dart';
import 'package:fl_clash/smart_anchor/services/profile_wiring.dart';
import 'package:fl_clash/smart_anchor/services/route_rank_snapshot.dart';
import 'package:fl_clash/smart_anchor/services/route_recovery_policy.dart';
import 'package:flutter/foundation.dart' show mapEquals;
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

bool _isControl(Proxy proxy) =>
    const {
      'DIRECT',
      'REJECT',
      'REJECT-DROP',
      'PASS',
      'COMPATIBLE',
    }.contains(proxy.name) ||
    GroupTypeExtension.getGroupType(proxy.type) != null;

String routeTypePreferenceLabel(
  RouteTypePreference value, {
  required bool zh,
}) => switch (value) {
  RouteTypePreference.all => zh ? '全部显示' : 'Show all',
  RouteTypePreference.residential => zh ? '只显示家宽' : 'Residential only',
  RouteTypePreference.datacenter => zh ? '只显示机房' : 'Datacenter only',
};

class ProxyRouteProjection {
  const ProxyRouteProjection({
    required this.group,
    required this.rows,
    required this.recommended,
    required this.activeExcluded,
    required this.noVerifiedMatch,
    required this.waitingForNetwork,
  });

  final Group group;
  final Map<String, RouteRankRow> rows;
  final bool recommended;
  final bool activeExcluded;
  final bool noVerifiedMatch;
  final bool waitingForNetwork;

  @override
  bool operator ==(Object other) =>
      other is ProxyRouteProjection &&
      group == other.group &&
      recommended == other.recommended &&
      activeExcluded == other.activeExcluded &&
      noVerifiedMatch == other.noVerifiedMatch &&
      waitingForNetwork == other.waitingForNetwork &&
      mapEquals(rows, other.rows);

  @override
  int get hashCode => Object.hash(
    group,
    recommended,
    activeExcluded,
    noVerifiedMatch,
    waitingForNetwork,
    Object.hashAllUnordered(
      rows.entries.map((entry) => Object.hash(entry.key, entry.value)),
    ),
  );

  String? statusNotice(BuildContext context) {
    final zh = context.appLocalizations.localeName.startsWith('zh');
    final messages = [
      if (activeExcluded)
        zh ? '当前仍在使用原节点，不符合此筛选' : 'Current route kept; outside this filter',
      if (noVerifiedMatch)
        zh ? '暂无已核验、符合筛选的节点' : 'No verified nodes match this filter',
      if (waitingForNetwork)
        zh
            ? '未确认网络可用，保持当前节点'
            : 'Network availability unconfirmed; keeping the current route',
    ];
    return messages.isEmpty ? null : messages.join(' · ');
  }

  String? notice(BuildContext context) {
    final zh = context.appLocalizations.localeName.startsWith('zh');
    final status = statusNotice(context);
    if (status != null) return status;
    if (!recommended || rows.isEmpty) return null;
    return zh
        ? '推荐顺序用于后续故障恢复；距离按当前列表上一项计算'
        : 'Recommendation order guides future recovery; distances are to the previous row';
  }
}

/// Consume the one policy ranking. UI search contributes a visibility subset
/// only; a previous optional name/delay sort must not change ranked tie order.
ProxyRouteProjection projectProxyRoutes(
  WidgetRef ref,
  Group group, {
  required Group? originalGroup,
  required SmartAnchorInput input,
  required int? profileId,
}) {
  final anchor = ref.read(smartAnchorProvider.notifier);
  final serviceId =
      effectiveSmartServices(input)
          .where((service) => smartGroupName(service) == group.name)
          .firstOrNull
          ?.serviceId ??
      '';
  final recommended = serviceId.isNotEmpty;
  final filter = input.routeTypePreferenceFor(profileId);
  final original = originalGroup ?? group;
  final visible = {for (final item in group.all) item.name: item};
  final orderedLeaves = <String>{
    for (final item in original.all)
      if (recommended && visible.containsKey(item.name) && !_isControl(item))
        item.name,
    for (final item in group.all)
      if (!_isControl(item)) item.name,
  };
  final primaryName = original.all
      .where((item) => item.name == original.now && !_isControl(item))
      .firstOrNull
      ?.name;
  final rows = anchor.routeRankSnapshot(
    serviceId: serviceId,
    primaryName: primaryName,
    routeNames: orderedLeaves,
    preserveOrder: !recommended,
  );
  final activeExcluded =
      filter != RouteTypePreference.all &&
      primaryName != null &&
      anchor
          .routeRankSnapshot(
            serviceId: serviceId,
            primaryName: primaryName,
            routeNames: [primaryName],
          )
          .isEmpty;
  final renderedNames = {for (final row in rows) row.name};
  final rowByName = {
    for (final row in rows)
      if (recommended ||
          row.type != VerifiedRouteType.unknown ||
          (row.city?.isNotEmpty ?? false) ||
          (row.adminRegion?.isNotEmpty ?? false) ||
          (row.countryCode?.isNotEmpty ?? false) ||
          row.latencyMs != null ||
          row.successRate != null)
        row.name: row,
  };
  return ProxyRouteProjection(
    group: group.copyWith(
      all: [
        if (recommended) ...[
          for (final row in rows)
            if (visible[row.name] case final Proxy item) item,
          for (final item in group.all)
            if (_isControl(item)) item,
        ] else
          for (final item in group.all)
            if (_isControl(item) || renderedNames.contains(item.name)) item,
      ],
    ),
    rows: rowByName,
    recommended: recommended,
    activeExcluded: activeExcluded,
    noVerifiedMatch:
        filter != RouteTypePreference.all &&
        orderedLeaves.isNotEmpty &&
        rows.isEmpty,
    waitingForNetwork:
        serviceId.isNotEmpty &&
        anchor.routeRecoveryWaitingForNetwork(serviceId, primaryName),
  );
}

String routeRowDetail(
  RouteRankRow row, {
  required bool zh,
  bool first = false,
}) {
  final parts = <String>{};
  for (final part in [row.city, row.adminRegion, row.countryCode]) {
    if (part != null && part.trim().isNotEmpty) parts.add(part.trim());
  }
  final place = parts.isEmpty
      ? (zh ? '地区未知' : 'Location unknown')
      : parts.join(' / ');
  final distance = row.distanceFromPreviousKm;
  final previous = first
      ? (zh ? '无上一项' : 'No previous row')
      : distance == null || !distance.isFinite || distance < 0
      ? (zh ? '距上一项未知' : 'Previous-row distance unknown')
      : '${zh ? '距上一项' : 'From previous'} ${distance.toStringAsFixed(distance >= 100 ? 0 : 1)} km';
  final classification = switch (row.type) {
    VerifiedRouteType.residential => zh ? '家宽' : 'Residential',
    VerifiedRouteType.datacenter => zh ? '机房' : 'Datacenter',
    VerifiedRouteType.other => zh ? '其他类型' : 'Other type',
    VerifiedRouteType.unknown => zh ? '类型未知' : 'Type unknown',
  };
  final latency = row.latencyMs;
  return [
    place,
    previous,
    classification,
    if (latency != null) '${zh ? '服务探测延迟' : 'Service probe'} $latency ms',
  ].join(' · ');
}
