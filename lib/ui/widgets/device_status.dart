import 'package:flutter/material.dart';

import '../../state/device_session.dart';
import '../theme.dart';
import '../ui_settings.dart';

/// Status copy and tone for one device session: connection stage first, then
/// coarser status — auth failure and kicked each keep their own sentence,
/// a connected device with running tasks says so, offline is last.
///
/// Extracted verbatim from the device list's private `_deviceMeta` (design
/// 3.4): the scheduled page's device bar and the coming automation / off-peak
/// pages share it, so the device list keeps one mapping only.
(String, Color) deviceStatusMeta(BuildContext context, DeviceSession? session) {
  // Kicked is terminal: it outranks the stage and the coarse status, because
  // a kick racing the connect tail can leave `connected` behind. The
  // auth-required pair keeps its older precedence (login prompt wins).
  final kicked = session?.kicked == true;
  if (kicked && session?.failureReason != 'auth-required') {
    return (tr(context, 'status.kicked'), ZInk.dangerTone(context));
  }
  final stage = session?.connectionStage;
  // B-03/V4: the stage wins over the coarse status — the production shapes
  // of the three stages do NOT sit on `status == connecting` (a drop redial
  // keeps `connected`, a forced rebuild suspends to `disconnected`), so
  // gating on that status hid every one of them. `kicked` still wins: it is
  // the terminal state and must never be papered over by a stage.
  final showStage = stage != null && session?.kicked != true;
  return showStage
      ? (tr(context, 'status.stage.$stage'), ZInk.accent(context))
      : switch (session?.status) {
          DeviceStatus.connected =>
            session != null && session.runningTaskCount > 0
                ? (trP(context, 'status.tasksRunning',
                      ['${session.runningTaskCount}']),
                    ZInk.successTone(context))
                : (tr(context, 'status.online'), ZInk.successTone(context)),
          DeviceStatus.connecting =>
            (tr(context, 'status.connecting'), ZInk.accent(context)),
          DeviceStatus.error => session?.failureReason == 'auth-required'
              ? (tr(context, 'status.authRequired'), ZInk.dangerTone(context))
              : session?.kicked == true
                  ? (tr(context, 'status.kicked'), ZInk.dangerTone(context))
                  : (tr(context, 'status.error'), ZInk.dangerTone(context)),
          _ => (tr(context, 'status.offline'), ZInk.ghost(context)),
        };
}
