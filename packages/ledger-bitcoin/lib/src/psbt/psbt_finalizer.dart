import "dart:typed_data";

import "package:ledger_bitcoin/src/psbt/constants.dart";
import "package:ledger_bitcoin/src/psbt/psbtv2.dart";
import "package:ledger_bitcoin/src/utils/buffer_writer.dart";

/// This roughly implements the "input finalizer" role of BIP370 (PSBTv2
/// https://github.com/bitcoin/bips/blob/master/bip-0370.mediawiki). However
/// the role is documented in BIP174 (PSBTv0
/// https://github.com/bitcoin/bips/blob/master/bip-0174.mediawiki).
///
/// Verify that all inputs have a signature, and set inputFinalScriptwitness
/// and/or inputFinalScriptSig depending on the type of the spent outputs. Clean
/// fields that aren't useful anymore, partial signatures, redeem script and
/// derivation paths.
///
/// @param psbt The psbt with all signatures added as partial sigs, either
/// through PSBT_IN_PARTIAL_SIG or PSBT_IN_TAP_KEY_SIG
extension InputFinalizer on PsbtV2 {
  void finalize() {
    // First check that each input has a signature
    final inputCount = getGlobalInputCount();
    for (var i = 0; i < inputCount; i++) {
      final legacyPubkeys = getInputKeyDatas(i, PSBTIn.partialSig);
      final taprootSig = getInputTapKeySig(i);
      if (legacyPubkeys.isEmpty && taprootSig == null) {
        throw Exception('No signature for input $i present');
      }
      if (legacyPubkeys.isNotEmpty) {
        if (taprootSig != null) {
          throw Exception('Both taproot and non-taproot signatures present.');
        }

        final isSegwitV0 = getInputWitnessUtxo(i) != null;
        final redeemScript = getInputRedeemScript(i);
        final isWrappedSegwit = redeemScript != null;

        // Multisig: wsh(multi), sh(wsh(multi)) or legacy sh(multi)
        final multisigScript = getInputWitnessScript(i) ?? (isSegwitV0 ? null : redeemScript);
        final multisig = multisigScript != null ? _parseMultisig(multisigScript) : null;
        if (multisig != null) {
          finalizeMultisigInput(
            i,
            multisigScript!,
            multisig.threshold,
            multisig.pubkeys,
            isSegwitV0,
            redeemScript,
          );
          clearFinalizedInput(i);
          continue;
        }

        if (legacyPubkeys.length > 1) {
          throw Exception('Expected exactly one signature, got ${legacyPubkeys.length}');
        }
        final signature = getInputPartialSig(i, legacyPubkeys[0]);
        if (signature == null) {
          throw Exception('Expected partial signature for input $i');
        }
        if (isSegwitV0) {
          final witnessBuf = BufferWriter()
            ..writeVarInt(2)
            ..writeVarInt(signature.length)
            ..writeSlice(signature)
            ..writeVarInt(legacyPubkeys[0].length)
            ..writeSlice(legacyPubkeys[0]);
          setInputFinalScriptwitness(i, witnessBuf.buffer());
          if (isWrappedSegwit) {
            if (redeemScript.isEmpty) {
              throw Exception("Expected non-empty redeemscript. Can't finalize intput $i");
            }
            final scriptSigBuf = BufferWriter()
              ..writeUInt8(redeemScript.length) // Push redeemScript length
              ..writeSlice(redeemScript);
            setInputFinalScriptsig(i, scriptSigBuf.buffer());
          }
        } else {
          // Legacy input
          final scriptSig = BufferWriter();
          _writePush(scriptSig, signature);
          _writePush(scriptSig, legacyPubkeys[0]);
          setInputFinalScriptsig(i, scriptSig.buffer());
        }
      } else {
        // Taproot input
        final signature = getInputTapKeySig(i);
        if (signature == null) {
          throw Exception("No taproot signature found");
        }
        if (signature.length != 64 && signature.length != 65) {
          throw Exception("Unexpected length of schnorr signature.");
        }
        final witnessBuf = BufferWriter()
          ..writeVarInt(1)
          ..writeVarSlice(signature);
        setInputFinalScriptwitness(i, witnessBuf.buffer());
      }
      clearFinalizedInput(i);
    }
  }

