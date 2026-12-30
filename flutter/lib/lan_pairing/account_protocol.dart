part of 'protocol.dart';

const _accountProtocol = 'rustdesk-account/1';
const _maxBookBytes = 2 * 1024 * 1024;

typedef AccountProof = Future<String> Function(String request);

class AccountDenied implements Exception {}

enum AccountAction { login, load, save }

extension AccountChannel on PairSession {
  bool get supportsAccounts => _socket.selectedProtocol == _accountProtocol;

  Future<List<int>> _credentials(AccountProof proof, [String? grant]) async {
    final pin = sha256.convert(_socket.peerCertificate!.der).bytes;
    final request = <int>[...pin];
    if (grant != null) {
      final id = base64Decode(grant);
      if (id.length != 32) throw const FormatException();
      _send([68, ...id]); // D
      request.addAll([...id, ...await _read(32).timeout(_timeout)]);
    }
    final bytes = base64Decode(await proof(base64Encode(request)));
    if (bytes.length != (grant == null ? 32 : 64)) {
      throw const FormatException();
    }
    return bytes;
  }

  Future<void> enrollAccount(AccountProof proof) async {
    if (!supportsAccounts || controlApproved) throw const FormatException();
    _send(await _credentials(proof));
    if ((await _read(1).timeout(_timeout)).single != 89) {
      throw AccountDenied();
    }
  }

  Future<Map<String, dynamic>> account(
      Identity trusted, AccountProof proof, AccountAction action,
      {Map<String, dynamic>? book}) async {
    if (!supportsAccounts || !trusted.sameDevice(identity)) {
      throw AccountDenied();
    }
    _send([65]); // A
    if (trusted.grant == null) _send([80]); // P
    _send(await _credentials(proof, trusted.grant));
    if ((await _read(1).timeout(_timeout)).single != 89) {
      throw AccountDenied();
    }
    if (action == AccountAction.save) {
      final data = utf8.encode(jsonEncode(book!));
      if (data.length > _maxBookBytes) throw const FormatException();
      _send([
        83,
        ...(ByteData(4)..setUint32(0, data.length)).buffer.asUint8List()
      ]);
      final elapsed = Stopwatch()..start();
      for (var offset = 0; offset < data.length;) {
        final count = _socket.write(data, offset);
        offset += count;
        if (count == 0) {
          if (elapsed.elapsed > _timeout) throw TimeoutException('LAN write');
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
      }
    } else {
      _send([action == AccountAction.login ? 76 : 71]); // L or G
    }
    final header = Uint8List.fromList(await _read(4).timeout(_timeout));
    final length = ByteData.sublistView(header).getUint32(0);
    if (length > _maxBookBytes) throw const FormatException();
    return jsonDecode(utf8.decode(await _read(length).timeout(_timeout)));
  }
}
