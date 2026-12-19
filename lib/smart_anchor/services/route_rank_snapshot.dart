import '../models/node_metadata.dart';
import 'link_quality.dart';
import 'profile_wiring.dart';
import 'route_recovery_policy.dart';
import 'service_access.dart';

/// A display snapshot, not authorization to use or switch any route.
typedef RouteRankRow = ({
  String name,
  VerifiedRouteType type,
  String? city,
  String? adminRegion,
  String? countryCode,
  double? distanceFromPreviousKm,
  int? latencyMs,
  double? successRate,
  bool isCurrent,
  bool isCandidate,
});

typedef _RankEntry = ({
  String name,
  NodeMetadataCache? metadata,
  VerifiedRouteType type,
  GeoPoint? location,
  double? distance,
  int? latency,
  double? successRate,
  bool qualified,
});

/// Ranks only group-supplied leaf names; never infer identity from exit IP.
/// Restored name-keyed observations from another session are not attributed to
/// the rank until the current profile has produced its own route observation.
List<RouteRankRow> buildRouteRankSnapshot({
  required SmartAnchorInput smart,
  required int? profileId,
  required String serviceId,
  required String? primaryName,
  required Iterable<String> routeNames,
  required LinkSummary Function(String) quality,
  required DateTime now,
  int? observedSinceMs,
  int? Function(String)? latency,
  bool preserveOrder = false,
}) {
  final names = routeNames.where((name) => name.isNotEmpty).toSet();
  final nowMs = now.millisecondsSinceEpoch;
  final preference = smart.routeTypePreferenceFor(profileId);
  final service = smart.services
      .where((s) => s.serviceId == serviceId)
      .firstOrNull;
  final qualified = service == null || !service.isEnabled
      ? const <String>{}
      : candidateDecisionForService(
          smart,
          service,
          names.toList(),
          currentName: primaryName,
        ).decision.qualified.toSet();

  NodeMetadataCache? observation(String? name) {
    final value = smart.metadataByProxy[name];
    if (name == null ||
        value == null ||
        profileId == null ||
        observedSinceMs == null ||
        value.proxyName != name ||
        value.egressIp.isEmpty ||
        value.updatedAt < observedSinceMs ||
        value.updatedAt > nowMs ||
        nowMs - value.updatedAt >= value.ttlHours * 3600000) {
      return null;
    }
    return value;
  }

  GeoPoint? point(NodeMetadataCache? m) {
    if (m == null ||
        m.countryDisputed ||
        (m.latitude == 0 && m.longitude == 0) ||
        !m.latitude.isFinite ||
        m.latitude.abs() > 90 ||
        !m.longitude.isFinite ||
        m.longitude.abs() > 180) {
      return null;
    }
    return (latitude: m.latitude, longitude: m.longitude);
  }

  final primary = point(observation(primaryName));
  final entries = <_RankEntry>[];
  for (final name in names) {
    final m = observation(name);
    final type = switch (m?.ipType.trim().toLowerCase()) {
      'residential' => VerifiedRouteType.residential,
      'hosting' || 'datacenter' => VerifiedRouteType.datacenter,
      'mobile' || 'business' => VerifiedRouteType.other,
      _ => VerifiedRouteType.unknown,
    };
    if (preference == RouteTypePreference.residential &&
            type != VerifiedRouteType.residential ||
        preference == RouteTypePreference.datacenter &&
            type != VerifiedRouteType.datacenter) {
      continue;
    }
    final location = point(m);
    final access = smart.accessByService[serviceId]?[name];
    final measured = m == null ? null : quality(name);
    final isCandidate =
        qualified.contains(name) &&
        m != null &&
        measured?.successRate != null &&
        measured!.successRate! > 0 &&
        access != null &&
        access.serviceId == serviceId &&
        access.proxyName == name &&
        access.borrowedFrom == null &&
        access.egressIp == m.egressIp &&
        access.isAccessible &&
        access.checkedAt >= observedSinceMs! &&
        access.checkedAt <= nowMs &&
        nowMs - access.checkedAt <= const Duration(minutes: 2).inMilliseconds;
    final nativeDelay = m == null ? null : latency?.call(name);
    entries.add((
      name: name,
      metadata: m,
      type: type,
      location: location,
      distance: estimatedDistanceKm(primary, location),
      latency: nativeDelay != null && nativeDelay >= 0 ? nativeDelay : null,
      successRate: measured?.successRate,
      qualified: isCandidate,
    ));
  }

  int compareKnown(num? a, num? b) {
    if (a == null) return b == null ? 0 : 1;
    if (b == null) return -1;
    return a.compareTo(b);
  }

  if (!preserveOrder) {
    entries.sort((a, b) {
      if (a.name == primaryName) return -1;
      if (b.name == primaryName) return 1;
      if (a.qualified != b.qualified) return a.qualified ? -1 : 1;
      final reliability = compareKnown(
        a.successRate == null ? null : -a.successRate!,
        b.successRate == null ? null : -b.successRate!,
      );
      if (reliability != 0) return reliability;
      final distance = compareKnown(a.distance, b.distance);
      if (distance != 0) return distance;
      final delay = compareKnown(a.latency, b.latency);
      if (delay != 0) return delay;
      return a.name.compareTo(b.name);
    });
  }
  GeoPoint? previous;
  return List.unmodifiable(
    entries.map((entry) {
      final distance = estimatedDistanceKm(previous, entry.location);
      previous = entry.location;
      final m = entry.metadata;
      return (
        name: entry.name,
        type: entry.type,
        city: m?.city,
        adminRegion: m?.adminRegion,
        countryCode: m?.countryDisputed == false ? m?.countryCode : null,
        distanceFromPreviousKm: distance,
        latencyMs: entry.latency,
        successRate: entry.successRate,
        isCurrent: entry.name == primaryName,
        isCandidate: entry.qualified,
      );
    }),
  );
}

bool routeRecoveryNeedsLocalProof({
  required SmartAnchorInput smart,
  required String serviceId,
  required String? currentName,
  required int observedSinceMs,
  required DateTime now,
}) {
  if (!smart.autoFailoverEnabled || currentName == null) return false;
  final value = smart.accessByService[serviceId]?[currentName];
  final currentIp = smart.metadataByProxy[currentName]?.egressIp;
  final nowMs = now.millisecondsSinceEpoch;
  return value != null &&
      currentIp != null &&
      currentIp.isNotEmpty &&
      value.serviceId == serviceId &&
      value.proxyName == currentName &&
      value.egressIp == currentIp &&
      value.borrowedFrom == null &&
      value.reason == ServiceAccessReason.networkFailed &&
      value.checkedAt >= observedSinceMs &&
      value.checkedAt <= nowMs &&
      nowMs - value.checkedAt <= const Duration(minutes: 2).inMilliseconds;
}
