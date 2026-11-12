import 'dart:typed_data';

import 'package:ledger_flutter_plus/ledger_flutter_plus_dart.dart';
import 'package:ledger_litecoin/src/ledger/litecoin_instructions.dart';
import 'package:ledger_litecoin/src/utils/bip32_path_helper.dart';
import 'package:ledger_litecoin/src/utils/bip32_path_to_buffer.dart';

/// This command is used to sign message using a private key.
///
/// This command has been supported since firmware version 1.0.8
///
/// The input data is the message to sign, streamed to the device in 255 bytes maximum data chunks
class LitecoinSignMsgOperation extends LedgerComplexOperation<Uint8List> {
  /// The [derivationPath] is a Bip32-path used to derive the public key/Address
  /// If the path is not standard, an error is returned
  final String derivationPath;

  /// The raw [message] to sign. The device prepends the coin's magic header
  /// (e.g. "\x19Litecoin Signed Message:\n") and the varint length itself,
  /// so don't add them here. Must not be empty.
  final Uint8List message;

  const LitecoinSignMsgOperation(this.message, this.derivationPath);

  // The signature is returned using the standard ASN-1 encoding.
  // To convert it to the proprietary Bitcoin-QT format, the host has to :
  //
  // Get the parity of the first byte (sequence) : P
  // Add 27 to P if the public key is not compressed, otherwise add 31 to P
  // Return the Base64 encoded version of P || r || s
  @override
  Future<Uint8List> invoke(LedgerSendFct send) async {
    final path = BIPPath.fromString(derivationPath).toPathArray();

    var offset = 0;
    final firstChunkMaxSize = 150 - 1 - path.length - 4 * 4;
    final firstChunkSize = offset + firstChunkMaxSize > message.length
        ? message.length
        : firstChunkMaxSize;

    // Send first chunk
    final firstChunk = ByteDataWriter()
      ..write(packDerivationPath(path))
      ..writeUint16(message.length)
      ..write(message.sublist(0, firstChunkSize));

    await send(_apdu(0x00, 0x01, firstChunk.toBytes()));

    offset = firstChunkSize;

    while (offset < message.length) {
      final chunkSize =
          offset + 150 > message.length ? message.length - offset : 150;

      await send(_apdu(0x00, 0x80, message.sublist(offset, offset + chunkSize)));
      offset += chunkSize;
    }

    final reader = await send(_apdu(0x80, 0x00, Uint8List.fromList([0x00])));
    final response = reader.read(reader.remainingLength);

    // Strip the trailing status word (9000)
    return response.sublist(0, response.length - 2);
  }

  LedgerSimpleOperation _apdu(int p1, int p2, Uint8List data) =>
      LedgerSimpleOperation(
        cla: btcCLA,
        ins: signMessageINS,
        p1: p1,
        p2: p2,
        data: data,
        prependDataLength: true,
        debugName: 'LitecoinSignMsgOperation',
      );
}
