import 'dart:typed_data';

import 'package:ledger_bitcoin/src/psbt/psbt_finalizer.dart';
import 'package:ledger_bitcoin/src/psbt/psbtv2.dart';
import 'package:test/test.dart';

Uint8List _key(int b) => Uint8List.fromList([0x02, ...List.filled(32, b)]);
Uint8List _sig(int b) => Uint8List.fromList([0x30, ...List.filled(70, b), 0x01]);

Uint8List _multisigScript(int m, List<Uint8List> keys) => Uint8List.fromList([
      0x50 + m,
      for (final k in keys) ...[k.length, ...k],
      0x50 + keys.length,
      0xae,
    ]);

PsbtV2 _psbt(Uint8List script) => PsbtV2()
  ..setGlobalPsbtVersion(2)
  ..setGlobalTxVersion(2)
  ..setGlobalInputCount(1)
  ..setGlobalOutputCount(0)
  ..setInputWitnessUtxo(0, Uint8List(8), Uint8List(34))
  ..setInputWitnessScript(0, script);

void main() {
  final keys = [_key(1), _key(2), _key(3)];
  final script = _multisigScript(2, keys);

  test('finalizes 2-of-3 wsh multisig with sigs in script order', () {
    final psbt = _psbt(script)
      ..setInputPartialSig(0, keys[2], _sig(3))
      ..setInputPartialSig(0, keys[0], _sig(1));

    psbt.finalize();

    final expected = BytesBuilder()
      ..addByte(4) // stack items
      ..addByte(0) // dummy
      ..addByte(72)
      ..add(_sig(1))
      ..addByte(72)
      ..add(_sig(3))
      ..addByte(script.length)
      ..add(script);
    expect(psbt.getInputFinalScriptwitness(0), expected.toBytes());
    expect(psbt.getInputWitnessScript(0), isNull);
  });

  test('throws when below threshold', () {
    final psbt = _psbt(script)..setInputPartialSig(0, keys[1], _sig(2));
    expect(() => psbt.finalize(), throwsException);
  });
}
