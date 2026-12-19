part of '../action.dart';

/// Whether switching [groupName] must close live connections even when
/// the global setting is off. A smart-group switch changes the egress a
/// service's long-lived connections were opened through; leaving them
/// alive would keep the account on the old exit after a lock change or a
/// failover moved the group, so smart groups and machine-driven switches
/// always close.
bool smartSwitchForcesClose({
  required String groupName,
  required String trigger,
  required SmartAnchorInput smart,
}) {
  if (trigger == 'lock-change' || trigger.startsWith('auto-failover')) {
    return true;
  }
  for (final service in smart.services) {
    if (service.isEnabled && smartGroupName(service) == groupName) {
      return true;
    }
  }
  return false;
}

Map<String, int> flattenDelays(DelayMap delayMap) {
  final delays = <String, int>{};
  for (final byProxy in delayMap.values) {
    for (final entry in byProxy.entries) {
      final value = entry.value;
      if (value == null) {
        continue;
      }
      final existing = delays[entry.key];
      if (existing == null ||
          (value >= 0 && (existing < 0 || value < existing))) {
        delays[entry.key] = value;
      }
    }
  }
  return delays;
}

bool _smartCandidatePoolsChangedTask(
  (SmartAnchorInput, SmartAnchorInput, List<String>) inputs,
) => smartCandidatePoolsChanged(inputs.$1, inputs.$2, inputs.$3);

class _DelayTestTarget {
  const _DelayTestTarget({
    required this.proxyName,
    required this.testUrl,
    required this.key,
  });

  final String proxyName;
  final String testUrl;
  final String key;
}

typedef _DelayTestBatch = ({List<Proxy> proxies, String? testUrl});

/// The tests queued or running, shared by every request until all have settled.
class _DelayWindow {
  final TaskPool pool = TaskPool(maxConcurrentDelayTests);
  final Map<String, Future<void>> probes = {};
  final Completer<void> cancelled = Completer<void>();
}

@Riverpod(keepAlive: true)
class ProxiesAction extends _$ProxiesAction {
  CoreController get _core => ref.read(coreHandlerProvider);

  _DelayWindow? _delayWindow;

  final Map<String, String> _pendingSelectedRollback = {};

  Future<void>? _groupBuild;

  Future<void>? _nextGroupBuild;

  /// Outlives a failed watch, so that the next reload reopens it.
  StreamSubscription<ProxyUpdate>? _groupsFeed;

  Completer<void> _groupsSnapshot = Completer<void>()..complete();

  @override
  void build() {
    ref.onDispose(() => _delayWindow?.cancelled.complete());
    ref.onDispose(closeGroupsFeed);
    ref.onDispose(() => _smartAnchorMonitorTimer?.cancel());
    ref.listen(
      smartAnchorProvider.select((state) => state.switchEvents),
      (_, history) => _failoverGuard.restoreSwitches(
        history,
        DateTime.now().millisecondsSinceEpoch,
      ),
      fireImmediately: true,
    );
    ref.listen(isStartProvider, (_, started) {
      if (started) {
        _smartAnchorMonitorTimer ??= Timer.periodic(
          smartAnchorMonitorInterval,
          (_) => unawaited(smartAnchorMonitorTick()),
        );
        unawaited(Future<void>.microtask(smartAnchorMonitorTick));
      } else {
        _smartAnchorMonitorTimer?.cancel();
        _smartAnchorMonitorTimer = null;
      }
    }, fireImmediately: true);
    ref.listen(coreStatusProvider, (_, next) {
      if (next != CoreStatus.connected) {
        cancelDelayTests();
      }
    });
  }

  void cancelDelayTests() {
    final window = _delayWindow;
    _delayWindow = null;
    window?.cancelled.complete();
    ref.read(pendingDelayTestsProvider.notifier).clear();
  }

  void openGroupsFeed() {
    ref.read(proxyWorkerProvider).onFailed = _recoverGroupsFeed;
    _watchGroups();
  }

  void closeGroupsFeed() {
    unawaited(_groupsFeed?.cancel());
    _groupsFeed = null;
    // A cancelled watch reports nothing more.
    _releaseGroupsWaiters();
  }

  /// A new watch lists at once what the open one reports only after a debounce.
  Future<void> reloadGroups() {
    if (_groupsFeed != null) {
      _watchGroups();
    }
    return groupsListed();
  }

  Future<void> groupsListed() async {
    await _groupsSnapshot.future;
    if (ref.mounted) {
      await updateGroups();
    }
  }

  void _watchGroups() {
    final updates = _core.api.watchProxies();
    unawaited(_groupsFeed?.cancel());
    if (_groupsSnapshot.isCompleted) {
      _groupsSnapshot = Completer<void>();
    }
    final worker = ref.read(proxyWorkerProvider);
    _groupsFeed = updates.listen(
      (update) {
        worker.apply(update);
        if (update is ProxiesReset) {
          _releaseGroupsWaiters();
        }
        unawaited(updateGroups());
      },
      onError: (Object error) {
        commonPrint.log(
          'proxies feed: ${compactError(error)}',
          logLevel: coreFailureLogLevel(error),
        );
        _releaseGroupsWaiters();
      },
      onDone: _releaseGroupsWaiters,
    );
  }

