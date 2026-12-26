import 'dart:convert';
import 'dart:io';

import 'package:flutter_hbb/lan_pairing/protocol.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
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
