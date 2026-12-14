import 'package:flutter/material.dart';

import '../models/network_models.dart';
import '../models/network_protocol.dart';

/// Inline in Models: no extra route or dialog, and connection checks require no
/// confirmation step. The single submit sends only the explicit test request.
class NetworkModelForm extends StatefulWidget {
  const NetworkModelForm({super.key, required this.models});
  final NetworkModels models;
  @override
  State<NetworkModelForm> createState() => _NetworkModelFormState();
}

class _NetworkModelFormState extends State<NetworkModelForm> {
  final _address = TextEditingController();
  final _key = TextEditingController();
  bool _open = false, _busy = false;
  String? _error;
  @override
  void dispose() {
    _address.dispose();
    _key.dispose();
    super.dispose();
  }

  Future<void> _connect() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.models.connect(_address.text, _key.text);
      if (mounted) {
        _key.clear();
        setState(() => _open = false);
      }
    } catch (e) {
      if (mounted) {
        setState(
          () => _error = e is NetworkModelException
              ? e.message
              : 'Could not connect. Check the address and API key, then try again.',
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => !_open
      ? ListTile(
          key: const ValueKey('add-network-model'),
          leading: const Icon(Icons.add),
          title: const Text('Add a network model'),
          onTap: () => setState(() => _open = true),
        )
      : Padding(
          padding: const EdgeInsets.symmetric(vertical: 12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                'Add a network model',
                style: Theme.of(context).textTheme.titleMedium,
              ),
              const SizedBox(height: 8),
              const Text(
                'Your questions and matching source snippets go to this server. Cache runs its own tools, searches and citation checks on this device. The server provides the model and compute only.',
              ),
              const SizedBox(height: 12),
              TextField(
                key: const ValueKey('network-address'),
                controller: _address,
                enabled: !_busy,
                autocorrect: false,
                keyboardType: TextInputType.url,
                decoration: const InputDecoration(
                  labelText: 'Server address',
                  hintText: 'http://192.168.1.10:11434 or https://server/api',
                ),
              ),
              const SizedBox(height: 8),
              TextField(
                key: const ValueKey('network-key'),
                controller: _key,
                enabled: !_busy,
                obscureText: true,
                autocorrect: false,
                enableSuggestions: false,
                decoration: const InputDecoration(
                  labelText: 'API key (optional)',
                ),
                onSubmitted: (_) => _busy ? null : _connect(),
              ),
              if (_error != null)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text(_error!),
                ),
              const SizedBox(height: 8),
              FilledButton(
                key: const ValueKey('connect-network-model'),
                onPressed: _busy ? null : _connect,
                child: Text(_busy ? 'Checking models and tools…' : 'Connect'),
              ),
            ],
          ),
        );
}
