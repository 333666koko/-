import 'dart:typed_data';

import 'package:flutter/services.dart';

/// In-memory camera bridge for the isolated Perlica pocket chat.
/// Opening capture presents the native in-app dialog; bytes arrive only after
/// the user's shutter action. No intent, path, or gallery is used.
final class PocketCamera {
  const PocketCamera();

  static const MethodChannel _channel =
      MethodChannel('com.luna.luna/perlica_pocket_camera');

  Future<Uint8List?> capture() => _channel.invokeMethod<Uint8List>('capture', null);

  Future<void> cancel() async {
    await _channel.invokeMethod<void>('cancel', null);
  }
}

/// Currentness predicate shared by the chat's camera completion guard.
bool pocketCameraResultIsCurrent({
  required bool active,
  required bool foreground,
  required bool routeCurrent,
  required bool sameController,
  required bool sameConfirmationEpoch,
  required bool sameDraftRevision,
}) => active && foreground && routeCurrent && sameController &&
    sameConfirmationEpoch && sameDraftRevision;

/// Return only fixed, safe UI text; never expose platform exception details.
String pocketCameraErrorText(Object error) => error is PlatformException &&
        error.code == 'POCKET_CAMERA_PERMISSION'
    ? '需要相机权限才能拍摄；请在系统提示中允许后重新点相机。'
    : '暂时无法拍摄；请重新点相机后再试。';
