import 'dart:typed_data';

import 'package:ledger_bitcoin/src/ledger/ledger_input_operation.dart';
import 'package:ledger_bitcoin/src/utils/buffer_writer.dart';
import 'package:ledger_bitcoin/src/wallet_policy.dart';
import 'package:ledger_flutter_plus/ledger_flutter_plus_dart.dart';

/// Registers a wallet policy on the device, after validating it with the user.
class BitcoinRegisterWalletOperation extends LedgerInputOperation<Uint8List> {
  final WalletPolicy walletPolicy;

  BitcoinRegisterWalletOperation({required this.walletPolicy}) : super(0xE1, 0x02);

  @override
  Future<Uint8List> read(ByteDataReader reader) async => reader.read(reader.remainingLength);

  @override
  int get p1 => 0x00;

  @override
  int get p2 => 0x00;

  @override
  Future<Uint8List> writeInputData() async =>
      (BufferWriter()..writeVarSlice(walletPolicy.serialize())).buffer();
}
