import 'dart:typed_data';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:multicast_dns/multicast_dns.dart';

part 'account_protocol.dart';

const pairingPort = 21120;
const _controlProtocol = 'rustdesk-control/1';
const defaultDesktopPort = 21118;
const _timeout = Duration(seconds: 4);

bool _private(InternetAddress address) {
  final ip = address.rawAddress;
  return ip.length == 4 &&
      (ip[0] == 10 ||
          ip[0] == 172 && ip[1] >= 16 && ip[1] <= 31 ||
          ip[0] == 192 && ip[1] == 168);
}

Future<List<String>> discover({Map<String, String>? names}) async {
  if (!Platform.isWindows) return _discover(MDnsClient(), names);

  final interfaces =
      await NetworkInterface.list(type: InternetAddressType.IPv4);
  final addresses = interfaces.expand((nic) => nic.addresses).where(_private);
  final results =
      await Future.wait(addresses.map((ip) => _discoverWindows(ip, names)));
  return results.expand((hosts) => hosts).toSet().take(16).toList();
}

Future<List<String>> _discoverWindows(
    InternetAddress address, Map<String, String>? names) async {
  // Use a one-shot mDNS query per adapter. An ephemeral source port requests
  // unicast replies, so no multicast group membership is needed on Windows.
  RawDatagramSocket? socket;
  try {
    final dns = MDnsClient(rawDatagramSocketFactory: (host, port,
        {bool reuseAddress = true,
        bool reusePort = false,
        int ttl = 255}) async {
      final udp = await RawDatagramSocket.bind(address, 0, ttl: ttl);
      socket = udp;
      udp.setRawOption(RawSocketOption(RawSocketOption.levelIPv4,
          RawSocketOption.IPv4MulticastInterface, address.rawAddress));
      return udp;
    });
    return await _discover(dns, names);
  } on SocketException {
    return [];
  } on OSError {
    return [];
  } finally {
    socket?.close();
  }
}

Future<List<String>> _discover(
    MDnsClient dns, Map<String, String>? names) async {
  const wait = Duration(milliseconds: 1500);
  final hosts = <String>{};
  try {
    await dns.start(
      interfacesFactory:
          Platform.isWindows ? (_) async => <NetworkInterface>[] : null,
    );
    final services = await dns
        .lookup<PtrResourceRecord>(
          ResourceRecordQuery.serverPointer('_rdpair._tcp.local'),
          timeout: wait,
        )
        .map((r) => r.domainName)
        .take(16)
        .toSet();
    await Future.wait(
      services.map((name) async {
        final targets = await dns
            .lookup<SrvResourceRecord>(
              ResourceRecordQuery.service(name),
              timeout: wait,
            )
            .where((r) => r.port == pairingPort && r.target.endsWith('.local'))
            .map((r) => r.target)
            .take(4)
            .toSet();
        for (final target in targets) {
          await for (final record in dns.lookup<IPAddressResourceRecord>(
            ResourceRecordQuery.addressIPv4(target),
            timeout: wait,
          )) {
            if (_private(record.address) && hosts.length < 16) {
              hosts.add(record.address.address);
              // The advertised name is for display only.
              names?[record.address.address] =
                  target.substring(0, target.length - 6);
            }
          }
        }
      }),
    );
    return hosts.toList();
  } finally {
    dns.stop();
  }
}

class Identity {
  final String host;
  final String key;
  final String pin;
  final int desktopPort;
  final String? grant;
  const Identity(this.host, this.key, this.pin,
      {this.desktopPort = defaultDesktopPort, this.grant});

  factory Identity.fromSaved(String saved) {
    final values = jsonDecode(saved) as List;
    final port = values.length == 3 ? defaultDesktopPort : values[3] as int;
    if (port < 1 || port > 65535) throw const FormatException();
    final grant = values.length > 4 ? values[4] as String : null;
    if (grant != null && base64Decode(grant).length != 32) {
      throw const FormatException();
    }
    return Identity(values[0], values[1], values[2],
        desktopPort: port, grant: grant);
  }

  String get saved => jsonEncode([
        host,
        key,
        pin,
        if (desktopPort != defaultDesktopPort || grant != null) desktopPort,
        if (grant != null) grant,
      ]);

