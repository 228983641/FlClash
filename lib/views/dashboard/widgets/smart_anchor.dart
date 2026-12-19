import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/l10n/l10n.dart';
import 'package:flutter/rendering.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/providers.dart';
import 'package:fl_clash/providers/smart_anchor.dart';
import 'package:fl_clash/smart_anchor/models/anchor_path.dart';
import 'package:fl_clash/smart_anchor/models/node_metadata.dart';
import 'package:fl_clash/smart_anchor/models/service_anchor.dart';
import 'package:fl_clash/smart_anchor/models/service_group.dart';
import 'package:fl_clash/smart_anchor/models/service_toggle_config.dart';
import 'package:fl_clash/smart_anchor/models/switch_event.dart';
import 'package:fl_clash/smart_anchor/services/profile_wiring.dart';
import 'package:fl_clash/smart_anchor/services/scoring_engine.dart';
import 'package:fl_clash/smart_anchor/services/subscription_merger.dart';
import 'package:fl_clash/ui/icons/icons.dart';
import 'package:fl_clash/views/smart_anchor.dart';
import 'package:fl_clash/views/smart_anchor_globe.dart';
import 'package:fl_clash/widgets/widgets.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'card.dart';

bool _zh(BuildContext context) =>
    context.appLocalizations.localeName.startsWith('zh');

String smartAnchorHubTitle(BuildContext context) =>
    _zh(context) ? '智能锚点 · 节点路径' : 'Smart anchor · Node path';

Future<void> _showSmartAnchorDetail(BuildContext context, {String? serviceId}) {
  return showSheet(
    context: context,
    builder: (_) => SmartAnchorDetailView(initialServiceId: serviceId),
  );
}

class SmartAnchorCard extends ConsumerWidget {
  const SmartAnchorCard({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final appLocalizations = context.appLocalizations;
    final input = ref.watch(smartAnchorProvider);
    final services = effectiveSmartServices(input);
    final enabled = services.where((service) => service.isEnabled).toList();
    final chosen =
        enabled
            .where(
              (service) => input.paths[service.serviceId]?.isNotEmpty == true,
            )
            .firstOrNull ??
        enabled.firstOrNull;
    final lastPath = input.paths[chosen?.serviceId]?.lastOrNull;
    final latestPathText = lastPath == null
        ? (_zh(context) ? '暂无历史路径' : 'No path history')
        : '${_zh(context) ? '上次记录' : 'Last recorded'}: '
              '${lastPath.placeLabel} · ${_hhmm(lastPath.recordedAt)}';
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    SwitchEvent? lastEvent;
    var frozen = false;
    for (final service in enabled) {
      final events = input.switchEvents[service.serviceId] ?? const [];
      if (events.isEmpty) {
        continue;
      }
      if (isSwitchFrozen(events, nowMs)) {
        frozen = true;
      }
      final last = events.last;
      if (lastEvent == null || last.switchedAt > lastEvent.switchedAt) {
        lastEvent = last;
      }
    }
    return DashboardCard(
      semanticLabel: smartAnchorHubTitle(context),
      onTap: () =>
          _showSmartAnchorDetail(context, serviceId: chosen?.serviceId),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          DashboardCardHeader(
            glyph: AppGlyphs.verified,
            title: smartAnchorHubTitle(context),
            chevron: true,
          ),
          const SizedBox(height: 12),
          Text(
            enabled.isEmpty
                ? appLocalizations.turnOff
                : '${enabled.length} ${appLocalizations.smartAnchorServices}',
            style: AppTextStyle.subheadline.of(context),
          ),
          const SizedBox(height: 6),
          Text(
            latestPathText,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: AppTextStyle.footnote.of(context),
          ),
          if (lastEvent != null) ...[
            const SizedBox(height: 6),
            Text(
              '${appLocalizations.smartAnchorLastSwitch}: '
              '${lastEvent.fromProxy} → ${lastEvent.toProxy} '
              '(${_switchReasonLabel(appLocalizations, lastEvent.reason)} '
              '${_hhmm(lastEvent.switchedAt)})',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: AppTextStyle.footnote.of(context),
            ),
          ],
          if (frozen) ...[
            const SizedBox(height: 6),
            Text(
              appLocalizations.smartAnchorSwitchFrozen,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: AppTextStyle.footnote.of(context, emphasized: true),
            ),
          ],
        ],
      ),
    );
  }
}

