import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:ledger_bitcoin/src/bitcoin_transformer.dart';
import 'package:ledger_bitcoin/src/client_command_interpreter.dart';
import 'package:ledger_bitcoin/src/ledger_app_version.dart';
import 'package:ledger_bitcoin/src/operations/bitcoin_extended_public_key_operation.dart';
import 'package:ledger_bitcoin/src/operations/bitcoin_master_fingerprint_operation.dart';
import 'package:ledger_bitcoin/src/operations/bitcoin_register_wallet_operation.dart';
import 'package:ledger_bitcoin/src/operations/bitcoin_sign_message_operation.dart';
import 'package:ledger_bitcoin/src/operations/bitcoin_sign_psbt_operation.dart';
import 'package:ledger_bitcoin/src/operations/bitcoin_version_operation.dart';
import 'package:ledger_bitcoin/src/operations/bitcoin_wallet_address_operation.dart';
import 'package:ledger_bitcoin/src/psbt/merkelized_psbt.dart';
import 'package:ledger_bitcoin/src/psbt/psbt_extractor.dart';
import 'package:ledger_bitcoin/src/psbt/psbt_finalizer.dart';
import 'package:ledger_bitcoin/src/psbt/psbtv2.dart';
import 'package:ledger_bitcoin/src/utils/bip32_path.dart';
import 'package:ledger_bitcoin/src/utils/buffer_reader.dart';
import 'package:ledger_bitcoin/src/utils/create_key_helper.dart';
import 'package:ledger_bitcoin/src/utils/ledger_extension.dart';
import 'package:ledger_bitcoin/src/utils/merkle/merkle.dart';
import 'package:ledger_bitcoin/src/utils/uint8list_extension.dart';
import 'package:ledger_bitcoin/src/wallet_policy.dart';
import 'package:ledger_flutter_plus/ledger_flutter_plus.dart';

class BitcoinLedgerApp {
  BitcoinTransformer transformer;
  final LedgerConnection connection;

  String derivationPath;

  BitcoinLedgerApp(
    this.connection, {
    this.transformer = const BitcoinTransformer(),
    this.derivationPath = "m/84'/0'/0'/0/0",
  });

  Future<List<String>> getAccounts({String? accountsDerivationPath}) async {
    final bipPath = BIPPath.fromString(accountsDerivationPath ?? derivationPath);
    final masterFingerprint = await getMasterFingerprint();
    final accountXPub = await getXPubKey(derivationPath: bipPath.toHardenedBIPPath().toString());

    final addr = await _getWalletAddress(
      path: bipPath,
      accountXPub: accountXPub,
      masterFingerprint: masterFingerprint,
      descrTempl: "wpkh(@0/**)",
      display: false,
    );
    return [addr.toAsciiString()];
  }

  Future<LedgerAppVersion> getVersion(LedgerDevice device) => connection
      .sendOperation<LedgerAppVersion>(BitcoinVersionOperation(), transformer: transformer);

  /// Returns an extended public key at the given derivation path, serialized as per BIP-32
  Future<String> getXPubKey({required String derivationPath, bool displayPublicKey = false}) =>
      connection.sendOperation<String>(
          BitcoinExtendedPublicKeyOperation(
              displayPublicKey: displayPublicKey, derivationPath: derivationPath),
          transformer: transformer);

  /// Returns the fingerprint of the master public key
  Future<Uint8List> getMasterFingerprint() => connection
      .sendOperation<Uint8List>(BitcoinMasterFingerprintOperation(), transformer: transformer);

  Future<Uint8List> signTransaction(Uint8List transaction) {
    final psbt = PsbtV2();
    psbt.deserialize(transaction);
    return signPsbt(psbt: psbt);
  }

  // Base 64 Encoded v, r, s
  Future<Uint8List> signMessage({required Uint8List message, String? signDerivationPath}) async {
    final clientInterpreter = ClientCommandInterpreter(() => {});

    // prepare ClientCommandInterpreter
    final nChunks = (message.length / 64).ceil();
    final chunks = <Uint8List>[];
    for (var i = 0; i < nChunks; i++) {
      final end = min(message.length, 64 * i + 64);
      chunks.add(message.sublist(64 * i, end));
    }

    clientInterpreter.addKnownList(chunks);
    final chunksRoot = Merkle(chunks.map((m) => hashLeaf(m)).toList()).root;

    return await connection.runFlow(
      BitcoinSignMessageOperation(
        derivationPath: signDerivationPath ?? derivationPath,
        messageLength: message.length,
        messageMerkleRoot: chunksRoot,
      ),
      clientInterpreter,
    );
  }

  /// Registers a wallet policy on the device, after validating it with the user.
  /// [walletPolicy] the named policy to register (e.g. `wsh(sortedmulti(2,@0/**,@1/**))`)
  /// Returns the 32-byte wallet id and the 32-byte wallet HMAC
  Future<({Uint8List walletId, Uint8List walletHMAC})> registerWallet({
    required WalletPolicy walletPolicy,
  }) async {
    final clientInterpreter = ClientCommandInterpreter(() {})
      ..addKnownList(walletPolicy.keys.map((k) => ascii.encode(k)).toList())
      ..addKnownPreimage(ascii.encode(walletPolicy.descriptorTemplate));

    final response = await connection.runFlow(
        BitcoinRegisterWalletOperation(walletPolicy: walletPolicy), clientInterpreter);

    if (response.length != 64) {
      throw Exception("Invalid response length: ${response.length}");
    }

    return (walletId: response.sublist(0, 32), walletHMAC: response.sublist(32));
  }

