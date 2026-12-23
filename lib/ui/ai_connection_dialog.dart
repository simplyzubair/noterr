import 'package:flutter/material.dart';

import '../services/routine_assistant.dart';

class AiConnectionDialog extends StatefulWidget {
  const AiConnectionDialog({super.key, this.connection});

  final AiConnection? connection;

  @override
  State<AiConnectionDialog> createState() => _AiConnectionDialogState();
}

class _AiConnectionDialogState extends State<AiConnectionDialog> {
  final _form = GlobalKey<FormState>();
  late AiProvider _provider =
      widget.connection?.provider ?? AiProvider.deepSeek;
  late String _model = widget.connection?.model ?? _provider.model;
  late String _url = widget.connection?.customUrl ?? '';
  late String _key = widget.connection?.key ?? '';

  void _submit() {
    if (!_form.currentState!.validate()) return;
    Navigator.pop(
        context, AiConnection(_provider, _model, _key, customUrl: _url));
  }

  void _select(AiProvider? value) {
    if (value == null || value == _provider) return;
    setState(() {
      _provider = value;
      _model = value.model;
      _key = '';
      _url = '';
    });
  }

  Widget _field(String label, Widget input) => Padding(
        padding: const EdgeInsets.only(bottom: 18),
        child:
            Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Text(label,
              style:
                  const TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
          const SizedBox(height: 7),
          input,
        ]),
      );

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final compact = MediaQuery.sizeOf(context).width < 500;
    final inset = compact ? 18.0 : 26.0;
    return Dialog(
      constraints: const BoxConstraints(maxWidth: 464),
      insetPadding: EdgeInsets.all(compact ? 12 : 32),
      clipBehavior: Clip.antiAlias,
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        Flexible(
            child: SingleChildScrollView(
          padding: EdgeInsets.fromLTRB(inset, inset, inset, 22),
          child: Form(
              key: _form,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(children: [
                    Container(
                      width: 40,
                      height: 40,
                      decoration: BoxDecoration(
                          color: colors.primaryContainer,
                          borderRadius: BorderRadius.circular(12)),
                      child: Icon(Icons.auto_awesome_rounded,
                          color: colors.primary, size: 22),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                        child: Text('Connect AI',
                            style: theme.textTheme.titleLarge)),
                  ]),
                  const SizedBox(height: 24),
                  _field(
                      'Provider',
                      DropdownButtonFormField<AiProvider>(
                        initialValue: _provider,
                        isExpanded: true,
                        borderRadius: BorderRadius.circular(12),
                        icon: Icon(Icons.unfold_more_rounded,
                            size: 19, color: colors.onSurfaceVariant),
                        items: [
                          for (final option in AiProvider.values)
                            DropdownMenuItem(
                                value: option,
                                child: Text(option.label,
                                    overflow: TextOverflow.ellipsis))
                        ],
                        onChanged: _select,
                      )),
                  if (_provider == AiProvider.custom)
                    _field(
                        'Chat completions URL',
                        TextFormField(
                          initialValue: _url,
                          keyboardType: TextInputType.url,
                          autocorrect: false,
                          decoration: const InputDecoration(
                              hintText: 'https://…/v1/chat/completions',
                              errorMaxLines: 2),
                          onChanged: (value) => _url = value.trim(),
                          validator: (_) {
                            try {
                              AiConnection(_provider, _model, _key,
                                      customUrl: _url)
                                  .endpoint;
                              return null;
                            } on FormatException {
                              return 'Enter an HTTPS URL without query parameters.';
                            }
                          },
                        )),
                  _field(
                      'Model ID',
                      TextFormField(
                        key: ValueKey(_provider),
                        initialValue: _model,
                        autocorrect: false,
                        enableSuggestions: false,
                        decoration: const InputDecoration(
                            hintText: 'Model with tool calling'),
                        onChanged: (value) => _model = value.trim(),
                        validator: (_) =>
                            _model.isEmpty ? 'Enter a model ID' : null,
                      )),
                  _field(
                      'API key',
                      TextFormField(
                        key: ValueKey(_provider.name),
                        initialValue: _key,
                        obscureText: true,
                        enableSuggestions: false,
                        autocorrect: false,
                        decoration: const InputDecoration(
                            prefixIcon: Icon(Icons.key_rounded, size: 19),
                            hintText: 'Paste your API key'),
                        onChanged: (value) => _key = value.trim(),
                        onFieldSubmitted: (_) => _submit(),
                        validator: (_) =>
                            _key.isEmpty ? 'Enter your API key' : null,
                      )),
                  Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Icon(Icons.lock_outline_rounded,
                        size: 16, color: colors.onSurfaceVariant),
                    const SizedBox(width: 8),
                    Expanded(
                        child: Text(
                            'Saved in your encrypted vault so you won’t be asked again after restarts or updates.',
                            style: theme.textTheme.bodySmall)),
                  ]),
                  const SizedBox(height: 10),
                  Text(
                      'Your provider receives recent chat, goals, your routine and tasks for today and tomorrow. API charges may apply.',
                      style: theme.textTheme.bodySmall),
                ],
              )),
        )),
        const Divider(),
        ColoredBox(
            color: colors.surfaceContainerLow,
            child: Padding(
              padding: EdgeInsets.symmetric(horizontal: inset, vertical: 14),
              child: OverflowBar(
                  alignment: MainAxisAlignment.end,
                  spacing: 10,
                  overflowSpacing: 6,
                  children: [
                    if (widget.connection != null)
                      TextButton(
                          onPressed: () => Navigator.pop(context,
                              const AiConnection(AiProvider.deepSeek, '', '')),
                          child: const Text('Remove')),
                    OutlinedButton(
                        style: OutlinedButton.styleFrom(
                            backgroundColor: colors.surfaceContainerLowest,
                            foregroundColor: colors.onSurface,
                            side: BorderSide(color: colors.outlineVariant)),
                        onPressed: () => Navigator.pop(context),
                        child: const Text('Cancel')),
                    FilledButton(
                        onPressed: _submit, child: const Text('Use key')),
                  ]),
            )),
      ]),
    );
  }
}