  void _releaseGroupsWaiters() {
    if (!_groupsSnapshot.isCompleted) {
      _groupsSnapshot.complete();
    }
  }

  void _recoverGroupsFeed(Object error) {
    if (_groupsFeed == null) {
      return;
    }
    commonPrint.log(
      'proxy worker failed, reopening proxies feed: ${compactError(error)}',
      logLevel: coreFailureLogLevel(error),
    );
    final worker = ref.read(proxyWorkerProvider);
    // Rearmed only by a good build: a snapshot that always fails would loop.
    worker
      ..onFailed = null
      ..onBuilt = () {
        worker
          ..onBuilt = null
          ..onFailed = _recoverGroupsFeed;
      };
    try {
      _watchGroups();
    } catch (reopenError) {
      commonPrint.log(
        'proxies feed reopen failed: ${compactError(reopenError)}',
        logLevel: coreFailureLogLevel(reopenError),
      );
    }
  }

  void updateGroupsDebounce([Duration? duration]) {
    debouncer.call(FunctionTag.updateGroups, updateGroups, duration: duration);
  }

  void changeProxyDebounce(
    String groupName,
    String proxyName, {
    String trigger = 'tap',
    VoidCallback? onApplied,
  }) {
    final profileId = ref.read(currentProfileIdProvider);
    _pendingSelectedRollback.putIfAbsent(
      groupName,
      () => _currentSelectedName(groupName),
    );
    ref
        .read(profilesActionProvider.notifier)
        .updateCurrentSelectedMap(groupName, proxyName);
    debouncer.call((FunctionTag.changeProxy, groupName), (
      String groupName,
      String proxyName,
    ) async {
      if (!ref.mounted || profileId != ref.read(currentProfileIdProvider)) {
        _pendingSelectedRollback.remove(groupName);
        return;
      }
      final applied = await changeProxy(
        groupName: groupName,
        proxyName: proxyName,
        trigger: trigger,
      );
      if (!ref.mounted || profileId != ref.read(currentProfileIdProvider)) {
        return;
      }
      if (applied) {
        onApplied?.call();
      }
      updateGroupsDebounce();
    }, args: [groupName, proxyName]);
  }

  String _currentSelectedName(String groupName) {
    return ref.read(currentProfileProvider)?.selectedMap[groupName] ?? '';
  }

  /// One build at a time; a call ends with the first build begun after it.
  Future<void> updateGroups() {
    if (_nextGroupBuild case final next?) {
      return next;
    }
    final running = _groupBuild;
    if (running == null) {
      return _startGroupBuild();
    }
    return _nextGroupBuild = running.then((_) {
      _nextGroupBuild = null;
      return _startGroupBuild();
    });
  }

  Future<void> _startGroupBuild() =>
      _groupBuild = _buildGroups().whenComplete(() => _groupBuild = null);

  Future<void> _buildGroups() async {
    try {
      final sortType = ref.read(
        proxiesStyleSettingProvider.select((state) => state.sortType),
      );
      final DelayMap delayMap = sortType == ProxiesSortType.delay
          ? ref.read(delayDataSourceProvider)
          : const {};
      final groups = await ref
          .read(proxyWorkerProvider)
          .build(
            sortType: sortType,
            delayMap: delayMap,
            defaultTestUrl: ref.read(
              patchClashConfigProvider.select((state) => state.testUrl),
            ),
            selectedMap: ref.read(
              currentProfileProvider.select(
                (state) => state?.selectedMap ?? {},
              ),
            ),
          );
      if (groups == null || !ref.mounted) {
        return;
      }
      ref.read(groupsProvider.notifier).value = groups;
      final smart = ref.read(smartAnchorProvider);
      if (smart.services.any((service) => service.isEnabled)) {
        final groupNames = {for (final group in groups) group.name};
        final names = <String>{};
        final currents = <String>[];
        for (final group in groups) {
          if (group.name.startsWith('🎯 Smart-') &&
              group.now != null &&
              !currents.contains(group.now)) {
            currents.add(group.now!);
          }
          for (final proxy in group.all) {
            if (!groupNames.contains(proxy.name)) {
              names.add(proxy.name);
            }
          }
        }
        // Must not be awaited: updateGroups runs inside the setup/start path
        // (applyProfile onUpdated, initCore), and a full auto delay test here
        // blocks the VPN start until every node has been tested.
        final pending =
            _smartAnchorProbeAfterDelayTest(
              groups: groups,
              names: names.toList(),
              current: currents.isEmpty ? '' : currents.last,
              currents: currents,
            ).catchError((Object e) {
              commonPrint.log('smart anchor auto delay test failed: $e');
            });
        smartAnchorAutoDelayTestForTesting = pending;
        unawaited(pending);
      }
      smartAnchorLockComplianceCheck();
    } catch (e) {
      commonPrint.log(
        'updateGroups failed: $e',
        logLevel: coreFailureLogLevel(e),
      );
    }
  }