String _hhmm(int ms) {
  final time = DateTime.fromMillisecondsSinceEpoch(ms);
  return '${time.hour.toString().padLeft(2, '0')}:'
      '${time.minute.toString().padLeft(2, '0')}';
}

String _switchReasonLabel(AppLocalizations appLocalizations, String reason) {
  switch (reason) {
    case 'regionBlocked':
      return appLocalizations.smartAnchorReasonRegionBlocked;
    case 'networkFailed':
      return appLocalizations.smartAnchorReasonNetworkFailed;
    case 'auto-failover':
    case 'auto-failover-unprobed':
      return appLocalizations.smartAnchorPathAuto;
    case 'lock-change':
      return appLocalizations.countryLock;
    default:
      return reason;
  }
}

class _RawMemberPath {
  const _RawMemberPath({
    required this.color,
    required this.points,
    required this.anchor,
    required this.anchorPlace,
  });

  final Color color;
  final List<AnchorPathPoint> points;
  final ({double lat, double lon})? anchor;
  final String? anchorPlace;
}

class _PathPainter extends CustomPainter {
  const _PathPainter({
    required this.members,
    required this.gridColor,
    required this.anchorColor,
    required this.bracketColor,
    required this.backgroundColor,
    required this.anchorTitle,
    required this.labelStyle,
    required this.labelStyleBold,
  });

  final List<_RawMemberPath> members;
  final Color gridColor;
  final Color anchorColor;
  final Color bracketColor;
  final Color backgroundColor;
  final String anchorTitle;
  final TextStyle labelStyle;
  final TextStyle labelStyleBold;

  double _niceStep(double span) {
    const steps = [5.0, 10.0, 15.0, 30.0, 45.0, 60.0, 90.0];
    for (final step in steps) {
      if (span / 4 <= step) {
        return step;
      }
    }
    return 90.0;
  }

  String _lonLabel(double lon) {
    final value = lon.abs();
    final text = value == value.roundToDouble()
        ? value.toInt().toString()
        : value.toStringAsFixed(1);
    return lon < 0 ? '$text°W' : '$text°E';
  }

  String _latLabel(double lat) {
    final value = lat.abs();
    final text = value == value.roundToDouble()
        ? value.toInt().toString()
        : value.toStringAsFixed(1);
    return lat < 0 ? '$text°S' : '$text°N';
  }

  void _drawLabel(
    Canvas canvas,
    String text,
    Offset offset, {
    bool bold = false,
  }) {
    final painter = TextPainter(
      text: TextSpan(text: text, style: bold ? labelStyleBold : labelStyle),
      textDirection: TextDirection.ltr,
    )..layout();
    canvas.drawRect(
      offset & painter.size,
      Paint()..color = backgroundColor.withValues(alpha: 0.7),
    );
    painter.paint(canvas, offset);
  }

