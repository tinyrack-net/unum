#pragma once
#include <cerrno>
#include <cstdlib>
#include <string>
#include <fcntl.h>
#include <unistd.h>

namespace {
// Keep IPC out of Chromium subprocesses and library stdout. Only the UI thread
// touches these descriptors; never block its message loop waiting for Rust.
int TakePipe(int fd) {
  int copy = fcntl(fd, F_DUPFD_CLOEXEC, 3);
  int null = open("/dev/null", O_RDWR);
  if (copy < 0 || null < 0 || dup2(null, fd) < 0 ||
      fcntl(copy, F_SETFL, O_NONBLOCK) < 0) std::abort();
  close(null);
  return copy;
}

class Pipe {
 public:
  static constexpr int kWouldBlock = -2;
  bool Flush(std::string& data, size_t& sent) {
    if (sent == data.size()) return true;
    const ssize_t n = write(out_, data.data()+sent, data.size()-sent);
    if (n < 0) return errno == EAGAIN || errno == EINTR;
    sent += n;
    if (sent == data.size()) { data.clear(); sent = 0; }
    return true;
  }
  int Read(char* data, size_t size) {
    const ssize_t n = read(in_, data, size);
    if (n < 0 && (errno == EAGAIN || errno == EINTR)) return kWouldBlock;
    return static_cast<int>(n);
  }
 private:
  const int in_ = TakePipe(STDIN_FILENO), out_ = TakePipe(STDOUT_FILENO);
};
}  // namespace
