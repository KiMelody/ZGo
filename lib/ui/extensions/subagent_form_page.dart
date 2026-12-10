import 'package:flutter/material.dart';

import '../../protocol/conversation.dart';
import '../../protocol/extension_catalog.dart';
import '../../state/device_session.dart';
import '../theme.dart';
import '../ui_settings.dart';
import '../widgets/page_frame.dart';
import '../widgets/settings_group.dart';
import 'subagent_model_sheet.dart';

/// Create / edit form of one user-scope subagent (`createAgent` /
/// `updateAgent`, official 4.2.0). The field set is the confirmed minimal
/// one (design §4 / decisions S3): name, description, system prompt and an
/// optional model; editing sends back the fields the list modelled and
/// warns that desktop-only advanced fields are reset.
class SubagentFormPage extends StatefulWidget {
  final ExtensionCatalogHost host;
  final Map<String, dynamic> project;

  /// Null creates a new agent; non-null edits [agent].
  final SubagentAgent? agent;

  const SubagentFormPage({
    super.key,
    required this.host,
    required this.project,
    this.agent,
  });

  @override
  State<SubagentFormPage> createState() => _SubagentFormPageState();
}

class _SubagentFormPageState extends State<SubagentFormPage> {
  static const _reservedNames = {'general-purpose', 'explore'};

  final TextEditingController _nameCtrl = TextEditingController();
  final TextEditingController _descriptionCtrl = TextEditingController();
  final TextEditingController _promptCtrl = TextEditingController();

  WorkspacePrep? _prep;
  SubagentModelSelection? _model;

  /// True once the user opened the model picker and saved a choice —
  /// including the explicit "inherit default" pick. Distinguishes "not
  /// touched" (re-send the list's raw field) from "cleared" (omit
  /// `modelSelection`; the update rewrites the whole config).
  bool _modelTouched = false;
  String? _nameError;
  String? _descriptionError;
  String? _promptError;
  bool _saving = false;

  bool get _editing => widget.agent != null;

  @override
  void initState() {
    super.initState();
    final agent = widget.agent;
    if (agent != null) {
      _nameCtrl.text = agent.name;
      _descriptionCtrl.text = agent.description ?? '';
      _promptCtrl.text = agent.systemPrompt ?? '';
      _model = agent.explicitModelSelection;
    }
    _loadPrep();
  }

  Future<void> _loadPrep() async {
    try {
      final prep = await widget.host.prepareWorkspace();
      if (!mounted) return;
      setState(() => _prep = prep);
    } catch (_) {
      // The model row degrades to the unavailable copy; the rest of the
      // form keeps working (design §3 prep-failure rule).
    }
  }

