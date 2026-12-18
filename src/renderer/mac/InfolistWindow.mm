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

#include <Carbon/Carbon.h>
#include <objc/message.h>

#import "InfolistView.h"

#include "absl/log/log.h"
#include "base/coordinates.h"
#include "client/client_interface.h"
#include "protocol/commands.pb.h"
#include "renderer/mac/InfolistWindow.h"
#include "renderer/renderer_style_handler.h"

using mozc::commands::CandidateWindow;
using mozc::commands::Output;
using mozc::commands::SessionCommand;

namespace mozc {
namespace renderer {
namespace mac {

InfolistWindow::InfolistWindow() : command_sender_(nullptr) {}

// The timer's block holds this window without keeping it alive: it is
// invalidated here, on the main thread that runs it.
InfolistWindow::~InfolistWindow() { CancelDelay(); }

void InfolistWindow::SetSendCommandInterface(client::SendCommandInterface* send_command_interface) {
  command_sender_ = send_command_interface;
}

void InfolistWindow::SetWritingDirection(
    WritingDirection writing_direction) {
  writing_direction_ = writing_direction;
  if (view_ != nil) {
    [(InfolistView*)view_ setWritingDirection:writing_direction_];
  }
}

void InfolistWindow::SetCandidateWindow(const CandidateWindow& candidate_window) {
  if (candidate_window.candidate_size() == 0) {
    return;
  }

  if (!window_) {
    InitWindow();
  }
  InfolistView* infolist_view = (InfolistView*)view_;
  [infolist_view setWritingDirection:writing_direction_];
  [infolist_view setCandidateWindow:&candidate_window];
  [infolist_view setNeedsDisplay:YES];
  NSSize size = [infolist_view updateLayout];
  ResizeWindow(size.width, size.height);

  const RendererStyleHandler::CandidateWindowEffectStyle effect_style =
      RendererStyleHandler::GetCandidateWindowEffectStyle(
          RendererStyleHandler::RendererStyleType::kCandidate);
  SetWindowEffects(
      effect_style.opacity_percent,
      static_cast<CGFloat>(RendererStyleHandler::GetCandidateWindowCornerRadius(
          RendererStyleHandler::RendererStyleType::kCandidate)),
      effect_style.shadow);
}

void InfolistWindow::InitWindow() {
  RendererBaseWindow::InitWindow();
  [window_ setOpaque:NO];
  [window_ setHasShadow:NO];
  [window_ setBackgroundColor:NSColor.clearColor];
}

// One pending change at a time: a new one, or an immediate Show or Hide,
// replaces it.
void InfolistWindow::SetVisibleAfter(bool visible, int delay) {
  DLOG(INFO) << "InfolistWindow::SetVisibleAfter(" << visible << ")";
  CancelDelay();
  lasttimer_ = [NSTimer scheduledTimerWithTimeInterval:delay / 1000.0
                                               repeats:NO
                                                 block:^(NSTimer *) {
                                                   if (visible) {
                                                     Show();
                                                   } else {
                                                     Hide();
                                                   }
                                                 }];
}

void InfolistWindow::CancelDelay() {
  [lasttimer_ invalidate];
  lasttimer_ = nil;
}

void InfolistWindow::Hide() {
  CancelDelay();
  RendererBaseWindow::Hide();
}

void InfolistWindow::Show() {
  CancelDelay();
  RendererBaseWindow::Show();
}

void InfolistWindow::ResetView() {
  DLOG(INFO) << "InfolistWindow::ResetView()";
  view_ = [[InfolistView alloc] initWithFrame:NSMakeRect(0, 0, 1, 1)];
  [(InfolistView*)view_ setWritingDirection:writing_direction_];
}

}  // namespace mac
}  // namespace renderer
}  // namespace mozc
