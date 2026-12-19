import 'package:fl_clash/smart_anchor/models/switch_event.dart';
import 'package:fl_clash/smart_anchor/services/service_access.dart';
import 'package:fl_clash/smart_anchor/services/sticky_monitor.dart';
import 'package:flutter_test/flutter_test.dart';

ServiceAccessResult resultFor(String name, ServiceAccessReason reason) {
  return ServiceAccessResult(
    serviceId: 'youtube',
    proxyName: name,
    egressIp: '1.2.3.4',
    reason: reason,
    checkedAt: DateTime.now().millisecondsSinceEpoch,
  );
}

FailoverTarget? note(
  FailoverGuard guard, {
  String currentName = 'A',
  ServiceAccessReason? reason = ServiceAccessReason.blocked,
  List<String> preferred = const [],
  List<String> fallback = const [],
  Map<String, ServiceAccessResult> accessByProxy = const {},
  bool addVerified = true,
  int nowMs = 1000,
  int? probeAtMs,
}) {
  final recordedAt = probeAtMs != null && probeAtMs > nowMs ? probeAtMs : nowMs;
  return guard.noteResult(
    serviceId: 'youtube',
    currentName: currentName,
    reason: reason,
    preferred: preferred,
    fallback: fallback,
    accessByProxy: {
      if (addVerified)
        for (final name in [...preferred, ...fallback])
          name: ServiceAccessResult(
            serviceId: 'youtube',
            proxyName: name,
            egressIp: '1.2.3.4',
            reason: ServiceAccessReason.accessible,
            checkedAt: recordedAt,
          ),
      ...accessByProxy,
    },
    nowMs: recordedAt,
    probeAtMs: probeAtMs,
  );
}

