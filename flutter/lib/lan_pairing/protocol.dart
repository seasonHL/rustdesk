import 'dart:typed_data';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:multicast_dns/multicast_dns.dart';

const pairingPort = 21120;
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
  const Identity(this.host, this.key, this.pin);

  bool sameDevice(Identity other) => key == other.key && pin == other.pin;

  String get desktopAddress => '$host:21118';

  Future<Identity?> locate(Iterable<String> hosts,
      Future<Identity> Function(String) identify) async {
    for (final address in hosts.toSet()) {
      try {
        final candidate = await identify(address);
        if (candidate.host == address && sameDevice(candidate)) {
          return candidate;
        }
      } catch (_) {
        // A stale advertisement must not hide a matching device on another IP.
      }
    }
    return null;
  }
}

class PairSession {
  final SecureSocket _socket;
  final StreamIterator<int> _input;
  late final Identity identity;
  late final List<int> _header;

  PairSession._(this._socket)
      : _input = StreamIterator(_socket.expand<int>((chunk) => chunk));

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
    // A self-signed certificate is authenticated by the comparison or a
    // previously saved pin. Discovery alone never authorizes an update.
    final socket = await SecureSocket.connect(
      address,
      pairingPort,
      onBadCertificate: (_) => true,
      timeout: _timeout,
    );
    final session = PairSession._(socket);
    try {
      final header = await session._read(40).timeout(_timeout);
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

  Future<String> compare() async {
    _socket.add([80]); // P
    final commitment = await _read(32).timeout(_timeout);
    final random = Random.secure();
    final challenge = List.generate(32, (_) => random.nextInt(256));
    _socket.add(challenge);
    final nonce = await _read(32).timeout(_timeout);
    final pin = sha256.convert(_socket.peerCertificate!.der).bytes;
    return comparisonCode(_header, pin, commitment, challenge, nonce);
  }

  Future<bool> approved() async =>
      (await _read(1).timeout(const Duration(seconds: 65))).single == 89;

  void close() {
    _socket.destroy();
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
