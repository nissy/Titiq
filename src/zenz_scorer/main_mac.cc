// The Zenz scorer on macOS: serves the private Unix-domain socket and answers
// every request with the model loaded in this process (llama_verifier.h):
// sentence checks (kZenzWireVersionVerify).
// It starts no other process and opens no network socket.

#include <limits.h>
#include <mach-o/dyld.h>
#include <sys/sysctl.h>

#include <chrono>
#include <csignal>
#include <cstdint>
#include <cstdlib>
#include <filesystem>
#include <iostream>
#include <memory>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

#if defined(TITIQ_VERIFY_INSTANCE)
#include <unistd.h>

#include <atomic>

#include "base/mac/verify_parent.h"
#endif

#include "zenz/zenz_unix_socket_path.h"
#include "zenz_scorer/llama_verifier.h"
#include "zenz_scorer/posix_server.h"
#include "zenz_scorer/rinna_scorer.h"

namespace {

constexpr char kModelPath[] = "models/zenz-v3.2-small-Q5_K_M.gguf";

#if defined(TITIQ_VERIFY_INSTANCE)
// The parent watch runs on a worker queue. Signal handlers also use this
// flag, so the atomic operations must be lock-free.
std::atomic<std::sig_atomic_t> g_shutdown_requested{0};
static_assert(decltype(g_shutdown_requested)::is_always_lock_free);

void StopChecker() {
  // Normally the 250 ms accept loop returns and the server destructor
  // removes its socket and unlocks. Bound even a stalled load or request
  // when the parent exits or asks us to stop. alarm is async-signal-safe.
  if (!g_shutdown_requested.exchange(1)) ::alarm(1);
}

void HandleSignal(int) { StopChecker(); }
#else
volatile std::sig_atomic_t g_shutdown_requested = 0;
void HandleSignal(int) { g_shutdown_requested = 1; }
#endif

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
#if defined(__arm64__)
  // Only increase parallelism when the top performance level alone
  // can run the whole initial batch. Unknown topology keeps the default.
  int cores = 0;
  size_t size = sizeof(cores);
  if (sysctlbyname("hw.perflevel0.physicalcpu", &cores, &size, nullptr, 0) ==
          0 &&
      size == sizeof(cores) && cores >= 8)
    options.initial_batch_threads = 8;
#endif
  options.model_path = std::string(executable_directory) + "/" + kModelPath;
#if defined(TITIQ_VERIFY_INSTANCE)
  // Checker builds only, for measuring: without the reuse of the shared
  // beginning (TITIQ_ZENZ_VERIFY_REUSE=0) and with another thread count.
  if (const char* reuse = std::getenv("TITIQ_ZENZ_VERIFY_REUSE");
      reuse != nullptr && reuse[0] == '0') {
    options.reuse_prefix = false;
  }
  const char* legacy = std::getenv("TITIQ_ZENZ_VERIFY_THREADS");
  const char* cpu = std::getenv("TITIQ_ZENZ_VERIFY_CPU_THREADS");
  const char* metal = std::getenv("TITIQ_ZENZ_VERIFY_METAL_THREADS");
  // A checker must never silently benchmark the defaults on a typo.
  auto invalid = [] {
    std::cerr << "invalid or conflicting checker thread settings\n";
    std::exit(2);
  };
  if (cpu || legacy) options.initial_batch_threads = 0;
  if (legacy != nullptr) {
    if (cpu || metal || *legacy < '1' || *legacy > '9' || legacy[1]) {
      invalid();
    }
    const int n = *legacy - '0';
    options.cpu = options.metal = {n, n, n > 4 ? 4 : n};
  }
  auto parse = [&](const char* value, mozc::zenz_scorer::ThreadSettings& out) {
    if (!value) return;
    // Exactly three digits: single, batch, maximum scoring parts.
    const std::string_view digits(value);
    if (digits.size() != 3 ||
        digits.find_first_not_of("123456789") != std::string_view::npos ||
        digits[2] > '4') {
      invalid();
    }
    out = {digits[0] - '0', digits[1] - '0', digits[2] - '0'};
  };
  parse(cpu, options.cpu);
  parse(metal, options.metal);
  // And on the CPU alone (TITIQ_ZENZ_VERIFY_GPU=0), or with a GPU that
  // fails to load (=fail) or to evaluate (=fail-decode), to test the change
  // to the CPU.
  if (const char* gpu = std::getenv("TITIQ_ZENZ_VERIFY_GPU"); gpu != nullptr) {
    const std::string_view value(gpu);
    options.use_gpu = value != "0";
    options.fail_gpu_for_test = value == "fail";
    options.fail_gpu_decode_for_test = value == "fail-decode";
  }
#endif  // TITIQ_VERIFY_INSTANCE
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
#if defined(TITIQ_VERIFY_INSTANCE)
  std::signal(SIGALRM, [](int) { std::_Exit(3); });
#endif
  std::signal(SIGINT, HandleSignal);
  std::signal(SIGTERM, HandleSignal);

#if defined(TITIQ_VERIFY_INSTANCE)
  mozc::mac::WatchCheckerParent(StopChecker);
  if (g_shutdown_requested) return 3;
#endif

