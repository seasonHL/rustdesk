import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../common.dart';
import '../common/hbbs/hbbs.dart';
import '../consts.dart';
import '../common/widgets/home_style.dart';
import '../desktop/pages/desktop_setting_page.dart';
import '../models/platform_model.dart';
import '../models/peer_model.dart';
import '../utils/multi_window_manager.dart';
import 'account.dart';
import 'protocol.dart';

part 'login.dart';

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

Future<void> _apply(Identity server, {Future<void> Function()? enroll}) async {
  if (!_allowed) throw StateError('Locked');
  final previous = await _settings();
  final oldPair = enroll == null ? null : bind.mainGetLocalOption(key: _trust);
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
    if (enroll != null) {
      if (bind.mainGetLocalOption(key: _trust) != server.saved) {
        throw StateError('Device authorization was not saved');
      }
      await enroll();
    }
    _device.value = server;
  } catch (_) {
    if (oldPair != null &&
        bind.mainGetLocalOption(key: _trust) == server.saved) {
      await bind.mainSetLocalOption(key: _trust, value: oldPair);
    }
    await setServerConfig(null, null, previous);
    rethrow;
  }
}

void startLanPairing() {
  Future<void> refresh() async {
    await _refresh();
    await _syncLanAccount();
  }

  refresh();
  Timer.periodic(const Duration(minutes: 1), (_) => refresh());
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
      original.grant != found.grant ||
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

Future<bool> openPairedLanPeer(BuildContext context, String peerId) async {
  final server = _device.value;
  if (server == null || server.grant == null || peerId.isEmpty) return false;
  if (peerId == server.desktopAddress &&
      gFFI.userModel.lanAccount?.pairing == server.saved) {
    await _openDesktop(context, server);
    return true;
  }
  final id = await bind.mainGetCommon(key: 'lan-peer-id:${server.host}');
  if (id != peerId) return false;
  // Discovery selects the card. Only the verified pairing can open the session.
  if (context.mounted) await _openDesktop(context, server);
  return true;
}

Future<void> _openDesktop(BuildContext context, Identity selected) async {
  if (_connecting) return;
  _connecting = true;
  try {
    final address = await resolvePairedDesktop(selected.saved, notify: true);
    if (!context.mounted || address == null) return;
    final found = _device.value;
    if (found == null || address != found.desktopAddress) return;
    await rustDeskWinManager.newRemoteDesktop(address,
        loginMethod: found.loginMethod, lanPairing: found.saved);
  } finally {
    _connecting = false;
  }
}

Widget lanPairingAction() {
  if (!_allowed) return const SizedBox.shrink();
  return ValueListenableBuilder<Identity?>(
    valueListenable: _device,
    builder: (context, server, _) {
      final label = translate(
          server == null ? 'Pair with LAN server' : 'Paired LAN device');
      void manage() {
        if (isDesktop) {
          DesktopSettingPage.switch2page(SettingsTabKey.network);
        } else {
          showLanPairing(context);
        }
      }

      final text = ConstrainedBox(
        constraints: BoxConstraints(maxWidth: isMobile ? 110 : 155),
        child: Text(label,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: isMobile ? 12 : 13, height: 1.25)),
      );
      final style = TextButton.styleFrom(
          foregroundColor: HomeStyle.blue(context),
          minimumSize: Size(0, isMobile ? 48 : 36),
          padding: const EdgeInsets.symmetric(horizontal: 8));
      return Tooltip(
        message: label,
        excludeFromSemantics: true,
        child: isMobile
            ? TextButton(onPressed: manage, style: style, child: text)
            : TextButton.icon(
                onPressed: manage,
                style: style,
                icon: const Icon(Icons.devices_outlined, size: 20),
                label: text,
              ),
      );
    },
  );
}