  String get loginMethod => grant == null ? '' : 'lan-control:$grant';

  String get grantLabel => base64Decode(grant ?? '')
      .take(6)
      .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
      .join();

  bool sameDevice(Identity other) => key == other.key && pin == other.pin;

  String get desktopAddress => '$host:$desktopPort';

  Future<bool> desktopAvailable({bool requireControl = false}) async {
    final address = InternetAddress(host);
    if (!_private(address)) return false;
    Socket? socket;
    try {
      socket = await Socket.connect(address, desktopPort, timeout: _timeout);
      // hbbs WebSocket can also listen on 21118. A direct RustDesk host
      // sends a framed Message.hash (field 9) before receiving any input.
      final bytes = StreamIterator(socket.expand<int>((chunk) => chunk));
      Future<bool> greeting() async {
        if (!await bytes.moveNext()) return false;
        final remaining = bytes.current & 3;
        var frame = bytes.current;
        for (var i = 0; i < remaining; i++) {
          if (!await bytes.moveNext()) return false;
          frame |= bytes.current << (8 * (i + 1));
        }
        if (!await bytes.moveNext() || bytes.current != 0x4a) return false;
        if (!requireControl) return true;
        final size = frame >> 2;
        if (size > 1024) return false;
        final payload = <int>[];
        for (var i = 1; i < size; i++) {
          if (!await bytes.moveNext()) return false;
          payload.add(bytes.current);
        }
        return hasControlNonce(payload);
      }

      return await greeting().timeout(_timeout);
    } on SocketException {
      return false;
    } on TimeoutException {
      return false;
    } finally {
      socket?.destroy();
    }
  }

  Future<Identity?> locate(Iterable<String> hosts,
      Future<Identity> Function(String) identify) async {
    final result = Completer<Identity?>();
    final addresses = hosts.toSet().take(16);
    Future.wait(addresses.map((address) async {
      try {
        final candidate = await identify(address);
        if (!result.isCompleted &&
            candidate.host == address &&
            sameDevice(candidate)) {
          result.complete(Identity(address, key, pin,
              desktopPort: desktopPort, grant: grant));
        }
      } catch (_) {
        // A stale advertisement must not hide a matching device on another IP.
      }
    })).then((_) {
      if (!result.isCompleted) result.complete(null);
    });
    return result.future;
  }
}

// Message.hash has only length-delimited fields. Recognition is a capability
// check for the pairing dialog; the native stream authenticates both peers.
bool hasControlNonce(List<int> payload) {
  var offset = 0;
  int length() {
    var n = 0;
    for (var shift = 0; shift <= 28 && offset < payload.length; shift += 7) {
      final byte = payload[offset++];
      n |= (byte & 127) << shift;
      if (byte < 128) return n;
    }
    return -1;
  }

  final size = length();
  if (size != payload.length - offset) return false;
  while (offset < payload.length) {
    final tag = length();
    final count = length();
    if (tag & 7 != 2 || count < 0 || offset + count > payload.length) {
      return false;
    }
    if (tag == 26) return count == 32;
    offset += count;
  }
  return false;
}

class PairSession {
  final RawSecureSocket _socket;
  final StreamIterator<int> _input;
  late final Identity identity;
  late final List<int> _header;
  bool _controlRequested = false;
  bool controlApproved = false;

  PairSession._(this._socket)
      : _input = StreamIterator(_socket
            .takeWhile((event) => event != RawSocketEvent.readClosed)
            .where((event) => event == RawSocketEvent.read)
            .expand<int>((_) => _socket.read() ?? const <int>[]));

  void _send(List<int> bytes) {
    if (_socket.write(bytes) != bytes.length) {
      throw const SocketException('Incomplete pairing write');
    }
  }

  Future<List<int>> _read(int size) async {
    final data = <int>[];
    while (data.length < size) {
      if (!await _input.moveNext()) throw const SocketException('Closed');
      data.add(_input.current);
    }
    return data;
  }

