import 'dart:async';

import 'package:fl_clash/core/core.dart';
import 'package:fl_clash/providers/config.dart';
import 'package:fl_clash/providers/core.dart';
import 'package:fl_clash/providers/smart_anchor.dart';
import 'package:fl_clash/smart_anchor/models/service_toggle_config.dart';
import 'package:fl_clash/smart_anchor/services/profile_wiring.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:riverpod/riverpod.dart';

import '../helpers/core_mocks.dart';
import '../helpers/probe_dtos.dart';

class _MemorySmartAnchor extends SmartAnchor {
  @override
  SmartAnchorInput build() => SmartAnchorInput(
    services: [defaultServiceToggles.first.copyWith(isEnabled: true)],
  );

  @override
  void update(SmartAnchorInput next) => state = next;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late CoreMocks mocks;
  late MockCoreApi api;
  late ProviderContainer container;
  late SmartAnchor notifier;

  setUp(() {
    mocks = coreMocks();
    api = mocks.api;
    stubOutboundIp(api, (_) async => outboundIpOf(error: 'timeout'));
    stubCheckServices(
      api,
      (_) async => [serviceItem('claude', status: 'timeout')],
    );
    container = ProviderContainer(
      overrides: [
        coreHandlerProvider.overrideWithValue(mocks.controller),
        currentProfileIdProvider.overrideWithBuild((_, _) => 1),
        smartAnchorProvider.overrideWith(_MemorySmartAnchor.new),
      ],
    );
    container.listen(currentProfileIdProvider, (_, _) {});
    notifier = container.read(smartAnchorProvider.notifier);
  });

  tearDown(() => container.dispose());

  Future<int> probe({List<String> names = const ['A']}) => notifier.probeNodes(
    proxyNames: names,
    currentProxyName: 'A',
    force: true,
    updateThrottle: false,
  );

  test('overlapping rounds do not issue duplicate requests', () async {
    final pending = Completer<OutboundIp>();
    stubOutboundIp(api, (_) => pending.future);
    final first = probe();
    expect(await probe(), 0);
    verifyOutboundIp(api).called(1);
    pending.complete(outboundIpOf(error: 'timeout'));
    await first;
    expect(
      container.read(smartAnchorProvider).accessByService['claude'],
      contains('A'),
    );
    await probe();
    verifyOutboundIp(api).called(1);
  });

  test(
    'health checks finish while discovery is blocked and survive its merge',
    () async {
      final pending = Completer<OutboundIp>();
      stubOutboundIp(api, (_) => pending.future);
      final healthTime = DateTime.now().millisecondsSinceEpoch;
      stubCheckServices(api, (sweep) async {
        final health = sweep.timeout == 3000;
        return [
          serviceItem(
            'claude',
            status: health ? 'available' : 'timeout',
            checkedAt: health ? healthTime : healthTime - 1000,
          ),
        ];
      });
      final discovery = probe();
      expect(await notifier.probeHealth(proxyNames: ['A']), 1);
      final checked = container
          .read(smartAnchorProvider)
          .accessByService['claude']!['A']!;
      verify(
        () => api.checkServices(
          any(),
          any(),
          timeout: any(named: 'timeout', that: equals(3000)),
          guard: any(named: 'guard'),
        ),
      ).called(1);
      pending.complete(outboundIpOf(error: 'timeout'));
      await discovery;
      expect(
        container
            .read(smartAnchorProvider)
            .accessByService['claude']!['A']!
            .checkedAt,
        checked.checkedAt,
      );
    },
  );

  test('a profile change discards results and stops later chunks', () async {
    final pending = Completer<OutboundIp>();
    stubOutboundIp(api, (_) => pending.future);
    final first = probe(names: ['A', 'B', 'C', 'D', 'E']);
    container.read(currentProfileIdProvider.notifier).value = 2;
    pending.complete(outboundIpOf(error: 'timeout'));
    expect(await first, 0);
    verifyOutboundIp(api).called(4);
    expect(container.read(smartAnchorProvider).accessByService, isEmpty);
  });

  test('a failed lookup does not keep the round permanently busy', () async {
    stubOutboundIp(api, (_) async => throw StateError('probe failed'));
    expect(await probe(), 0);
    stubOutboundIp(api, (_) async => outboundIpOf(error: 'timeout'));
    await probe();
    expect(
      container.read(smartAnchorProvider).accessByService['claude'],
      contains('A'),
    );
  });

  test(
    'switching away and back still invalidates the in-flight round',
    () async {
      final pending = Completer<OutboundIp>();
      stubOutboundIp(api, (_) => pending.future);
      final first = probe();
      container.read(currentProfileIdProvider.notifier).value = 2;
      container.read(currentProfileIdProvider.notifier).value = 1;
      pending.complete(outboundIpOf(error: 'timeout'));
      expect(await first, 0);
      expect(container.read(smartAnchorProvider).accessByService, isEmpty);
    },
  );

  test('changing profiles does not inherit the previous throttle', () async {
    Future<int> throttled() =>
        notifier.probeNodes(proxyNames: ['A'], currentProxyName: 'A');
    await throttled();
    await throttled();
    verifyOutboundIp(api).called(1);
    container.read(currentProfileIdProvider.notifier).value = 2;
    await throttled();
    verifyOutboundIp(api).called(1);
  });
}
