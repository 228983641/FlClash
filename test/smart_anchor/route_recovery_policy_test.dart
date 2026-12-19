import 'package:fl_clash/smart_anchor/services/route_recovery_policy.dart';
import 'package:flutter_test/flutter_test.dart';

final _now = DateTime.utc(2026, 12, 19);
const _scope = (profile: 'sample', service: 'fixture', generation: 7);
const _later = (profile: 'sample', service: 'fixture', generation: 8);
const _other = (profile: 'sample', service: 'other', generation: 7);
const _differentProfile = (profile: 'other', service: 'fixture', generation: 7);
const _current = 'current';
const _policy = RouteRecoveryPolicy();
const _primary = (latitude: 0.0, longitude: 0.0);

ReachabilityEvidence _reach(
  Reachability status, {
  String? route,
  RecoveryScope scope = _scope,
  int seconds = -1,
  String? exitIp,
}) => ReachabilityEvidence(
  scope: scope,
  observedAt: _now.add(Duration(seconds: seconds)),
  status: status,
  routeId: route,
  exitIp: exitIp,
);

RecoveryCandidate _candidate(
  String id, {
  VerifiedRouteType type = VerifiedRouteType.residential,
  int expiry = 60,
  String? exitIp = '192.0.2.1',
  String? classifiedIp = '192.0.2.1',
  String? proofIp = '192.0.2.1',
  ({double latitude, double longitude})? at,
  Reachability status = Reachability.reachable,
  RecoveryScope scope = _scope,
  int seconds = -1,
  int? attempts = 4,
  int successes = 4,
  int? latencyMs,
  ({String benchmarkId, double mbps})? bandwidth,
  String? measurementRoute,
  RecoveryScope? measurementScope,
}) => RecoveryCandidate(
  routeId: id,
  type: type,
  typeExpiresAt: _now.add(Duration(seconds: expiry)),
  location: at,
  observedExitIp: exitIp,
  classifiedExitIp: classifiedIp,
  serviceEvidence: _reach(
    status,
    route: id,
    scope: scope,
    seconds: seconds,
    exitIp: proofIp,
  ),
  performance: attempts == null
      ? null
      : RoutePerformance(
          scope: measurementScope ?? scope,
          routeId: measurementRoute ?? id,
          observedAt: _now.add(Duration(seconds: seconds)),
          successes: successes,
          exitIp: proofIp,
          attempts: attempts,
          latency: latencyMs == null ? null : Duration(milliseconds: latencyMs),
          bandwidth: bandwidth,
        ),
);

List<ReachabilityEvidence> _failures() => [
  _reach(Reachability.unreachable, route: _current, seconds: -4),
  _reach(Reachability.unreachable, route: _current, seconds: -2),
];

FaultEvidence _isolated() => FaultEvidence(
  localNetwork: _reach(Reachability.reachable),
  currentRoute: _failures(),
  independentRoute: _reach(Reachability.reachable, route: 'proof'),
);

RecoveryRound _round(
  Iterable<RecoveryCandidate> candidates, {
  RouteTypePreference preference = RouteTypePreference.all,
  GeoPoint? anchor,
  String? benchmark,
  RouteRecoveryPolicy policy = _policy,
}) => policy.beginRound(
  scope: _scope,
  currentRouteId: _current,
  preference: preference,
  candidates: candidates,
  now: _now,
  primaryLocation: anchor,
  comparableBandwidthBenchmarkId: benchmark,
);

RecoveryDecision _step(
  RecoveryRound round,
  Iterable<RecoveryCandidate> candidates, {
  RecoveryScope scope = _scope,
  FaultEvidence? fault,
}) => round.next(
  latestScope: scope,
  evidence: fault ?? _isolated(),
  latestCandidates: candidates,
  now: _now.add(const Duration(seconds: 5)),
);

