typedef LinkKey = ({int? profile, String service, String node, String ip});

enum LinkVerdict { success, networkFailure }

typedef _Sample = ({int at, LinkVerdict verdict, int? latencyMs});
typedef LinkSummary = ({
  int samples,
  double? successRate,
  double? latencyVariationMs,
});

class LinkQualityWindow {
  LinkQualityWindow();

  static const maxAgeMs = 10 * 60 * 1000;
  static const maxSamples = 30;
  static const minSamples = 3;
  static const maxLinks = 128;

  final _links = <LinkKey, List<_Sample>>{};

  void record(
    LinkKey key, {
    required int at,
    required int now,
    required LinkVerdict verdict,
    int? latencyMs,
  }) {
    if (key.ip.isEmpty || at <= 0 || at > now || now - at > maxAgeMs) return;
    _links.removeWhere(
      (k, samples) =>
          samples.isEmpty ||
          samples.last.at > now ||
          now - samples.last.at > maxAgeMs,
    );
    final previous = _links[key];
    if (previous != null && previous.last.at >= at) return;
    _links.remove(key);
    final samples = _links[key] = previous ?? [];
    samples.removeWhere((sample) => now - sample.at > maxAgeMs);
    samples.add((at: at, verdict: verdict, latencyMs: latencyMs));
    if (samples.length > maxSamples) samples.removeAt(0);
    if (_links.length > maxLinks) _links.remove(_links.keys.first);
  }

  int? latestLatency(LinkKey key, int now, {int sinceMs = 0}) {
    final samples = _links[key];
    if (samples == null) return null;
    for (final s in samples.reversed) {
      if (s.at >= sinceMs &&
          s.at <= now &&
          now - s.at <= maxAgeMs &&
          s.verdict == LinkVerdict.success &&
          (s.latencyMs ?? 0) > 0) {
        return s.latencyMs;
      }
    }
    return null;
  }

  LinkSummary summary(LinkKey key, int now, {int sinceMs = 0}) {
    final samples = (_links[key] ?? const <_Sample>[])
        .where((s) => s.at >= sinceMs && s.at <= now && now - s.at <= maxAgeMs)
        .toList();
    final good = samples.where((s) => s.verdict == LinkVerdict.success);
    final delays = [
      for (final s in good)
        if (s.latencyMs case final int ms when ms > 0) ms,
    ];
    var variation = 0;
    for (var i = 1; i < delays.length; i++) {
      variation += (delays[i] - delays[i - 1]).abs();
    }
    return (
      samples: samples.length,
      successRate: samples.length < minSamples
          ? null
          : good.length / samples.length,
      latencyVariationMs: delays.length < minSamples
          ? null
          : variation / (delays.length - 1),
    );
  }
}

typedef TransferCounter = ({int id, int startedAt, int received});

double? observedDownloadMbps(
  Iterable<TransferCounter> before,
  Iterable<TransferCounter> after,
  Duration elapsed,
) {
  if (elapsed.inMicroseconds <= 0) return null;
  final baseline = {for (final c in before) (c.id, c.startedAt): c.received};
  var bytes = 0;
  for (final c in after) {
    final start = baseline[(c.id, c.startedAt)];
    if (start != null && c.received >= start) bytes += c.received - start;
  }
  return bytes > 0 ? bytes * 8 / elapsed.inMicroseconds : null;
}
