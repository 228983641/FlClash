import 'dart:math' as math;

/// Changing profile, service, network, selected route, or policy invalidates
/// outstanding evidence. The caller must allocate a new generation at each
/// such boundary, including an A -> B -> A route change.
typedef RecoveryScope = ({String profile, String service, int generation});

enum RouteTypePreference { all, residential, datacenter }

enum VerifiedRouteType { residential, datacenter, other, unknown }

enum Reachability { reachable, unreachable, unknown }

enum RecoveryFault {
  noFault,
  localNetworkOutage,
  commonServiceOutage,
  isolatedRouteFailure,
  unknown,
}

typedef GeoPoint = ({double latitude, double longitude});

class ReachabilityEvidence {
  const ReachabilityEvidence({
    required this.scope,
    required this.observedAt,
    required this.status,
    this.routeId,
    this.exitIp,
  });

  final RecoveryScope scope;
  final DateTime observedAt;
  final Reachability status;

  /// A stable connection identity, not its display name or exit IP. Null is
  /// reserved for local-network and independent service-wide observations.
  final String? routeId;
  final String? exitIp;
}

class RecoveryCandidate {
  const RecoveryCandidate({
    required this.routeId,
    required this.type,
    this.typeExpiresAt,
    this.observedExitIp,
    this.classifiedExitIp,
    this.location,
    this.serviceEvidence,
    this.performance,
  });

  final String routeId;
  final VerifiedRouteType type;

  /// Expiry of a verified classification for this specific route's observed
  /// exit. The caller must discard this evidence on a changed/unknown exit.
  final DateTime? typeExpiresAt;
  final String? observedExitIp;
  final String? classifiedExitIp;
  final GeoPoint? location;
  final ReachabilityEvidence? serviceEvidence;
  final RoutePerformance? performance;

  bool matchesType(RouteTypePreference preference, DateTime now) {
    if (preference == RouteTypePreference.all) return true;
    if (typeExpiresAt?.isAfter(now) != true ||
        observedExitIp?.isNotEmpty != true ||
        observedExitIp != classifiedExitIp) {
      return false;
    }
    return switch (preference) {
      RouteTypePreference.all => true,
      RouteTypePreference.residential => type == VerifiedRouteType.residential,
      RouteTypePreference.datacenter => type == VerifiedRouteType.datacenter,
    };
  }
}

class RoutePerformance {
  const RoutePerformance({
    required this.scope,
    required this.routeId,
    required this.observedAt,
    required this.successes,
    required this.attempts,
    this.latency,
    this.bandwidth,
    this.exitIp,
  });

  final RecoveryScope scope;
  final String routeId;
  final DateTime observedAt;
  final int successes;
  final int attempts;
  final Duration? latency;
  final String? exitIp;

  /// Never pass passive observed traffic here. This is a benchmark done
  /// under the named, comparable test conditions for this route and scope.
  final ({String benchmarkId, double mbps})? bandwidth;
}

class FaultEvidence {
  const FaultEvidence({
    this.localNetwork,
    this.serviceWide,
    this.currentRoute = const [],
    this.independentRoute,
  });

  final ReachabilityEvidence? localNetwork;

  /// Independently observed service status, not inferred solely because two
  /// routes failed or assumed from a successful unrelated endpoint.
  final ReachabilityEvidence? serviceWide;
  final List<ReachabilityEvidence> currentRoute;
  final ReachabilityEvidence? independentRoute;
}

enum RecoveryAction {
  keepCurrent,
  validateBackup,
  switchToBackup,
  waitForSwitch,
  noBackup,
}

class RecoveryDecision {
  const RecoveryDecision({
    required this.scope,
    required this.action,
    required this.fault,
    this.routeId,
  });

  final RecoveryScope scope;
  final RecoveryAction action;
  final RecoveryFault fault;
  final String? routeId;

  /// Recheck immediately before dispatching any asynchronous route change.
  bool appliesTo(RecoveryScope latestScope) => scope == latestScope;
}

