import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../common.dart';
import '../consts.dart';
import '../models/platform_model.dart';
import '../utils/multi_window_manager.dart';
import 'protocol.dart';

const _trust = 'lan-pairing-v1';
final _device = ValueNotifier<Identity?>(null);
final _name = ValueNotifier<String>('');
Future<Identity?>? _pending;
bool _connecting = false;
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
      value: server.saved,
    );
    _device.value = server;
  } catch (_) {
    await setServerConfig(null, null, previous);
    rethrow;
  }
}

void startLanPairing() {
  _refresh();
  Timer.periodic(const Duration(minutes: 1), (_) => _refresh());
}

Future<Identity> _identify(String host) async {
  final session = await PairSession.connect(host);
  try {
    return session.identity;
  } finally {
    session.close();
  }
}

Future<Identity?> _refresh() =>
    _pending ??= _scanSaved().whenComplete(() => _pending = null);

Future<Identity?> _scanSaved() async {
  if (_dialogOpen) return null;
  try {
    final saved = bind.mainGetLocalOption(key: _trust);
    if (saved.isEmpty || !_allowed) {
      _device.value = null;
      return null;
    }
    final trusted = Identity.fromSaved(saved);
    final current = await _settings();
    if (_dialogOpen || bind.mainGetLocalOption(key: _trust) != saved) {
      return null;
    }
    if (!_matches(current, trusted)) {
      _device.value = null;
      return null;
    }
    _device.value = trusted;
    final names = <String, String>{};
    final hosts = await discover(names: names);
    // A multi-homed Mac may advertise multiple addresses for the same device.
    final preferred = hosts.remove(trusted.host)
        ? await trusted.locate([trusted.host], _identify)
        : null;
    final found = preferred ?? await trusted.locate(hosts, _identify);
    if (found == null ||
        !_matches(await _settings(), trusted) ||
        _dialogOpen ||
        bind.mainGetLocalOption(key: _trust) != saved) return null;
    if (found.host != trusted.host) await _apply(found);
    _name.value = names[found.host] ?? '';
    return found;
  } catch (_) {
    // Keep the last verified configuration while offline.
    return null;
  }
}

String _desktopError(Identity server) =>
    '${translate('Connection Error')} · ${server.desktopAddress}\n'
    '${translate('Enable direct IP access')} · ${translate('Remote Port')} ${server.desktopPort}';

Future<String?> resolvePairedDesktop(String pairing, {bool notify = false}) async {
  final current = _device.value;
  final original = Identity.fromSaved(pairing);
  if (current == null || !original.sameDevice(current) || !_allowed) return null;
  final found =
      await current.locate([current.host], _identify) ?? await _refresh();
  if (found == null ||
      !original.sameDevice(found) ||
      !_matches(await _settings(), found) ||
      bind.mainGetLocalOption(key: _trust) != found.saved) {
    if (notify) showToast(translate('Connection Error'));
    return null;
  }
  if (!await found.desktopAvailable()) {
    if (notify) showToast(_desktopError(found));
    return null;
  }
  if (bind.mainGetLocalOption(key: _trust) != found.saved) return null;
  return found.desktopAddress;
}

Future<void> _openDesktop(BuildContext context, Identity selected) async {
  if (_connecting) return;
  _connecting = true;
  try {
    final address = await resolvePairedDesktop(selected.saved, notify: true);
    if (!context.mounted || address == null) return;
    final found = _device.value;
    if (found == null || address != found.desktopAddress) return;
    await rustDeskWinManager.newRemoteDesktop(address, lanPairing: found.saved);
  } finally {
    _connecting = false;
  }
}

Widget pairedLanDevice() => ValueListenableBuilder<Identity?>(
      valueListenable: _device,
      builder: (context, server, _) {
        if (server == null) return const SizedBox.shrink();
        return Padding(
            padding: const EdgeInsets.only(right: 12),
            child: Tooltip(
              message: translate('Double-click to control the paired device'),
              child: Material(
                color: Theme.of(context).colorScheme.primary.withOpacity(0.08),
                borderRadius: BorderRadius.circular(8),
                child: InkWell(
                  borderRadius: BorderRadius.circular(8),
                  onDoubleTap: () => _openDesktop(context, server),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    child: Row(children: [
                      const Icon(Icons.desktop_mac_outlined, size: 20),
                      const SizedBox(width: 10),
                      Expanded(
                          child: ValueListenableBuilder<String>(
                        valueListenable: _name,
                        builder: (_, name, __) => Text(
                            name.isEmpty
                                ? translate('Paired LAN device')
                                : name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis),
                      )),
                      Text(server.host),
                      const SizedBox(width: 8),
                      TextButton(
                          onPressed: () => _openDesktop(context, server),
                          child: Text(translate('Connect'))),
                    ]),
                  ),
                ),
              ),
            ));
      },
    );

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
  String port = '${_device.value?.desktopPort ?? defaultDesktopPort}';
  String? desktopError;
  List<String> hosts = [];
  final names = <String, String>{};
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
      desktopError = null;
      message = 'Connecting...';
      hosts = [];
    });
    try {
      final results = await discover(names: names);
      if (!mounted) return;
      setState(() {
        hosts = results;
        message = results.isEmpty ? 'No LAN server found' : '';
      });
    } catch (_) {
      fail();
    }
  }

  void fail([String? error]) {
    if (!mounted) return;
    expiry?.cancel();
    session?.close();
    session = null;
    setState(() {
      desktopError = error;
      message = error == null ? 'Pairing failed or expired' : '';
      code = null;
      accepted = confirmed = saving = false;
    });
  }

  Future<void> pair(String host) async {
    final number = int.tryParse(port);
    if (number == null || number < 1 || number > 65535) {
      setState(() => message = 'Invalid port');
      return;
    }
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
      final peer = session!.identity;
      final server = Identity(peer.host, peer.key, peer.pin,
          desktopPort: int.parse(port));
      if (isDesktop && !await server.desktopAvailable()) {
        return fail(_desktopError(server));
      }
      if (!mounted) return;
      await _apply(server);
      _name.value = names[server.host] ?? '';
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
              if (desktopError != null) Text(desktopError!),
              if (isDesktop && hosts.isNotEmpty)
                TextFormField(
                  initialValue: port,
                  onChanged: (value) => port = value,
                  keyboardType: TextInputType.number,
                  inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                  decoration: InputDecoration(
                    labelText:
                        '${translate('Direct IP Access')} · ${translate('Remote Port')}',
                  ),
                ),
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
                _device.value = null;
                _name.value = '';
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
