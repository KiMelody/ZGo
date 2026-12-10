import 'package:flutter/material.dart';

import '../../protocol/conversation.dart';
import '../../protocol/extension_catalog.dart';
import '../../state/device_session.dart';
import '../../state/new_task_defaults.dart';
import '../theme.dart';
import '../ui_settings.dart';
import '../widgets/sheet_scaffold.dart';

/// Result of the model-override sheet. A null [selection] clears the
/// override; [inheritParentModel] records the built-in "follow the main
/// model" state (plugins never set it).
class SubagentModelOverrideResult {
  final SubagentModelSelection? selection;
  final bool inheritParentModel;

  const SubagentModelOverrideResult({
    this.selection,
    this.inheritParentModel = false,
  });
}

/// Result of the form page's model picker: a null [selection] means
/// "inherit default" (the form then omits `modelSelection` from the config
/// unless the list already carried one).
class SubagentModelPick {
  final SubagentModelSelection? selection;

  const SubagentModelPick(this.selection);
}

/// Opens the override sheet for a plugin / built-in agent row. Returns null
/// when dismissed without saving; failures keep the sheet open.
Future<SubagentModelOverrideResult?> showSubagentModelOverrideSheet(
  BuildContext context, {
  required ExtensionCatalogHost host,
  required SubagentAgent agent,
}) {
  return showZSheet<SubagentModelOverrideResult>(
    context,
    isScrollControlled: true,
    builder: (sheetContext) => zSheetScaffold(
      sheetContext,
      child: _SubagentModelSheet(host: host, agent: agent),
    ),
  );
}

/// Opens the create/edit form's model picker. [prep] is the page-cached
/// `prepareWorkspace` answer (the form loads it once on open); null renders
/// the unavailable copy instead of loading again.
Future<SubagentModelPick?> showSubagentModelPicker(
  BuildContext context, {
  required WorkspacePrep? prep,
  required SubagentModelSelection? initial,
}) {
  return showZSheet<SubagentModelPick>(
    context,
    isScrollControlled: true,
    builder: (sheetContext) => zSheetScaffold(
      sheetContext,
      child: _SubagentModelPicker(prep: prep, initial: initial),
    ),
  );
}

List<ConfigOptionValue> subagentModelOptions(WorkspacePrep? prep) =>
    prep?.option('model')?.options ?? const [];

/// Splits one composite `provider/model` option into the wire selection.
/// Returns null when either half is empty (the option is unusable on the
/// strict wire schema).
SubagentModelSelection? subagentSelectionOf(
  ConfigOptionValue option, {
  String? reasoningLevel,
}) {
  final slash = option.value.indexOf('/');
  final providerId = option.modelProviderId ??
      (slash > 0 ? option.value.substring(0, slash) : '');
  final modelId = slash >= 0 ? option.value.substring(slash + 1) : option.value;
  if (providerId.isEmpty || modelId.isEmpty) return null;
  return SubagentModelSelection(
    providerId: providerId,
    modelId: modelId,
    reasoningLevel: reasoningLevel,
  );
}

/// Preselected level of [option] when it becomes the active model: the
/// existing override's level on the same model, else the model default,
/// else nothing (the saved selection then omits `options`).
String? subagentPreselectedLevel(
  ConfigOptionValue option,
  SubagentModelSelection? previous,
) {
  final levels = option.modelThoughtLevels ?? const <String>[];
  final existing = previous?.composite == option.value
      ? previous?.reasoningLevel
      : null;
  if (existing != null && levels.contains(existing)) return existing;
  final fallback = option.modelDefaultThoughtLevel;
  if (fallback != null && levels.contains(fallback)) return fallback;
  return null;
}

/// One selectable model line (radio + name + provider subtitle).
Widget _modelRow(
  BuildContext context, {
  required ConfigOptionValue option,
  required bool selected,
  required VoidCallback onTap,
}) {
  return InkWell(
    onTap: onTap,
    child: Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Row(
        children: [
          Icon(
            selected
                ? ZSymbols.radio_button_checked
                : ZSymbols.radio_button_unchecked,
            size: 18,
            color: selected ? ZInk.accent(context) : ZInk.ghost(context),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              option.name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: ZType.body.copyWith(color: ZInk.solid(context)),
            ),
          ),
          if (option.modelProviderName != null) ...[
            const SizedBox(width: 8),
            Text(
              option.modelProviderName!,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: ZType.caption.copyWith(color: ZInk.faint(context)),
            ),
          ],
        ],
      ),
    ),
  );
}

/// One radio-style option line (inherit / follow / pick).
Widget _optionRow(
  BuildContext context, {
  required String label,
  required bool selected,
  required VoidCallback? onTap,
  bool inset = true,
}) {
  return InkWell(
    onTap: onTap,
    child: Padding(
      padding: EdgeInsets.fromLTRB(
        inset ? ZSpacing.card : 0,
        10,
        inset ? ZSpacing.card : 0,
        10,
      ),
      child: Row(
        children: [
          Icon(
            selected
                ? ZSymbols.radio_button_checked
                : ZSymbols.radio_button_unchecked,
            size: 20,
            color: selected ? ZInk.accent(context) : ZInk.ghost(context),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Text(
              label,
              style: ZType.body.copyWith(color: ZInk.solid(context)),
            ),
          ),
        ],
      ),
    ),
  );
}

