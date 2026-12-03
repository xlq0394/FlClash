import 'dart:async';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/common/service_probe.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/app.dart';
import 'package:fl_clash/providers/config.dart';
import 'package:fl_clash/providers/core.dart';
import 'package:fl_clash/providers/ip_quality.dart';
import 'package:fl_clash/providers/outbound_ip.dart';
import 'package:fl_clash/providers/state.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

enum ProxyIpProbePhase { idle, probing, done, failed }

@immutable
class ProxyIpEntry {
  const ProxyIpEntry({
    this.phase = ProxyIpProbePhase.idle,
    this.ip,
    this.quality,
  });

  final ProxyIpProbePhase phase;
  final String? ip;
  final IpQuality? quality;

  bool get isProbing => phase == ProxyIpProbePhase.probing;

  @override
  bool operator ==(Object other) =>
      other is ProxyIpEntry &&
      other.phase == phase &&
      other.ip == ip &&
      other.quality == quality;

  @override
  int get hashCode => Object.hash(phase, ip, quality);
}

@immutable
class ProxyIpProbeState {
  const ProxyIpProbeState({
    this.entries = const {},
    this.probingGroups = const {},
  });

  final Map<String, ProxyIpEntry> entries;
  final Set<String> probingGroups;

  ProxyIpEntry entryOf(String proxyName) =>
      entries[proxyName] ?? const ProxyIpEntry();

  bool isGroupProbing(String groupName) => probingGroups.contains(groupName);

  @override
  bool operator ==(Object other) =>
      other is ProxyIpProbeState &&
      mapEquals(other.entries, entries) &&
      setEquals(other.probingGroups, probingGroups);

  @override
  int get hashCode => Object.hash(
    Object.hashAllUnordered(
      entries.entries.map((entry) => Object.hash(entry.key, entry.value)),
    ),
    Object.hashAllUnordered(probingGroups),
  );
}

class ProxyIpProbeNotifier extends Notifier<ProxyIpProbeState> {
  final TaskPool _pool = TaskPool(4);
  int _epoch = 0;

  @override
  ProxyIpProbeState build() {
    ref.listen(coreStatusProvider, (_, next) {
      if (next != CoreStatus.connected) {
        _reset();
      }
    });
    ref.listen(currentProfileIdProvider, (_, _) {
      _reset();
    });
    return const ProxyIpProbeState();
  }

  void _reset() {
    _epoch++;
    if (state.entries.isEmpty && state.probingGroups.isEmpty) {
      return;
    }
    state = const ProxyIpProbeState();
  }

  String? resolveLeafProxyName(String proxyName) {
    if (proxyName.isEmpty || reservedCustomProxyNames.contains(proxyName)) {
      return null;
    }
    final groups = ref.read(groupsProvider);
    final selectedMap = ref.read(
      currentProfileProvider.select((profile) => profile?.selectedMap ?? {}),
    );
    final resolved = computeRealSelectedProxyState(
      proxyName,
      groups: groups,
      selectedMap: selectedMap,
    ).proxyName;
    if (resolved.isEmpty || reservedCustomProxyNames.contains(resolved)) {
      return null;
    }
    return resolved;
  }

  Future<void> probeProxy(String proxyName, {bool force = false}) async {
    if (ref.read(coreStatusProvider) != CoreStatus.connected) {
      return;
    }
    final targetName = resolveLeafProxyName(proxyName);
    if (targetName == null) {
      return;
    }
    final current = state.entryOf(targetName);
    if (current.isProbing) {
      return;
    }
    if (!force && current.phase != ProxyIpProbePhase.idle) {
      return;
    }

    final runEpoch = _epoch;
    _setEntry(
      targetName,
      ProxyIpEntry(
        phase: ProxyIpProbePhase.probing,
        ip: current.ip,
        quality: current.quality,
      ),
    );

    await _pool.run(() => _runProbe(targetName, runEpoch, force: force));
  }

  Future<void> probeGroup(
    String groupName, {
    bool matchSearch = true,
    bool force = false,
  }) async {
    if (ref.read(coreStatusProvider) != CoreStatus.connected) {
      return;
    }
    if (state.isGroupProbing(groupName)) {
      return;
    }
    final group = ref.read(groupsProvider).getGroup(groupName);
    if (group == null) {
      return;
    }
    final query = SearchQuery(
      matchSearch ? ref.read(queryProvider(QueryTag.proxies)) : '',
    );
    final seen = <String>{};
    final targets = <String>[];
    for (final proxy in group.all.whereMatches(query, (p) => p.searchFields)) {
      final leaf = resolveLeafProxyName(proxy.name);
      if (leaf != null && seen.add(leaf)) {
        targets.add(leaf);
      }
    }
    if (targets.isEmpty) {
      return;
    }

    _setGroupProbing(groupName, true);
    try {
      await Future.wait(
        targets.map((target) => probeProxy(target, force: force)),
      );
    } finally {
      if (ref.mounted) {
        _setGroupProbing(groupName, false);
      }
    }
  }

  Future<void> _runProbe(
    String targetName,
    int runEpoch, {
    required bool force,
  }) async {
    if (!ref.mounted ||
        runEpoch != _epoch ||
        ref.read(coreStatusProvider) != CoreStatus.connected) {
      return;
    }

    try {
      var ip = force ? null : ref.read(outboundIpProbeProvider).valueOf(targetName)?.ip;
      if (ip == null || ip.isEmpty) {
        final result = await lookupOutboundIp(
          ref.read(coreHandlerProvider),
          targetName,
        );
        if (!ref.mounted || runEpoch != _epoch) {
          return;
        }
        ip = parseOutboundIp(result)?.ip;
      }

      if (ip == null || ip.isEmpty) {
        _setEntry(targetName, const ProxyIpEntry(phase: ProxyIpProbePhase.failed));
        return;
      }

      if (force) {
        ref.invalidate(ipQualityProvider(ip));
      }
      final quality = await ref.read(ipQualityProvider(ip).future);
      if (!ref.mounted || runEpoch != _epoch) {
        return;
      }
      _setEntry(
        targetName,
        ProxyIpEntry(
          phase: ProxyIpProbePhase.done,
          ip: ip,
          quality: quality,
        ),
      );
    } catch (error) {
      if (!ref.mounted || runEpoch != _epoch) {
        return;
      }
      commonPrint.log(
        'Proxy IP type probe failed for $targetName: $error',
        logLevel: coreFailureLogLevel(error),
      );
      _setEntry(targetName, const ProxyIpEntry(phase: ProxyIpProbePhase.failed));
    }
  }

  void _setEntry(String targetName, ProxyIpEntry entry) {
    if (!ref.mounted) {
      return;
    }
    state = ProxyIpProbeState(
      entries: {...state.entries, targetName: entry},
      probingGroups: state.probingGroups,
    );
  }

  void _setGroupProbing(String groupName, bool probing) {
    if (!ref.mounted) {
      return;
    }
    final nextGroups = Set<String>.from(state.probingGroups);
    if (probing) {
      nextGroups.add(groupName);
    } else {
      nextGroups.remove(groupName);
    }
    state = ProxyIpProbeState(
      entries: state.entries,
      probingGroups: nextGroups,
    );
  }
}

final proxyIpProbeProvider =
    NotifierProvider<ProxyIpProbeNotifier, ProxyIpProbeState>(
      ProxyIpProbeNotifier.new,
    );