class RouteRecoveryPolicy {
  const RouteRecoveryPolicy({
    this.freshness = const Duration(seconds: 45),
    this.maximumSwitchAttempts = 2,
  });

  final Duration freshness;
  final int maximumSwitchAttempts;

  bool _fresh(DateTime at, DateTime now) {
    final age = now.difference(at);
    return !age.isNegative && age <= freshness;
  }

  bool _matches(
    ReachabilityEvidence? observation,
    RecoveryScope scope,
    DateTime now, {
    required String? routeId,
  }) =>
      observation != null &&
      observation.scope == scope &&
      observation.routeId == routeId &&
      _fresh(observation.observedAt, now);

  RecoveryFault classify({
    required RecoveryScope scope,
    required String currentRouteId,
    required FaultEvidence evidence,
    required DateTime now,
  }) {
    final local = evidence.localNetwork;
    final service = evidence.serviceWide;
    final reference = evidence.independentRoute;
    if (_matches(local, scope, now, routeId: null) &&
        local!.status == Reachability.unreachable) {
      return RecoveryFault.localNetworkOutage;
    }
    final currentByTime = <DateTime, Reachability>{};
    for (final observation in evidence.currentRoute) {
      if (!_matches(observation, scope, now, routeId: currentRouteId)) {
        continue;
      }
      final at = observation.observedAt.toUtc();
      final previous = currentByTime[at];
      currentByTime[at] = previous == null || previous == observation.status
          ? observation.status
          : Reachability.unknown;
    }
    final times = currentByTime.keys.toList()..sort();
    if (times.isNotEmpty &&
        currentByTime[times.last] == Reachability.reachable) {
      return RecoveryFault.noFault;
    }
    if (!_matches(local, scope, now, routeId: null) ||
        local!.status != Reachability.reachable) {
      return RecoveryFault.unknown;
    }
    final goodReference =
        reference != null &&
        reference.routeId != null &&
        reference.routeId!.isNotEmpty &&
        reference.routeId != currentRouteId &&
        _matches(reference, scope, now, routeId: reference.routeId) &&
        reference.status == Reachability.reachable;
    if (_matches(service, scope, now, routeId: null) &&
        service!.status == Reachability.unreachable) {
      // Conflict is indeterminate; neither inconclusive signals nor an
      // independently verified outage should cause automatic switching.
      return goodReference
          ? RecoveryFault.unknown
          : RecoveryFault.commonServiceOutage;
    }
    if (goodReference &&
        times.length >= 2 &&
        currentByTime[times.last] == Reachability.unreachable &&
        currentByTime[times[times.length - 2]] == Reachability.unreachable) {
      return RecoveryFault.isolatedRouteFailure;
    }
    return RecoveryFault.unknown;
  }

  /// Freezes the ranked standby order for this route and scope. Reachability
  /// gates admission before performance comparison; a faster failed path
  /// cannot outrank any verified path.
  RecoveryRound beginRound({
    required RecoveryScope scope,
    required String currentRouteId,
    required RouteTypePreference preference,
    required Iterable<RecoveryCandidate> candidates,
    required DateTime now,
    GeoPoint? primaryLocation,
    String? comparableBandwidthBenchmarkId,
  }) {
    final ranked = _uniqueByRoute(candidates).values
        .where((candidate) {
          return candidate.routeId != currentRouteId &&
              _accepts(candidate, preference, scope, now);
        })
        .toList(growable: false);
    ranked.sort((a, b) {
      final first = _metrics(a, scope, now, comparableBandwidthBenchmarkId);
      final second = _metrics(b, scope, now, comparableBandwidthBenchmarkId);
      var order = _knownFirst(
        first.successRate,
        second.successRate,
        high: true,
      );
      if (order != 0) return order;
      order = _knownFirst(
        estimatedDistanceKm(primaryLocation, a.location),
        estimatedDistanceKm(primaryLocation, b.location),
      );
      if (order != 0) return order;
      order = _knownFirst(first.latencyMicros, second.latencyMicros);
      if (order != 0) return order;
      order = _knownFirst(
        first.bandwidthMbps,
        second.bandwidthMbps,
        high: true,
      );
      if (order != 0) return order;
      return a.routeId.compareTo(b.routeId);
    });
    return RecoveryRound._(
      this,
      scope,
      currentRouteId,
      preference,
      now,
      List.unmodifiable(ranked.map((candidate) => candidate.routeId)),
    );
  }

