// Copyright 2010-2021, Google Inc.
// All rights reserved.
//
// Redistribution and use in source and binary forms, with or without
// modification, are permitted provided that the following conditions are
// met:
//
//     * Redistributions of source code must retain the above copyright
// notice, this list of conditions and the following disclaimer.
//     * Redistributions in binary form must reproduce the above
// copyright notice, this list of conditions and the following disclaimer
// in the documentation and/or other materials provided with the
// distribution.
//     * Neither the name of Google Inc. nor the names of its
// contributors may be used to endorse or promote products derived from
// this software without specific prior written permission.
//
// THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS
// "AS IS" AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT
// LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR
// A PARTICULAR PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT
// OWNER OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL,
// SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT
// LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE,
// DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY
// THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
// (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
// OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.

#ifndef MOZC_RENDERER_RENDERER_CLIENT_H_
#define MOZC_RENDERER_RENDERER_CLIENT_H_

#include <memory>

#include "absl/base/nullability.h"
#include "protocol/renderer_command.pb.h"
#include "renderer/renderer_interface.h"
#include "renderer/renderer_link.h"

namespace mozc {
namespace renderer {

// One input field's use of the out-proc renderer. All clients of this process
// share one RendererLink, which starts the renderer and orders the commands.
class RendererClient final : public RendererInterface {
 public:
  static std::unique_ptr<RendererClient> Create();

  static std::unique_ptr<RendererClient> CreateForTesting(
      std::shared_ptr<RendererLink> absl_nonnull link);

  RendererClient(const RendererClient&) = delete;
  RendererClient& operator=(const RendererClient&) = delete;
  // Hides what this client displayed. Does not wait for the watch.
  ~RendererClient() override;

  // Has the renderer started if it is not running. Does not wait for the
  // request. If the process ends first, its exit waits for the request.
  bool Activate() override;

  // Returns true if a renderer that has answered is running.
  bool IsAvailable() const override;

  // Shuts down the renderer if it is running.
  // Returns true if the function finishes without error.
  // If force is true, the process is killed.
  // Otherwise RendererCommand::SHUTDOWN is used.
  bool Shutdown(bool force);

  // Returns false only for a hide that is not known to have taken effect yet.
  bool ExecCommand(const commands::RendererCommand& command) override;

  // Sets the flag of error dialog suppression, for this process.
  void set_suppress_error_dialog(bool suppress);

 private:
  explicit RendererClient(std::shared_ptr<RendererLink> absl_nonnull link);

  const std::shared_ptr<RendererLink> absl_nonnull link_;
  const RendererLink::FieldId field_;
};

}  // namespace renderer
}  // namespace mozc

#endif  // MOZC_RENDERER_RENDERER_CLIENT_H_