/// Thought-level chip row (wire values inside [levels]; labels resolved
/// through [thoughtLevelLabel]).
Widget _levelChips(
  BuildContext context, {
  required WorkspacePrep? prep,
  required List<String> levels,
  required String? selected,
  required ValueChanged<String> onPick,
}) {
  return Padding(
    padding: const EdgeInsets.only(top: 4, bottom: 8),
    child: Wrap(
      spacing: 8,
      runSpacing: 8,
      children: [
        for (final level in levels)
          InkWell(
            borderRadius: BorderRadius.circular(ZRadius.pill),
            onTap: () => onPick(level),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
              decoration: BoxDecoration(
                color: level == selected
                    ? ZInk.accentSoft(context, alpha: 0.16)
                    : ZInk.tile(context),
                borderRadius: BorderRadius.circular(ZRadius.pill),
                border: Border.all(
                  color: level == selected
                      ? ZInk.accent(context)
                      : ZInk.hairline(context),
                ),
              ),
              child: Text(
                thoughtLevelLabel(prep, level),
                style: ZType.caption.copyWith(
                  color: level == selected
                      ? ZInk.accentText(context)
                      : ZInk.muted(context),
                ),
              ),
            ),
          ),
      ],
    ),
  );
}

class _UnavailableNote extends StatelessWidget {
  const _UnavailableNote();

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 12),
      child: Text(
        tr(context, 'extensions.subagentModelsUnavailable'),
        style: ZType.caption.copyWith(color: ZInk.faint(context)),
      ),
    );
  }
}

class _SubagentModelSheet extends StatefulWidget {
  final ExtensionCatalogHost host;
  final SubagentAgent agent;

  const _SubagentModelSheet({required this.host, required this.agent});

  @override
  State<_SubagentModelSheet> createState() => _SubagentModelSheetState();
}

enum _Mode { inherit, follow, pick }

class _SubagentModelSheetState extends State<_SubagentModelSheet> {
  late _Mode _mode;
  SubagentModelSelection? _selection;
  String? _level;
  WorkspacePrep? _prep;
  bool _loading = true;
  bool _failed = false;
  bool _saving = false;

  bool get _builtIn => widget.agent.group == 'built-in';

  @override
  void initState() {
    super.initState();
    final explicit = widget.agent.explicitModelSelection;
    _selection = explicit;
    _level = explicit?.reasoningLevel;
    if (_builtIn && widget.agent.inheritParentModel) {
      _mode = _Mode.follow;
    } else if (explicit != null) {
      _mode = _Mode.pick;
    } else {
      _mode = _Mode.inherit;
    }
    _load();
  }

  Future<void> _load() async {
    try {
      final prep = await widget.host.prepareWorkspace();
      if (!mounted) return;
      setState(() {
        _prep = prep;
        _loading = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _failed = true;
        _loading = false;
      });
    }
  }

  ConfigOptionValue? get _selectedModel => _selection == null
      ? null
      : modelOptionOf(_prep, _selection!.composite);

  List<String> get _levels =>
      _selectedModel?.modelThoughtLevels ?? const [];

  bool get _canSave => !_saving && (_mode != _Mode.pick || _selection != null);

  void _pickModel(ConfigOptionValue option) {
    final level = subagentPreselectedLevel(option, _selection);
    final selection = subagentSelectionOf(option, reasoningLevel: level);
    if (selection == null) return;
    setState(() {
      _selection = selection;
      _level = level;
    });
  }

  SubagentModelSelection? get _submittedSelection {
    final selection = _selection;
    if (selection == null) return null;
    return SubagentModelSelection(
      providerId: selection.providerId,
      modelId: selection.modelId,
      reasoningLevel: _level,
    );
  }