void main() {
  group('recovery fault classification', () {
    RecoveryFault classify(FaultEvidence evidence) => _policy.classify(
      scope: _scope,
      currentRouteId: _current,
      evidence: evidence,
      now: _now,
    );

    test('whole-network outage prevents switching', () {
      final offline = FaultEvidence(
        localNetwork: _reach(Reachability.unreachable),
        currentRoute: _failures(),
        independentRoute: _reach(Reachability.reachable, route: 'proof'),
      );
      expect(classify(offline), RecoveryFault.localNetworkOutage);
      final round = _round([_candidate('a')]);
      expect(
        _step(round, [_candidate('a', seconds: 2)], fault: offline).action,
        RecoveryAction.keepCurrent,
      );
    });

    test('explicit common service outage cannot become route failure', () {
      final outage = FaultEvidence(
        localNetwork: _reach(Reachability.reachable),
        currentRoute: _failures(),
        serviceWide: _reach(Reachability.unreachable),
      );
      expect(classify(outage), RecoveryFault.commonServiceOutage);
      final contradictory = FaultEvidence(
        localNetwork: _reach(Reachability.reachable),
        currentRoute: _failures(),
        serviceWide: _reach(Reachability.unreachable),
        independentRoute: _reach(Reachability.reachable, route: 'proof'),
      );
      expect(classify(contradictory), RecoveryFault.unknown);
    });

    test('unproven local access cannot substantiate a service outage', () {
      for (final local in [
        null,
        _reach(Reachability.reachable, seconds: -46),
        _reach(Reachability.reachable, scope: _later),
        _reach(Reachability.unknown),
      ]) {
        expect(
          classify(
            FaultEvidence(
              localNetwork: local,
              currentRoute: _failures(),
              serviceWide: _reach(Reachability.unreachable),
            ),
          ),
          RecoveryFault.unknown,
        );
      }
    });

    test('healthy current route survives preference changes', () {
      final round = _round([
        _candidate('current', type: VerifiedRouteType.datacenter),
        _candidate('a'),
      ], preference: RouteTypePreference.residential);
      final healthy = FaultEvidence(
        localNetwork: _reach(Reachability.reachable),
        currentRoute: [_reach(Reachability.reachable, route: _current)],
      );
      expect(
        _step(round, [_candidate('a', seconds: 2)], fault: healthy).action,
        RecoveryAction.keepCurrent,
      );
    });

    test(
      'two distinct current failures plus independent pass are required',
      () {
        expect(classify(_isolated()), RecoveryFault.isolatedRouteFailure);
        for (final current in [
          [_failures().first, _failures().first],
          [
            _failures().first,
            _reach(Reachability.unreachable, route: _current, scope: _other),
          ],
          [
            _failures().first,
            _reach(Reachability.unreachable, route: _current, seconds: -80),
          ],
          [_failures().first, _reach(Reachability.unknown, route: _current)],
        ]) {
          expect(
            classify(
              FaultEvidence(
                localNetwork: _reach(Reachability.reachable),
                currentRoute: current,
                independentRoute: _reach(
                  Reachability.reachable,
                  route: 'proof',
                ),
              ),
            ),
            RecoveryFault.unknown,
          );
        }
        expect(
          classify(
            FaultEvidence(
              localNetwork: _reach(Reachability.reachable),
              currentRoute: _failures(),
              independentRoute: _reach(Reachability.reachable, route: _current),
            ),
          ),
          RecoveryFault.unknown,
        );
      },
    );
  });

  group('deterministic snapshot', () {
    test(
      'restricted type excludes unknown/other/expired, all keeps known links',
      () {
        final routes = [
          _candidate('home'),
          _candidate('dc', type: VerifiedRouteType.datacenter),
          _candidate('other', type: VerifiedRouteType.other),
          _candidate('unknown', type: VerifiedRouteType.unknown),
          _candidate('expired', expiry: 0),
          _candidate('failed', status: Reachability.unreachable),
          _candidate('wrong-service', scope: _other),
          _candidate('wrong-profile', scope: _differentProfile),
          _candidate('old', seconds: -65),
          _candidate('future', seconds: 1),
          _candidate('new-exit', exitIp: '192.0.2.2'),
        ];
        expect(
          _round(
            routes,
            preference: RouteTypePreference.residential,
          ).orderedBackups,
          ['home'],
        );
        expect(
          _round(
            routes,
            preference: RouteTypePreference.datacenter,
          ).orderedBackups,
          ['dc'],
        );
        expect(_round(routes).orderedBackups, [
          'dc',
          'expired',
          'home',
          'other',
          'unknown',
        ]);
      },
    );

    test('same exit must not collapse different connection identities', () {
      const sharedExit = '192.0.2.44';
      final routes = [
        _candidate(
          'a-via-config-one',
          at: _primary,
          latencyMs: 90,
          exitIp: sharedExit,
          proofIp: sharedExit,
        ),
        _candidate(
          'b-via-config-two',
          at: _primary,
          latencyMs: 30,
          exitIp: sharedExit,
          proofIp: sharedExit,
        ),
        _candidate('ambiguous'),
        _candidate('ambiguous', latencyMs: 1),
      ];
      expect(_round(routes, anchor: _primary).orderedBackups, [
        'b-via-config-two',
        'a-via-config-one',
      ]);
      expect(_round(routes.reversed, anchor: _primary).orderedBackups, [
        'b-via-config-two',
        'a-via-config-one',
      ]);
    });

    test(
      'reliability, known distance, latency, comparable bandwidth, stable ties',
      () {
        const close = (latitude: 0.0, longitude: 0.5);
        const far = (latitude: 0.0, longitude: 2.0);
        final routes = [
          _candidate('slow', at: close, latencyMs: 23),
          _candidate('far', at: far, latencyMs: 6),
          _candidate('location-unknown', latencyMs: 1),
          _candidate(
            'fast-B',
            at: close,
            latencyMs: 20,
            bandwidth: (benchmarkId: 'bounded-1', mbps: 8),
          ),
          _candidate(
            'fast-A',
            at: close,
            latencyMs: 20,
            bandwidth: (benchmarkId: 'bounded-1', mbps: 8),
          ),
          _candidate(
            'fast-C',
            at: close,
            latencyMs: 20,
            bandwidth: (benchmarkId: 'bounded-1', mbps: 4),
          ),
          _candidate(
            'fast-X',
            at: close,
            latencyMs: 20,
            bandwidth: (benchmarkId: 'different', mbps: 100),
          ),
          _candidate('less-reliable', at: _primary, latencyMs: 1, successes: 3),
        ];
        expect(
          _round(
            routes.reversed,
            anchor: _primary,
            benchmark: 'bounded-1',
          ).orderedBackups,
          [
            'fast-A',
            'fast-B',
            'fast-C',
            'fast-X',
            'slow',
            'far',
            'location-unknown',
            'less-reliable',
          ],
        );
        expect(_round(routes, anchor: _primary).orderedBackups.take(4), [
          'fast-A',
          'fast-B',
          'fast-C',
          'fast-X',
        ]);
      },
    );

    test('bad observations cannot fabricate better measurements', () {
      final routes = [
        _candidate('negative-latency', at: _primary, latencyMs: -9),
        _candidate('valid-latency', at: _primary, latencyMs: 40),
        _candidate(
          'wrong-route',
          at: _primary,
          latencyMs: 1,
          measurementRoute: 'valid-latency',
        ),
        _candidate(
          'wrong-scope',
          at: _primary,
          latencyMs: 1,
          measurementScope: _later,
        ),
        _candidate(
          'invalid-ratio',
          at: _primary,
          latencyMs: 1,
          attempts: 3,
          successes: 4,
        ),
      ];
      expect(
        _round(routes, anchor: _primary).orderedBackups.first,
        'valid-latency',
      );
    });
  });

  group('application guards', () {
    test('no old scope, future, equal-time or pre-round proof can switch', () {
      final round = _round([_candidate('a')]);
      for (final changedScope in [_later, _other, _differentProfile]) {
        expect(
          _step(round, [
            _candidate('a', seconds: 2),
          ], scope: changedScope).action,
          RecoveryAction.keepCurrent,
        );
      }
      for (final candidate in [
        _candidate('a', seconds: 2, scope: _later),
        _candidate('a', seconds: 2, scope: _other),
        _candidate('a', seconds: 2, scope: _differentProfile),
        _candidate('a', seconds: 6),
        _candidate('a', seconds: 0),
        _candidate('a', seconds: -1),
        _candidate('a', seconds: 2, exitIp: '192.0.2.2'),
      ]) {
        final result = _step(round, [candidate]);
        expect(result.action, RecoveryAction.validateBackup);
        expect(result.routeId, 'a');
        expect(result.appliesTo(_later), false);
      }
    });

    test('switch sequentially, only one in flight, retries are bounded', () {
      final round = _round([
        _candidate('a'),
        _candidate('b'),
        _candidate('c'),
        _candidate('d'),
      ]);
      final refreshed = [
        _candidate('a', seconds: 2, status: Reachability.unreachable),
        _candidate('b', seconds: 2),
        _candidate('c', seconds: 2),
        _candidate('d', seconds: 2),
      ];
      var result = _step(round, refreshed);
      expect(result.action, RecoveryAction.switchToBackup);
      expect(result.routeId, 'b');
      result = _step(round, refreshed);
      expect(result.action, RecoveryAction.waitForSwitch);
      expect(result.routeId, 'b');
      expect(
        round.finishSwitch(latestScope: _later, routeId: 'b', applied: false),
        false,
      );
      expect(
        round.finishSwitch(latestScope: _scope, routeId: 'd', applied: false),
        false,
      );
      expect(
        round.finishSwitch(latestScope: _scope, routeId: 'b', applied: false),
        true,
      );
      result = _step(round, refreshed);
      expect(result.action, RecoveryAction.switchToBackup);
      expect(result.routeId, 'c');
      expect(
        round.finishSwitch(latestScope: _scope, routeId: 'c', applied: false),
        true,
      );
      expect(_step(round, refreshed).action, RecoveryAction.noBackup);
    });

    test(
      'switch success closes the old round and changed route type is skipped',
      () {
        final round = _round([
          _candidate('a'),
          _candidate('b'),
          _candidate('c'),
        ], preference: RouteTypePreference.residential);
        final refreshed = [
          _candidate('a', seconds: 2, type: VerifiedRouteType.datacenter),
          _candidate('b', seconds: 2),
          _candidate('c', seconds: 2),
        ];
        expect(_step(round, refreshed).routeId, 'b');
        expect(
          round.finishSwitch(latestScope: _scope, routeId: 'b', applied: true),
          true,
        );
        expect(_step(round, refreshed).action, RecoveryAction.keepCurrent);
      },
    );

    test('known failing backup is skipped but unknown is not selected', () {
      final round = _round([_candidate('a'), _candidate('b')]);
      final refreshed = [
        _candidate('a', seconds: 2, status: Reachability.unreachable),
        _candidate('b', seconds: 2, status: Reachability.unknown),
      ];
      expect(_step(round, refreshed).action, RecoveryAction.noBackup);
    });
  });

  test('display distances are adjacent and preserve missing data', () {
    const one = (latitude: 0.0, longitude: 1.0);
    const three = (latitude: 0.0, longitude: 3.0);
    final rows = [
      _candidate('a', at: _primary),
      _candidate('b', at: one),
      _candidate('c', at: three),
      _candidate('d'),
      _candidate('e', at: three),
    ];
    final values = adjacentRouteDistances(rows);
    expect(values[0], isNull);
    expect(values[1], closeTo(111.2, 0.2));
    expect(values[2], closeTo(222.4, 0.2));
    expect(values[3], isNull);
    expect(values[4], isNull);
    expect(
      estimatedDistanceKm(_primary, (latitude: 100.0, longitude: 2.0)),
      isNull,
    );
  });
}
