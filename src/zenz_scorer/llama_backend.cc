#include "zenz_scorer/llama_backend.h"

#if defined(_WIN32)
#error "llama_backend.cc must not be built on Windows"
#endif

#include <utility>

#include "zenz/zenz_token_info.h"
#include "zenz/zenz_wire_protocol.h"
#include "zenz_scorer/llama_http_client.h"

namespace mozc {
namespace zenz_scorer {
namespace {

// Candidates reported for every generated token. Mozc's own continuation is
// usually among the first few; 10 keeps the answer near 1 KiB a token.
constexpr int kZenzTokenInfoCandidates = 10;

PosixZenzResponse ConvertResponse(
    LlamaHttpCompletionResponse completion) {
  PosixZenzResponse response;
  response.value = std::move(completion.value);
  response.token_info = ::mozc::zenz::EncodeZenzTokenInfo(completion.tokens);
  response.debug = completion.debug.empty() ? "llama_http_unknown"
                                            : std::move(completion.debug);

  switch (completion.status) {
    case LlamaHttpCompletionStatus::kOk:
      response.status = ::mozc::zenz::kZenzWireStatusOk;
      break;
    case LlamaHttpCompletionStatus::kTimeout:
      response.status = ::mozc::zenz::kZenzWireStatusTimeout;
      response.value.clear();
      response.token_info.clear();
      break;
    case LlamaHttpCompletionStatus::kError:
      response.status = ::mozc::zenz::kZenzWireStatusError;
      response.value.clear();
      response.token_info.clear();
      break;
  }
  return response;
}

}  // namespace

PosixZenzBackend CreateLlamaHttpBackend(LlamaBackendOptions options) {
  return [options = std::move(options)](
             const PosixZenzRequest& request) -> PosixZenzResponse {
    LlamaHttpCompletionRequest completion_request;
    completion_request.port = options.port;
    completion_request.api_key = options.api_key;
    completion_request.n_predict = options.n_predict;
    completion_request.timeout_msec = request.timeout_msec;
    completion_request.max_output_chars = request.max_output_chars;
    completion_request.prompt = request.prompt;
    completion_request.cancellation_fd = request.peer_fd;
    if (request.want_token_info) {
      completion_request.n_probs = kZenzTokenInfoCandidates;
    }
    return ConvertResponse(
        PostLlamaHttpCompletion(completion_request));
  };
}

}  // namespace zenz_scorer
}  // namespace mozc
