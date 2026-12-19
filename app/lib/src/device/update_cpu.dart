import 'dart:ffi';

String get updateCpu => switch (Abi.current()) {
  Abi.linuxArm64 || Abi.windowsArm64 || Abi.macosArm64 => 'arm64',
  Abi.linuxX64 || Abi.windowsX64 => 'amd64',
  _ => throw UnsupportedError('Unsupported CPU'),
};
