import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:zgo/protocol/conversation.dart';
import 'package:zgo/protocol/extension_catalog.dart';
import 'package:zgo/state/device_session.dart';
import 'package:zgo/ui/theme.dart';
import 'package:zgo/ui/ui_settings.dart';

/// Records every channel call and answers from one per-channel table.
class FakeDesktop {
  final calls = <(String, String, List<Object?>)>[];
  final handlers = <String, dynamic Function(String, List<Object?>)>{};

  Future<dynamic> call(String channel, String method, List<Object?> args) {
    calls.add((channel, method, args));
    final handler = handlers[channel];
    if (handler == null) throw StateError('unexpected $channel.$method');
    return Future.sync(() => handler(method, args));
  }

  int countOf(String channel) =>
      calls.where((call) => call.$1 == channel).length;

  List<(String, String, List<Object?>)> callsOf(String channel) =>
      calls.where((call) => call.$1 == channel).toList();
}

class FakeHost extends ChangeNotifier implements ExtensionCatalogHost {
  FakeHost({
    required this.desktop,
    this.scope = const {'workspacePath': '/repo/app'},
    this.ready = true,
    this.scopeIsProject = false,
    this.projects = const [],
  }) : extensionCatalogPort = ExtensionCatalogPort(desktop.call);

  final FakeDesktop desktop;
  @override
  final ExtensionCatalogPort extensionCatalogPort;
  Map<String, dynamic>? scope;
  bool ready;
  bool scopeIsProject;
  final List<Map<String, dynamic>> projects;

  @override
  Map<String, dynamic>? get extensionScope => scope;

  @override
  bool get sessionReady => ready;

  /// Model selector source for the subagent sheet / form tests; cases that
  /// need real options assign [prep] before pumping.
  WorkspacePrep prep = WorkspacePrep.fromMap({});

  /// Thrown by [prepareWorkspace] when set (sheet / form degradation tests).
  Object? prepError;

  @override
  Future<WorkspacePrep> prepareWorkspace() async {
    final error = prepError;
    if (error != null) throw error;
    return prep;
  }

  @override
  List<Map<String, dynamic>> get extensionProjects => projects;

  @override
  bool get extensionScopeIsProject => scopeIsProject;

  void setReady(bool value) {
    ready = value;
    notifyListeners();
  }

  void setScope(Map<String, dynamic>? value) {
    scope = value;
    notifyListeners();
  }
}

Widget wrap(Widget child, {String locale = 'zh-CN'}) => MaterialApp(
      theme: buildLightTheme(),
      darkTheme: buildDarkTheme(),
      builder: (context, child) => CardTheme(
        data: zCardTheme(Theme.of(context).brightness),
        child: UiSettingsProvider(
          settings: UiSettings()..locale = locale,
          child: child!,
        ),
      ),
      home: child,
    );

/// Logical 390x844 phone viewport with enough height for the full list.
void useTall(WidgetTester tester) {
  tester.view.physicalSize = const Size(1000, 2800);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
}