  static Future<PairSession> connect(String host) async {
    final address = InternetAddress(host);
    if (!_private(address)) throw const FormatException();
    final elapsed = Stopwatch()..start();
    final tcp =
        await RawSocket.connect(address, pairingPort, timeout: _timeout);
    return handshake(tcp, timeout: _timeout - elapsed.elapsed);
  }

  static Future<PairSession> handshake(RawSocket tcp,
      {Duration timeout = _timeout}) async {
    // SecureSocket.connect's timeout only covers TCP. Keep the raw socket
    // available to close if the peer never finishes the TLS handshake.
    final RawSecureSocket socket;
    final String host;
    final elapsed = Stopwatch()..start();
    try {
      host = tcp.remoteAddress.address;
      // A self-signed certificate is authenticated by the comparison or a
      // previously saved pin. Discovery alone never authorizes an update.
      socket = await RawSecureSocket.secure(
        tcp,
        host: host,
        supportedProtocols: const [_accountProtocol, _controlProtocol],
        onBadCertificate: (_) => true,
      ).timeout(timeout);
    } catch (_) {
      tcp.close();
      rethrow;
    }
    final session = PairSession._(socket);
    try {
      final header = await session._read(40).timeout(timeout - elapsed.elapsed);
      if (ascii.decode(header.take(4).toList()) != 'RDP1' ||
          InternetAddress.fromRawAddress(
                Uint8List.fromList(header.sublist(4, 8)),
              ).address !=
              host) {
        throw const FormatException();
      }
      session._header = header;
      session.identity = Identity(
        host,
        base64Encode(header.sublist(8)),
        sha256.convert(socket.peerCertificate!.der).toString(),
      );
      return session;
    } catch (_) {
      session.close();
      rethrow;
    }
  }

  Future<String> compare({bool requestControl = false}) async {
    _controlRequested = requestControl &&
        (supportsAccounts || _socket.selectedProtocol == _controlProtocol);
    _send([_controlRequested ? 68 : 80]); // D or legacy P
    final commitment = await _read(32).timeout(_timeout);
    final random = Random.secure();
    final challenge = List.generate(32, (_) => random.nextInt(256));
    _send(challenge);
    final nonce = await _read(32).timeout(_timeout);
    final pin = sha256.convert(_socket.peerCertificate!.der).bytes;
    return comparisonCode(_header, pin, commitment, challenge, nonce);
  }

  Future<bool> approved() async {
    final reply = (await _read(1).timeout(const Duration(seconds: 65))).single;
    controlApproved = _controlRequested && reply == 71; // G
    return controlApproved || reply == 89;
  }

  Future<void> enroll(List<int> bytes) async {
    if (!controlApproved || bytes.length != 64) throw const FormatException();
    _send(bytes);
    if ((await _read(1).timeout(_timeout)).single != 89) {
      throw const SocketException('Device enrollment failed');
    }
  }

  Future<void> revoke(
      Identity trusted, Future<String> Function(String) proof) async {
    if (!trusted.sameDevice(identity) ||
        (!supportsAccounts && _socket.selectedProtocol != _controlProtocol)) {
      throw const FormatException();
    }
    final id = base64Decode(trusted.grant!);
    _send([82, ...id]); // R
    final nonce = await _read(32).timeout(_timeout);
    final response = base64Decode(await proof(base64Encode([...id, ...nonce])));
    if (response.length != 32) throw const FormatException();
    _send(response);
    if ((await _read(1).timeout(_timeout)).single != 89) {
      throw const SocketException('Device revocation failed');
    }
  }

  void close() {
    _socket.close();
    _input.cancel();
  }
}

String comparisonCode(List<int> header, List<int> pin, List<int> commitment,
    List<int> challenge, List<int> nonce) {
  if (header.length != 40 ||
      [pin, commitment, challenge, nonce].any((part) => part.length != 32)) {
    throw const FormatException();
  }
  if (sha256.convert([...header, ...pin, ...nonce]) != Digest(commitment)) {
    throw const FormatException();
  }
  final digest = sha256.convert([...commitment, ...challenge, ...nonce]);
  final number = digest.bytes.take(4).fold<int>(0, (n, b) => n * 256 + b);
  return (number % 1000000).toString().padLeft(6, '0');
}
