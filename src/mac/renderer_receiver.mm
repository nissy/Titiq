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

#import "mac/renderer_receiver.h"

#include <string>

#include "protocol/candidate_window.pb.h"
#include "protocol/commands.pb.h"

@implementation RendererReceiver {
  /** NSConnection to communicate with the renderer process. */
  NSConnection *_rendererConnection;
  std::string _inputSessionID;
}

@synthesize currentController = _currentController;

- (void)setCurrentController:(id<ControllerCallback>)controller {
  // Repeated activation of the same client can accompany a redraw. Leaving
  // an input field always clears the receiver, even when IMK reuses its
  // controller. A new UUID also invalidates callbacks across an IME restart.
  if (controller && controller == _currentController) return;
  _currentController = controller;
  _inputSessionID.clear();
  if (controller) {
    uuid_t bytes;
    [[NSUUID UUID] getUUIDBytes:bytes];
    _inputSessionID.assign(reinterpret_cast<const char *>(bytes), sizeof(bytes));
  }
}

- (void)bindCandidateWindow:(mozc::commands::CandidateWindow *)window {
  while (window) {
    window->set_mac_input_session_id(_inputSessionID);
    window = window->has_sub_candidate_window() ? window->mutable_sub_candidate_window() : nullptr;
  }
}

- (id)initWithName:(NSString *)name {
  self = [super init];
  if (self) {
    // _rendererConnection receives IPC calls from the renderer process.
    // See: renderer/mac/mac_server_send_command.mm
    _rendererConnection = [[NSConnection alloc] init];
    [_rendererConnection setRootObject:self];
    [_rendererConnection registerName:name];
  }
  return self;
}

#pragma mark ServerCallback
// Methods inherited from the ServerCallback protocol (see: common.h).

// sendData is a method of the ServerCallback protocol.
- (void)sendData:(NSData *)data {
  mozc::commands::SessionCommand command;
  const int32_t length = static_cast<int32_t>([data length]);
  if (!command.ParseFromArray([data bytes], length) ||
      command.mac_input_session_id().empty() || command.mac_input_session_id() != _inputSessionID) {
    return;
  }
  // This identifies the renderer's destination only. Never put it in
  // session replay, learning or undo history.
  command.clear_mac_input_session_id();
  [_currentController sendCommand:command];
}

// outputResult is a method of the ServerCallback protocol.
- (void)outputResult:(NSData *)result {
  mozc::commands::Output output;
  const int32_t length = static_cast<int32_t>([result length]);
  if (!output.ParseFromArray([result bytes], length)) {
    return;
  }

  [_currentController outputResult:output];
}
@end