  void _drawDashedLine(Canvas canvas, Offset from, Offset to, Paint paint) {
    const dash = 6.0;
    const gap = 4.0;
    final total = (to - from).distance;
    if (total == 0) {
      return;
    }
    var drawn = 0.0;
    while (drawn < total) {
      final start = from + (to - from) * (drawn / total);
      final endLength = math.min(drawn + dash, total);
      final end = from + (to - from) * (endLength / total);
      canvas.drawLine(start, end, paint);
      drawn += dash + gap;
    }
  }

  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawRect(Offset.zero & size, Paint()..color = backgroundColor);
    final lats = <double>[];
    final lons = <double>[];
    for (final member in members) {
      for (final point in member.points) {
        lats.add(point.latitude);
        lons.add(point.longitude);
      }
      if (member.anchor != null) {
        lats.add(member.anchor!.lat);
        lons.add(member.anchor!.lon);
      }
    }
    if (lats.isEmpty) {
      return;
    }
    var minLat = lats.reduce(math.min);
    var maxLat = lats.reduce(math.max);
    var minLon = lons.reduce(math.min);
    var maxLon = lons.reduce(math.max);
    if (maxLat - minLat < 10) {
      final mid = (minLat + maxLat) / 2;
      minLat = mid - 5;
      maxLat = mid + 5;
    }
    if (maxLon - minLon < 10) {
      final mid = (minLon + maxLon) / 2;
      minLon = mid - 5;
      maxLon = mid + 5;
    }
    minLat -= 2;
    maxLat += 2;
    minLon -= 2;
    maxLon += 2;
    Offset project(double lat, double lon) {
      return Offset(
        (lon - minLon) / (maxLon - minLon) * size.width,
        size.height - (lat - minLat) / (maxLat - minLat) * size.height,
      );
    }

    final gridPaint = Paint()
      ..color = gridColor
      ..strokeWidth = 1;
    final lonStep = _niceStep(maxLon - minLon);
    var lon = (minLon / lonStep).ceil() * lonStep;
    while (lon <= maxLon) {
      final x = project(minLat, lon).dx;
      canvas.drawLine(Offset(x, 0), Offset(x, size.height), gridPaint);
      _drawLabel(canvas, _lonLabel(lon), Offset(x + 2, size.height - 12));
      lon += lonStep;
    }
    final latStep = _niceStep(maxLat - minLat);
    var lat = (minLat / latStep).ceil() * latStep;
    while (lat <= maxLat) {
      final y = project(lat, minLon).dy;
      canvas.drawLine(Offset(0, y), Offset(size.width, y), gridPaint);
      _drawLabel(canvas, _latLabel(lat), Offset(2, y + 2));
      lat += latStep;
    }
    final bracketPaint = Paint()
      ..color = bracketColor
      ..strokeWidth = 1.5
      ..style = PaintingStyle.stroke;
    const bracketLen = 14.0;
    const inset = 5.0;
    final corners = [
      (const Offset(inset, inset), const Offset(1, 1)),
      (Offset(size.width - inset, inset), const Offset(-1, 1)),
      (Offset(inset, size.height - inset), const Offset(1, -1)),
      (Offset(size.width - inset, size.height - inset), const Offset(-1, -1)),
    ];
    for (final (origin, direction) in corners) {
      final path = Path()
        ..moveTo(origin.dx + direction.dx * bracketLen, origin.dy)
        ..lineTo(origin.dx, origin.dy)
        ..lineTo(origin.dx, origin.dy + direction.dy * bracketLen);
      canvas.drawPath(path, bracketPaint);
    }
    final compassX = size.width - 20;
    const compassY = 20.0;
    canvas.drawPath(
      Path()
        ..moveTo(compassX, compassY - 7)
        ..lineTo(compassX - 5, compassY + 5)
        ..lineTo(compassX + 5, compassY + 5)
        ..close(),
      Paint()..color = bracketColor,
    );
    _drawLabel(canvas, 'N', Offset(compassX - 3, compassY + 7), bold: true);
    for (final member in members) {
      if (member.points.length > 1) {
        final path = Path();
        for (var i = 0; i < member.points.length; i++) {
          final offset = project(
            member.points[i].latitude,
            member.points[i].longitude,
          );
          if (i == 0) {
            path.moveTo(offset.dx, offset.dy);
          } else {
            path.lineTo(offset.dx, offset.dy);
          }
        }
        canvas.drawPath(
          path,
          Paint()
            ..color = member.color
            ..style = PaintingStyle.stroke
            ..strokeWidth = 2
            ..strokeJoin = StrokeJoin.round,
        );
      }
      if (member.anchor != null && member.points.isNotEmpty) {
        final anchorOffset = project(member.anchor!.lat, member.anchor!.lon);
        final last = member.points.last;
        final lastOffset = project(last.latitude, last.longitude);
        _drawDashedLine(
          canvas,
          anchorOffset,
          lastOffset,
          Paint()
            ..color = anchorColor.withValues(alpha: 0.55)
            ..strokeWidth = 1.5,
        );
      }
      for (var i = 0; i < member.points.length; i++) {
        final point = member.points[i];
        final offset = project(point.latitude, point.longitude);
        final isLast = i == member.points.length - 1;
        if (isLast) {
          canvas.drawCircle(
            offset,
            13,
            Paint()..color = member.color.withValues(alpha: 0.18),
          );
        }
        canvas.drawCircle(
          offset,
          isLast ? 6 : 3.5,
          Paint()..color = member.color,
        );
        if (isLast) {
          canvas.drawCircle(
            offset,
            9,
            Paint()
              ..color = member.color
              ..style = PaintingStyle.stroke
              ..strokeWidth = 1.5,
          );
          canvas.drawCircle(offset, 2, Paint()..color = backgroundColor);
          final labelX = offset.dx > size.width - 70
              ? offset.dx - 62
              : offset.dx + 10;
          _drawLabel(
            canvas,
            point.placeLabel,
            Offset(labelX, offset.dy - 16),
            bold: true,
          );
        }
      }
      if (member.anchor != null) {
        final offset = project(member.anchor!.lat, member.anchor!.lon);
        canvas.drawCircle(
          offset,
          15,
          Paint()..color = anchorColor.withValues(alpha: 0.18),
        );
        final diamond = Path()
          ..moveTo(offset.dx, offset.dy - 8)
          ..lineTo(offset.dx + 8, offset.dy)
          ..lineTo(offset.dx, offset.dy + 8)
          ..lineTo(offset.dx - 8, offset.dy)
          ..close();
        canvas.drawPath(diamond, Paint()..color = anchorColor);
        canvas.drawCircle(offset, 2.5, Paint()..color = backgroundColor);
        final label = member.anchorPlace == null
            ? anchorTitle
            : '$anchorTitle · ${member.anchorPlace}';
        final labelX = offset.dx > size.width - 90
            ? offset.dx - 84
            : offset.dx + 10;
        _drawLabel(canvas, label, Offset(labelX, offset.dy - 16), bold: true);
      }
    }
  }

  @override
  bool shouldRepaint(_PathPainter oldDelegate) => true;
}

