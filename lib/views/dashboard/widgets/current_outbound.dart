import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/core/service_probe.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/ip_quality.dart';
import 'package:fl_clash/providers/outbound_ip.dart';
import 'package:fl_clash/providers/providers.dart';
import 'package:fl_clash/providers/routed_probe.dart';
import 'package:fl_clash/views/dashboard/layout.dart';
import 'package:fl_clash/views/dashboard/style.dart';
import 'package:fl_clash/widgets/widgets.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'current_outbound_exit.dart';
import 'status_metrics.dart';

const _builtinOutbounds = {'DIRECT', 'REJECT', 'REJECT-DROP', 'PASS'};

bool isBuiltinOutbound(String name) => _builtinOutbounds.contains(name);

/// The observed exit of one test request, not a selected node's metadata.
class ExitStatusContent extends ConsumerStatefulWidget {
  const ExitStatusContent({
    super.key,
    required this.header,
    required this.running,
    required this.suspended,
  });

  final Widget header;
  final bool running;
  final bool suspended;

  @override
  ConsumerState<ExitStatusContent> createState() => _ExitStatusContentState();
}

class _ExitStatusContentState extends ConsumerState<ExitStatusContent> {
  late final OutboundIpProbe _probe;

  @override
  void initState() {
    super.initState();
    _probe = ref.read(outboundIpProbeProvider.notifier)..watch(routedOutbound);
  }

  @override
  void dispose() {
    _probe.unwatch(routedOutbound);
    super.dispose();
  }

  void _refresh(String? ip) {
    _probe.refresh(const [routedOutbound]);
    if (ip != null && ref.read(ipQualityProvider(ip)).hasError) {
      ref.invalidate(ipQualityProvider(ip));
    }
  }

  @override
  Widget build(BuildContext context) {
    final entry = ref.watch(
      outboundIpProbeProvider.select((state) => state.entryOf(routedOutbound)),
    );
    final route = ref.watch(routeTrackerProvider);
    final phase = entry.phase;
    final stamp = entry.stamp;
    final confirmed = route.live && stamp != null && route.isFresh(stamp);
    // A newer probe may preserve a prior value while it checks. Only a
    // live, matching route stamp can associate that value with this card.
    final ipInfo = confirmed ? entry.value : null;
    final failed = confirmed && phase == ProbePhase.failed && ipInfo == null;
    final awaitingExit = ipInfo == null && !failed;
    final zh = context.appLocalizations.localeName.startsWith('zh');
    final probeLabel = switch ((
      route.live && route.synced,
      route.proxied,
      awaitingExit,
      phase == ProbePhase.probing,
    )) {
      (false, _, _, _) => zh ? '等待路由状态' : 'Waiting for route',
      (true, true, true, _) => zh ? '规则出口待确认' : 'Checking rule-route exit',
      (true, false, true, _) => zh ? '直连出口待确认' : 'Checking direct exit',
      (true, true, false, true) => zh ? '规则出口复核中' : 'Rechecking rule route',
      (true, false, false, true) => zh ? '直连出口复核中' : 'Rechecking direct exit',
      (true, true, false, false) => zh ? '按规则探测' : 'Rule-route probe',
      (true, false, false, false) => zh ? '直连探测' : 'Direct-route probe',
    };
    final qualityState = ipInfo == null
        ? null
        : ref.watch(ipQualityProvider(ipInfo.ip));
    final quality = qualityState?.value;
    final qualityLoading =
        qualityState != null && quality == null && qualityState.isLoading;
    final countryCode = ipInfo?.countryCode ?? '';
    final measurement = confirmed && phase == ProbePhase.fresh && ipInfo != null
        ? entry.measurement
        : null;
    final region = countryCode.trim().toUpperCase();
    // A country code is an estimate provided by that request's IP source,
    // not GPS/city data or the profile's configured node location.
    final estimatedRegion =
        measurement != null &&
            RegExp(r'^[A-Z]{2}$').hasMatch(region) &&
            region != 'XX' &&
            region != 'ZZ'
        ? region
        : null;
    return _ExitColumn(
      // Also drop the flag's visual transition when the route changes;
      // the prior country must not linger with a new pending route.
      key: ValueKey((
        route.coreEpoch,
        route.routeVersion,
        route.hostEpoch,
        route.proxied,
        route.live,
        route.synced,
      )),
      probeLabel: probeLabel,
      measurement: measurement,
      estimatedRegion: estimatedRegion,
      probeDescription: zh
          ? '只代表本次测试请求，不代表节点资料或所有应用流量。'
          : 'This exit belongs only to the test request, not node metadata or all app traffic.',
      header: widget.header,
      running: widget.running,
      suspended: widget.suspended,
      info: ipInfo,
      flag: countryCode.isNotEmpty
          ? CountryFlag(countryCode)
          : awaitingExit
          ? const AwaitedFlag()
          : const UnknownFlag(),
      failed: failed,
      loading: awaitingExit || qualityLoading,
      checking: phase == ProbePhase.probing || qualityLoading,
      quality: quality,
      onRefresh: () => _refresh(ipInfo?.ip),
    );
  }
}

// An address reserved for documentation, so it is nobody's.
const _previewExit = IpInfo(ip: '203.0.113.1', countryCode: '');

/// [ExitStatusContent] with an example address, for a preview that must look
/// nothing up.
class ExitStatusPreview extends StatelessWidget {
  const ExitStatusPreview({
    super.key,
    required this.header,
    required this.running,
    required this.suspended,
  });

  final Widget header;
  final bool running;
  final bool suspended;

