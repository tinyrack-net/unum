#ifndef RUNNER_POD_DESKTOP_H_
#define RUNNER_POD_DESKTOP_H_

#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>
#include <windows.h>

#include <memory>

class PodDesktop {
 public:
  PodDesktop(flutter::BinaryMessenger* messenger, HWND view);
  ~PodDesktop();

 private:
  struct Session;
  flutter::MethodChannel<flutter::EncodableValue> channel_;
  std::shared_ptr<Session> current_;
};

#endif  // RUNNER_POD_DESKTOP_H_