class SmartAnchorDetailView extends ConsumerStatefulWidget {
  const SmartAnchorDetailView({super.key, this.initialServiceId});

  final String? initialServiceId;

  @override
  ConsumerState<SmartAnchorDetailView> createState() =>
      _SmartAnchorDetailViewState();
}

String _formatKm(double km) {
  if (km >= 100) {
    return '${km.round()} km';
  }
  return '${km.toStringAsFixed(1)} km';
}

class _SmartAnchorDetailViewState extends ConsumerState<SmartAnchorDetailView> {
  String? _selectedId;
  final _diagramKey = GlobalKey();

  Future<void> _exportDiagram() async {
    final boundary =
        _diagramKey.currentContext?.findRenderObject()
            as RenderRepaintBoundary?;
    if (boundary == null) {
      return;
    }
    final image = await boundary.toImage(pixelRatio: 3);
    final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
    final png = bytes?.buffer.asUint8List();
    if (png == null) {
      return;
    }
    await Picker().saveFile('smart-anchor-path.png', png);
  }

  void _setAnchor(String serviceId, NodeMetadataCache meta, String proxyName) {
    ref
        .read(smartAnchorProvider.notifier)
        .setAnchor(
          serviceId,
          ServiceAnchor(
            serviceTag: serviceId,
            countryCode: meta.countryCode,
            lastProxyName: proxyName,
            egressIp: meta.egressIp,
            subnet24: meta.egressIp.contains('.')
                ? meta.egressIp.split('.').take(3).join('.')
                : '',
            asn: meta.asn,
            isp: '',
            latitude: meta.latitude,
            longitude: meta.longitude,
            city: '',
            confirmedAt: DateTime.now().millisecondsSinceEpoch,
          ),
        );
  }