  void updateCurrentGroupName(String groupName) {
    final profile = ref.read(currentProfileProvider);
    if (profile == null || profile.currentGroupName == groupName) return;
    ref
        .read(profilesProvider.notifier)
        .put(profile.copyWith(currentGroupName: groupName));
  }

  void updateCurrentUnfoldSet(Set<String> value) {
    final currentProfile = ref.read(currentProfileProvider);
    if (currentProfile == null) return;
    ref
        .read(profilesProvider.notifier)
        .put(currentProfile.copyWith(unfoldSet: value));
  }

  void setDelays(Iterable<Delay> delays) {
    ref.read(delayDataSourceProvider.notifier).setDelays(delays);
  }

  Future<bool> changeProxy({
    required String groupName,
    required String proxyName,
    String trigger = 'tap',
  }) async {
    final profilesAction = ref.read(profilesActionProvider.notifier);
    final rollbackName =
        _pendingSelectedRollback.remove(groupName) ??
        _currentSelectedName(groupName);
    profilesAction.updateCurrentSelectedMap(groupName, proxyName);
    final guardedSwitch = smartSwitchForcesClose(
      groupName: groupName,
      trigger: trigger,
      smart: ref.read(smartAnchorProvider),
    );
    final sync = ref.read(coreStateSyncProvider);
    final bool changed;
    sync.selectStarted(groupName);
    try {
      final result = await _core.api.selectProxy(groupName, proxyName);
      sync.selectEnded(groupName, result.seq);
      changed = result.changed;
    } catch (error) {
      commonPrint.log(
        'changeProxy($groupName -> $proxyName) failed: $error',
        logLevel: coreFailureLogLevel(error),
      );
      final groups = ref.read(groupsProvider);
      final group = groups.getGroup(groupName);
      final groupNames = {for (final item in groups) item.name};
      final memberNames = group == null
          ? const <String>[]
          : _memberNamesOf(group, groupNames);
      commonPrint.log(
        saSwitchFailedLine(
          groupName: groupName,
          target: proxyName,
          inGroup: memberNames.contains(proxyName),
          memberCount: memberNames.length,
        ),
      );
      // Only a refusal the Core itself answered blacklists the target; a
      // transport error says nothing about the target and must not block a
      // later retry.
      if (group != null && error is CoreMethodException) {
        _rejectedSwitchTargets['$groupName\x00$proxyName'] = _memberSignature(
          memberNames,
        );
      }
      profilesAction.updateCurrentSelectedMap(groupName, rollbackName);
      sync.selectEnded(groupName, null);
      dialogs.showBanner(
        currentAppLocalizations.changeProxyFailedTip,
        level: BannerLevel.error,
      );
      return false;
    }
    _rejectedSwitchTargets.remove('$groupName\x00$proxyName');
    if (!changed) {
      return false;
    }
    try {
      final closeAll = ref.read(appSettingProvider).closeConnections;
      if (closeAll || guardedSwitch) {
        await _core.api.closeConnections();
      } else {
        await _core.api.resetNetwork();
      }
    } catch (error) {
      commonPrint.log(
        'changeProxy($groupName -> $proxyName) connection reset failed: $error',
        logLevel: coreFailureLogLevel(error),
      );
    }
    // After the reset, which closes the probes out through the tunnel too.
    ref.read(routeTrackerProvider.notifier).markPicked();
    return true;
  }

  Future<void> updateProvider(
    ExternalProvider provider, {
    bool showLoading = false,
  }) async {
    final operation = showLoading
        ? ref
              .read(updatingKeysProvider.notifier)
              .start(provider.updatingKey, scope: UpdatingScope.core)
        : null;
    try {
      final clashProvidersAction = ref.read(
        clashProvidersActionProvider.notifier,
      );
      final ruleSet = await clashProvidersAction.remoteProviderOf(provider);
      if (ruleSet != null) {
        await clashProvidersAction.syncRemote(ruleSet);
      }
      await _core.api.updateProvider(provider.name);
      ref
          .read(providersProvider.notifier)
          .setProvider(await _core.api.getExternalProvider(provider.name));
    } finally {
      if (operation != null) {
        ref
            .read(updatingKeysProvider.notifier)
            .stop(provider.updatingKey, operation);
      }
    }
  }

  Future<void> sideLoadExternalProvider(
    ExternalProvider provider,
    String data, {
    bool showLoading = false,
  }) async {
    final operation = showLoading
        ? ref
              .read(updatingKeysProvider.notifier)
              .start(provider.updatingKey, scope: UpdatingScope.core)
        : null;
    try {
      await _core.api.sideLoadProvider(provider.name, data);
      ref
          .read(providersProvider.notifier)
          .setProvider(await _core.api.getExternalProvider(provider.name));
    } finally {
      if (operation != null) {
        ref
            .read(updatingKeysProvider.notifier)
            .stop(provider.updatingKey, operation);
      }
    }
  }

