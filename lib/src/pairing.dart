import 'package:cryptography/cryptography.dart';

class PairingSession {
  const PairingSession({
    required this.id,
    required this.code,
    required this.keyPair,
    required this.publicKey,
    required this.expiresAt,
    this.failedAttempts = 0,
  });

  final String id;
  final String code;
  final SimpleKeyPair keyPair;
  final SimplePublicKey publicKey;
  final DateTime expiresAt;
  final int failedAttempts;

  bool get expired => DateTime.now().isAfter(expiresAt);

  PairingSession withFailedAttempt() {
    return PairingSession(
      id: id,
      code: code,
      keyPair: keyPair,
      publicKey: publicKey,
      expiresAt: expiresAt,
      failedAttempts: failedAttempts + 1,
    );
  }
}

class PairingSessionHolder {
  PairingSession? current;

  PairingSession? validSession() {
    final session = current;
    if (session == null) return null;
    if (session.expired || session.failedAttempts >= 3) {
      current = null;
      return null;
    }
    return session;
  }

  void clear() {
    current = null;
  }
}
