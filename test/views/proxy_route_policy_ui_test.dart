import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/smart_anchor.dart';
import 'package:fl_clash/smart_anchor/services/profile_wiring.dart';
import 'package:fl_clash/smart_anchor/services/route_rank_snapshot.dart';
import 'package:fl_clash/smart_anchor/services/route_recovery_policy.dart';
import 'package:fl_clash/views/proxies/route_policy_ui.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/test_app.dart';

class _FixturePolicy extends SmartAnchor {
  @override
  SmartAnchorInput build() => const SmartAnchorInput(
    routeTypePreferencesByProfile: {1: RouteTypePreference.residential},
  );

  @override
  List<RouteRankRow> routeRankSnapshot({
    required String serviceId,
    required String? primaryName,
    required Iterable<String> routeNames,
    bool preserveOrder = false,
  }) => [
    if (routeNames.contains('home'))
      (
        name: 'home',
        type: VerifiedRouteType.residential,
        city: 'Lab city',
        adminRegion: null,
        countryCode: 'GB',
        distanceFromPreviousKm: null,
        latencyMs: 10,
        successRate: 1.0,
        isCurrent: false,
        isCandidate: true,
      ),
  ];
}

void main() {
  RouteRankRow row({
    String? city,
    String? country,
    double? distance,
    int? latency,
    VerifiedRouteType type = VerifiedRouteType.unknown,
  }) => (
    name: 'test-route',
    type: type,
    city: city,
    adminRegion: null,
    countryCode: country,
    distanceFromPreviousKm: distance,
    latencyMs: latency,
    successRate: null,
    isCurrent: false,
    isCandidate: false,
  );

  test(
    'geography is estimated and distance is explicitly relative to the previous row',
    () {
      final detail = routeRowDetail(
        row(city: 'Synthetic city', country: 'JP', distance: 12.4, latency: 81),
        zh: false,
      );
      expect(detail, contains('Synthetic city / JP'));
      expect(detail, contains('From previous 12.4 km'));
      expect(detail, contains('Service probe 81 ms'));
      expect(detail, contains('Type unknown'));
    },
  );

  test(
    'first, unknown coordinates, and proved zero distances stay distinct',
    () {
      expect(
        routeRowDetail(row(), zh: false, first: true),
        contains('No previous row'),
      );
      expect(routeRowDetail(row(), zh: true), contains('距上一项未知'));
      expect(
        routeRowDetail(row(distance: double.nan), zh: true),
        isNot(contains('NaN')),
      );
      expect(
        routeRowDetail(row(distance: 0), zh: true),
        contains('距上一项 0.0 km'),
      );
    },
  );

  test('type labels do not depend on a subscription label or a node name', () {
    expect(
      routeRowDetail(row(type: VerifiedRouteType.residential), zh: true),
      contains('家宽'),
    );
    expect(routeTypePreferenceLabel(RouteTypePreference.all, zh: true), '全部显示');
    expect(
      routeTypePreferenceLabel(RouteTypePreference.datacenter, zh: false),
      'Datacenter only',
    );
  });
  testWidgets('restricted view keeps route selection and controls untouched', (
    tester,
  ) async {
    const group = Group(
      name: 'Lab group',
      type: GroupType.Selector,
      now: 'server',
      all: [
        Proxy(name: 'server', type: 'vless'),
        Proxy(name: 'unknown', type: 'vless'),
        Proxy(name: 'home', type: 'vless'),
        Proxy(name: 'DIRECT', type: 'Direct'),
      ],
    );
    await tester.pumpWidget(
      TestApp(
        locale: const Locale('en'),
        includeNavigatorKey: false,
        overrides: [smartAnchorProvider.overrideWith(_FixturePolicy.new)],
        child: Consumer(
          builder: (context, ref, _) {
            final projection = projectProxyRoutes(
              ref,
              group,
              originalGroup: group,
              input: ref.watch(smartAnchorProvider),
              profileId: 1,
            );
            return Text(
              '${projection.group.now} | '
              '${projection.group.all.map((item) => item.name).join(',')} | '
              '${projection.statusNotice(context)}',
            );
          },
        ),
      ),
    );
    expect(
      find.text(
        'server | home,DIRECT | Current route kept; outside this filter',
      ),
      findsOneWidget,
    );
    expect(group.now, 'server');
    expect(group.all, hasLength(4));
  });
}