  Future<void> _save() async {
    final selection = _mode == _Mode.pick ? _submittedSelection : null;
    final inherit = _mode == _Mode.follow;
    setState(() => _saving = true);
    try {
      if (_builtIn) {
        await widget.host.extensionCatalogPort.setBuiltInAgentModel(
          agentName: widget.agent.name,
          modelSelection: selection?.toJson(),
          inheritParentModel: inherit,
        );
      } else {
        await widget.host.extensionCatalogPort.setPluginAgentModel(
          agentId: widget.agent.id,
          modelSelection: selection?.toJson(),
        );
      }
      if (!mounted) return;
      Navigator.of(context).pop(
        SubagentModelOverrideResult(
          selection: selection,
          inheritParentModel: inherit,
        ),
      );
    } catch (e) {
      if (!mounted) return;
      setState(() => _saving = false);
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('$e')));
    }
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(ZSpacing.card, 4, ZSpacing.card, 8),
          child: Text(
            trP(context, 'extensions.subagentOverrideTitle', [
              widget.agent.name,
            ]),
            style: ZType.heading,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
          ),
        ),
        _optionRow(
          context,
          label: tr(context, 'extensions.subagentModelInherit'),
          selected: _mode == _Mode.inherit,
          onTap: () => setState(() => _mode = _Mode.inherit),
        ),
        if (_builtIn)
          _optionRow(
            context,
            label: tr(context, 'extensions.subagentModelFollowMain'),
            selected: _mode == _Mode.follow,
            onTap: () => setState(() => _mode = _Mode.follow),
          ),
        _optionRow(
          context,
          label: tr(context, 'extensions.subagentModelSelect'),
          selected: _mode == _Mode.pick,
          onTap: () => setState(() => _mode = _Mode.pick),
        ),
        if (_mode == _Mode.pick) ..._expanded(context),
        Padding(
          padding: const EdgeInsets.fromLTRB(
            ZSpacing.card,
            12,
            ZSpacing.card,
            16,
          ),
          child: SizedBox(
            width: double.infinity,
            child: FilledButton(
              onPressed: _canSave ? _save : null,
              child: _saving
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : Text(tr(context, 'common.save')),
            ),
          ),
        ),
      ],
    );
  }

  List<Widget> _expanded(BuildContext context) {
    final models = subagentModelOptions(_prep);
    final levels = _levels;
    return [
      Padding(
        padding: const EdgeInsets.fromLTRB(ZSpacing.card, 0, ZSpacing.card, 0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _optionRow(
              context,
              label: tr(context, 'extensions.subagentModelInherit'),
              selected: false,
              inset: false,
              onTap: () => setState(() => _mode = _Mode.inherit),
            ),
            const Divider(height: 1),
            if (_loading)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 16),
                child: Center(
                  child: SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                ),
              )
            else if (_failed || models.isEmpty)
              const _UnavailableNote()
            else
              for (final option in models)
                _modelRow(
                  context,
                  option: option,
                  selected: _selection?.composite == option.value,
                  onTap: () => _pickModel(option),
                ),
            if (levels.isNotEmpty)
              _levelChips(
                context,
                prep: _prep,
                levels: levels,
                selected: _level,
                onPick: (level) => setState(() => _level = level),
              ),
          ],
        ),
      ),
    ];
  }
}

class _SubagentModelPicker extends StatefulWidget {
  final WorkspacePrep? prep;
  final SubagentModelSelection? initial;

  const _SubagentModelPicker({required this.prep, required this.initial});

  @override
  State<_SubagentModelPicker> createState() => _SubagentModelPickerState();
}

class _SubagentModelPickerState extends State<_SubagentModelPicker> {
  late SubagentModelSelection? _selection;
  late String? _level;

  @override
  void initState() {
    super.initState();
    _selection = widget.initial;
    _level = widget.initial?.reasoningLevel;
  }

  ConfigOptionValue? get _selectedModel => _selection == null
      ? null
      : modelOptionOf(widget.prep, _selection!.composite);

  List<String> get _levels =>
      _selectedModel?.modelThoughtLevels ?? const [];

  void _pickModel(ConfigOptionValue option) {
    final level = subagentPreselectedLevel(option, _selection);
    final selection = subagentSelectionOf(option, reasoningLevel: level);
    if (selection == null) return;
    setState(() {
      _selection = selection;
      _level = level;
    });
  }

  void _save() {
    final selection = _selection;
    Navigator.of(context).pop(
      SubagentModelPick(
        selection == null
            ? null
            : SubagentModelSelection(
                providerId: selection.providerId,
                modelId: selection.modelId,
                reasoningLevel: _level,
              ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final models = subagentModelOptions(widget.prep);
    final levels = _levels;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(ZSpacing.card, 4, ZSpacing.card, 8),
          child: Text(
            tr(context, 'extensions.subagentFieldModel'),
            style: ZType.heading,
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: ZSpacing.card),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _optionRow(
                context,
                label: tr(context, 'extensions.subagentModelInherit'),
                selected: _selection == null,
                inset: false,
                onTap: () => setState(() {
                  _selection = null;
                  _level = null;
                }),
              ),
              const Divider(height: 1),
              if (models.isEmpty)
                const _UnavailableNote()
              else
                for (final option in models)
                  _modelRow(
                    context,
                    option: option,
                    selected: _selection?.composite == option.value,
                    onTap: () => _pickModel(option),
                  ),
              if (levels.isNotEmpty)
                _levelChips(
                  context,
                  prep: widget.prep,
                  levels: levels,
                  selected: _level,
                  onPick: (level) => setState(() => _level = level),
                ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(
            ZSpacing.card,
            12,
            ZSpacing.card,
            16,
          ),
          child: SizedBox(
            width: double.infinity,
            child: FilledButton(
              onPressed: _save,
              child: Text(tr(context, 'common.save')),
            ),
          ),
        ),
      ],
    );
  }
}
