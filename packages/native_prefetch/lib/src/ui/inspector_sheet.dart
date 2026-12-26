/// In-app debug inspector widget for live `.npf` cache and diagnostics.
library;

// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import '../../native_prefetch.dart';

/// Modal bottom sheet widget displaying live `.npf` cache entries, recent
/// PII-redacted native logs, per-host `backoff.json` state, and manual
/// invalidate / trigger controls (`docs/SPEC.md` §10.3).
class NativePrefetchInspectorSheet extends StatefulWidget {
  const NativePrefetchInspectorSheet({super.key, this.logLimit = 50});

  /// Maximum number of recent PII-redacted native logs to load.
  final int logLimit;

  /// Convenience helper to present [NativePrefetchInspectorSheet] as a modal
  /// bottom sheet.
  static Future<void> show(BuildContext context, {int logLimit = 50}) {
    return showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (_) => FractionallySizedBox(
        heightFactor: 0.85,
        child: NativePrefetchInspectorSheet(logLimit: logLimit),
      ),
    );
  }

  @override
  State<NativePrefetchInspectorSheet> createState() =>
      _NativePrefetchInspectorSheetState();
}

class _NativePrefetchInspectorSheetState
    extends State<NativePrefetchInspectorSheet> {
  final TextEditingController _endpointController = TextEditingController();

  bool _loading = true;
  String? _error;
  PrefetchStats? _stats;
  List<NpfEntrySummary> _entries = const <NpfEntrySummary>[];
  List<PrefetchLogEntry> _logs = const <PrefetchLogEntry>[];
  Map<String, BackoffHostState> _backoffHosts =
      const <String, BackoffHostState>{};
  String? _triggerStatus;

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  @override
  void dispose() {
    _endpointController.dispose();
    super.dispose();
  }

  Future<void> _refresh() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final PrefetchStats stats = await NativePrefetch.getStats();
      final List<NpfEntrySummary> entries =
          await NativePrefetch.listCachedEntries();
      final List<PrefetchLogEntry> logs = await NativePrefetch.getRecentLogs(
        limit: widget.logLimit,
      );
      final Map<String, BackoffHostState> backoff =
          await NativePrefetch.getBackoffHosts();
      if (!mounted) {
        return;
      }
      setState(() {
        _stats = stats;
        _entries = entries;
        _logs = logs;
        _backoffHosts = backoff;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) {
        return;
      }
      setState(() {
        _error = e.toString();
        _loading = false;
      });
    }
  }

  Future<void> _invalidateEndpoint(String endpointId) async {
    await NativePrefetch.invalidateEndpoint(endpointId);
    await _refresh();
  }

  Future<void> _clearAll() async {
    await NativePrefetch.clearAll();
    await _refresh();
  }

  Future<void> _triggerManual() async {
    final String endpointId = _endpointController.text.trim();
    if (endpointId.isEmpty) {
      return;
    }
    try {
      final PrefetchTriggerResult res =
          await NativePrefetch.triggerManualPrefetch(endpointId);
      if (!mounted) {
        return;
      }
      setState(() {
        _triggerStatus =
            '${res.endpointId}: ${res.outcome}'
            '${res.statusCode != null ? ' (HTTP ${res.statusCode})' : ''}'
            '${res.errorCode != null ? ' [${res.errorCode}]' : ''}';
      });
      await _refresh();
    } catch (e) {
      if (!mounted) {
        return;
      }
      setState(() {
        _triggerStatus = 'Trigger failed: $e';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return DefaultTabController(
      length: 3,
      child: SafeArea(
        child: Column(
          children: <Widget>[
            _buildHeader(context),
            if (_stats != null) _buildStatsRow(_stats!),
            const TabBar(
              tabs: <Tab>[
                Tab(text: 'Cache'),
                Tab(text: 'Logs'),
                Tab(text: 'Backoff'),
              ],
            ),
            Expanded(
              child: _loading
                  ? const Center(child: CircularProgressIndicator())
                  : _error != null
                  ? Center(
                      child: Padding(
                        padding: const EdgeInsets.all(16),
                        child: Text('Error: $_error'),
                      ),
                    )
                  : TabBarView(
                      children: <Widget>[
                        _buildCacheTab(),
                        _buildLogsTab(),
                        _buildBackoffTab(),
                      ],
                    ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildHeader(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 8, 4),
      child: Row(
        children: <Widget>[
          const Expanded(
            child: Text(
              'Native Prefetch Inspector',
              style: TextStyle(fontSize: 18, fontWeight: FontWeight.w600),
            ),
          ),
          IconButton(
            tooltip: 'Refresh',
            onPressed: _refresh,
            icon: const Icon(Icons.refresh),
          ),
          TextButton(
            onPressed: _clearAll,
            child: const Text('Clear All'),
          ),
        ],
      ),
    );
  }

  Widget _buildStatsRow(PrefetchStats stats) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
      child: Wrap(
        spacing: 8,
        runSpacing: 4,
        children: <Widget>[
          Chip(label: Text('Entries: ${stats.entryCount}')),
          Chip(label: Text('Size: ${_formatBytes(stats.totalCacheBytes)}')),
          Chip(label: Text('Backoff: ${stats.backoffHostCount}')),
        ],
      ),
    );
  }

  Widget _buildCacheTab() {
    if (_entries.isEmpty) {
      return const Center(child: Text('No cached .npf entries.'));
    }
    final int nowMs = DateTime.now().millisecondsSinceEpoch;
    return ListView.separated(
      padding: const EdgeInsets.all(12),
      itemCount: _entries.length,
      separatorBuilder: (_, _) => const Divider(height: 1),
      itemBuilder: (BuildContext context, int index) {
        final NpfEntrySummary item = _entries[index];
        final int remainingSec =
            (item.metadata.expiresAtMs - nowMs) ~/ 1000;
        final String ttlLabel = remainingSec > 0
            ? 'TTL ${remainingSec}s'
            : 'Expired';
        return ListTile(
          contentPadding: const EdgeInsets.symmetric(
            horizontal: 8,
            vertical: 4,
          ),
          leading: Icon(
            item.isEncrypted ? Icons.lock : Icons.lock_open,
            size: 20,
          ),
          title: Text(
            '${item.metadata.endpointId} (${item.metadata.statusCode})',
            style: const TextStyle(fontWeight: FontWeight.w600),
          ),
          subtitle: Text(
            '${item.metadata.method} ${item.metadata.normalizedUrl}\n'
            '$ttlLabel • ${_formatBytes(item.totalFileBytes)} • ${item.metadata.source}',
          ),
          isThreeLine: true,
          trailing: TextButton(
            onPressed: () => _invalidateEndpoint(item.metadata.endpointId),
            child: const Text('Invalidate'),
          ),
        );
      },
    );
  }

  Widget _buildLogsTab() {
    if (_logs.isEmpty) {
      return const Center(child: Text('No diagnostic logs recorded.'));
    }
    return ListView.separated(
      padding: const EdgeInsets.all(12),
      itemCount: _logs.length,
      separatorBuilder: (_, _) => const Divider(height: 1),
      itemBuilder: (BuildContext context, int index) {
        final PrefetchLogEntry log = _logs[index];
        return ListTile(
          dense: true,
          title: Text('${log.endpointId} • ${log.outcome}'),
          subtitle: Text(
            '${log.urlTemplateRedacted}\n'
            '${log.source} • ${log.latencyMs}ms • ${_formatBytes(log.bodyBytes)}'
            '${log.errorCode != null ? ' • ${log.errorCode}' : ''}',
          ),
          isThreeLine: true,
        );
      },
    );
  }

  Widget _buildBackoffTab() {
    final int nowMs = DateTime.now().millisecondsSinceEpoch;
    final List<BackoffHostState> hosts = _backoffHosts.values.toList();
    return ListView(
      padding: const EdgeInsets.all(16),
      children: <Widget>[
        const Text(
          'Manual Prefetch Trigger',
          style: TextStyle(fontWeight: FontWeight.w600),
        ),
        const SizedBox(height: 8),
        Row(
          children: <Widget>[
            Expanded(
              child: TextField(
                controller: _endpointController,
                decoration: const InputDecoration(
                  hintText: 'Endpoint ID (e.g. chat_thread)',
                  border: OutlineInputBorder(),
                  isDense: true,
                ),
              ),
            ),
            const SizedBox(width: 8),
            ElevatedButton(
              onPressed: _triggerManual,
              child: const Text('Trigger'),
            ),
          ],
        ),
        if (_triggerStatus != null) ...<Widget>[
          const SizedBox(height: 8),
          Text(_triggerStatus!),
        ],
        const SizedBox(height: 16),
        const Text(
          'Active Host Backoffs',
          style: TextStyle(fontWeight: FontWeight.w600),
        ),
        const SizedBox(height: 8),
        if (hosts.isEmpty)
          const Text('No hosts currently in backoff.')
        else
          ...hosts.map((BackoffHostState h) {
            final int remSec = (h.backoffUntilMs - nowMs) ~/ 1000;
            return ListTile(
              dense: true,
              title: Text(h.host),
              subtitle: Text(
                'HTTP ${h.reasonStatus} • '
                '${remSec > 0 ? '${remSec}s remaining' : 'expired'}',
              ),
            );
          }),
      ],
    );
  }

  static String _formatBytes(int bytes) {
    if (bytes < 1024) {
      return '$bytes B';
    }
    if (bytes < 1024 * 1024) {
      return '${(bytes / 1024).toStringAsFixed(1)} KB';
    }
    return '${(bytes / (1024 * 1024)).toStringAsFixed(2)} MB';
  }
}
