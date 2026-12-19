import 'dart:io';

enum AnchorAdmissionStage {
  waitingForOsBlock,
  waitingForProbe,
  waitingForUser,
  waitingForOsAllow,
  allowed,
}

typedef AnchorRoute = ({
  String scope,
  String profileRevision,
  int networkGeneration,
  int coreEpoch,
  int routeVersion,
  String node,
  String egressIp,
});

class AnchorAdmission {
  AnchorAdmission({required this.scope});

  static const probeLimitMs = 30 * 1000;
  static const permitLimitMs = 120 * 1000;

  final String scope;
  int _generation = 0;
  var _stage = AnchorAdmissionStage.waitingForOsBlock;
  AnchorRoute? _route;
  int? _observedAt;
  int? _leaseUntil;

  int get generation => _generation;
  AnchorAdmissionStage get stage => _stage;

  int invalidate() {
    _generation++;
    _route = null;
    _observedAt = null;
    _leaseUntil = null;
    _stage = AnchorAdmissionStage.waitingForOsBlock;
    return _generation;
  }

  bool acknowledgeBlock({required int generation, required bool osVerified}) {
    if (generation != _generation ||
        _stage != AnchorAdmissionStage.waitingForOsBlock ||
        !osVerified) {
      return false;
    }
    _stage = AnchorAdmissionStage.waitingForProbe;
    return true;
  }

  bool offerProbe({
    required int generation,
    required AnchorRoute route,
    required bool success,
    required int observedAt,
    required int now,
  }) {
    if (generation != _generation ||
        _stage != AnchorAdmissionStage.waitingForProbe ||
        !_validProof(route, success, observedAt, now)) {
      return false;
    }
    _route = route;
    _observedAt = observedAt;
    _stage = AnchorAdmissionStage.waitingForUser;
    return true;
  }

  bool confirm({
    required int generation,
    required AnchorRoute route,
    required int now,
  }) {
    if (generation != _generation ||
        _stage != AnchorAdmissionStage.waitingForUser ||
        !_matchesFreshProbe(route, now)) {
      return false;
    }
    _stage = AnchorAdmissionStage.waitingForOsAllow;
    return true;
  }

  bool acknowledgeAllow({
    required int generation,
    required AnchorRoute route,
    required bool osVerified,
    required int now,
  }) {
    if (generation != _generation ||
        _stage != AnchorAdmissionStage.waitingForOsAllow ||
        !osVerified ||
        !_matchesFreshProbe(route, now)) {
      return false;
    }
    _leaseUntil = now + permitLimitMs;
    _stage = AnchorAdmissionStage.allowed;
    return true;
  }

  bool mayForward({
    required int generation,
    required AnchorRoute route,
    required int now,
  }) =>
      generation == _generation &&
      _stage == AnchorAdmissionStage.allowed &&
      _route == route &&
      _observedAt != null &&
      now >= _observedAt! &&
      _leaseUntil != null &&
      now < _leaseUntil!;

  bool renew({
    required int generation,
    required AnchorRoute route,
    required bool success,
    required int observedAt,
    required int now,
  }) {
    if (!mayForward(generation: generation, route: route, now: now) ||
        !_validProof(route, success, observedAt, now) ||
        observedAt <= _observedAt!) {
      return false;
    }
    _observedAt = observedAt;
    _leaseUntil = now + permitLimitMs;
    return true;
  }

  bool _matchesFreshProbe(AnchorRoute route, int now) {
    final at = _observedAt;
    return _route == route &&
        at != null &&
        now >= at &&
        now - at < probeLimitMs;
  }

  bool _validProof(AnchorRoute route, bool success, int observedAt, int now) =>
      success &&
      route.scope == scope &&
      scope.isNotEmpty &&
      route.profileRevision.isNotEmpty &&
      route.networkGeneration > 0 &&
      route.coreEpoch > 0 &&
      route.routeVersion > 0 &&
      route.node.isNotEmpty &&
      route.node != 'DIRECT' &&
      route.node != 'REJECT' &&
      route.node != 'REJECT-DROP' &&
      InternetAddress.tryParse(route.egressIp) != null &&
      observedAt >= 0 &&
      now >= observedAt &&
      now - observedAt < probeLimitMs;
}