  bool _accepts(
    RecoveryCandidate candidate,
    RouteTypePreference preference,
    RecoveryScope scope,
    DateTime now,
  ) {
    final sample = candidate.serviceEvidence;
    return sample != null &&
        candidate.matchesType(preference, now) &&
        _matches(sample, scope, now, routeId: candidate.routeId) &&
        sample.exitIp == candidate.observedExitIp &&
        sample.status == Reachability.reachable;
  }

  ({double? successRate, int? latencyMicros, double? bandwidthMbps}) _metrics(
    RecoveryCandidate candidate,
    RecoveryScope scope,
    DateTime now,
    String? comparableBandwidthBenchmarkId,
  ) {
    final sample = candidate.performance;
    if (sample == null ||
        sample.scope != scope ||
        sample.routeId != candidate.routeId ||
        sample.exitIp != candidate.observedExitIp ||
        !_fresh(sample.observedAt, now)) {
      return (successRate: null, latencyMicros: null, bandwidthMbps: null);
    }
    final bandwidth = sample.bandwidth;
    final latency = sample.latency;
    return (
      successRate:
          sample.attempts >= 3 &&
              sample.successes >= 0 &&
              sample.successes <= sample.attempts
          ? sample.successes / sample.attempts
          : null,
      latencyMicros: latency != null && !latency.isNegative
          ? latency.inMicroseconds
          : null,
      bandwidthMbps:
          comparableBandwidthBenchmarkId != null &&
              comparableBandwidthBenchmarkId.isNotEmpty &&
              bandwidth != null &&
              bandwidth.benchmarkId == comparableBandwidthBenchmarkId &&
              bandwidth.mbps.isFinite &&
              bandwidth.mbps > 0
          ? bandwidth.mbps
          : null,
    );
  }
}

class RecoveryRound {
  RecoveryRound._(
    this._policy,
    this.scope,
    this.currentRouteId,
    this.preference,
    this.startedAt,
    this.orderedBackups,
  );

  final RouteRecoveryPolicy _policy;
  final RecoveryScope scope;
  final String currentRouteId;
  final RouteTypePreference preference;
  final DateTime startedAt;
  final List<String> orderedBackups;
  final _failedValidation = <String>{};
  final _issuedSwitches = <String>{};
  String? _pendingSwitch;
  bool _switched = false;

  /// Only a matching completion can release the one in-flight switch. A
  /// successful completion closes the round even if the feed has not yet
  /// published its new route generation.
  bool finishSwitch({
    required RecoveryScope latestScope,
    required String routeId,
    required bool applied,
  }) {
    if (latestScope != scope || _pendingSwitch != routeId) return false;
    _pendingSwitch = null;
    _switched = applied;
    return true;
  }