void main() {
  group('health standby scheduling', () {
    const now = 1000000;
    ServiceAccessResult access(
      String name,
      int checkedAt, {
      ServiceAccessReason reason = ServiceAccessReason.networkFailed,
      String? borrowedFrom,
    }) => ServiceAccessResult(
      serviceId: 'youtube',
      proxyName: name,
      egressIp: '1.2.3.4',
      reason: reason,
      checkedAt: checkedAt,
      borrowedFrom: borrowedFrom,
    );

    List<String> select(Map<String, ServiceAccessResult> results) =>
        selectHealthStandbys(
          ranked: ['current', 'DIRECT', 'A', 'B', 'C', 'REJECT'],
          currentName: 'current',
          serviceId: 'youtube',
          accessByProxy: results,
          nowMs: now,
        );

    test('recent failures yield to later candidates', () {
      expect(select({'A': access('A', now - 10)}), ['B', 'C']);
    });

    test('exhausted candidates are retried oldest first', () {
      expect(
        select({
          'A': access('A', now - 10),
          'B': access('B', now - 30),
          'C': access('C', now - 20),
        }),
        ['B', 'C'],
      );
    });

    test('old failures and borrowed failures keep route priority', () {
      expect(
        select({
          'A': access('A', now - 120000),
          'B': access('B', now - 10, borrowedFrom: 'claude'),
        }),
        ['A', 'B'],
      );
    });

    test('a recovered candidate regains its route priority', () {
      expect(
        select({
          'A': access('A', now - 10, reason: ServiceAccessReason.accessible),
        }),
        ['A', 'B'],
      );
    });
  });

  SwitchEvent switched(
    int time, {
    String service = 'youtube',
    String to = 'B',
  }) {
    return SwitchEvent(
      serviceId: service,
      fromProxy: 'A',
      toProxy: to,
      reason: 'networkFailed',
      switchedAt: time,
    );
  }

  test('restored history is sorted, idempotent and service-specific', () {
    final guard = FailoverGuard();
    final history = {
      'youtube': [switched(180000), switched(1000), switched(90000)],
      'claude': [switched(200000, service: 'claude')],
    };
    guard.restoreSwitches(history, 210000);
    guard.restoreSwitches(history, 210000);
    expect(guard.isFrozen('youtube', 210000), isTrue);
    expect(guard.isFrozen('claude', 210000), isFalse);
    expect(guard.frozenUntilMs('youtube', 210000), 601000);
    expect(guard.isFrozen('youtube', 601001), isFalse);
  });

  test('old, mismatched and unchanged events do not consume the budget', () {
    final guard = FailoverGuard();
    guard.restoreSwitches({
      'youtube': [
        switched(1),
        switched(650000, service: 'claude'),
        switched(650000, to: 'A'),
        switched(0),
      ],
    }, 700000);
    note(guard, preferred: ['B'], nowMs: 700001);
    expect(note(guard, preferred: ['B'], nowMs: 700002)?.name, 'B');
  });

  test('restored latest switch determines cooldown regardless of order', () {
    final guard = FailoverGuard();
    guard.restoreSwitches({
      'youtube': [switched(150000), switched(1000)],
    }, 160000);
    note(guard, preferred: ['B'], nowMs: 160001);
    expect(note(guard, preferred: ['B'], nowMs: 160002), isNull);
    note(guard, preferred: ['B'], nowMs: 210000);
    expect(note(guard, preferred: ['B'], nowMs: 210001)?.name, 'B');
  });

  test('clock rollback keeps distinct switches but bounds the freeze', () {
    final guard = FailoverGuard();
    guard.restoreSwitches({
      'youtube': [switched(200000), switched(300000), switched(400000)],
    }, 100000);
    expect(guard.isFrozen('youtube', 100000), isTrue);
    expect(guard.isFrozen('youtube', 700001), isFalse);
  });

  test('unconfirmed proposals do not consume the freeze budget', () {
    final guard = FailoverGuard();
    for (var i = 0; i < 8; i++) {
      note(guard, preferred: ['B'], nowMs: 1000 + i * 2000);
      expect(note(guard, preferred: ['B'], nowMs: 2000 + i * 2000)?.name, 'B');
    }
    expect(guard.isFrozen('youtube', 17000), isFalse);
  });

  test('confirmed switches enter cooldown before another decision', () {
    final guard = FailoverGuard();
    guard.confirmSwitch('youtube', 1000);
    note(guard, preferred: ['B'], nowMs: 2000);
    expect(note(guard, preferred: ['B'], nowMs: 3000), isNull);
    note(guard, preferred: ['B'], nowMs: 62000);
    expect(note(guard, preferred: ['B'], nowMs: 63000)?.name, 'B');
  });

  test('reading one failed probe twice does not confirm a failure', () {
    final guard = FailoverGuard();
    expect(note(guard, preferred: ['B'], nowMs: 1000), isNull);
    expect(note(guard, preferred: ['B'], nowMs: 1000), isNull);
    expect(note(guard, preferred: ['B'], nowMs: 2000)?.name, 'B');
  });

  test(
    'a candidate that recently failed the network is not a failover target',
    () {
      final guard = FailoverGuard();
      final access = {'B': resultFor('B', ServiceAccessReason.networkFailed)};
      note(guard, preferred: ['B'], accessByProxy: access, nowMs: 1000);
      expect(
        note(guard, preferred: ['B'], accessByProxy: access, nowMs: 2000),
        isNull,
      );
    },
  );

  test('two failures switch once, and a recovered node never pulls back', () {
    final guard = FailoverGuard();
    const preferred = ['A', 'B'];
    expect(note(guard, preferred: preferred), isNull);
    final target = note(guard, preferred: preferred, nowMs: 2000);
    expect(target?.name, 'B');
    expect(target?.isFallback, isFalse);
    expect(
      note(
        guard,
        currentName: 'B',
        reason: ServiceAccessReason.accessible,
        preferred: preferred,
        nowMs: 3000,
      ),
      isNull,
    );
  });

  test('all failure reasons require direct, fresh standby evidence', () {
    for (final reason in [
      ServiceAccessReason.blocked,
      ServiceAccessReason.restricted,
      ServiceAccessReason.networkFailed,
    ]) {
      final guard = FailoverGuard();
      note(guard, preferred: ['B'], addVerified: false, reason: reason);
      expect(
        note(
          guard,
          preferred: ['B'],
          addVerified: false,
          reason: reason,
          nowMs: 2000,
        ),
        isNull,
      );
    }
  });

  test('ranking changes alone never switch the current node', () {
    final guard = FailoverGuard();
    expect(
      note(
        guard,
        reason: ServiceAccessReason.accessible,
        preferred: ['B', 'A'],
      ),
      isNull,
    );
  });

  test('a manual switch resets the failure count', () {
    final guard = FailoverGuard();
    const preferred = ['A', 'B'];
    note(guard, preferred: preferred);
    expect(note(guard, currentName: 'B', preferred: preferred), isNull);
  });

  test('never switches to a region-blocked node', () {
    final guard = FailoverGuard();
    const preferred = ['A', 'B'];
    final access = {'B': resultFor('B', ServiceAccessReason.regionBlocked)};
    note(guard, preferred: preferred, accessByProxy: access);
    expect(
      note(guard, preferred: preferred, accessByProxy: access, nowMs: 2000),
      isNull,
    );
  });

  test('split blocking verdicts count toward failover like regionBlocked', () {
    for (final reason in [
      ServiceAccessReason.ispBlocked,
      ServiceAccessReason.restricted,
      ServiceAccessReason.blocked,
    ]) {
      final guard = FailoverGuard();
      const preferred = ['A', 'B'];
      expect(note(guard, reason: reason, preferred: preferred), isNull);
      final target = note(
        guard,
        reason: reason,
        preferred: preferred,
        nowMs: 2000,
      );
      expect(target?.name, 'B', reason: '$reason');
    }
  });

  test('never switches to a node carrying a split blocking verdict', () {
    for (final reason in [
      ServiceAccessReason.ispBlocked,
      ServiceAccessReason.restricted,
      ServiceAccessReason.blocked,
    ]) {
      final guard = FailoverGuard();
      const preferred = ['A', 'B'];
      final access = {'B': resultFor('B', reason)};
      note(guard, preferred: preferred, accessByProxy: access);
      expect(
        note(guard, preferred: preferred, accessByProxy: access, nowMs: 2000),
        isNull,
        reason: '$reason',
      );
    }
  });

  test('borrowed evidence cannot qualify a candidate', () {
    final guard = FailoverGuard();
    const preferred = ['A', 'B'];
    final access = {
      'B': ServiceAccessResult(
        serviceId: 'youtube',
        proxyName: 'B',
        egressIp: '1.2.3.4',
        reason: ServiceAccessReason.regionBlocked,
        checkedAt: DateTime.now().millisecondsSinceEpoch,
        borrowedFrom: 'google',
      ),
    };
    note(guard, preferred: preferred, accessByProxy: access);
    final target = note(
      guard,
      preferred: preferred,
      accessByProxy: access,
      nowMs: 2000,
    );
    expect(target, isNull);
  });

  test('never switches to a built-in target', () {
    final guard = FailoverGuard();
    const preferred = ['A', 'REJECT', 'DIRECT', 'REJECT-DROP', 'B'];
    note(guard, preferred: preferred);
    final target = note(guard, preferred: preferred, nowMs: 2000);
    expect(target?.name, 'B');
    expect(target?.isFallback, isFalse);
  });

  test('no more than three switches in ten minutes, then frozen', () {
    final guard = FailoverGuard(cooldownMs: 0);
    const preferred = ['A', 'B', 'C', 'D', 'E'];
    var current = 'A';
    var switches = 0;
    for (var cycle = 0; cycle < 8; cycle++) {
      FailoverTarget? target;
      for (var attempt = 0; attempt < 2; attempt++) {
        target = note(
          guard,
          currentName: current,
          preferred: preferred,
          nowMs: 1000 + cycle * 1000,
          probeAtMs: 1000 + cycle * 1000 + attempt,
        );
      }
      if (target != null) {
        guard.confirmSwitch('youtube', 1000 + cycle * 1000);
        switches += 1;
        current = target.name;
      }
    }
    expect(switches, 3);
  });

  test('a service outage never counts as a node failure', () {
    final guard = FailoverGuard();
    const preferred = ['A', 'B'];
    note(guard, reason: ServiceAccessReason.serviceDown, preferred: preferred);
    expect(
      note(
        guard,
        reason: ServiceAccessReason.serviceDown,
        preferred: preferred,
        nowMs: 2000,
      ),
      isNull,
    );
  });

  test('preferred candidates win over fallback ones', () {
    final guard = FailoverGuard();
    note(guard, preferred: ['K1'], fallback: ['U1']);
    final target = note(
      guard,
      preferred: ['K1'],
      fallback: ['U1'],
      nowMs: 2000,
    );
    expect(target?.name, 'K1');
    expect(target?.isFallback, isFalse);
  });

  test('fallback is used and flagged when no preferred candidate remains', () {
    final guard = FailoverGuard();
    const fallback = ['U1', 'U2'];
    note(guard, fallback: fallback);
    final target = note(guard, fallback: fallback, nowMs: 2000);
    expect(target?.name, 'U1');
    expect(target?.isFallback, isTrue);
  });

  test('fallback scan skips built-in and region-blocked names too', () {
    final guard = FailoverGuard();
    const fallback = ['DIRECT', 'U-blocked', 'U2'];
    final access = {
      'U-blocked': resultFor('U-blocked', ServiceAccessReason.regionBlocked),
    };
    note(guard, fallback: fallback, accessByProxy: access);
    final target = note(
      guard,
      fallback: fallback,
      accessByProxy: access,
      nowMs: 2000,
    );
    expect(target?.name, 'U2');
    expect(target?.isFallback, isTrue);
  });

  test('a blocked preferred layer falls through to the fallback layer', () {
    final guard = FailoverGuard();
    const preferred = ['K-blocked'];
    const fallback = ['U1'];
    final access = {
      'K-blocked': resultFor('K-blocked', ServiceAccessReason.regionBlocked),
    };
    note(
      guard,
      preferred: preferred,
      fallback: fallback,
      accessByProxy: access,
    );
    final target = note(
      guard,
      preferred: preferred,
      fallback: fallback,
      accessByProxy: access,
      nowMs: 2000,
    );
    expect(target?.name, 'U1');
    expect(target?.isFallback, isTrue);
  });

  test('lastCountedFailures keeps the count that led to a decision', () {
    final guard = FailoverGuard();
    const preferred = ['A', 'B'];
    expect(note(guard, preferred: preferred), isNull);
    expect(guard.lastCountedFailures, 1);
    expect(note(guard, preferred: preferred, nowMs: 2000)?.name, 'B');
    expect(guard.lastCountedFailures, 2);
  });

  test('freeze state is readable and lifts with the window', () {
    final guard = FailoverGuard(cooldownMs: 0);
    const preferred = ['A', 'B', 'C', 'D', 'E'];
    var current = 'A';
    for (var cycle = 0; cycle < 3; cycle++) {
      FailoverTarget? target;
      for (var attempt = 0; attempt < 2; attempt++) {
        target = note(
          guard,
          currentName: current,
          preferred: preferred,
          nowMs: 1000 + cycle * 1000,
          probeAtMs: 1000 + cycle * 1000 + attempt,
        );
      }
      current = target!.name;
      guard.confirmSwitch('youtube', 1000 + cycle * 1000);
    }
    // Switches landed at 1000, 2000, 3000 per the helper's second call.
    expect(guard.isFrozen('youtube', 3000), isTrue);
    expect(guard.frozenUntilMs('youtube', 3000), 1000 + 10 * 60 * 1000);
    expect(guard.isFrozen('youtube', 1000 + 10 * 60 * 1000 + 1), isFalse);
    expect(guard.frozenUntilMs('youtube', 1000 + 10 * 60 * 1000 + 1), isNull);
    expect(guard.isFrozen('claude', 3000), isFalse);
  });

  test('failures count once per probe across both layers', () {
    final guard = FailoverGuard();
    const preferred = ['K1'];
    const fallback = ['U1'];
    expect(note(guard, preferred: preferred, fallback: fallback), isNull);
    final target = note(
      guard,
      preferred: preferred,
      fallback: fallback,
      nowMs: 2000,
    );
    expect(target?.name, 'K1');
    expect(
      note(guard, currentName: 'K1', preferred: preferred, fallback: fallback),
      isNull,
    );
  });
}