  @override
  Widget build(BuildContext context) {
    final appLocalizations = context.appLocalizations;
    final input = ref.watch(smartAnchorProvider);
    final groups = ref.watch(groupsProvider);
    final services = effectiveSmartServices(input);
    final serviceById = {
      for (final service in services) service.serviceId: service,
    };
    final entries = <({String id, String label, List<String> members})>[
      for (final group in defaultServiceGroups)
        (id: group.id, label: group.displayName, members: group.serviceIds),
      for (final service in services)
        if (groupForService(service.serviceId) == null)
          (
            id: 'custom:${service.serviceId}',
            label: service.displayName,
            members: [service.serviceId],
          ),
    ];
    final selected =
        entries.where((entry) => entry.id == _selectedId).firstOrNull ??
        entries
            .where((entry) => entry.members.contains(widget.initialServiceId))
            .firstOrNull ??
        entries
            .where(
              (entry) => entry.members.any(
                (member) => (input.paths[member] ?? const []).isNotEmpty,
              ),
            )
            .firstOrNull ??
        entries
            .where(
              (entry) => entry.members.any(
                (member) => serviceById[member]?.isEnabled == true,
              ),
            )
            .firstOrNull ??
        entries.firstOrNull;
    final palette = [
      context.colorScheme.primary,
      context.colorScheme.tertiary,
      context.colorScheme.error,
      context.colorScheme.secondary,
    ];
    final members = <_RawMemberPath>[];
    if (selected != null) {
      for (var i = 0; i < selected.members.length; i++) {
        final memberId = selected.members[i];
        final anchor = input.anchors[memberId];
        members.add(
          _RawMemberPath(
            color: palette[i % palette.length],
            points: input.paths[memberId] ?? const [],
            anchor:
                anchor == null ||
                    (anchor.latitude == 0 && anchor.longitude == 0)
                ? null
                : (lat: anchor.latitude, lon: anchor.longitude),
            anchorPlace: anchor == null
                ? null
                : anchor.city.isEmpty
                ? anchor.countryCode
                : anchor.city,
          ),
        );
      }
    }
    final hasPoints = members.any((member) => member.points.isNotEmpty);
    final recent = [
      for (final member in members)
        for (final point in member.points) point,
    ]..sort((a, b) => b.recordedAt.compareTo(a.recordedAt));
    String? backToAnchorGroup;
    String? backToAnchorProxy;
    String? setAnchorServiceId;
    NodeMetadataCache? setAnchorMeta;
    String? setAnchorProxy;
    if (selected != null) {
      for (final memberId in selected.members) {
        final group = groups.getGroup(
          smartGroupNameForId(memberId, serviceById),
        );
        final current = group?.now;
        final meta = current == null ? null : input.metadataByProxy[current];
        if (current != null && meta != null) {
          setAnchorServiceId = memberId;
          setAnchorMeta = meta;
          setAnchorProxy = current;
          break;
        }
      }
    }
    if (selected != null) {
      for (final memberId in selected.members) {
        final anchor = input.anchors[memberId];
        if (anchor == null) {
          continue;
        }
        final group = groups.getGroup(
          smartGroupNameForId(memberId, serviceById),
        );
        if (group == null) {
          continue;
        }
        if (group.all.any((proxy) => proxy.name == anchor.lastProxyName)) {
          backToAnchorGroup = group.name;
          backToAnchorProxy = anchor.lastProxyName;
          break;
        }
      }
    }
    final zh = _zh(context);
    final proxyRunning = ref.watch(isStartProvider);
    return Scaffold(
      title: smartAnchorHubTitle(context),
      body: ListView(
        padding: EdgeInsetsDirectional.fromSTEB(
          16,
          context.contentTopPadding,
          16,
          context.bottomInset + 16,
        ),
        children: [
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                for (final entry in entries)
                  Padding(
                    padding: const EdgeInsets.only(right: 6),
                    child: Chip(
                      label: entry.label,
                      selected: selected?.id == entry.id,
                      onPressed: () {
                        setState(() {
                          _selectedId = entry.id;
                        });
                      },
                    ),
                  ),
              ],
            ),
          ),
          if (selected != null) ...[
            const SizedBox(height: 18),
            generateSection(
              title: zh
                  ? '链路质量 · 最近匹配的服务探测'
                  : 'Link quality · Last matching service probe',
              items: [
                for (final memberId in selected.members)
                  Builder(
                    builder: (context) {
                      final group = groups.getGroup(
                        smartGroupNameForId(memberId, serviceById),
                      );
                      final node = group?.now;
                      final service = serviceById[memberId];
                      if (service?.isEnabled != true || !proxyRunning) {
                        return DecorationListItem(
                          title: Text(service?.displayName ?? memberId),
                          subtitle: Text(
                            zh
                                ? '未启用或代理已暂停'
                                : 'Service disabled or proxy stopped',
                          ),
                        );
                      }
                      final meta = node == null
                          ? null
                          : input.metadataByProxy[node];
                      final check = node == null
                          ? null
                          : input.accessByService[memberId]?[node];
                      final age = check == null
                          ? -1
                          : DateTime.now().millisecondsSinceEpoch -
                                check.checkedAt;
                      final matched =
                          check != null &&
                              check.borrowedFrom == null &&
                              check.serviceId == memberId &&
                              check.proxyName == node &&
                              check.egressIp.isNotEmpty &&
                              check.egressIp == meta?.egressIp &&
                              age >= 0 &&
                              age <= const Duration(minutes: 2).inMilliseconds
                          ? check
                          : null;
                      final verdict = matched == null
                          ? (zh ? '待验证，未确认当前出口' : 'Awaiting a matching probe')
                          : matched.isAccessible
                          ? (zh ? '上次探测可达' : 'Last probe reachable')
                          : (zh
                                ? '上次探测未确认可达'
                                : 'Last probe did not confirm reachability');
                      final summary = matched != null && node != null
                          ? ref
                                .read(smartAnchorProvider.notifier)
                                .linkQuality(memberId, node)
                          : null;
                      final rate = summary?.successRate;
                      final jitter = summary?.latencyVariationMs;
                      return DecorationListItem(
                        title: Text(service?.displayName ?? memberId),
                        subtitle: Text(
                          [
                            verdict,
                            if (matched != null) _hhmm(matched.checkedAt),
                            if (summary != null)
                              rate == null
                                  ? (zh
                                        ? '样本不足（${summary.samples}/3）'
                                        : 'Insufficient samples (${summary.samples}/3)')
                                  : (zh
                                        ? '近 10 分钟成功率 ${(rate * 100).round()}%'
                                        : 'Last 10 min success ${(rate * 100).round()}%'),
                            if (jitter != null)
                              zh
                                  ? '延迟波动 ${jitter.toStringAsFixed(0)} ms'
                                  : 'Delay variation ${jitter.toStringAsFixed(0)} ms',
                          ].join(' · '),
                        ),
                      );
                    },
                  ),
              ],
            ),
          ],
          const SizedBox(height: 18),
          Text(
            zh ? '历史路径与事件' : 'Path history and events',
            style: AppTextStyle.subheadline.of(context, emphasized: true),
          ),
          const SizedBox(height: 8),
          if (!hasPoints)
            Text(
              appLocalizations.smartAnchorPathEmpty,
              style: AppTextStyle.footnote.of(context),
            )
          else ...[
            RepaintBoundary(
              key: _diagramKey,
              child: SizedBox(
                height: 180,
                width: double.infinity,
                child: CustomPaint(
                  painter: _PathPainter(
                    members: members,
                    gridColor: context.colorScheme.outlineVariant,
                    anchorColor: context.colorScheme.tertiary,
                    bracketColor: context.colorScheme.primary,
                    backgroundColor: context.colorScheme.surfaceContainerLow,
                    anchorTitle: appLocalizations.smartAnchorPathAnchor,
                    labelStyle: AppTextStyle.footnote
                        .of(context)
                        .copyWith(color: context.colorScheme.onSurfaceVariant),
                    labelStyleBold: AppTextStyle.footnote
                        .of(context, emphasized: true)
                        .copyWith(color: context.colorScheme.onSurfaceVariant),
                  ),
                ),
              ),
            ),
            const SizedBox(height: 8),
            for (var i = 0; i < (selected?.members.length ?? 0); i++) ...[
              Row(
                children: [
                  Container(
                    width: 10,
                    height: 10,
                    decoration: BoxDecoration(
                      color: palette[i % palette.length],
                      shape: BoxShape.circle,
                    ),
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      serviceById[selected!.members[i]]?.displayName ??
                          selected.members[i],
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: AppTextStyle.footnote.of(context),
                    ),
                  ),
                  Text(
                    members[i].points.isEmpty
                        ? '—'
                        : '${members[i].points.last.placeLabel} '
                              '${_hhmm(members[i].points.last.recordedAt)}'
                              '${members[i].anchor == null ? '' : ' · ${appLocalizations.smartAnchorPathFromAnchor} ${_formatKm(ScoringEngine.haversineKm(members[i].anchor!.lat, members[i].anchor!.lon, members[i].points.last.latitude, members[i].points.last.longitude))}'}',
                    style: AppTextStyle.footnote.of(context),
                  ),
                ],
              ),
              const SizedBox(height: 4),
            ],
            for (final point in recent.take(5))
              Builder(
                builder: (context) {
                  String noteLabel;
                  if (point.note.startsWith('auto:')) {
                    final reason = point.note.substring(5);
                    final reasonLabel = reason == 'regionBlocked'
                        ? appLocalizations.smartAnchorReasonRegionBlocked
                        : reason == 'networkFailed'
                        ? appLocalizations.smartAnchorReasonNetworkFailed
                        : '';
                    noteLabel = reasonLabel.isEmpty
                        ? appLocalizations.smartAnchorPathAuto
                        : '${appLocalizations.smartAnchorPathAuto}（$reasonLabel）';
                  } else if (point.note == 'manual') {
                    noteLabel = appLocalizations.smartAnchorPathManual;
                  } else {
                    noteLabel = appLocalizations.smartAnchorPathStart;
                  }
                  String moveLabel = '';
                  for (final member in members) {
                    final index = member.points.indexOf(point);
                    if (index < 0) {
                      continue;
                    }
                    if (index > 0) {
                      final prev = member.points[index - 1];
                      moveLabel =
                          ' · +${_formatKm(ScoringEngine.haversineKm(prev.latitude, prev.longitude, point.latitude, point.longitude))}';
                    } else if (member.anchor != null) {
                      moveLabel =
                          ' · +${_formatKm(ScoringEngine.haversineKm(member.anchor!.lat, member.anchor!.lon, point.latitude, point.longitude))}';
                    }
                    break;
                  }
                  return Text(
                    '${_hhmm(point.recordedAt)} ${point.placeLabel} '
                    '${point.proxyName} · $noteLabel$moveLabel',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: AppTextStyle.footnote.of(context),
                  );
                },
              ),
            Text(
              zh
                  ? '以上为历史记录，不代表当前出口。'
                  : 'Historical observations, not the current exit.',
              style: AppTextStyle.footnote.of(context),
            ),
          ],
          if (selected != null) ...[
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 4,
              children: [
                if (backToAnchorGroup != null)
                  TonalButton(
                    label: appLocalizations.smartAnchorBackToAnchor,
                    onPressed: () {
                      ref
                          .read(proxiesActionProvider.notifier)
                          .changeProxyDebounce(
                            backToAnchorGroup!,
                            backToAnchorProxy!,
                          );
                    },
                  ),
                if (setAnchorServiceId != null)
                  TonalButton(
                    label: appLocalizations.smartAnchorSetAnchor,
                    onPressed: () => _setAnchor(
                      setAnchorServiceId!,
                      setAnchorMeta!,
                      setAnchorProxy!,
                    ),
                  ),
                TonalButton(
                  label: appLocalizations.smartAnchorPathGlobe,
                  onPressed: hasPoints
                      ? () {
                          BaseNavigator.push(
                            context,
                            SmartAnchorGlobeView(
                              title: selected.label,
                              tracks: [
                                for (var i = 0; i < members.length; i++)
                                  GlobeTrack(
                                    label:
                                        serviceById[selected.members[i]]
                                            ?.displayName ??
                                        selected.members[i],
                                    color: members[i].color,
                                    points: members[i].points,
                                    anchorLat: members[i].anchor?.lat,
                                    anchorLon: members[i].anchor?.lon,
                                    anchorPlace: members[i].anchorPlace,
                                  ),
                              ],
                            ),
                          );
                        }
                      : null,
                ),
                TonalButton(
                  label: appLocalizations.smartAnchorPathExport,
                  onPressed: hasPoints ? _exportDiagram : null,
                ),
                TextButton(
                  onPressed: hasPoints
                      ? () async {
                          final confirmed = await dialogs.showMessage(
                            title: appLocalizations.smartAnchorPathClear,
                            message: TextSpan(
                              text:
                                  appLocalizations.smartAnchorClearPathConfirm,
                            ),
                            destructive: true,
                          );
                          if (confirmed != true) {
                            return;
                          }
                          for (final memberId in selected.members) {
                            ref
                                .read(smartAnchorProvider.notifier)
                                .clearPath(memberId);
                          }
                        }
                      : null,
                  child: Text(appLocalizations.smartAnchorPathClear),
                ),
              ],
            ),
          ],
          const SizedBox(height: 18),
          generateSection(
            title: zh ? '高级操作' : 'Advanced',
            items: [
              DecorationListItem(
                title: Text(zh ? '智能锚点设置' : 'Smart anchor settings'),
                subtitle: Text(
                  zh
                      ? '服务规则、备用与自动切换'
                      : 'Services, standby, and automatic switching',
                ),
                onPressed: () => BaseNavigator.push(
                  context,
                  const SmartAnchorSettingsView(),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class AggregationCard extends ConsumerWidget {
  const AggregationCard({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final appLocalizations = context.appLocalizations;
    final input = ref.watch(smartAnchorProvider);
    final hasSources = input.aggregationSources.isNotEmpty;
    return DashboardCard(
      semanticLabel: appLocalizations.subscriptionAggregation,
      onTap: () => showSheet(
        context: context,
        builder: (_) => const SmartAnchorSettingsView(),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          DashboardCardHeader(
            glyph: AppGlyphs.layers,
            title: appLocalizations.subscriptionAggregation,
            chevron: true,
          ),
          const SizedBox(height: 12),
          Text(
            !hasSources
                ? appLocalizations.turnOff
                : input.aggregationMode == AggregationGroupMode.primaryOnly
                ? appLocalizations.aggregationPrimaryOnly
                : appLocalizations.aggregationMergeAll,
            style: AppTextStyle.subheadline.of(context),
          ),
          if (hasSources) ...[
            const SizedBox(height: 6),
            const Text(
              '🔗 聚合全部节点',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ],
        ],
      ),
    );
  }
}
