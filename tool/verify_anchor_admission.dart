import '../lib/smart_anchor/services/anchor_admission.dart';

const approved = (
  scope: 'sample-app',
  profileRevision: 'profile-1',
  networkGeneration: 1,
  coreEpoch: 1,
  routeVersion: 10,
  node: 'A',
  egressIp: '192.0.2.1',
);
final changed = (
  scope: approved.scope,
  profileRevision: approved.profileRevision,
  networkGeneration: approved.networkGeneration + 1,
  coreEpoch: approved.coreEpoch,
  routeVersion: approved.routeVersion + 1,
  node: 'B',
  egressIp: '192.0.2.2',
);
final gate = AnchorAdmission(scope: approved.scope);
int checks = 0;
void expect(bool value) {
  checks++;
  if (!value) throw StateError('Check $checks failed');
}

void main() {
  final g = gate.generation;
  expect(!gate.mayForward(generation: g, route: approved, now: 10));
  expect(!gate.acknowledgeBlock(generation: g, osVerified: false));
  expect(
    !gate.offerProbe(
      generation: g,
      route: approved,
      success: true,
      observedAt: 8,
      now: 10,
    ),
  );
  expect(gate.acknowledgeBlock(generation: g, osVerified: true));
  expect(
    !gate.offerProbe(
      generation: g,
      route: approved,
      success: false,
      observedAt: 8,
      now: 10,
    ),
  );
  expect(
    !gate.offerProbe(
      generation: g,
      route: approved,
      success: true,
      observedAt: 8,
      now: 40000,
    ),
  );
  expect(
    gate.offerProbe(
      generation: g,
      route: approved,
      success: true,
      observedAt: 8,
      now: 10,
    ),
  );
  expect(!gate.confirm(generation: g, route: changed, now: 12));
  expect(!gate.mayForward(generation: g, route: approved, now: 10));
  expect(gate.confirm(generation: g, route: approved, now: 12));
  expect(
    !gate.acknowledgeAllow(
      generation: g,
      route: approved,
      osVerified: false,
      now: 14,
    ),
  );
  expect(!gate.mayForward(generation: g, route: approved, now: 14));
  expect(
    gate.acknowledgeAllow(
      generation: g,
      route: approved,
      osVerified: true,
      now: 14,
    ),
  );
  expect(gate.mayForward(generation: g, route: approved, now: 15));
  expect(!gate.mayForward(generation: g, route: changed, now: 15));
  expect(
    !gate.renew(
      generation: g,
      route: approved,
      success: true,
      observedAt: 8,
      now: 16,
    ),
  );
  expect(
    gate.renew(
      generation: g,
      route: approved,
      success: true,
      observedAt: 20,
      now: 20,
    ),
  );
  expect(!gate.mayForward(generation: g, route: approved, now: 120020));
  final newer = gate.invalidate();
  expect(!gate.mayForward(generation: g, route: approved, now: 21));
  expect(
    !gate.acknowledgeAllow(
      generation: g,
      route: approved,
      osVerified: true,
      now: 21,
    ),
  );
  expect(gate.acknowledgeBlock(generation: newer, osVerified: true));
  expect(
    !gate.offerProbe(
      generation: g,
      route: changed,
      success: true,
      observedAt: 22,
      now: 23,
    ),
  );
  expect(!gate.mayForward(generation: newer, route: changed, now: 23));
  print('$checks checks passed');
}