  @override
  Widget build(BuildContext context) {
    final zh = context.appLocalizations.localeName.startsWith('zh');
    return _ExitColumn(
      probeLabel: zh ? '示例' : 'Example',
      probeDescription: zh
          ? '界面效果示例，未进行探测。'
          : 'Design preview, not a measured exit.',
      header: header,
      running: running,
      suspended: suspended,
      info: _previewExit,
      flag: const UnknownFlag(),
      failed: false,
      loading: false,
      checking: false,
      quality: null,
      onRefresh: () {},
    );
  }
}

class _ExitColumn extends StatelessWidget {
  const _ExitColumn({
    super.key,
    required this.probeLabel,
    required this.probeDescription,
    this.measurement,
    this.estimatedRegion,
    required this.header,
    required this.running,
    required this.suspended,
    required this.info,
    required this.flag,
    required this.failed,
    required this.loading,
    required this.checking,
    required this.quality,
    required this.onRefresh,
  });

  final String probeLabel;
  final String probeDescription;
  final ProbeMeasurement? measurement;
  final String? estimatedRegion;
  final Widget header;
  final bool running;
  final bool suspended;
  final IpInfo? info;
  final ExitFlag flag;
  final bool failed;
  final bool loading;
  final bool checking;
  final IpQuality? quality;
  final VoidCallback onRefresh;

  @override
  Widget build(BuildContext context) {
    final density = DashboardDensityScope.of(context);
    final metrics = statusMetricsOf(density);
    return Padding(
      padding: metrics.padding,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          header,
          SizedBox(height: metrics.heroTop),
          OutboundExitRow(
            probeLabel: probeLabel,
            probeDescription: probeDescription,
            info: info,
            flag: flag,
            failed: failed,
            loading: loading,
            checking: checking,
            onRefresh: onRefresh,
            quality: quality,
            active: running,
            badgeSize: metrics.badgeSize,
            ipStyle: metrics.ip,
            large: !density.isDesktop,
          ),
          if (density.isDesktop) const Spacer() else const SizedBox(height: 16),
          _Cells(
            quality: quality,
            measurement: measurement,
            estimatedRegion: estimatedRegion,
            loading: loading,
            active: running && !suspended,
            gap: metrics.cellGap,
          ),
        ],
      ),
    );
  }
}

class _Cells extends StatelessWidget {
  const _Cells({
    required this.quality,
    required this.measurement,
    required this.estimatedRegion,
    required this.loading,
    required this.active,
    required this.gap,
  });

  final IpQuality? quality;
  final ProbeMeasurement? measurement;
  final String? estimatedRegion;
  final bool loading;
  final bool active;
  final double gap;

  @override
  Widget build(BuildContext context) {
    final appLocalizations = context.appLocalizations;
    final zh = appLocalizations.localeName.startsWith('zh');
    final measuredWhen = measurement?.observedAt.showTime;
    final latency = measurement?.responseDelayMs;
    final organization = switch (quality) {
      IpQuality(organization: final name?) when name.isNotEmpty => name,
      IpQuality(asn: final asn?) => 'AS$asn',
      _ => null,
    };
    final cells = [
      _Cell(
        label: appLocalizations.runTime,
        value: active ? const _RunTimeValue() : const _Placeholder(),
      ),
      _Cell(
        label: appLocalizations.ipOrganization,
        value: organization != null
            ? _CellText(organization)
            : loading
            ? SkeletonText(width: 96, style: _cellStyle(context))
            : const _Placeholder(),
      ),
      Tooltip(
        message: zh
            ? '同一探测请求收到响应头的耗时${measuredWhen == null ? '' : '：$measuredWhen'}'
            : 'Time to response headers for the same probe${measuredWhen == null ? '' : ': $measuredWhen'}',
        child: _Cell(
          label: zh ? '探测延迟' : 'Probe latency',
          value: _CellText(
            latency == null ? (zh ? '待测' : 'Unmeasured') : '$latency ms',
          ),
        ),
      ),
      Tooltip(
        message: zh
            ? '同一测试出口的 IP 估计地区，不是定位结果'
            : 'IP-estimated region of this test exit, not device location',
        child: _Cell(
          label: zh ? 'IP 估计地区' : 'IP-estimated region',
          value: _CellText(estimatedRegion ?? (zh ? '未知' : 'Unknown')),
        ),
      ),
    ];
    Widget row(Iterable<Widget> items) => Row(
      spacing: gap,
      children: [for (final item in items) Expanded(child: item)],
    );
    return LayoutBuilder(
      builder: (context, constraints) {
        final density = DashboardDensityScope.of(context);
        if (density.isDesktop || constraints.maxWidth >= 280) return row(cells);
        return Column(
          spacing: 8,
          mainAxisSize: MainAxisSize.min,
          children: [row(cells.take(2)), row(cells.skip(2))],
        );
      },
    );
  }
}

class _Cell extends StatelessWidget {
  const _Cell({required this.label, required this.value});

  final String label;
  final Widget value;

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: DashboardText.label(context),
        ),
        const SizedBox(height: 2),
        value,
      ],
    );
  }
}

TextStyle _cellStyle(BuildContext context) =>
    AppTextStyle.subheadline.of(context, emphasized: true).toTabular;

class _CellText extends StatelessWidget {
  const _CellText(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    return Text(
      text,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: _cellStyle(context),
    );
  }
}

class _Placeholder extends StatelessWidget {
  const _Placeholder();

  @override
  Widget build(BuildContext context) {
    return Text('—', maxLines: 1, style: _cellStyle(context));
  }
}

class _RunTimeValue extends ConsumerWidget {
  const _RunTimeValue();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return _CellText(getTimeText(ref.watch(runTimeProvider)));
  }
}
