import 'package:fl_clash/smart_anchor/services/link_quality.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const key = (profile: 1, service: 'sample', node: 'A', ip: '192.0.2.1');

  test(
    'deduplicates observations and preserves unknown until sample floor',
    () {
      final history = LinkQualityWindow();
      void sample(int at, LinkVerdict verdict, [int? ms]) {
        history.record(key, at: at, now: 1000, verdict: verdict, latencyMs: ms);
      }

      sample(100, LinkVerdict.success, 100);
      sample(100, LinkVerdict.networkFailure);
      sample(200, LinkVerdict.success, 110);
      expect(history.summary(key, 1000).successRate, isNull);
      sample(300, LinkVerdict.networkFailure);
      sample(400, LinkVerdict.success, 130);
      expect(history.summary(key, 1000), (
        samples: 4,
        successRate: 0.75,
        latencyVariationMs: 15.0,
      ));
      expect(history.summary(key, 700000).samples, 0);
    },
  );

  test('new profile, service, node or exit never inherits old evidence', () {
    final history = LinkQualityWindow();
    history.record(key, at: 1, now: 1, verdict: LinkVerdict.success);
    for (final other in [
      (profile: 2, service: key.service, node: key.node, ip: key.ip),
      (profile: 1, service: 'other', node: key.node, ip: key.ip),
      (profile: 1, service: key.service, node: 'B', ip: key.ip),
      (profile: 1, service: key.service, node: key.node, ip: '192.0.2.2'),
    ]) {
      expect(history.summary(other, 1).samples, 0);
    }
  });

  test('observes only growing counters on the same connections', () {
    const before = [
      (id: 1, startedAt: 10, received: 10),
      (id: 2, startedAt: 20, received: 100),
    ];
    const after = [
      (id: 1, startedAt: 10, received: 1000010),
      (id: 2, startedAt: 21, received: 1000000),
    ];
    const elapsed = Duration(seconds: 2);
    expect(observedDownloadMbps(before, after, elapsed), 4.0);
    expect(observedDownloadMbps(before, before, elapsed), isNull);
    expect(observedDownloadMbps(before, after, Duration.zero), isNull);
  });
}
