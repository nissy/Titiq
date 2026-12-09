#ifndef MOZC_ZENZ_SCORER_LLAMA_HTTP_CLIENT_H_
#define MOZC_ZENZ_SCORER_LLAMA_HTTP_CLIENT_H_

#include <cstdint>
#include <string>
#include <vector>

#include "zenz/zenz_token_info.h"

namespace mozc {
namespace zenz_scorer {

enum class LlamaHttpCompletionStatus {
  kOk,
  kError,
  kTimeout,
};

struct LlamaHttpCompletionRequest {
  int port = 0;
  std::string api_key;
  int n_predict = 64;
  uint32_t timeout_msec = 0;
  uint32_t max_output_chars = 0;
  std::string prompt;
  // Ask for this many candidates for every generated token, with their
  // probabilities (llama-server's n_probs). 0 asks for none.
  int n_probs = 0;
  // Reject a completion that stopped at n_predict or max_output_chars before
  // the model ended it. Such a text is a prefix: showing it would drop the
  // tail of the user's input. Readiness probes, which only check that
  // inference runs, turn this off.
  bool reject_truncated_output = true;
  // Optional peer socket watched for closure; owned by the scorer caller.
  // The file descriptor is not closed by the HTTP client.
  int cancellation_fd = -1;
};

struct LlamaHttpCompletionResponse {
  LlamaHttpCompletionStatus status = LlamaHttpCompletionStatus::kError;
  std::string value;
  std::string debug;
  // The generated tokens with their candidates, when n_probs was asked for
  // and llama-server reported them; empty otherwise.
  std::vector<zenz::ZenzTokenInfo> tokens;
};

// Sends one non-streaming completion request to a llama-server listening on
// 127.0.0.1.  The timeout is an absolute budget shared by connect, write, and
// read operations.
LlamaHttpCompletionResponse PostLlamaHttpCompletion(
    const LlamaHttpCompletionRequest& request);

}  // namespace zenz_scorer
}  // namespace mozc

#endif  // MOZC_ZENZ_SCORER_LLAMA_HTTP_CLIENT_H_
