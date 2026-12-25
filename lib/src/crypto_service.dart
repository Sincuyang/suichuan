import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

class CryptoService {
  CryptoService()
    : _x25519 = X25519(),
      _aes = AesGcm.with256bits(),
      _hkdf = Hkdf(hmac: Hmac.sha256(), outputLength: 32);

  final X25519 _x25519;
  final AesGcm _aes;
  final Hkdf _hkdf;
  final Random _random = Random.secure();

  Uint8List randomBytes(int length) {
    return Uint8List.fromList(
      List<int>.generate(length, (_) => _random.nextInt(256)),
    );
  }

  String randomHex(int byteLength) {
    return randomBytes(byteLength)
        .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
        .join();
  }

  String randomPairingCode({int length = 8}) {
    const alphabet = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
    final bytes = randomBytes(length);
    return List.generate(
      length,
      (index) => alphabet[bytes[index] % alphabet.length],
    ).join();
  }

  String normalizePairingCode(String code) {
    return code.replaceAll(RegExp(r'\s+'), '').toUpperCase();
  }

  Future<SimpleKeyPair> newEphemeralKeyPair() => _x25519.newKeyPair();

  Future<SimplePublicKey> publicKeyOf(SimpleKeyPair keyPair) {
    return keyPair.extractPublicKey();
  }

  SimplePublicKey publicKeyFromBytes(List<int> bytes) {
    return SimplePublicKey(bytes, type: KeyPairType.x25519);
  }

  Future<SecretKey> derivePairingKey({
    required SimpleKeyPair localKeyPair,
    required SimplePublicKey remotePublicKey,
    required String sessionId,
    required String pairingCode,
  }) async {
    final sharedSecret = await _x25519.sharedSecretKey(
      keyPair: localKeyPair,
      remotePublicKey: remotePublicKey,
    );
    return _hkdf.deriveKey(
      secretKey: sharedSecret,
      nonce: utf8.encode('suichuan-pair-v1|$sessionId'),
      info: utf8.encode(normalizePairingCode(pairingCode)),
    );
  }

  Future<SecretKey> deriveSessionKey({
    required String sharedToken,
    required String firstDeviceId,
    required String secondDeviceId,
  }) async {
    final ids = [firstDeviceId, secondDeviceId]..sort();
    return _hkdf.deriveKey(
      secretKey: SecretKey(base64.decode(sharedToken)),
      nonce: utf8.encode('suichuan-session-salt-v1'),
      info: utf8.encode('suichuan-session-v1|${ids.join('|')}'),
    );
  }

  Future<Map<String, String>> encryptJson({
    required Map<String, dynamic> value,
    required SecretKey secretKey,
    required String aad,
  }) async {
    final box = await _aes.encrypt(
      utf8.encode(jsonEncode(value)),
      secretKey: secretKey,
      aad: utf8.encode(aad),
    );
    return {
      'nonce': base64.encode(box.nonce),
      'cipherText': base64.encode(box.cipherText),
      'mac': base64.encode(box.mac.bytes),
    };
  }

  Future<Map<String, dynamic>> decryptJson({
    required Map<String, dynamic> envelope,
    required SecretKey secretKey,
    required String aad,
  }) async {
    final clearBytes = await _aes.decrypt(
      SecretBox(
        base64.decode(envelope['cipherText'] as String),
        nonce: base64.decode(envelope['nonce'] as String),
        mac: Mac(base64.decode(envelope['mac'] as String)),
      ),
      secretKey: secretKey,
      aad: utf8.encode(aad),
    );
    final decoded = jsonDecode(utf8.decode(clearBytes));
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('加密消息格式不正确');
    }
    return decoded;
  }

  Future<SecretBox> encryptBytes({
    required List<int> clearBytes,
    required SecretKey secretKey,
    required List<int> nonce,
    required String aad,
  }) {
    return _aes.encrypt(
      clearBytes,
      secretKey: secretKey,
      nonce: nonce,
      aad: utf8.encode(aad),
    );
  }

  Future<List<int>> decryptBytes({
    required List<int> cipherText,
    required List<int> nonce,
    required List<int> macBytes,
    required SecretKey secretKey,
    required String aad,
  }) {
    return _aes.decrypt(
      SecretBox(cipherText, nonce: nonce, mac: Mac(macBytes)),
      secretKey: secretKey,
      aad: utf8.encode(aad),
    );
  }

  Uint8List chunkNonce(Uint8List prefix, int index) {
    if (prefix.length != 12) {
      throw ArgumentError.value(prefix.length, 'prefix', '必须为 12 字节');
    }
    final nonce = Uint8List.fromList(prefix);
    final data = ByteData.sublistView(nonce);
    data.setUint64(4, index, Endian.big);
    return nonce;
  }

  Uint8List fileNoncePrefix() {
    final prefix = randomBytes(12);
    prefix.fillRange(4, 12, 0);
    return prefix;
  }
}
