import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_hbb/lan_pairing/protocol.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('a stalled pairing handshake times out and closes the connection',
      () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);
    final accepted = server.first;
    final tcp = await RawSocket.connect(server.address, server.port);
    final peer = await accepted;
    addTearDown(peer.destroy);
    final closed = peer.drain<void>();
    await expectLater(
        PairSession.handshake(tcp, timeout: const Duration(milliseconds: 250)),
        throwsA(isA<TimeoutException>()));
    await closed.timeout(const Duration(seconds: 2));
  }, timeout: const Timeout(Duration(seconds: 10)));

  test('Windows discovery completes even with unusable virtual adapters',
      () async {
    await expectLater(discover(), completion(isA<List<String>>()));
  }, skip: !Platform.isWindows);

  test('a paired desktop follows its identity across IP changes', () async {
    const saved = Identity('10.0.0.1', 'key', 'pin');
    final devices = [
      const Identity('10.0.0.1', 'key', 'other'),
      const Identity('10.0.0.2', 'other', 'pin'),
      const Identity('10.0.0.3', 'key', 'pin'),
    ];
    Future<Identity> read(String ip) async =>
        devices.firstWhere((item) => item.host == ip);
    final addresses = devices.map((item) => item.host);
    expect(await saved.locate(addresses.take(2), read), isNull);
    final found = await saved.locate(['10.0.0.4', ...addresses], read);
    expect(found?.desktopAddress, '10.0.0.3:21118');
  });

  test('custom port follows the verified device past a stalled address',
      () async {
    final old = Identity.fromSaved('["10.0.0.1","key","pin"]');
    expect(old.desktopAddress, '10.0.0.1:21118');
    final saved = Identity.fromSaved(
        Identity(old.host, old.key, old.pin, desktopPort: 31005).saved);
    final stalled = Completer<Identity>();
    final found = await saved.locate([old.host, '10.0.0.2'], (host) async {
      if (host == old.host) return stalled.future;
      return Identity(host, old.key, old.pin);
    }).timeout(const Duration(seconds: 1));
    stalled.complete(old);
    expect(found?.desktopAddress, '10.0.0.2:31005');
  });

  test('only a desktop with an enrollment challenge offers device control', () {
    final legacy = [10, 1, 65, 18, 1, 66];
    expect(hasControlNonce([legacy.length, ...legacy]), isFalse);
    final fields = [...legacy, 26, 32, ...List.filled(32, 0)];
    expect(hasControlNonce([fields.length, ...fields]), isTrue);
    expect(hasControlNonce([fields.length, ...fields.take(12)]), isFalse);
  });

  test(
      'an explicit desktop grant survives discovery without upgrading old pairs',
      () async {
    final old = Identity.fromSaved('["10.0.0.1","key","pin"]');
    expect(old.loginMethod, isEmpty);
    final id = base64Encode(List.filled(32, 1));
    final saved = Identity.fromSaved(
        Identity(old.host, old.key, old.pin, grant: id).saved);
    final moved = await saved
        .locate(['10.0.0.2'], (ip) async => Identity(ip, old.key, old.pin));
    expect(moved?.loginMethod, 'lan-control:$id');
    expect(moved?.grantLabel, '010101010101');
    expect(moved?.desktopAddress, '10.0.0.2:21118');
  });

  final header = [...ascii.encode('RDP1'), 10, 0, 0, 1, ...List.filled(32, 0)];
  final pin = List.filled(32, 1);
  final challenge = List.filled(32, 13);
  final nonce = List.filled(32, 3);
  final commitment =
      base64Decode('Ro4t1dP5gOxl5cXB0CIl9n/Wj7yLUiYP13ANEbkfPh4=');

  test('matches the Mac comparison including leading zeroes', () {
    expect(comparisonCode(header, pin, commitment, challenge, nonce), '003738');
  });

  test('rejects a changed address, server key, TLS pin or opening', () {
    for (final part in [header, pin, nonce]) {
      for (var i = 0; i < part.length; i++) {
        part[i] ^= 1;
        expect(() => comparisonCode(header, pin, commitment, challenge, nonce),
            throwsFormatException);
        part[i] ^= 1;
      }
    }
  });

  test('discovery cannot direct the client to a public address', () async {
    await expectLater(
        PairSession.connect('203.0.113.1'), throwsFormatException);
  });
}