  Future<Uint8List> _getWalletAddress({
    required BIPPath path,
    required String accountXPub,
    required Uint8List masterFingerprint,
    required String descrTempl,
    required bool display,
  }) async {
    final pathElements = path.toPathArray();
    final accountPath = path.hardenedPath;

    if (accountPath.length + 2 != pathElements.length) return Uint8List(0);

    final policy =
        WalletPolicy("", descrTempl, [createKey(masterFingerprint, accountPath, accountXPub)]);
    final changeAndIndex = pathElements.sublist(pathElements.length - 2);

    return _getWalletAddressWithPolicy(
        policy: policy,
        change: changeAndIndex.first,
        addressIndex: changeAndIndex.last,
        display: display);
  }

  Future<Uint8List> _getWalletAddressWithPolicy({
    required WalletPolicy policy,
    required int change,
    required int addressIndex,
    required bool display,
  }) async {
    final clientInterpreter = ClientCommandInterpreter(() {});
    clientInterpreter.addKnownList(policy.keys.map((k) => ascii.encode(k)).toList());
    clientInterpreter.addKnownPreimage(ascii.encode(policy.descriptorTemplate));
    clientInterpreter.addKnownPreimage(policy.serialize());

    return await connection.runFlow(
      BitcoinWalletAddressOperation(
        walletPolicy: policy,
        change: change,
        addressIndex: addressIndex,
        displayWalletAddress: display,
      ),
      clientInterpreter,
    );
  }

  Future<Uint8List> signPsbt({
    required PsbtV2 psbt,
  }) async {
    final bipPath = BIPPath.fromString(derivationPath);
    final masterFingerprint = await getMasterFingerprint();
    final accountXPub = await getXPubKey(derivationPath: bipPath.toHardenedBIPPath().toString());

    psbt = await _signPsbt(
      psbt: psbt,
      walletPolicy: NativeSegwitWalletPolicy(
        [createKey(masterFingerprint, bipPath.hardenedPath, accountXPub)],
      ),
    );

    psbt.finalize();
    return psbt.extract();
  }

  Future<PsbtV2> signMultisigPsbt({
    required PsbtV2 psbt,
    required WalletPolicy walletPolicy,
    required Uint8List walletHMAC,
  }) => _signPsbt(psbt: psbt, walletPolicy: walletPolicy, walletHMAC: walletHMAC);


  Future<PsbtV2> _signPsbt({
    required PsbtV2 psbt,
    required WalletPolicy walletPolicy,
    Uint8List? walletHMAC,
  }) async {
    final merkelizedPsbt = MerkelizedPsbt(psbt);

    if (walletHMAC != null && walletHMAC.length != 32) {
      throw Exception("Invalid HMAC length");
    }

    // prepare ClientCommandInterpreter
    final clientInterpreter = ClientCommandInterpreter(() {})
      ..addKnownList(walletPolicy.keys.map((k) => ascii.encode(k)).toList())
      ..addKnownPreimage(ascii.encode(walletPolicy.descriptorTemplate))
      ..addKnownPreimage(walletPolicy.serialize())
      ..addKnownMapping(merkelizedPsbt.globalMerkleMap);

    for (final map in merkelizedPsbt.inputMerkleMaps) {
      clientInterpreter.addKnownMapping(map);
    }
    for (final map in merkelizedPsbt.outputMerkleMaps) {
      clientInterpreter.addKnownMapping(map);
    }

    clientInterpreter.addKnownList(merkelizedPsbt.inputMapCommitments);
    final inputMapsRoot = Merkle(
      merkelizedPsbt.inputMapCommitments.map((m) => hashLeaf(m)),
    ).root;
    clientInterpreter.addKnownList(merkelizedPsbt.outputMapCommitments);
    final outputMapsRoot = Merkle(
      merkelizedPsbt.outputMapCommitments.map((m) => hashLeaf(m)),
    ).root;

    await connection.runFlow(
      BitcoinSignPsbtOperation(
          walletPolicy: walletPolicy,
          globalKeysValuesRoot: merkelizedPsbt.globalKeysValuesRoot,
          inputCount: merkelizedPsbt.getGlobalInputCount(),
          inputsMapsRoot: inputMapsRoot,
          outputCount: merkelizedPsbt.getGlobalOutputCount(),
          outputsMapsRoot: outputMapsRoot,
          walletHMAC: walletHMAC,
      ),
      clientInterpreter,
    );

    // The results yielded via the YIELD command respect the following format: <input_index> <pubkey_augm_len> <pubkey_augm> <signature>
    for (final inputAndSig in clientInterpreter.yielded) {
      final reader = BufferReader(inputAndSig);
      final inputIndex = reader.readVarInt();
      final pubkeyAugm = reader.readSlice(reader.readUInt8());
      final signature = reader.readSlice(reader.available());

      if (pubkeyAugm.length == 33) {
        psbt.setInputPartialSig(inputIndex, pubkeyAugm, signature);
      } else if (pubkeyAugm.length == 32) {
        psbt.setInputTapKeySig(inputIndex, signature);
      } else {
        // 64 bytes: x-only pubkey + leaf hash -> taproot script path signature
        throw Exception('Taproot script path signatures are not supported (input $inputIndex)');
      }
    }

    return psbt;
  }
}
