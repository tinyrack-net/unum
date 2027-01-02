#ifndef RUNNER_POD_DESKTOP_H_
#define RUNNER_POD_DESKTOP_H_

#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>
#include <windows.h>

#include <memory>

class CapsuleDesktop {
 public:
  CapsuleDesktop(flutter::BinaryMessenger* messenger, HWND view);
  ~CapsuleDesktop();

 private:
  struct Session;
  flutter::MethodChannel<flutter::EncodableValue> channel_;
  flutter::MethodChannel<flutter::EncodableValue> capture_channel_;
  std::shared_ptr<Session> current_;
  std::shared_ptr<Session> capture_;
};

#endif  // RUNNER_POD_DESKTOP_H_