  /// Only one already-verified backup can be offered per call. An offered
  /// switch is consumed; on a failed attempt the next call can progress, but
  /// an obsolete round must never survive a successful route change.
  RecoveryDecision next({
    required RecoveryScope latestScope,
    required FaultEvidence evidence,
    required Iterable<RecoveryCandidate> latestCandidates,
    required DateTime now,
  }) {
    RecoveryDecision decision(
      RecoveryAction action,
      RecoveryFault fault, [
      String? routeId,
    ]) => RecoveryDecision(
      scope: scope,
      action: action,
      fault: fault,
      routeId: routeId,
    );
    if (latestScope != scope || now.isBefore(startedAt) || _switched) {
      return decision(RecoveryAction.keepCurrent, RecoveryFault.unknown);
    }
    final fault = _policy.classify(
      scope: scope,
      currentRouteId: currentRouteId,
      evidence: evidence,
      now: now,
    );
    if (fault != RecoveryFault.isolatedRouteFailure) {
      return decision(RecoveryAction.keepCurrent, fault);
    }
    if (_pendingSwitch case final pending?) {
      return decision(RecoveryAction.waitForSwitch, fault, pending);
    }
    if (_issuedSwitches.length >= _policy.maximumSwitchAttempts) {
      return decision(RecoveryAction.noBackup, fault);
    }
    final routes = _uniqueByRoute(latestCandidates);
    for (final id in orderedBackups) {
      if (_failedValidation.contains(id) || _issuedSwitches.contains(id)) {
        continue;
      }
      final candidate = routes[id];
      if (candidate == null || !candidate.matchesType(preference, now)) {
        continue;
      }
      final sample = candidate.serviceEvidence;
      if (sample == null ||
          !_policy._matches(sample, scope, now, routeId: id) ||
          sample.exitIp != candidate.observedExitIp ||
          !sample.observedAt.isAfter(startedAt)) {
        // This is a request for the caller to perform a bounded validation,
        // not permission to change the selection. After a completed timeout,
        // the caller supplies a fresh unreachable observation for this node.
        return decision(RecoveryAction.validateBackup, fault, id);
      }
      if (sample.status != Reachability.reachable) {
        _failedValidation.add(id);
        continue;
      }
      _issuedSwitches.add(id);
      _pendingSwitch = id;
      return decision(RecoveryAction.switchToBackup, fault, id);
    }
    return decision(RecoveryAction.noBackup, fault);
  }
}

Map<String, RecoveryCandidate> _uniqueByRoute(
  Iterable<RecoveryCandidate> candidates,
) {
  final unique = <String, RecoveryCandidate>{};
  final duplicates = <String>{};
  for (final candidate in candidates) {
    if (candidate.routeId.isEmpty || duplicates.contains(candidate.routeId)) {
      continue;
    }
    if (unique.containsKey(candidate.routeId)) {
      unique.remove(candidate.routeId);
      duplicates.add(candidate.routeId);
    } else {
      unique[candidate.routeId] = candidate;
    }
  }
  return unique;
}

int _knownFirst(num? a, num? b, {bool high = false}) {
  if (a == null) return b == null ? 0 : 1;
  if (b == null) return -1;
  return high ? b.compareTo(a) : a.compareTo(b);
}

/// Straight-line distance between approximate locations; not network latency.
double? estimatedDistanceKm(GeoPoint? a, GeoPoint? b) {
  bool valid(GeoPoint p) =>
      p.latitude.isFinite &&
      p.longitude.isFinite &&
      p.latitude.abs() <= 90 &&
      p.longitude.abs() <= 180;
  if (a == null || b == null || !valid(a) || !valid(b)) return null;
  double radians(double degrees) => degrees * math.pi / 180;
  final latDelta = radians(b.latitude - a.latitude);
  final lonDelta = radians(b.longitude - a.longitude);
  final latTerm = math.sin(latDelta / 2);
  final lonTerm = math.sin(lonDelta / 2);
  final haversine =
      latTerm * latTerm +
      math.cos(radians(a.latitude)) *
          math.cos(radians(b.latitude)) *
          lonTerm *
          lonTerm;
  final clamped = haversine.clamp(0.0, 1.0);
  return 2 * 6371.0088 * math.asin(math.sqrt(clamped));
}

/// Distances shown in row order: row 3 compares with row 2, not the ranking
/// reference. An unknown previous location is not skipped or treated as (0,0).
List<double?> adjacentRouteDistances(Iterable<RecoveryCandidate> rows) {
  GeoPoint? previous;
  final distances = <double?>[];
  for (final row in rows) {
    distances.add(estimatedDistanceKm(previous, row.location));
    previous = row.location;
  }
  return List.unmodifiable(distances);
}
