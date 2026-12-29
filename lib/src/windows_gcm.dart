import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:cryptography/cryptography.dart'
    show SecretBoxAuthenticationError;

// Windows CNG BCRYPT_AUTHENTICATED_CIPHER_MODE_INFO, single-call operation.
final class _AuthInfo extends Struct {
  @Uint32()
  external int size;
  @Uint32()
  external int version;
  external Pointer<Uint8> nonce;
  @Uint32()
  external int nonceLength;
  external Pointer<Uint8> aad;
  @Uint32()
  external int aadLength;
  external Pointer<Uint8> tag;
  @Uint32()
  external int tagLength;
  external Pointer<Uint8> context;
  @Uint32()
  external int contextLength;
  @Uint32()
  external int aadTotal;
  @Uint64()
  external int dataTotal;
  @Uint32()
  external int flags;
}

typedef _CryptNative = Int32 Function(
  Pointer<Void>,
  Pointer<Uint8>,
  Uint32,
  Pointer<_AuthInfo>,
  Pointer<Uint8>,
  Uint32,
  Pointer<Uint8>,
  Uint32,
  Pointer<Uint32>,
  Uint32,
);
typedef _Crypt = int Function(
  Pointer<Void>,
  Pointer<Uint8>,
  int,
  Pointer<_AuthInfo>,
  Pointer<Uint8>,
  int,
  Pointer<Uint8>,
  int,
  Pointer<Uint32>,
  int,
);

// Resolve lazily on Windows. All native handles are scoped to one block.
final _cng = DynamicLibrary.open('bcrypt.dll');
final _open = _cng
    .lookupFunction<
      Int32 Function(
        Pointer<Pointer<Void>>,
        Pointer<Utf16>,
        Pointer<Utf16>,
        Uint32,
      ),
      int Function(Pointer<Pointer<Void>>, Pointer<Utf16>, Pointer<Utf16>, int)
    >('BCryptOpenAlgorithmProvider');
final _close = _cng
    .lookupFunction<
      Int32 Function(Pointer<Void>, Uint32),
      int Function(Pointer<Void>, int)
    >('BCryptCloseAlgorithmProvider');
final _set = _cng
    .lookupFunction<
      Int32 Function(
        Pointer<Void>,
        Pointer<Utf16>,
        Pointer<Uint8>,
        Uint32,
        Uint32,
      ),
      int Function(Pointer<Void>, Pointer<Utf16>, Pointer<Uint8>, int, int)
    >('BCryptSetProperty');
final _generate = _cng
    .lookupFunction<
      Int32 Function(
        Pointer<Void>,
        Pointer<Pointer<Void>>,
        Pointer<Uint8>,
        Uint32,
        Pointer<Uint8>,
        Uint32,
        Uint32,
      ),
      int Function(
        Pointer<Void>,
        Pointer<Pointer<Void>>,
        Pointer<Uint8>,
        int,
        Pointer<Uint8>,
        int,
        int,
      )
    >('BCryptGenerateSymmetricKey');
final _destroy = _cng
    .lookupFunction<Int32 Function(Pointer<Void>), int Function(Pointer<Void>)>(
      'BCryptDestroyKey',
    );
final _encrypt = _cng.lookupFunction<_CryptNative, _Crypt>('BCryptEncrypt');
final _decrypt = _cng.lookupFunction<_CryptNative, _Crypt>('BCryptDecrypt');

/// Returns ciphertext followed by the tag for encryption, plaintext for
/// decryption. Null denotes unavailable provider. Never return unverified bytes.
Uint8List? windowsGcm(
  List<int> key,
  List<int> nonce,
  List<int> aad,
  List<int> input,
  List<int>? tag,
) {
  if (sizeOf<IntPtr>() != 8 || sizeOf<_AuthInfo>() != 88) return null;
  if (key.length != 32 ||
      nonce.length != 12 ||
      (tag != null && tag.length != 16)) {
    throw ArgumentError('Unexpected AES-GCM parameters');
  }
  return using((arena) {
    Pointer<Uint8> copy(List<int> bytes) {
      final ptr = arena<Uint8>(bytes.length);
      ptr.asTypedList(bytes.length).setAll(0, bytes);
      return ptr;
    }

    final algorithm = arena<Pointer<Void>>();
    if (_open(algorithm, 'AES'.toNativeUtf16(allocator: arena), nullptr, 0) !=
        0) {
      return null;
    }
    try {
      const mode = 'ChainingModeGCM';
      if (_set(
            algorithm.value,
            'ChainingMode'.toNativeUtf16(allocator: arena),
            mode.toNativeUtf16(allocator: arena).cast(),
            (mode.length + 1) * 2,
            0,
          ) !=
          0) {
        return null;
      }
      final handle = arena<Pointer<Void>>();
      final raw = copy(key);
      final status = _generate(
        algorithm.value,
        handle,
        nullptr,
        0,
        raw,
        key.length,
        0,
      );
      raw.asTypedList(key.length).fillRange(0, key.length, 0);
      if (status != 0) return null;
      try {
        final auth = arena<_AuthInfo>();
        final data = copy(input);
        final n = arena<Uint32>();
        auth.ref
          ..size = sizeOf<_AuthInfo>()
          ..version = 1
          ..nonce = copy(nonce)
          ..nonceLength = nonce.length
          ..aad = copy(aad)
          ..aadLength = aad.length
          ..tag = tag == null ? arena<Uint8>(16) : copy(tag)
          ..tagLength = 16;
        final op = tag == null ? _encrypt : _decrypt;
        try {
          final status = op(
            handle.value,
            data,
            input.length,
            auth,
            nullptr,
            0,
            data,
            input.length,
            n,
            0,
          );
          if (tag != null && status != 0) {
            throw SecretBoxAuthenticationError();
          }
          if (status != 0 || n.value != input.length) {
            throw StateError('Windows AES-GCM operation failed ($status)');
          }
          final result = Uint8List(input.length + (tag == null ? 16 : 0));
          result.setAll(0, data.asTypedList(input.length));
          if (tag == null) {
            result.setAll(input.length, auth.ref.tag.asTypedList(16));
          }
          return result;
        } finally {
          data.asTypedList(input.length).fillRange(0, input.length, 0);
        }
      } finally {
        _destroy(handle.value);
      }
    } finally {
      _close(algorithm.value, 0);
    }
  });
}