  const std::string executable_directory = GetExecutableDirectory();
  if (executable_directory.empty()) {
    std::cerr << "[titiq-zenz-scorer] executable_path_unavailable\n";
    return 1;
  }
  const std::string socket_path = mozc::zenz::GetZenzUnixSocketPath();
  if (socket_path.empty()) {
    // Do not load the model when the user runtime root is invalid.
    std::cerr << "[titiq-zenz-scorer] socket_path_unavailable\n";
    return 1;
  }

  mozc::zenz_scorer::PosixZenzBackend backend;
  mozc::zenz_scorer::PosixZenzScorerServer server(
      socket_path,
      [&backend](const auto& request) { return backend(request); });
  std::string error;
  // Only the scorer that holds the lock loads the model: a second one started
  // at the same time ends here without loading it.
  if (!server.Lock(&error)) {
    std::cerr << "[titiq-zenz-scorer] start failed: " << error << '\n';
    return 1;
  }
  // Opt in by packaging the second model alongside Zenz. Never load a
  // path supplied by a client. A Zenz-only package keeps the v3 protocol.
  const std::string model =
      executable_directory + "/models/rinna-japanese-gpt2-xsmall-Q8_0.gguf";
  std::error_code ec;
  mozc::zenz_scorer::BatchScore score;
  mozc::zenz_scorer::ContextBatchScore gains;
  // The serial server only borrows this future. Release its final owner
  // (and join a pending load) before the server drops its process lock.
  mozc::zenz_scorer::RinnaLoad prepared;
  auto options = LoadVerifierOptions(executable_directory);
  if (std::filesystem::is_regular_file(model, ec)) {
    // Overlap the independent CPU load with Zenz warmup. A rapid first
    // conversion can arrive before the client's prepare hint is delivered.
    options.on_first_context = [&prepared, model] {
      prepared = mozc::zenz_scorer::StartRinnaLoad(model);
    };
    score = [&prepared](auto context, const auto& choices, const auto& stop,
                        auto rerank_budget_msec) {
      // CreateLlamaVerifyBackend checks readiness before scoring.
      return prepared.get()->Score(context, choices, stop, rerank_budget_msec);
    };
    gains = [&prepared](auto context, const auto& choices, const auto& stop) {
      return prepared.get()->ContextGains(context, choices, stop);
    };
  }
  auto verifier =
      std::make_shared<mozc::zenz_scorer::LlamaVerifier>(std::move(options));
  // Loads the model before the socket appears. A model that cannot load is
  // tried again at a request (see CreateLlamaVerifyBackend).
  if (!verifier->Load(&error)) {
    std::cerr << "[titiq-zenz-scorer] model load failed: " << error << '\n';
  }
#if defined(TITIQ_VERIFY_INSTANCE)
  if (g_shutdown_requested) return 3;
#endif
  // Destroy the backend (and join its optional worker) before releasing
  // the borrowed model and before the server gives up its process lock.
  auto verify = mozc::zenz_scorer::CreateLlamaVerifyBackend(
      verifier, std::chrono::seconds(60), std::move(score),
      [&prepared] { return mozc::zenz_scorer::IsRinnaReady(prepared); },
      std::move(gains));
  struct ResetBackend {
    mozc::zenz_scorer::PosixZenzBackend& callback;
    ~ResetBackend() { callback = nullptr; }
  } reset{backend};
  backend = [verify = std::move(verify)](const auto& request) {
    if (request.prepare_rerank && !request.verify)
      return mozc::zenz_scorer::PosixZenzResponse{};
    return verify(request);
  };
  if (!server.Start(&error)) {
    std::cerr << "[titiq-zenz-scorer] start failed: " << error << '\n';
    return 1;
  }
  // The last failure the listener got over, logged once per run of it.
  std::string last_transient_error;
  while (g_shutdown_requested == 0) {
    if (!server.ServeOne(250, &error)) {
      std::cerr << "[titiq-zenz-scorer] serve failed: " << error << '\n';
      return 1;
    }
    if (!mozc::zenz_scorer::PosixZenzScorerServer::IsTransientListenerError(
            error)) {
      last_transient_error.clear();
    } else if (error != last_transient_error) {
      std::cerr << "[titiq-zenz-scorer] serve continues after: " << error
                << '\n';
      last_transient_error = error;
    }
  }
  return 0;
}
