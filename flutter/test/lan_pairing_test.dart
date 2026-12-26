import 'dart:convert';
import 'dart:io';

import 'package:flutter_hbb/lan_pairing/protocol.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('Windows discovery completes even with unusable virtual adapters',
      () async {
    await expectLater(discover(), completion(isA<List<String>>()));
  }, skip: !Platform.isWindows);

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
