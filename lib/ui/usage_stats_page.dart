import 'package:flutter/material.dart';

import '../state/device_store.dart';
import 'theme.dart';
import 'ui_settings.dart';
import 'widgets/device_name.dart';
import 'widgets/page_frame.dart';
import 'widgets/section_status.dart';
import 'widgets/settings_group.dart';

/// Purely local usage statistics: device count, per-device open counts
/// and recency. Nothing leaves the device.
class UsageStatsPage extends StatefulWidget {
  final DeviceStore store;
  final UiSettings ui;
  const UsageStatsPage({super.key, required this.store, required this.ui});

  @override
  State<UsageStatsPage> createState() => _UsageStatsPageState();
}

class _UsageStatsPageState extends State<UsageStatsPage> {
  @override
  void initState() {
    super.initState();
    widget.store.load();
  }

  @override
  Widget build(BuildContext context) {
    return ZPageFrame(
      appBar: AppBar(title: Text(tr(context, 'usage.title'))),
      child: AnimatedBuilder(
        animation: widget.store,
        builder: (context, _) {
          final devices = widget.store.devices;
          final totalOpens =
              devices.fold<int>(0, (sum, d) => sum + d.useCount);
          if (devices.isEmpty) {
            return ZEmptyState(
              icon: ZSymbols.devices,
              title: tr(context, 'sched.noDevices'),
            );
          }
          return ListView(
            padding: EdgeInsets.zero,
            children: [
              ZSettingsCard(
                child: Row(
                  children: [
                    Expanded(
                      child: _summaryUnit(
                        context,
                        tr(context, 'usage.summary.devices'),
                        '${devices.length}',
                        ZSymbols.devices,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: _summaryUnit(
                        context,
                        tr(context, 'usage.summary.opens'),
                        '$totalOpens',
                        ZSymbols.touch_app,
                      ),
                    ),
                  ],
                ),
              ),
              ZSettingsGroup(
                title: tr(context, 'usage.perDevice'),
                children: [
                  for (final d in devices)
                    ZSettingsRow(
                      icon: ZSymbols.devices,
                      title: deviceDisplayName(context, d.label),
                      subtitle: d.lastUsedAt != null
                          ? trP(context, 'devices.lastUsed', [
                              relativeTime(context, d.lastUsedAt!)
                            ])
                          : tr(context, 'usage.neverUsed'),
                      footer: Text(
                        trP(context, 'usage.addedAt', [
                          relativeTime(context, d.addedAt)
                        ]),
                      ),
                      trailing: Text(
                        trP(context, 'usage.opens', ['${d.useCount}']),
                        style: ZType.bodyStrong.copyWith(
                          color: ZInk.accent(context),
                        ),
                      ),
                    ),
                ],
              ),
            ],
          );
        },
      ),
    );
  }

  Widget _summaryUnit(
      BuildContext context, String label, String value, IconData icon) {
    return Row(
      children: [
        Icon(icon, size: 20, color: ZInk.accent(context)),
        const SizedBox(width: 10),
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(value,
                style: ZType.display.copyWith(color: ZInk.solid(context))),
            Text(label,
                style: ZType.caption.copyWith(color: ZInk.muted(context))),
          ],
        ),
      ],
    );
  }
}
