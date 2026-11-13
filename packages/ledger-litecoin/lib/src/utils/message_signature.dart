import 'dart:typed_data';

/// Converts the ASN-1 signature returned by `signMessage` into the
/// Bitcoin-QT / Electron Cash compact format (base64 of header || r || s).
///
/// The device encodes the parity of the signature in the first byte
/// (0x30 | parity). The header is 27 + parity for an uncompressed public key,
/// otherwise 31 + parity.
Uint8List toCompactMessageSignature(Uint8List signature, {bool compressed = true}) {
  final parity = signature[0] & 0x01;

  final rLength = signature[3];
  final r = signature.sublist(4, 4 + rLength);

  final sOffset = 4 + rLength + 2;
  final sLength = signature[sOffset - 1];
  final s = signature.sublist(sOffset, sOffset + sLength);

  return Uint8List.fromList([
    (compressed ? 31 : 27) + parity,
    ..._to32Bytes(r),
    ..._to32Bytes(s),
  ]);
}

/// Strips the DER sign padding (leading 0x00) and left-pads to 32 bytes.
Uint8List _to32Bytes(Uint8List value) {
  final start = value.length > 32 ? value.length - 32 : 0;
  return Uint8List(32)..setRange(32 - (value.length - start), 32, value.sublist(start));
}