  Future<void> addToLocalProxies(String proxyName) async {
    final appLocalizations = currentAppLocalizations;
    final definition = await _core.api.proxyDefinition(proxyName);
    if (definition == null) {
      throw MessageException(
        appLocalizations.customIssueMissingProxies(proxyName),
      );
    }
    final (proxies, groupNames) = await (
      database.customProxiesDao.query().get(),
      database.proxyGroupsDao.names().get(),
    ).wait;
    final (:name, :added) = importProxy(
      definition,
      existing: [for (final proxy in proxies) proxy.definition],
      groupNames: groupNames.toSet(),
    );
    if (added == null) {
      dialogs.showBanner(appLocalizations.alreadyInLocalProxies(name));
      return;
    }
    final order = indexing.generateKeyBetween(
      proxies.map((proxy) => proxy.order).nonNulls.lastOrNull,
      null,
    );
    await database.customProxies.put(
      CustomProxy.fromDefinition(added).copyWith(order: order).toCompanion(),
    );
    dialogs.showBanner(appLocalizations.addedToLocalProxies(name));
  }

  /// A tap on one node does not wait behind the tests already queued.
  Future<void> proxyDelayTest(Proxy proxy, [String? testUrl]) {
    return _runDelayTests([
      (proxies: [proxy], testUrl: testUrl),
    ], queued: false);
  }

  Future<void> delayTest(List<Proxy> proxies, [String? testUrl]) async {
    await _runDelayTests([(proxies: proxies, testUrl: testUrl)]);
    ref.read(sortNumProvider.notifier).add();
  }

  Future<void> delayTestGroups(List<Group> groups) async {
    await _runDelayTests([
      for (final group in groups) (proxies: group.all, testUrl: group.testUrl),
    ]);
    ref.read(sortNumProvider.notifier).add();
  }

  Future<void> delayTestPageGroup(
    String groupName, {
    bool matchSearch = true,
  }) async {
    final group = ref.read(groupsProvider).getGroup(groupName);
    if (group == null) {
      return;
    }
    final testing = ref.read(delayTestingGroupsProvider.notifier);
    if (!testing.start(groupName)) {
      return;
    }
    try {
      final query = SearchQuery(
        matchSearch ? ref.read(queryProvider(QueryTag.proxies)) : '',
      );
      await delayTest(
        group.all.whereMatches(query, (proxy) => proxy.searchFields).toList(),
        group.testUrl,
      );
    } finally {
      testing.stop(groupName);
    }
  }

  List<_DelayTestTarget> _resolveDelayTestTargets(
    List<_DelayTestBatch> batches,
  ) {
    final groups = ref.read(groupsProvider);
    final selectedMap = ref.read(
      currentProfileProvider.select((state) => state?.selectedMap ?? {}),
    );
    final seen = <String>{};
    final targets = <_DelayTestTarget>[];
    for (final batch in batches) {
      final fallbackTestUrl = ref.read(realTestUrlProvider(batch.testUrl));
      for (final proxy in batch.proxies) {
        final state = computeRealSelectedProxyState(
          proxy.name,
          groups: groups,
          selectedMap: selectedMap,
        );
        if (state.proxyName.isEmpty) {
          continue;
        }
        final currentTestUrl = state.testUrl.takeFirstValid([fallbackTestUrl]);
        final key = delayTestKey(currentTestUrl, state.proxyName);
        if (!seen.add(key)) {
          continue;
        }
        targets.add(
          _DelayTestTarget(
            proxyName: state.proxyName,
            testUrl: currentTestUrl,
            key: key,
          ),
        );
      }
    }
    return targets;
  }

  Future<void> _runDelayTests(
    List<_DelayTestBatch> batches, {
    bool queued = true,
  }) async {
    final targets = _resolveDelayTestTargets(batches);
    if (targets.isEmpty) {
      return;
    }
    final window = _delayWindow ??= _DelayWindow();
    final pending = ref.read(pendingDelayTestsProvider.notifier);
    final timeout = ref.read(appSettingProvider).delayTestTimeout;
    final added = [
      for (final target in targets)
        if (!window.probes.containsKey(target.key)) target,
    ];
    pending.queue(added.map((target) => target.key));
    for (final target in added) {
      Future<void> probe() => _probeDelay(window, target, timeout);
      final settled = queued ? window.pool.run(probe) : probe();
      window.probes[target.key] = settled.whenComplete(() {
        window.probes.remove(target.key);
        if (window.cancelled.isCompleted) {
          return;
        }
        pending.finish(target.key);
        if (window.probes.isEmpty) {
          _delayWindow = null;
        }
      });
    }
    await Future.wait([
      for (final target in targets) window.probes[target.key]!,
    ]);
  }

