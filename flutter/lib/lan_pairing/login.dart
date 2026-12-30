part of 'native.dart';

Future<String> _proof(String request) =>
    bind.mainGetCommon(key: 'lan-account:$request');

bool _canLogin(Identity server) {
  final user = gFFI.userModel;
  return _allowed &&
      !bind.isDisableAccount() &&
      !user.lanLoginPaused &&
      (!user.isLogin || user.lanAccount != null) &&
      bind.mainGetLocalOption(key: 'access_token').isEmpty &&
      bind.mainGetLocalOption(key: _trust) == server.saved;
}

Future<Map<String, dynamic>> _request(Identity server, AccountAction action,
    {Map<String, dynamic>? book}) async {
  if (!_canLogin(server) || !_matches(await _settings(), server)) {
    throw AccountDenied();
  }
  final session = await PairSession.connect(server.host);
  try {
    if (!_canLogin(server)) throw AccountDenied();
    return await session.account(server, _proof, action, book: book);
  } finally {
    session.close();
  }
}

Future<void> _syncLanAccount() async {
  final model = gFFI.userModel;
  final server = _device.value;
  final previous = model.lanAccount;
  if (server == null || !_canLogin(server)) {
    await model.endLanLogin();
    return;
  }
  try {
    final profile = await _request(server, AccountAction.login);
    final name = profile['name'] as String;
    if (!RegExp(r'^lan-[a-f0-9]{16}$').hasMatch(name)) throw AccountDenied();
    if (previous?.pairing == server.saved && previous?.user.name == name) {
      return;
    }
    final device = jsonDecode(bind.mainGetLoginDeviceInfo());
    final user =
        UserPayload.fromJson({'name': name, 'display_name': device['name']});
    final desktop = server.grant == null
        ? null
        : Peer.fromJson({
            'id': server.desktopAddress,
            'hostname': profile['host'],
            'platform': kPeerPlatformMacOS,
            'loginName': name,
          });
    if (previous != model.lanAccount || !_canLogin(server)) return;
    await model.endLanLogin();
    if (!_matches(await _settings(), server) || !_canLogin(server)) return;
    final account = LanAccount(server.saved, user, desktop, (book) async {
      try {
        return await _request(
            server, book == null ? AccountAction.load : AccountAction.save,
            book: book);
      } on AccountDenied {
        if (model.lanAccount?.pairing == server.saved) {
          await model.endLanLogin();
        }
        rethrow;
      }
    });
    await model.loginLan(account);
  } catch (_) {
    if (previous == model.lanAccount) await model.endLanLogin();
  }
}

Future<bool> retryLanLogin() async {
  if (_device.value == null || gFFI.userModel.isLogin) return false;
  gFFI.userModel.lanLoginPaused = false;
  await _syncLanAccount();
  return gFFI.userModel.lanAccount != null;
}