Widget pairedLanDevice() => ValueListenableBuilder<Identity?>(
      valueListenable: _device,
      builder: (context, server, _) {
        if (!isDesktop || server == null) return const SizedBox.shrink();
        final grant = server.grant;
        final hint = translate('Double-click to control the paired device');
        return Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Tooltip(
              message: grant == null ? hint : '$hint · ${server.grantLabel}',
              child: Material(
                color: HomeStyle.tint(context),
                borderRadius: HomeStyle.radius,
                child: InkWell(
                  borderRadius: HomeStyle.radius,
                  onDoubleTap: () => _openDesktop(context, server),
                  child: Padding(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                    child: Row(children: [
                      Icon(
                          grant == null
                              ? Icons.desktop_mac_outlined
                              : Icons.verified_user_outlined,
                          size: 20),
                      const SizedBox(width: 10),
                      Expanded(
                          child: ValueListenableBuilder<String>(
                        valueListenable: _name,
                        builder: (_, name, __) => Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                                name.isEmpty
                                    ? server.host
                                    : '$name · ${server.host}',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                    fontWeight: FontWeight.w600)),
                            Text(
                                translate(grant == null
                                    ? 'Server paired. Remote control still requires approval or a password.'
                                    : 'Device authorized for remote control'),
                                style: TextStyle(
                                    fontSize: 12,
                                    color: HomeStyle.secondary(context))),
                          ],
                        ),
                      )),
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
  String message = 'Search';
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
      message = 'Search';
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
      final requestControl = isDesktop &&
          await Identity(host, '', '', desktopPort: number)
              .desktopAvailable(requireControl: true);
      if (!mounted) return;
      final connection = await PairSession.connect(host);
      if (!mounted) {
        connection.close();
        return;
      }
      session = connection;
      final digits = await connection.compare(requestControl: requestControl);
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
      var server =
          Identity(peer.host, peer.key, peer.pin, desktopPort: int.parse(port));
      if (isDesktop &&
          !await server.desktopAvailable(
              requireControl: session!.controlApproved)) {
        return fail(_desktopError(server));
      }
      if (!mounted) return;
      if (session!.controlApproved) {
        final material = base64Decode(
            await bind.mainGetCommon(key: 'new-lan-control-grant'));
        if (!mounted) return;
        if (material.length != 64) return fail();
        server = Identity(peer.host, peer.key, peer.pin,
            desktopPort: server.desktopPort,
            grant: base64Encode(material.sublist(0, 32)));
        await _apply(server, enroll: () => session!.enroll(material));
      } else if (session!.supportsAccounts && !bind.isDisableAccount()) {
        await _apply(server, enroll: () => session!.enrollAccount(_proof));
      } else {
        await _apply(server);
      }
      gFFI.userModel.lanLoginPaused = false;
      unawaited(_syncLanAccount());
      _name.value = names[server.host] ?? '';
      if (mounted) {
        Navigator.pop(context);
        showToast(translate(!isDesktop
            ? 'Successful'
            : server.grant == null
                ? 'Server paired. Remote control still requires approval or a password.'
                : 'Device authorized for remote control'));
      }
    } catch (_) {
      fail();
    }
  }

  Future<void> stopDiscovery(String saved, Identity? trusted) async {
    if (saving) return;
    setState(() => saving = true);
    try {
      if (bind.mainGetLocalOption(key: _trust) != saved) return fail();
      if (trusted != null && trusted.grant != null) {
        final found = await trusted.locate([trusted.host], _identify) ??
            await trusted.locate(await discover(), _identify);
        if (found == null) throw StateError('Offline');
        final connection = await PairSession.connect(found.host);
        try {
          await connection.revoke(
              trusted,
              (request) =>
                  bind.mainGetCommon(key: 'revoke-lan-control:$request'));
        } finally {
          connection.close();
        }
      }
      if (bind.mainGetLocalOption(key: _trust) != saved) return fail();
      await bind.mainSetLocalOption(key: _trust, value: '');
      _device.value = null;
      _name.value = '';
      await gFFI.userModel.endLanLogin();
      if (mounted) Navigator.pop(context);
    } catch (_) {
      fail(translate(
          'Could not revoke access. Reconnect or run Manage.command on the Mac.'));
    }
  }

  @override
  Widget build(BuildContext context) {
    final saved = bind.mainGetLocalOption(key: _trust);
    Identity? trusted;
    if (saved.isNotEmpty) {
      try {
        trusted = Identity.fromSaved(saved);
      } catch (_) {
        // A malformed record can still be removed locally.
      }
    }
    final busy = message == 'Search' || message == 'Connecting...';
    return PopScope(
      canPop: !saving,
      child: AlertDialog(
        title: Text(translate('Pair with LAN server')),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (trusted != null && code == null)
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(trusted.grant == null
                      ? Icons.dns_outlined
                      : Icons.verified_user_outlined),
                  title: Text(trusted.host),
                  subtitle: Text(translate('Paired LAN device')),
                ),
              if (code == null && !busy && saved.isNotEmpty)
                TextButton(
                  style: TextButton.styleFrom(
                      foregroundColor: Theme.of(context).colorScheme.error),
                  onPressed:
                      saving ? null : () => stopDiscovery(saved, trusted),
                  child: Text(translate(trusted?.grant == null
                      ? 'Stop automatic discovery'
                      : 'Revoke remote control and stop discovery')),
                ),
              if (code == null && saved.isNotEmpty) const Divider(),
              if (busy || saving) const LinearProgressIndicator(),
              if (message.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 12),
                  child: Text(translate(message)),
                ),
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
                  leading:
                      Icon(Icons.dns_outlined, color: HomeStyle.blue(context)),
                  contentPadding: EdgeInsets.zero,
                  trailing: const Icon(Icons.chevron_right),
                  title: Text(
                      names[host]?.isNotEmpty == true ? names[host]! : host,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis),
                  subtitle: names[host]?.isNotEmpty == true ? Text(host) : null,
                  onTap: saving ? null : () => pair(host),
                ),
              if (code != null) ...[
                if (names[session!.identity.host]?.isNotEmpty == true)
                  Text(names[session!.identity.host]!,
                      maxLines: 1, overflow: TextOverflow.ellipsis),
                Text(session!.identity.host),
                Text(code!, style: Theme.of(context).textTheme.headlineMedium),
                if (confirmed) Text(translate('Waiting')),
              ],
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: saving ? null : () => Navigator.pop(context),
            child: Text(translate('Cancel')),
          ),
          if (code == null && !busy)
            ElevatedButton(
                style: hosts.isEmpty
                    ? HomeStyle.connect
                    : ElevatedButton.styleFrom(
                        elevation: 0,
                        backgroundColor: HomeStyle.tint(context),
                        foregroundColor: HomeStyle.blue(context)),
                onPressed: saving ? null : scan,
                child: Text(translate('Retry'))),
          if (code != null)
            ElevatedButton(
              style: HomeStyle.connect,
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