  Future<void> _probeDelay(
    _DelayWindow window,
    _DelayTestTarget target,
    int timeout,
  ) async {
    if (window.cancelled.isCompleted) {
      return;
    }
    ref.read(pendingDelayTestsProvider.notifier).start(target.key);
    try {
      final result = await _core.api.testDelay(
        target.proxyName,
        url: target.testUrl,
        timeout: timeout,
        abort: window.cancelled.future,
      );
      if (!window.cancelled.isCompleted) {
        ref.read(delayDataSourceProvider.notifier).setDelay(delayOf(result));
      }
    } catch (error) {
      if (window.cancelled.isCompleted) {
        return;
      }
      commonPrint.log(
        'Delay test failed for ${target.proxyName}: $error',
        logLevel: coreFailureLogLevel(error),
      );
      if (error is CoreMethodException && error.isCoreUnavailable) {
        cancelDelayTests();
      }
    }
  }

  final FailoverGuard _failoverGuard = FailoverGuard();
  final Set<String> _failoverFrozenLogged = {};
  bool _smartAnchorAutoDelayTesting = false;

  @visibleForTesting
  Future<void>? smartAnchorAutoDelayTestForTesting;

  Future<void> _smartAnchorProbeAfterDelayTest({
    required List<Group> groups,
    required List<String> names,
    required String current,
    required List<String> currents,
  }) async {
    if (_smartAnchorAutoDelayTesting) {
      return;
    }
    _smartAnchorAutoDelayTesting = true;
    try {
      var delays = flattenDelays(ref.read(delayDataSourceProvider));
      final hadNoDelays = delays.isEmpty;
      var didDelayWork = hadNoDelays;
      if (hadNoDelays) {
        await delayTestGroups(groups);
        delays = flattenDelays(ref.read(delayDataSourceProvider));
      } else {
        final proxyByName = <String, Proxy>{};
        for (final group in groups) {
          for (final proxy in group.all) {
            proxyByName.putIfAbsent(proxy.name, () => proxy);
          }
        }
        final missing = <Proxy>[];
        for (final name in names) {
          final proxy = proxyByName[name];
          if (proxy != null && !delays.containsKey(name)) {
            missing.add(proxy);
          }
        }
        if (missing.isNotEmpty) {
          didDelayWork = true;
          await delayTest(missing);
          delays = flattenDelays(ref.read(delayDataSourceProvider));
        }
      }
      if (didDelayWork) {
        commonPrint.log(saReprobeLine(source: 'profile-refresh'));
      }
      final beforeProbe = ref.read(smartAnchorProvider);
      final profileId = ref.read(currentProfileIdProvider);
      await ref
          .read(smartAnchorProvider.notifier)
          .probeNodes(
            proxyNames: names,
            currentProxyName: current,
            currentProxyNames: currents,
            delays: delays,
            force: hadNoDelays,
          );
      await _refreshSmartCandidatePools(beforeProbe, profileId, names);
      smartAnchorLockComplianceCheck();
      smartAnchorFailoverCheck();
    } finally {
      _smartAnchorAutoDelayTesting = false;
    }
  }

  Timer? _smartAnchorMonitorTimer;
  bool _smartAnchorMonitorRunning = false;

  Future<void> _refreshSmartCandidatePools(
    SmartAnchorInput previous,
    int? profileId,
    List<String> names,
  ) async {
    final next = ref.read(smartAnchorProvider);
    if (identical(previous, next)) {
      return;
    }
    final changed = await compute(_smartCandidatePoolsChangedTask, (
      previous,
      next,
      names,
    ));
    if (ref.mounted &&
        changed &&
        profileId == ref.read(currentProfileIdProvider)) {
      ref
          .read(setupActionProvider.notifier)
          .applyProfileDebounce(silence: true);
    }
  }

  final Map<String, String> _lastObservedCurrent = {};
  final Map<String, String> _pendingAutoSwitch = {};
  final Map<String, String> _pendingAutoReason = {};
  final Map<String, (String, int)> _anchorStableSince = {};

  void _scheduleSmartSwitch({
    required ServiceToggleConfig service,
    required String from,
    required String to,
    required String reason,
    required String trigger,
  }) {
    changeProxyDebounce(
      smartGroupName(service),
      to,
      trigger: trigger,
      onApplied: () {
        final nowMs = DateTime.now().millisecondsSinceEpoch;
        ref
            .read(smartAnchorProvider.notifier)
            .recordSwitchEvent(
              SwitchEvent(
                serviceId: service.serviceId,
                fromProxy: from,
                toProxy: to,
                reason: reason,
                switchedAt: nowMs,
              ),
            );
        _pendingAutoSwitch[service.serviceId] = to;
        _pendingAutoReason[service.serviceId] = reason;
      },
    );
  }

  final Map<String, String> _rejectedSwitchTargets = {};
  final Set<String> _anchorRejectLogged = {};

  List<String> _memberNamesOf(Group group, Set<String> groupNames) {
    return [
      for (final proxy in group.all)
        if (!groupNames.contains(proxy.name)) proxy.name,
    ];
  }