  /// Deletes fields that are no longer neccesary from the psbt.
  ///
  /// Note, the spec doesn't say anything about removing ouput fields
  /// like PSBT_OUT_BIP32_DERIVATION_PATH and others, so we keep them
  /// without actually knowing why. I think we should remove them too.
  void clearFinalizedInput(int inputIndex) {
    final keyTypes = [
      PSBTIn.bip32Derivation,
      PSBTIn.partialSig,
      PSBTIn.tapBip32Derivation,
      PSBTIn.tapKeySig,
      PSBTIn.witnessScript,
    ];
    final witnessUtxoAvailable = getInputWitnessUtxo(inputIndex) != null;
    final nonWitnessUtxoAvailable = getInputNonWitnessUtxo(inputIndex) != null;
    if (witnessUtxoAvailable && nonWitnessUtxoAvailable) {
      // Remove NON_WITNESS_UTXO for segwit v0 as it's only needed while signing.
      // Segwit v1 doesn't have NON_WITNESS_UTXO set.
      // See https://github.com/bitcoin/bips/blob/master/bip-0174.mediawiki#cite_note-7
      keyTypes.add(PSBTIn.nonWitnessUTXO);
    }
    deleteInputEntries(inputIndex, keyTypes);
  }

  /// Sets the final scriptWitness and/or scriptSig of a multisig input.
  ///
  /// CHECKMULTISIG expects the signatures in the same order as their pubkeys
  /// appear in the script, preceded by a dummy empty element.
  void finalizeMultisigInput(int inputIndex, Uint8List multisigScript, int threshold,
      List<Uint8List> pubkeys, bool isSegwitV0, Uint8List? redeemScript) {
    final signatures = pubkeys
        .map((pubkey) => getInputPartialSig(inputIndex, pubkey))
        .whereType<Uint8List>()
        .take(threshold)
        .toList();
    if (signatures.length < threshold) {
      throw Exception(
          'Expected $threshold signatures for input $inputIndex, got ${signatures.length}');
    }

    if (isSegwitV0) {
      final witnessBuf = BufferWriter()
        ..writeVarInt(signatures.length + 2)
        ..writeVarInt(0); // CHECKMULTISIG dummy element
      for (final signature in signatures) {
        witnessBuf.writeVarSlice(signature);
      }
      witnessBuf.writeVarSlice(multisigScript);
      setInputFinalScriptwitness(inputIndex, witnessBuf.buffer());

      if (redeemScript != null) {
        // sh(wsh(multi)): the scriptSig only pushes the P2WSH redeemScript
        final scriptSig = BufferWriter();
        _writePush(scriptSig, redeemScript);
        setInputFinalScriptsig(inputIndex, scriptSig.buffer());
      }
    } else {
      // Legacy sh(multi)
      final scriptSig = BufferWriter()..writeUInt8(0x00); // OP_0 dummy
      for (final signature in signatures) {
        _writePush(scriptSig, signature);
      }
      _writePush(scriptSig, multisigScript);
      setInputFinalScriptsig(inputIndex, scriptSig.buffer());
    }
  }

  /// Parses a `OP_m <pubkey>... OP_n OP_CHECKMULTISIG` script.
  /// Returns null if [script] is not a multisig script.
  ({int threshold, List<Uint8List> pubkeys})? _parseMultisig(Uint8List script) {
    const opCheckMultisig = 0xae;
    int? smallInt(int op) => op >= 0x51 && op <= 0x60 ? op - 0x50 : null;

    if (script.length < 3 || script.last != opCheckMultisig) return null;
    final threshold = smallInt(script.first);
    final keyCount = smallInt(script[script.length - 2]);
    if (threshold == null || keyCount == null || threshold > keyCount) {
      return null;
    }

    final pubkeys = <Uint8List>[];
    var offset = 1;
    while (offset < script.length - 2) {
      final pushLength = script[offset];
      if (pushLength != 33 && pushLength != 65) return null;
      if (offset + 1 + pushLength > script.length - 2) return null;
      pubkeys.add(script.sublist(offset + 1, offset + 1 + pushLength));
      offset += 1 + pushLength;
    }
    if (pubkeys.length != keyCount) return null;

    return (threshold: threshold, pubkeys: pubkeys);
  }

  /// Writes a script push operation to buf, which looks different
  /// depending on the size of the data. See
  /// https://en.bitcoin.it/wiki/Script#finalants
  ///
  /// [buf] the BufferWriter to write to
  /// [data] the Buffer to be pushed.
  void _writePush(BufferWriter buf, Uint8List data) {
    if (data.length <= 75) {
      buf.writeUInt8(data.length);
    } else if (data.length <= 255) {
      buf.writeUInt8(76);
      buf.writeUInt8(data.length);
    } else if (data.length <= 256 * 256) {
      buf.writeUInt8(77);
      final b = ByteData(2)..setUint16(0, data.length, Endian.little);
      buf.writeSlice(b.buffer.asUint8List());
    }
    buf.writeSlice(data);
  }
}
