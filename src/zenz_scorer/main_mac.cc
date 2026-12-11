// The Zenz scorer on macOS: serves the private Unix-domain socket and answers
// every request with the model loaded in this process (llama_verifier.h):
// sentence checks (kZenzWireVersionVerify).
// It starts no other process and opens no network socket.

#include <limits.h>
#include <mach-o/dyld.h>

#include <csignal>
#include <cstdint>
#include <cstdlib>
#include <iostream>
#include <memory>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

#include "zenz/zenz_unix_socket_path.h"
#include "zenz_scorer/llama_verifier.h"
#include "zenz_scorer/posix_server.h"

namespace {

constexpr int kThreads = 4;
constexpr char kModelPath[] = "models/zenz-v3.2-small-Q5_K_M.gguf";

volatile std::sig_atomic_t g_shutdown_requested = 0;

void HandleSignal(int) { g_shutdown_requested = 1; }

// The directory of this executable, symlinks resolved; empty if unknown.
std::string GetExecutableDirectory() {
  uint32_t size = PATH_MAX;
  std::vector<char> buffer(size, '\0');
  if (_NSGetExecutablePath(buffer.data(), &size) != 0) {
    buffer.assign(size, '\0');
    if (_NSGetExecutablePath(buffer.data(), &size) != 0) {
      return "";
    }
  }
  char resolved[PATH_MAX] = {};
  if (::realpath(buffer.data(), resolved) == nullptr) {
    return "";
  }
  const std::string_view path(resolved);
  const size_t separator = path.find_last_of('/');
  if (separator == std::string_view::npos || separator == 0) {
    return "";
  }
  return std::string(path.substr(0, separator));
}

mozc::zenz_scorer::LlamaVerifierOptions LoadVerifierOptions(
    std::string_view executable_directory) {
  mozc::zenz_scorer::LlamaVerifierOptions options;
  options.model_path = std::string(executable_directory) + "/" + kModelPath;
  options.threads = kThreads;
#if defined(MOZCOT_VERIFY_INSTANCE)
  // Checker builds only, for measuring: without the reuse of the shared
  // beginning (MOZCOT_ZENZ_VERIFY_REUSE=0) and with another thread count.
  if (const char* reuse = std::getenv("MOZCOT_ZENZ_VERIFY_REUSE");
      reuse != nullptr && reuse[0] == '0') {
    options.reuse_prefix = false;
  }
  if (const char* threads = std::getenv("MOZCOT_ZENZ_VERIFY_THREADS");
      threads != nullptr && threads[0] >= '1' && threads[0] <= '9' &&
      threads[1] == '\0') {
    options.threads = threads[0] - '0';
  }
  // And on the CPU alone (MOZCOT_ZENZ_VERIFY_GPU=0), or with a GPU that
  // fails to load (=fail) or to evaluate (=fail-decode), to test the change
  // to the CPU.
  if (const char* gpu = std::getenv("MOZCOT_ZENZ_VERIFY_GPU"); gpu != nullptr) {
    const std::string_view value(gpu);
    options.use_gpu = value != "0";
    options.fail_gpu_for_test = value == "fail";
    options.fail_gpu_decode_for_test = value == "fail-decode";
  }
#endif  // MOZCOT_VERIFY_INSTANCE
  return options;
}

}  // namespace

int main() {
  // Without residency sets, llama.cpp's Metal backend starts no thread that
  // wakes every 5 ms for as long as the scorer runs, idle included
  // (ggml_metal_rsets_init). The model is small and in use while typing, so
  // keeping its memory resident buys nothing measurable. Set before
  // LlamaVerifier starts the backend, which reads it once.
  ::setenv("GGML_METAL_NO_RESIDENCY", "1", 1);
  std::signal(SIGINT, HandleSignal);
  std::signal(SIGTERM, HandleSignal);

  const std::string executable_directory = GetExecutableDirectory();
  if (executable_directory.empty()) {
    std::cerr << "[mozcot-zenz-scorer] executable_path_unavailable\n";
    return 1;
  }
  const std::string socket_path = mozc::zenz::GetZenzUnixSocketPath();
  if (socket_path.empty()) {
    // Do not load the model when the user runtime root is invalid.
    std::cerr << "[mozcot-zenz-scorer] socket_path_unavailable\n";
    return 1;
  }

  auto verifier = std::make_shared<mozc::zenz_scorer::LlamaVerifier>(
      LoadVerifierOptions(executable_directory));
  mozc::zenz_scorer::PosixZenzScorerServer server(
      socket_path,
      mozc::zenz_scorer::CreateLlamaVerifyBackend(verifier));
  std::string error;
  // Only the scorer that holds the lock loads the model: a second one started
  // at the same time ends here without loading it.
  if (!server.Lock(&error)) {
    std::cerr << "[mozcot-zenz-scorer] start failed: " << error << '\n';
    return 1;
  }
  // Loads the model before the socket appears. A model that cannot load is
  // tried again at a request (see CreateLlamaVerifyBackend).
  if (!verifier->Load(&error)) {
    std::cerr << "[mozcot-zenz-scorer] model load failed: " << error << '\n';
  }
  if (!server.Start(&error)) {
    std::cerr << "[mozcot-zenz-scorer] start failed: " << error << '\n';
    return 1;
  }
  // The last failure the listener got over, logged once per run of it.
  std::string last_transient_error;
  while (g_shutdown_requested == 0) {
    if (!server.ServeOne(250, &error)) {
      std::cerr << "[mozcot-zenz-scorer] serve failed: " << error << '\n';
      return 1;
    }
    if (!mozc::zenz_scorer::PosixZenzScorerServer::IsTransientListenerError(
            error)) {
      last_transient_error.clear();
    } else if (error != last_transient_error) {
      std::cerr << "[mozcot-zenz-scorer] serve continues after: " << error
                << '\n';
      last_transient_error = error;
    }
  }
  return 0;
}
