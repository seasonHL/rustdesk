import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';

import '../common.dart';
import '../consts.dart';
import '../models/platform_model.dart';
import 'protocol.dart';

const _trust = 'lan-pairing-v1';
bool _busy = false;
bool _dialogOpen = false;

bool get _allowed =>
    !bind.isDisableSettings() &&
    bind.mainGetBuildinOption(key: kOptionHideNetworkSetting) != 'Y' &&
    bind.mainGetBuildinOption(key: kOptionHideServerSetting) != 'Y' &&
    ![
      'custom-rendezvous-server',
      'relay-server',
      'key',
      'api-server',
    ].any((key) => isOptionFixed(key));

Future<ServerConfig> _settings() async =>
    ServerConfig.fromOptions(jsonDecode(await bind.mainGetOptions()));

bool _matches(ServerConfig current, Identity server) =>
    current.idServer == server.host &&
    current.key == server.key &&
    current.relayServer == '${server.host}:21117' &&
    current.apiServer.isEmpty;

Future<void> _apply(Identity server) async {
  if (!_allowed) throw StateError('Locked');
  final previous = await _settings();
  try {
    await setServerConfig(
      null,
      null,
      ServerConfig(
        idServer: server.host,
        key: server.key,
        relayServer: '${server.host}:21117',
      ),
    );
    if (!_matches(await _settings(), server)) throw StateError('Save failed');
    await bind.mainSetLocalOption(
      key: _trust,
      value: jsonEncode([server.host, server.key, server.pin]),
    );
  } catch (_) {
    await setServerConfig(null, null, previous);
    rethrow;
  }
}

void startLanPairing() {
  _refresh();
  Timer.periodic(const Duration(minutes: 1), (_) => _refresh());
}

Future<void> _refresh() async {
  if (_busy || _dialogOpen) return;
  _busy = true;
  try {
    final saved = bind.mainGetLocalOption(key: _trust);
    if (saved.isEmpty || !_allowed) return;
    final values = jsonDecode(saved) as List;
    final trusted = Identity(values[0], values[1], values[2]);
    if (!_matches(await _settings(), trusted)) return;
    final hosts = await discover();
    if (hosts.contains(trusted.host)) return;
    for (final host in hosts) {
      PairSession? session;
      try {
        session = await PairSession.connect(host);
        final found = session.identity;
        if (found.pin != trusted.pin || found.key != trusted.key) continue;
        if (!_dialogOpen &&
            bind.mainGetLocalOption(key: _trust) == saved &&
            _matches(await _settings(), trusted)) {
          await _apply(found);
        }
        return;
      } catch (_) {
        // An unreachable or untrusted advertisement cannot change settings.
      } finally {
        session?.close();
      }
    }
  } catch (_) {
    // Keep the last verified configuration while offline.
  } finally {
    _busy = false;
  }
}

Future<void> showLanPairing(BuildContext context) async {
  if (!_allowed || _dialogOpen) return;
  _dialogOpen = true;
  try {
    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => const _PairDialog(),
    );
  } finally {
    _dialogOpen = false;
  }
}

class _PairDialog extends StatefulWidget {
  const _PairDialog();
  @override
  State<_PairDialog> createState() => _PairDialogState();
}

class _PairDialogState extends State<_PairDialog> {
  PairSession? session;
  List<String> hosts = [];
  String message = 'Connecting...';
  String? code;
  bool confirmed = false;
  bool accepted = false;
  bool saving = false;
  Timer? expiry;

  @override
  void initState() {
    super.initState();
    scan();
  }

  @override
  void dispose() {
    expiry?.cancel();
    session?.close();
    super.dispose();
  }

  Future<void> scan() async {
    setState(() {
      message = 'Connecting...';
      hosts = [];
    });
    try {
      final results = await discover();
      if (!mounted) return;
      setState(() {
        hosts = results;
        message = results.isEmpty ? 'No LAN server found' : '';
      });
    } catch (_) {
      fail();
    }
  }

  void fail() {
    if (!mounted) return;
    expiry?.cancel();
    session?.close();
    session = null;
    setState(() {
      message = 'Pairing failed or expired';
      code = null;
      accepted = confirmed = saving = false;
    });
  }

  Future<void> pair(String host) async {
    setState(() {
      hosts = [];
      message = 'Connecting...';
    });
    try {
      final connection = await PairSession.connect(host);
      if (!mounted) {
        connection.close();
        return;
      }
      session = connection;
      final digits = await connection.compare();
      if (!mounted) return;
      setState(() {
        code = digits;
        message =
            'Check that both devices show the same number before switching servers';
      });
      expiry = Timer(const Duration(seconds: 60), fail);
      final result = await connection.approved();
      if (!mounted || session != connection) return;
      if (!result) return fail();
      accepted = true;
      await finish();
    } catch (_) {
      fail();
    }
  }

  Future<void> finish() async {
    if (!confirmed || !accepted || saving) return;
    expiry?.cancel();
    setState(() => saving = true);
    try {
      await _apply(session!.identity);
      if (mounted) {
        Navigator.pop(context);
        showToast(translate('Successful'));
      }
    } catch (_) {
      fail();
    }
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: !saving,
      child: AlertDialog(
        title: Text(translate('Pair with LAN server')),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (message.isNotEmpty) Text(translate(message)),
              for (final host in hosts)
                ListTile(
                  leading: const Icon(Icons.dns_outlined),
                  title: Text(host),
                  onTap: () => pair(host),
                ),
              if (code != null) ...[
                Text(session!.identity.host),
                Text(code!, style: Theme.of(context).textTheme.headlineMedium),
                if (confirmed) Text(translate('Waiting')),
              ],
            ],
          ),
        ),
        actions: [
          if (code == null && bind.mainGetLocalOption(key: _trust).isNotEmpty)
            TextButton(
              onPressed: () async {
                await bind.mainSetLocalOption(key: _trust, value: '');
                if (mounted) Navigator.pop(context);
              },
              child: Text(translate('Stop automatic discovery')),
            ),
          if (code == null && message != 'Connecting...')
            TextButton(onPressed: scan, child: Text(translate('Retry'))),
          TextButton(
            onPressed: saving ? null : () => Navigator.pop(context),
            child: Text(translate('Cancel')),
          ),
          if (code != null)
            ElevatedButton(
              onPressed: confirmed
                  ? null
                  : () {
                      setState(() => confirmed = true);
                      finish();
                    },
              child: Text(translate('Numbers match')),
            ),
        ],
      ),
    );
  }
}
