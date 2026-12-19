import 'package:fl_clash/smart_anchor/models/node_metadata.dart';
import 'package:fl_clash/smart_anchor/services/persistence.dart';
import 'package:fl_clash/smart_anchor/services/profile_wiring.dart';
import 'package:fl_clash/smart_anchor/services/route_rank_snapshot.dart';
import 'package:fl_clash/smart_anchor/services/route_recovery_policy.dart';
import 'package:fl_clash/smart_anchor/services/service_access.dart';
import 'package:flutter_test/flutter_test.dart';

final _now = DateTime.utc(2026, 12, 19, 12);
final _epoch = _now.subtract(const Duration(minutes: 3)).millisecondsSinceEpoch;
const _scope = (profile: '1', service: 'example', generation: 4);

NodeMetadataCache _meta(String name, String type, double lon, {int? time}) =>
    NodeMetadataCache(
      proxyName: name,
      entryServer: '$name.example',
      egressIp: '192.0.2.10',
      countryCode: 'ZZ',
      latitude: 26,
      longitude: lon,
      asn: '',
      ipType: type,
      fraudScore: 0,
      purityScore: 0,
      wafPass: false,
      updatedAt: time ?? _now.millisecondsSinceEpoch,
    );

List<RouteRankRow> _rows(SmartAnchorInput input, {int profileId = 1}) =>
    buildRouteRankSnapshot(
      smart: input,
      profileId: profileId,
      serviceId: '',
      primaryName: 'current',
      routeNames: [
        'west',
        'east',
        'current',
        'unknown',
        'cross-profile',
        'west',
      ],
      quality: (_) => (samples: 0, successRate: null, latencyVariationMs: null),
      observedSinceMs: _epoch,
      now: _now,
    );

void main() {
  test('display-only order respects feed order and distances follow it', () {
    final input = SmartAnchorInput(
      metadataByProxy: {
        'far': _meta('far', 'residential', 14),
        'near': _meta('near', 'residential', 11),
        'current': _meta('current', 'hosting', 10),
      },
    );
    final rows = buildRouteRankSnapshot(
      smart: input,
      profileId: 1,
      serviceId: '',
      primaryName: 'current',
      routeNames: ['far', 'unknown', 'near', 'current'],
      quality: (_) => (samples: 0, successRate: null, latencyVariationMs: null),
      observedSinceMs: _epoch,
      preserveOrder: true,
      now: _now,
    );
    expect(rows.map((r) => r.name).toList(), [
      'far',
      'unknown',
      'near',
      'current',
    ]);
    expect(rows.take(3).map((r) => r.distanceFromPreviousKm).toList(), [
      null,
      null,
      null,
    ]);
    expect(rows.last.isCurrent, isTrue);
    expect(rows.last.distanceFromPreviousKm, greaterThan(1));
  });

  test(
    'per-profile category survives storage and keeps legacy defaults',
    () async {
      final memory = InMemorySmartAnchorRecordStore();
      final store = SmartAnchorStore(memory);
      await store.save(const SmartAnchorInput());
      expect(
        (await store.load())!.toInput().routeTypePreferenceFor(1),
        RouteTypePreference.all,
      );
      await store.save(
        const SmartAnchorInput(
          routeTypePreferencesByProfile: {
            1: RouteTypePreference.residential,
            2: RouteTypePreference.datacenter,
          },
        ),
      );
      final restored = (await store.load())!.toInput();
      expect(
        restored.routeTypePreferenceFor(1),
        RouteTypePreference.residential,
      );
      expect(
        restored.routeTypePreferenceFor(2),
        RouteTypePreference.datacenter,
      );
      expect(restored.routeTypePreferenceFor(null), RouteTypePreference.all);
      await memory.write(
        SmartAnchorStore.routeTypePreferencesKey,
        '{"1":"wrong","2":"datacenter","3":null}',
      );
      expect(
        (await store.load())!.toInput().routeTypePreferenceFor(2),
        RouteTypePreference.datacenter,
      );
      expect(
        (await store.load())!.toInput().routeTypePreferenceFor(1),
        RouteTypePreference.all,
      );
      await memory.write(SmartAnchorStore.routeTypePreferencesKey, 'bad JSON');
      expect(
        (await store.load())!.toInput().routeTypePreferenceFor(2),
        RouteTypePreference.all,
      );
    },
  );

  test('restricted view omits unverified rows without mutating live route', () {
    final input = SmartAnchorInput(
      routeTypePreferencesByProfile: const {1: RouteTypePreference.residential},
      metadataByProxy: {
        'current': _meta('current', 'hosting', 11),
        'east': _meta('east', 'residential', 13),
        'west': _meta('west', 'residential', 10),
        'cross-profile': _meta(
          'cross-profile',
          'residential',
          12,
          time: _epoch - 1,
        ),
      },
    );
    final rows = _rows(input);
    expect(rows.map((e) => e.name).toList(), ['west', 'east']);
    expect(rows.first.distanceFromPreviousKm, isNull);
    expect(rows.last.distanceFromPreviousKm, greaterThan(1));
    expect(rows.every((row) => !row.isCurrent && !row.isCandidate), isTrue);
    expect(input.metadataByProxy['current']!.ipType, 'hosting');
    final all = _rows(input, profileId: 2);
    expect(all.first.isCurrent, isTrue);
    expect(all.where((row) => row.type == VerifiedRouteType.unknown).length, 2);
  });

  test(
    'fresh failure may show hold, but stale, wrong service or wrong exit may not',
    () {
      bool hold({
        String serviceId = 'example',
        String ip = '192.0.2.10',
        int? checkedAt,
        String? donor,
        bool enabled = true,
      }) => routeRecoveryNeedsLocalProof(
        smart: SmartAnchorInput(
          autoFailoverEnabled: enabled,
          metadataByProxy: {'current': _meta('current', 'hosting', 11)},
          accessByService: {
            'example': {
              'current': ServiceAccessResult(
                serviceId: serviceId,
                proxyName: 'current',
                egressIp: ip,
                reason: ServiceAccessReason.networkFailed,
                borrowedFrom: donor,
                checkedAt: checkedAt ?? _now.millisecondsSinceEpoch,
              ),
            },
          },
        ),
        serviceId: 'example',
        currentName: 'current',
        observedSinceMs: _epoch,
        now: _now,
      );
      expect(hold(), isTrue);
      expect(hold(serviceId: 'other'), isFalse);
      expect(hold(ip: '192.0.2.11'), isFalse);
      expect(hold(checkedAt: _epoch - 1), isFalse);
      expect(hold(donor: 'other'), isFalse);
      expect(hold(enabled: false), isFalse);
    },
  );

  test('lack of independently validated local network keeps current route', () {
    final currentFailure = ReachabilityEvidence(
      scope: _scope,
      observedAt: _now,
      routeId: 'current',
      status: Reachability.unreachable,
    );
    final backupSuccess = ReachabilityEvidence(
      scope: _scope,
      observedAt: _now,
      routeId: 'backup',
      status: Reachability.reachable,
    );
    expect(
      const RouteRecoveryPolicy().classify(
        scope: _scope,
        currentRouteId: 'current',
        evidence: FaultEvidence(
          currentRoute: [currentFailure],
          independentRoute: backupSuccess,
        ),
        now: _now,
      ),
      RecoveryFault.unknown,
    );
  });
}