  String _memberSignature(List<String> memberNames) {
    final sorted = List.of(memberNames)..sort();
    return '${sorted.length}:${Object.hashAll(sorted)}';
  }

  bool _switchRejected(String groupName, String target, String signature) {
    return _rejectedSwitchTargets['$groupName\x00$target'] == signature;
  }

  void _observePathPoints(
    SmartAnchorInput smart,
    List<Group> groups,
    int nowMs,
  ) {
    for (final service in smart.services.where(
      (service) => service.isEnabled,
    )) {
      final groupName = smartGroupName(service);
      final group = groups.getGroup(groupName);
      final currentName = group?.now;
      if (currentName == null) {
        continue;
      }
      final currentMeta = smart.metadataByProxy[currentName];
      if (_lastObservedCurrent[service.serviceId] != currentName &&
          currentMeta != null) {
        final pendingReason = _pendingAutoReason[service.serviceId];
        final note = _pendingAutoSwitch[service.serviceId] == currentName
            ? 'auto:${pendingReason ?? 'unknown'}'
            : _lastObservedCurrent[service.serviceId] == null
            ? 'start'
            : 'manual';
        ref
            .read(smartAnchorProvider.notifier)
            .recordPathPoint(
              AnchorPathPoint(
                serviceId: service.serviceId,
                proxyName: currentName,
                latitude: currentMeta.latitude,
                longitude: currentMeta.longitude,
                countryCode: currentMeta.countryCode,
                city: '',
                recordedAt: nowMs,
                note: note,
              ),
            );
        _lastObservedCurrent[service.serviceId] = currentName;
      }
    }
  }

  int smartAnchorFailoverCheck() {
    final smart = ref.read(smartAnchorProvider);
    final groups = ref.read(groupsProvider);
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    _observePathPoints(smart, groups, nowMs);
    if (!smart.autoFailoverEnabled) {
      return 0;
    }
    var switches = 0;
    final groupNames = {for (final group in groups) group.name};
    final delays = flattenDelays(ref.read(delayDataSourceProvider));
    for (final service in smart.services.where(
      (service) => service.isEnabled,
    )) {
      final groupName = smartGroupName(service);
      final group = groups.getGroup(groupName);
      final currentName = group?.now;
      if (group == null || currentName == null) {
        continue;
      }
      _pendingAutoSwitch.remove(service.serviceId);
      _pendingAutoReason.remove(service.serviceId);
      final names = _memberNamesOf(group, groupNames);
      final decision = candidateDecisionForService(
        smart,
        service,
        names,
        currentName: currentName,
        delays: delays,
      );
      final currentAccess = decision.accessByProxy[currentName];
      final currentReason = currentAccess?.borrowedFrom == null
          ? currentAccess?.reason
          : null;
      final target = _failoverGuard.noteResult(
        serviceId: service.serviceId,
        currentName: currentName,
        reason: currentReason,
        preferred: decision.decision.qualified,
        fallback: decision.decision.fallback,
        accessByProxy: {
          for (final entry in decision.accessByProxy.entries)
            if (smart.metadataByProxy[entry.key]?.egressIp ==
                entry.value.egressIp)
              entry.key: entry.value,
        },
        nowMs: nowMs,
        probeAtMs: currentAccess?.checkedAt,
      );
      if (currentAccess != null &&
          (currentAccess.blocksRanking ||
              currentAccess.reason == ServiceAccessReason.networkFailed)) {
        commonPrint.log(
          saFailoverCountLine(
            serviceId: service.serviceId,
            node: currentName,
            reason: currentAccess.reason,
            count: currentAccess.borrowedFrom == null
                ? _failoverGuard.lastCountedFailures
                : 0,
            borrowed: currentAccess.borrowedFrom != null,
          ),
        );
      }
      final frozen = _failoverGuard.isFrozen(service.serviceId, nowMs);
      if (frozen && _failoverFrozenLogged.add(service.serviceId)) {
        commonPrint.log(
          saFailoverFreezeLine(
            serviceId: service.serviceId,
            untilMs:
                _failoverGuard.frozenUntilMs(service.serviceId, nowMs) ?? nowMs,
          ),
        );
      } else if (!frozen && _failoverFrozenLogged.remove(service.serviceId)) {
        commonPrint.log(saFailoverFreezeEndLine(serviceId: service.serviceId));
      }
      if (target != null) {
        final next = target.name;
        final switchReason = target.isFallback
            ? 'auto-failover-verified-fallback'
            : currentReason?.name ?? 'unknown';
        if (!names.contains(next)) {
          commonPrint.log(
            saSwitchSkipLine(
              serviceId: service.serviceId,
              groupName: groupName,
              target: next,
              why: 'not-member',
            ),
          );
          continue;
        }
        if (_switchRejected(groupName, next, _memberSignature(names))) {
          commonPrint.log(
            saSwitchSkipLine(
              serviceId: service.serviceId,
              groupName: groupName,
              target: next,
              why: 'rejected',
            ),
          );
          continue;
        }
        commonPrint.log(
          saFailoverSwitchLine(
            serviceId: service.serviceId,
            from: currentName,
            to: next,
            reason: switchReason,
            isFallback: target.isFallback,
          ),
        );
        _scheduleSmartSwitch(
          service: service,
          from: currentName,
          to: next,
          reason: switchReason,
          trigger: 'auto-failover',
        );
        switches++;
      }
    }
    return switches;
  }

