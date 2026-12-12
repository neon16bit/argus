import 'dart:async';
import 'package:argus/core/providers/providers.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

class TvdbSettingsSection extends ConsumerWidget {
  const TvdbSettingsSection({super.key});

  String _maskKey(String key) {
    if (key.length <= 8) return '••••••••';
    return '${key.substring(0, 4)}••••${key.substring(key.length - 4)}';
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final settings = ref.watch(settingsProvider);
    final isConfigured = settings.hasCustomTvdbKey;

    return ListTile(
      leading: const Icon(Icons.movie_filter_rounded),
      title: const Text('TheTVDB API Key'),
      subtitle: Text(
        isConfigured
            ? 'Configured (${_maskKey(settings.tvdbApiKey)})'
            : 'Optional • Add your own API key',
      ),
      onTap: () => showDialog<void>(
        context: context,
        builder: (_) => _TvdbKeyDialog(initialKey: settings.tvdbApiKey),
      ),
    );
  }
}

class _TvdbKeyDialog extends ConsumerStatefulWidget {
  final String initialKey;

  const _TvdbKeyDialog({required this.initialKey});

  @override
  ConsumerState<_TvdbKeyDialog> createState() => _TvdbKeyDialogState();
}

class _TvdbKeyDialogState extends ConsumerState<_TvdbKeyDialog> {
  late final TextEditingController _controller;
  bool _isTesting = false;
  String? _errorMessage;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(text: widget.initialKey);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _removeKey() async {
    await ref.read(settingsProvider.notifier).clearTvdbApiKey();
    if (mounted) Navigator.of(context).pop();
  }

  Future<void> _save() async {
    final key = _controller.text.trim();
    if (key.isEmpty) {
      await _removeKey();
      return;
    }

    setState(() {
      _isTesting = true;
      _errorMessage = null;
    });

    final (success, error) = await ref
        .read(tvdbProvider)
        .testConnection(testApiKey: key);

    if (!mounted) return;
    setState(() => _isTesting = false);

    if (!success) {
      setState(() => _errorMessage = error ?? 'Invalid API key');
      return;
    }

    await ref.read(settingsProvider.notifier).setTvdbApiKey(key);
    unawaited(ref.read(metadataBackfillProvider.notifier).runBackfill());
    if (mounted) {
      Navigator.of(context).pop();
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('TheTVDB API key saved.')));
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;

    return AlertDialog(
      title: const Text('TheTVDB API Key'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          TextField(
            controller: _controller,
            autofocus: true,
            decoration: const InputDecoration(
              labelText: 'API Key',
              hintText: 'Paste key here',
              border: OutlineInputBorder(),
            ),
            onChanged: (_) {
              if (_errorMessage != null) {
                setState(() => _errorMessage = null);
              }
            },
          ),
          const SizedBox(height: 8),
          InkWell(
            onTap: () => launchUrl(
              Uri.parse('https://thetvdb.com/dashboard/account/apikey'),
              mode: LaunchMode.externalApplication,
            ),
            borderRadius: BorderRadius.circular(4),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Flexible(
                    child: Text(
                      'Get an API key at thetvdb.com',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: colorScheme.primary,
                        decoration: TextDecoration.underline,
                      ),
                    ),
                  ),
                  const SizedBox(width: 4),
                  Icon(
                    Icons.open_in_new_rounded,
                    size: 12,
                    color: colorScheme.primary,
                  ),
                ],
              ),
            ),
          ),
          if (_errorMessage != null) ...[
            const SizedBox(height: 10),
            Text(
              _errorMessage!,
              style: theme.textTheme.bodySmall?.copyWith(
                color: colorScheme.error,
              ),
            ),
          ],
        ],
      ),
      actions: [
        if (widget.initialKey.trim().isNotEmpty)
          TextButton(
            onPressed: _isTesting ? null : _removeKey,
            child: const Text('Remove'),
          ),
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: _isTesting ? null : _save,
          child: _isTesting
              ? const SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Text('Save'),
        ),
      ],
    );
  }
}