  @override
  void dispose() {
    _nameCtrl.dispose();
    _descriptionCtrl.dispose();
    _promptCtrl.dispose();
    super.dispose();
  }

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }

  String _modelLabel(BuildContext context) {
    final model = _model;
    if (model == null) return tr(context, 'extensions.subagentModelInherit');
    final level = model.reasoningLevel;
    return level == null ? model.modelId : '${model.modelId} · $level';
  }

  Future<void> _pickModel() async {
    final pick = await showSubagentModelPicker(
      context,
      prep: _prep,
      initial: _model,
    );
    if (pick == null || !mounted) return;
    setState(() {
      _model = pick.selection;
      _modelTouched = true;
    });
  }

  /// Local validation first (official four rules); every branch keeps the
  /// form contents and shows an inline error instead of sending.
  bool _validate() {
    final name = _nameCtrl.text.trim();
    String? nameError;
    if (name.length < 3 || name.length > 50) {
      nameError = trP(context, 'extensions.subagentValidationNameLength', [
        '3',
        '50',
      ]);
    } else if (!RegExp(r'^[a-zA-Z0-9-]+$').hasMatch(name)) {
      nameError =
          tr(context, 'extensions.subagentValidationNameCharacters');
    } else if (_reservedNames.contains(name.toLowerCase())) {
      nameError = tr(context, 'extensions.subagentValidationNameReserved');
    }
    final descriptionError = _descriptionCtrl.text.trim().isEmpty
        ? tr(context, 'extensions.subagentValidationDescriptionRequired')
        : null;
    final promptError = _promptCtrl.text.trim().isEmpty
        ? tr(context, 'extensions.subagentValidationPromptRequired')
        : null;
    setState(() {
      _nameError = nameError;
      _descriptionError = descriptionError;
      _promptError = promptError;
    });
    return nameError == null &&
        descriptionError == null &&
        promptError == null;
  }

  Future<void> _save() async {
    if (_saving || !_validate()) return;
    final name = _nameCtrl.text.trim();
    final description = _descriptionCtrl.text.trim();
    final prompt = _promptCtrl.text.trim();
    final port = widget.host.extensionCatalogPort;
    setState(() => _saving = true);
    try {
      if (_editing) {
        final agent = widget.agent!;
        if (agent.id.isEmpty) {
          setState(() => _saving = false);
          _toast(tr(context, 'extensions.subagentDeleteUnavailable'));
          return;
        }
        final rawSelection = agent.raw['modelSelection'];
        // Untouched: re-send the list's raw field verbatim (unknown keys
        // included). Touched + picked: the form value. Touched + cleared:
        // omit the key — update rewrites the whole config, which clears the
        // override.
        final Map<String, dynamic>? modelField = _modelTouched
            ? _model?.toJson()
            : (rawSelection is Map
                ? Map<String, dynamic>.from(rawSelection)
                : null);
        final config = <String, dynamic>{
          'name': name,
          'description': description,
          'systemPrompt': prompt,
          if (agent.tools != null) 'tools': agent.tools,
          if (agent.color != null) 'color': agent.color,
          if (agent.injectAgentsMd != null)
            'injectAgentsMd': agent.injectAgentsMd,
          if (modelField != null) 'modelSelection': modelField,
        };
        await port.updateSubagent(
          agentId: agent.id,
          config: config,
          oldFilePath: (agent.path ?? '').isEmpty ? null : agent.path,
        );
      } else {
        final config = <String, dynamic>{
          'name': name,
          'description': description,
          'systemPrompt': prompt,
          if (_model != null) 'modelSelection': _model!.toJson(),
          'tools': const ['*'],
          'color': 'blue',
          'injectAgentsMd': true,
        };
        await port.createSubagent(config: config);
      }
      if (!mounted) return;
      Navigator.of(context).pop(true);
    } catch (e) {
      if (!mounted) return;
      setState(() => _saving = false);
      _toast('$e');
    }
  }

  Future<void> _delete() async {
    final agent = widget.agent;
    if (agent == null) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(tr(dialogContext, 'extensions.subagentDelete')),
        content: Text(
          trP(dialogContext, 'extensions.subagentDeleteConfirm', [agent.name]),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: Text(tr(dialogContext, 'common.cancel')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: Text(tr(dialogContext, 'extensions.subagentDelete')),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() => _saving = true);
    try {
      await widget.host.extensionCatalogPort.deleteSubagent(
        agentId: agent.id,
        filePath: agent.path ?? '',
      );
      if (!mounted) return;
      Navigator.of(context).pop(true);
    } catch (e) {
      if (!mounted) return;
      setState(() => _saving = false);
      _toast('$e');
    }
  }

  @override
  Widget build(BuildContext context) {
    final agent = widget.agent;
    final canDelete = agent != null &&
        agent.scope == 'user' &&
        agent.id.isNotEmpty &&
        (agent.path ?? '').isNotEmpty;
    return ZPageFrame(
      appBar: AppBar(
        title: Text(
          tr(
            context,
            _editing
                ? 'extensions.subagentEditTitle'
                : 'extensions.subagentCreate',
          ),
        ),
      ),
      description: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            tr(
              context,
              _editing
                  ? 'extensions.subagentEditDescription'
                  : 'extensions.subagentAddDescription',
            ),
            style: ZType.sub.copyWith(color: ZInk.muted(context)),
          ),
          const SizedBox(height: 4),
          Text(
            tr(context, 'extensions.subagentFormDescription'),
            style: ZType.caption.copyWith(color: ZInk.faint(context)),
          ),
        ],
      ),
      child: ListView(
        padding: EdgeInsets.zero,
        children: [
          if (_editing) ...[
            const SizedBox(height: 8),
            _advancedWarning(context),
          ],
          const SizedBox(height: ZSpacing.cardGap),
          ZSettingsGroup(children: [_formCard(context)]),
          const SizedBox(height: ZSpacing.cardGap),
          SizedBox(
            width: double.infinity,
            child: FilledButton(
              onPressed: _saving ? null : _save,
              child: _saving
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : Text(tr(context, 'common.save')),
            ),
          ),
          if (_editing && agent != null && agent.scope == 'user') ...[
            const SizedBox(height: 12),
            if (!canDelete) ...[
              Text(
                tr(context, 'extensions.subagentDeleteUnavailable'),
                style: ZType.caption.copyWith(color: ZInk.faint(context)),
              ),
              const SizedBox(height: 6),
            ],
            SizedBox(
              width: double.infinity,
              child: OutlinedButton(
                onPressed: _saving || !canDelete ? null : _delete,
                child: Text(
                  tr(context, 'extensions.subagentDelete'),
                  style: ZType.body.copyWith(
                    color: _saving || !canDelete
                        ? ZInk.faint(context)
                        : ZInk.dangerTone(context),
                  ),
                ),
              ),
            ),
          ],
          const SizedBox(height: ZPageFrame.bodyBottomPadding),
        ],
      ),
    );
  }

  Widget _advancedWarning(BuildContext context) {
    final tone = ZInk.warningTone(context);
    return Container(
      padding: const EdgeInsets.all(ZSpacing.card),
      decoration: BoxDecoration(
        color: tone.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(ZRadius.field),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(ZSymbols.warning_amber, size: 18, color: tone),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              tr(context, 'extensions.subagentAdvancedFieldsWarning'),
              style: ZType.caption.copyWith(color: tone),
            ),
          ),
        ],
      ),
    );
  }

  Widget _formCard(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.all(ZSpacing.card),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          TextField(
            controller: _nameCtrl,
            decoration: InputDecoration(
              labelText: tr(context, 'extensions.subagentFieldName'),
              hintText: tr(context, 'extensions.subagentFieldNameHint'),
              errorText: _nameError,
            ),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _descriptionCtrl,
            minLines: 2,
            maxLines: 3,
            decoration: InputDecoration(
              labelText: tr(context, 'extensions.subagentFieldDescription'),
              hintText:
                  tr(context, 'extensions.subagentFieldDescriptionHint'),
              errorText: _descriptionError,
            ),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _promptCtrl,
            minLines: 8,
            maxLines: 12,
            keyboardType: TextInputType.multiline,
            decoration: InputDecoration(
              labelText: tr(context, 'extensions.subagentFieldPrompt'),
              hintText: tr(context, 'extensions.subagentFieldPromptHint'),
              errorText: _promptError,
              alignLabelWithHint: true,
            ),
          ),
          const SizedBox(height: 12),
          InkWell(
            borderRadius: BorderRadius.circular(ZRadius.field),
            onTap: _pickModel,
            child: InputDecorator(
              decoration: InputDecoration(
                labelText: tr(context, 'extensions.subagentFieldModel'),
                suffixIcon: const Icon(ZSymbols.arrow_drop_down, size: 20),
              ),
              child: Text(
                _modelLabel(context),
                style: ZType.body.copyWith(
                  color: _model == null
                      ? ZInk.ghost(context)
                      : ZInk.soft(context),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