  int smartAnchorLockComplianceCheck() {
    final smart = ref.read(smartAnchorProvider);
    final groups = ref.read(groupsProvider);
    if (groups.isEmpty) {
      return 0;
    }
    final groupNames = {for (final group in groups) group.name};
    final delays = flattenDelays(ref.read(delayDataSourceProvider));
    var checked = 0;
    var reselected = 0;
    var noCandidate = 0;
    for (final service in smart.services.where(
      (service) => service.isEnabled,
    )) {
      final groupName = smartGroupName(service);
      final group = groups.getGroup(groupName);
      final currentName = group?.now;
      if (group == null || currentName == null) {
        continue;
      }
      checked++;
      final memberNames = _memberNamesOf(group, groupNames);
      final decision = lockReselectDecision(
        smart,
        service,
        memberNames,
        currentName,
        delays: delays,
      );
      if (decision.ranked.isEmpty) {
        noCandidate++;
      }
      final target = decision.target;
      if (target == null) {
        continue;
      }
      if (!memberNames.contains(target)) {
        commonPrint.log(
          saSwitchSkipLine(
            serviceId: service.serviceId,
            groupName: groupName,
            target: target,
            why: 'not-member',
          ),
        );
        continue;
      }
      if (_switchRejected(groupName, target, _memberSignature(memberNames))) {
        commonPrint.log(
          saSwitchSkipLine(
            serviceId: service.serviceId,
            groupName: groupName,
            target: target,
            why: 'rejected',
          ),
        );
        continue;
      }
      final currentAccess =
          smart.accessByService[service.serviceId]?[currentName];
      if (currentAccess != null &&
          currentAccess.borrowedFrom != null &&
          !currentAccess.isExpired &&
          currentAccess.blocksRanking) {
        commonPrint.log(
          saBorrowExcludeLine(
            serviceId: service.serviceId,
            node: currentName,
            donor: currentAccess.borrowedFrom!,
            via: 'compliance',
          ),
        );
      }
      commonPrint.log(
        saComplianceDecisionLine(
          serviceId: service.serviceId,
          groupName: groupName,
          currentName: currentName,
          target: target,
          currentUnknown: decision.currentUnknown,
          rankedTop: decision.ranked.take(3).toList(),
        ),
      );
      _scheduleSmartSwitch(
        service: service,
        from: currentName,
        to: target,
        reason: 'lock-change',
        trigger: 'lock-change',
      );
      reselected++;
    }
    if (checked > 0) {
      commonPrint.log(
        saComplianceSummaryLine(
          checked: checked,
          reselected: reselected,
          noCandidate: noCandidate,
        ),
      );
    }
    return reselected;
  }

  int _trackAnchorStability(SmartAnchorInput smart) {
    final groups = ref.read(groupsProvider);
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    var landed = 0;
    for (final service in smart.services.where((s) => s.isEnabled)) {
      final current = groups.getGroup(smartGroupName(service))?.now;
      if (current == null) {
        _anchorStableSince.remove(service.serviceId);
        continue;
      }
      final tracked = _anchorStableSince[service.serviceId];
      if (tracked == null || tracked.$1 != current) {
        _anchorStableSince[service.serviceId] = (current, nowMs);
        continue;
      }
      final existing = smart.anchors[service.serviceId];
      if (existing != null && existing.lastProxyName == current) {
        continue;
      }
      final meta = smart.metadataByProxy[current];
      if (meta == null) {
        continue;
      }
      if (nowMs - tracked.$2 >= 10 * 60 * 1000) {
        final access = smart.accessByService[service.serviceId] ?? const {};
        if (!ScoringEngine.anchorEligible(
          meta,
          service.lockedCountries,
          access,
        )) {
          if (_anchorRejectLogged.add('${service.serviceId}\x00$current')) {
            commonPrint.log(
              saAnchorRejectLine(
                serviceId: service.serviceId,
                node: current,
                why: 'hard-filter',
              ),
            );
          }
          continue;
        }
        _anchorRejectLogged.remove('${service.serviceId}\x00$current');
        commonPrint.log(
          saAnchorSetLine(
            serviceId: service.serviceId,
            node: current,
            countryCode: meta.countryCode,
          ),
        );
        if (existing != null && existing.lastProxyName != current) {
          commonPrint.log(
            saAnchorReplaceLine(
              serviceId: service.serviceId,
              from: existing.lastProxyName,
              to: current,
              why: 'stability',
            ),
          );
        }
        landed++;
        ref
            .read(smartAnchorProvider.notifier)
            .setAnchor(
              service.serviceId,
              ServiceAnchor(
                serviceTag: service.serviceId,
                countryCode: meta.countryCode,
                lastProxyName: current,
                egressIp: meta.egressIp,
                subnet24: meta.egressIp.contains('.')
                    ? meta.egressIp.split('.').take(3).join('.')
                    : '',
                asn: meta.asn,
                isp: '',
                latitude: meta.latitude,
                longitude: meta.longitude,
                city: '',
                confirmedAt: nowMs,
              ),
            );
      }
    }
    return landed;
  }

  void _logTickSummary({
    required int anchors,
    required int compliance,
    required int probeUpdated,
    required int failover,
  }) {
    if (anchors + compliance + probeUpdated + failover <= 0) {
      return;
    }
    commonPrint.log(
      saTickLine(
        anchors: anchors,
        compliance: compliance,
        probeUpdated: probeUpdated,
        failover: failover,
      ),
    );
  }

  Future<void> smartAnchorMonitorTick() async {
    if (_smartAnchorMonitorRunning) {
      return;
    }
    _smartAnchorMonitorRunning = true;
    try {
      if (!ref.read(isStartProvider)) {
        return;
      }
      final smart = ref.read(smartAnchorProvider);
      final tickAnchors = _trackAnchorStability(smart);
      final groups = ref.read(groupsProvider);
      _observePathPoints(smart, groups, DateTime.now().millisecondsSinceEpoch);
      final tickCompliance = smartAnchorLockComplianceCheck();
      final needsStrictRecovery = smart.services.any(
        (service) =>
            service.isEnabled &&
            service.restrictionMode == ServiceRestrictionMode.strict,
      );
      if (!smart.autoFailoverEnabled && !needsStrictRecovery) {
        _logTickSummary(
          anchors: tickAnchors,
          compliance: tickCompliance,
          probeUpdated: 0,
          failover: 0,
        );
        return;
      }
      final groupNames = {for (final group in groups) group.name};
      final names = <String>[];
      for (final group in groups) {
        for (final proxy in group.all) {
          if (!groupNames.contains(proxy.name) && !names.contains(proxy.name)) {
            names.add(proxy.name);
          }
        }
      }
      final currents = <String>[];
      for (final service in smart.services.where((s) => s.isEnabled)) {
        final current = groups.getGroup(smartGroupName(service))?.now;
        if (current != null && !currents.contains(current)) {
          currents.add(current);
        }
      }
      final delays = flattenDelays(ref.read(delayDataSourceProvider));
      final currentServices = <String, List<String>>{};
      final standbyServices = <String, List<String>>{};
      for (final service in smart.services.where((s) => s.isEnabled)) {
        final group = groups.getGroup(smartGroupName(service));
        if (group == null) continue;
        final current = group.now;
        final ranked = rankedProxiesForService(
          smart,
          service,
          _memberNamesOf(group, groupNames),
          delays: delays,
        );
        if (current != null) {
          (currentServices[current] ??= []).add(service.serviceId);
        }
        for (final name in selectHealthStandbys(
          ranked: ranked,
          currentName: current,
          serviceId: service.serviceId,
          accessByProxy: smart.accessByService[service.serviceId] ?? const {},
          nowMs: DateTime.now().millisecondsSinceEpoch,
        )) {
          (standbyServices[name] ??= []).add(service.serviceId);
        }
      }
      var tickProbed = 0;
      if (names.isNotEmpty) {
        tickProbed = await ref
            .read(smartAnchorProvider.notifier)
            .probeHealth(
              proxyNames: currentServices.keys.toList(),
              servicesByProxy: currentServices,
            );
        tickProbed += await ref
            .read(smartAnchorProvider.notifier)
            .probeHealth(
              proxyNames: standbyServices.keys.toList(),
              servicesByProxy: standbyServices,
            );
      }
      final tickFailover = smartAnchorFailoverCheck();
      _logTickSummary(
        anchors: tickAnchors,
        compliance: tickCompliance,
        probeUpdated: tickProbed,
        failover: tickFailover,
      );
      if (names.isNotEmpty) {
        final beforeProbe = ref.read(smartAnchorProvider);
        final profileId = ref.read(currentProfileIdProvider);
        unawaited(
          ref
              .read(smartAnchorProvider.notifier)
              .probeNodes(
                proxyNames: names,
                currentProxyName: currents.isEmpty ? '' : currents.first,
                currentProxyNames: currents,
                delays: delays,
                force: true,
                updateThrottle: false,
              )
              .then(
                (_) =>
                    _refreshSmartCandidatePools(beforeProbe, profileId, names),
              )
              .catchError((Object error) {
                commonPrint.log('Smart discovery failed: $error');
              }),
        );
      }
    } catch (error) {
      commonPrint.log(
        'Smart anchor monitor failed (${error.runtimeType})',
        logLevel: coreFailureLogLevel(error),
      );
    } finally {
      _smartAnchorMonitorRunning = false;
    }
  }
}
