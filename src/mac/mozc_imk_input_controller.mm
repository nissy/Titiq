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

#import "mac/mozc_imk_input_controller.h"

#import <Carbon/Carbon.h>
#import <Cocoa/Cocoa.h>
#import <InputMethodKit/IMKInputController.h>
#import <InputMethodKit/IMKServer.h>

#include <unistd.h>

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <limits>
#include <cstdlib>
#include <functional>
#include <map>
#include <memory>
#include <new>
#include <optional>
#include <set>
#include <string>
#include <utility>

#import "mac/KeyCodeMap.h"
#import "mac/continuation_key_tap.h"
#import "mac/renderer_receiver.h"
#include "mac/zenz_context_acquisition.h"

#include "absl/log/log.h"
#include "absl/strings/string_view.h"
#include "base/const.h"
#include "base/mac/mac_process.h"
#include "base/mac/mac_util.h"
#include "base/process.h"
#include "base/util.h"
#include "client/client.h"
#include "ipc/ipc.h"
#include "protocol/candidate_window.pb.h"
#include "protocol/commands.pb.h"
#include "protocol/config.pb.h"
#include "renderer/mac/live_reading.h"
#include "renderer/renderer_client.h"
#include "session/zenz_context_request.h"

using mozc::kProductNameInEnglish;
using mozc::MacProcess;
using mozc::commands::Capability;
using mozc::commands::CompositionMode;
using mozc::commands::KeyEvent;
using mozc::commands::Output;
using mozc::commands::Preedit;
using mozc::commands::RendererCommand;
using mozc::commands::SessionCommand;
using mozc::config::Config;
// less<> is necessary to compare between std::string and absl::string_view.
using SetOfString = std::set<std::string, std::less<>>;

@interface MozcImkInputController ()
- (void)cancelDelayedSessionCommand;
- (void)delayedInvokeSessionCommandFromTimer:(NSTimer *)timer;
- (void)dispatchSessionCommand:(const SessionCommand *)command client:(id)sender;
- (void)resetWritingDirection;
- (void)updateWritingDirectionFromAttributes:(NSDictionary *)attributes;
@end

namespace {

// markForStyle gives fixed near-black underline colors, which vanish on a
// dark background. System colors follow the app's light or dark look where
// the app draws them.
NSDictionary *WithUnderlineColor(NSDictionary *attributes, NSColor *color) {
  NSMutableDictionary *result = [attributes mutableCopy];
  result[NSUnderlineColorAttributeName] = color;
  return result;
}
// Global object used as a singleton used as a proxy to receive messages from
// the renderer process.
RendererReceiver *gRendererReceiver = nil;

// TODO(horo): This value should be get from system configuration.
//  DoubleClickInterval can be get from NSEvent (MacOSX ver >= 10.6)
constexpr NSTimeInterval kDoubleTapInterval = 0.5;

constexpr int kMaxSurroundingLength = 20;
// Legacy generic surrounding-context acquisition keeps the historical client
// length cap because some applications make attributedSubstringFromRange:
// expensive on large documents. Zenz-specific acquisition is independently
// bounded to a small native range and does not inherit this document-size cap.
constexpr int kGenericSurroundingTextClientLengthLimit = 1000;

constexpr absl::string_view kRomanModeId = "com.apple.inputmethod.Roman";
constexpr absl::string_view kKatakanaModeId = "com.apple.inputmethod.Japanese.Katakana";
constexpr absl::string_view kHalfWidthKanaModeId = "com.apple.inputmethod.Japanese.HalfWidthKana";
constexpr absl::string_view kFullWidthRomanModeId = "com.apple.inputmethod.Japanese.FullWidthRoman";
constexpr absl::string_view kHiraganaModeId = "com.apple.inputmethod.Japanese";

CompositionMode GetCompositionMode(absl::string_view mode_id) {
  if (mode_id.empty()) {
    LOG(ERROR) << "mode_id is initialized.";
    return mozc::commands::DIRECT;
  }
  DLOG(INFO) << mode_id;

  // The information for ID names was available at
  // /Library/Developer/CommandLineTools/SDKs/MacOSX.sdk/System/Library/Frameworks/
  // Carbon.framework/Versions/A/Frameworks/HIToolbox.framework/Versions/A/Headers/TextServices.h
  // These IDs are also defined in Info.plist.
  if (mode_id == kRomanModeId) {
    return mozc::commands::HALF_ASCII;
  }
  if (mode_id == kKatakanaModeId) {
    return mozc::commands::FULL_KATAKANA;
  }
  if (mode_id == kHalfWidthKanaModeId) {
    return mozc::commands::HALF_KATAKANA;
  }
  if (mode_id == kFullWidthRomanModeId) {
    return mozc::commands::FULL_ASCII;
  }
  if (mode_id == kHiraganaModeId) {
    return mozc::commands::HIRAGANA;
  }

  LOG(ERROR) << "The code should not reach here.";
  return mozc::commands::DIRECT;
}

absl::string_view GetModeId(CompositionMode mode) {
  switch (mode) {
    case mozc::commands::DIRECT:
    case mozc::commands::HALF_ASCII:
      return kRomanModeId;
    case mozc::commands::FULL_KATAKANA:
      return kKatakanaModeId;
    case mozc::commands::HALF_KATAKANA:
      return kHalfWidthKanaModeId;
    case mozc::commands::FULL_ASCII:
      return kFullWidthRomanModeId;
    case mozc::commands::HIRAGANA:
      return kHiraganaModeId;
    default:
      LOG(ERROR) << "The code should not reach here.";
      return kRomanModeId;
  }
}

// The IDs are assigned by the macOS tool bundle rules,
// using MACOS_BUNDLE_ID_PREFIX from config.bzl. Match only dictionary tools.
bool ShouldSuppressLiveConversion(absl::string_view bundle_id) {
  return bundle_id ==
             "org.mozc.inputmethod.Japanese.Tool.DictionaryCostInspector" ||
         bundle_id == "org.mozc.inputmethod.Japanese.Tool.DictionaryTool" ||
         bundle_id == "org.mozc.inputmethod.Japanese.Tool.WordRegisterDialog";
}

bool CanOpenLink(absl::string_view bundle_id) {
  // Should not open links during screensaver.
  return bundle_id != "com.apple.securityagent";
}

// How often the caret is looked at while a continuation is shown.
constexpr NSTimeInterval kGhostCaretWatchInterval = 0.25;
// A line of text is at least this high. Clients that do not tell where a
// character is answer with an empty rectangle, or with one next to empty.
constexpr double kMinLineHeight = 1;

bool CanSelectedRange(absl::string_view bundle_id) {
  // Do not call selectedRange: method for the following
  // applications because it could lead to application crash.
  const bool is_supported = bundle_id != "com.microsoft.Excel" &&
                            bundle_id != "com.microsoft.Powerpoint" &&
                            bundle_id != "com.microsoft.Word";
  return is_supported;
}

bool CanDisplayModeSwitch(absl::string_view bundle_id) {
  // Do not call selectInputMode: method for the following
  // applications because it could cause some unexpected behavior.
  // MS-Word: When the display mode goes to ASCII but there is no
  // compositions, it goes to direct input mode instead of Half-ASCII
  // mode.  When the first composition character is alphanumeric (such
  // like pressing Shift-A at first), that character is directly
  // inserted into application instead of composition starting "A".
  return bundle_id != "com.microsoft.Word";
}

bool CanSurroundingText(absl::string_view bundle_id) {
  // Disables the surrounding text feature for the following application
  // because calling attributedSubstringFromRange to it is very heavy.
  return bundle_id != "com.evernote.Evernote";
}

bool HasLiveConversionReading(const Output &output) {
  return output.has_preedit() &&
         (output.live_conversion() || output.pre_live_conversion_reading());
}

bool ShouldDisplayRendererForOutput(const Output &output,
                                    bool show_conversion_status_indicator) {
  const bool status_visible = show_conversion_status_indicator &&
      output.has_preedit() && output.preedit().segment_size() > 0;
  return (output.has_candidate_window() &&
          output.candidate_window().candidate_size() > 0) ||
         HasLiveConversionReading(output) || status_visible;
}

bool ShouldSuppressCandidateWindowForLiveConversion(
    const Output &output, bool use_live_conversion) {
  if (!use_live_conversion ||
      !output.has_candidate_window() ||
      output.candidate_window().candidate_size() == 0 ||
      output.live_conversion()) {
    return false;
  }

  const mozc::commands::CandidateWindow &candidate_window =
      output.candidate_window();

  // focused_index is the protocol-level distinction between an actual
  // candidate-selection state and a passive suggestion state.  Do not infer
  // this state from the physical key or require a particular category.
  return !candidate_window.has_focused_index();
}

bool ShouldRecalculateRendererPosition(const RendererCommand &command,
                                       bool show_conversion_status_indicator) {
  return !command.visible() || (command.has_output() &&
      (HasLiveConversionReading(command.output()) ||
       (show_conversion_status_indicator &&
        command.output().has_preedit())));
}

int32_t GetRendererAnchorPosition(const Output &output) {
  // CandidateWindow::position is the protocol-defined position within the
  // composition.  Live conversion must not replace it with cursor - 1,
  // because doing so moves a suggestion toward the end of a multi-character
  // preedit.
  if (output.has_candidate_window()) {
    return output.candidate_window().position();
  }

  // A live-conversion ruby window can be displayed without a candidate
  // window.  Such a window is anchored to the start of the composition.
  return 0;
}

void SetRendererRectangle(
    const NSRect &line_rect, const NSPoint &baseline,
    RendererCommand::Rectangle *rectangle) {
  const int right_offset = line_rect.size.width;
  const int top_offset = -line_rect.size.height;

  rectangle->set_left(baseline.x);
  rectangle->set_right(baseline.x + right_offset);
  rectangle->set_top(baseline.y + top_offset);
  rectangle->set_bottom(baseline.y);
}

NSUInteger CodePointOffsetToUtf16Offset(NSString *text, uint32_t code_point_offset) {
  const NSUInteger length = [text length];
  NSUInteger utf16_offset = 0;
  uint32_t current_code_point = 0;
  while (utf16_offset < length && current_code_point < code_point_offset) {
    const unichar first = [text characterAtIndex:utf16_offset];
    ++utf16_offset;
    if (first >= 0xD800 && first <= 0xDBFF && utf16_offset < length) {
      const unichar second = [text characterAtIndex:utf16_offset];
      if (second >= 0xDC00 && second <= 0xDFFF) {
        ++utf16_offset;
      }
    }
    ++current_code_point;
  }
  return utf16_offset;
}
bool IsHighSurrogate(unichar value) {
  return value >= 0xD800 && value <= 0xDBFF;
}

bool IsLowSurrogate(unichar value) {
  return value >= 0xDC00 && value <= 0xDFFF;
}

NSString *TrimIncompleteZenzSurrogateEdges(NSString *text) {
  if (text == nil) {
    return nil;
  }

  NSUInteger begin = 0;
  NSUInteger end = [text length];

  if (begin < end && IsLowSurrogate([text characterAtIndex:begin])) {
    ++begin;
  }
  if (begin < end && IsHighSurrogate([text characterAtIndex:end - 1])) {
    --end;
  }

  if (begin == 0 && end == [text length]) {
    return text;
  }
  return [text substringWithRange:NSMakeRange(begin, end - begin)];
}

}  // namespace

@implementation MozcImkInputController
#pragma mark accessors for testing
@synthesize keyCodeMap = keyCodeMap_;
@synthesize yenSignCharacter = yenSignCharacter_;
@synthesize mode = mode_;
@synthesize rendererCommand = rendererCommand_;
@synthesize replacementRange = replacementRange_;
@synthesize imkClientForTest = imkClientForTest_;
@synthesize useLiveConversionForTest = useLiveConversion_;
@synthesize useZenzContextAcquisitionForTest = useZenzContextAcquisition_;
@synthesize secureEventInputStateForTest = secureEventInputStateForTest_;
- (mozc::client::ClientInterface *)mozcClient {
  return mozcClient_.get();
}
- (void)setMozcClient:(std::unique_ptr<mozc::client::ClientInterface>)newMozcClient {
  mozcClient_ = std::move(newMozcClient);
}
- (mozc::renderer::RendererInterface *)renderer {
  return mozcRenderer_.get();
}
- (void)setRenderer:(std::unique_ptr<mozc::renderer::RendererInterface>)newRenderer {
  mozcRenderer_ = std::move(newRenderer);
}

#pragma mark object init/dealloc
// Initializer designated in IMKInputController. see:
// https://developer.apple.com/documentation/inputmethodkit/imkinputcontroller?language=objc

- (id)initWithServer:(IMKServer *)server delegate:(id)delegate client:(id)inputClient {
  // If server is nil, we are in the unit test environment.
  if (server == nil) {
    self = [super init];
    imkClientForTest_ = inputClient;
  } else {
    self = [super initWithServer:server delegate:delegate client:inputClient];
    imkClientForTest_ = nil;
  }
  if (!self) {
    return self;
  }
  keyCodeMap_ = [[KeyCodeMap alloc] init];
  replacementRange_ = NSMakeRange(NSNotFound, 0);
  originalString_ = [[NSMutableString alloc] init];
  composedString_ = [[NSMutableAttributedString alloc] init];
  cursorPosition_ = -1;
  useUnspecifiedSelectionRange_ = false;
  mode_ = mozc::commands::DIRECT;
  suppressSuggestion_ = false;
  yenSignCharacter_ = mozc::config::Config::YEN_SIGN;
  hasWritingDirection_ = false;
  verticalWriting_ = false;
  liveConversionAnchorLeft_ = 0;
  hasLiveConversionAnchorLeft_ = false;
  suppressLiveConversion_ = false;
  useLiveConversion_ = false;
  useConversionStatusIndicator_ = false;
  useZenzContextAcquisition_ = false;
  zenzReconversionPrecedingLength_ = 0;
  ghostTextShown_ = false;
  hasCompositionEnd_ = false;
  secureEventInputStateForTest_ = (server == nil) ? 0 : -1;
  // Unit tests inject mock renderer/client objects immediately after
  // construction. Avoid creating production process/IPC dependencies in the
  // server == nil test environment.
  if (server != nil) {
    mozcRenderer_ = mozc::renderer::RendererClient::Create();
    continuationKeyTap_ = [[MozcContinuationKeyTap alloc] init];
    mozcClient_ = mozc::client::ClientFactory::NewClient();
  }
  lastKeyDownTime_ = 0;
  lastKeyCode_ = 0;

  // We don't check the return value of NSBundle because it fails during tests.
  [[NSBundle mainBundle] loadNibNamed:@"Config" owner:self topLevelObjects:nil];
  const bool hasRuntimeDependencies =
      server == nil || (mozcRenderer_ != nullptr && mozcClient_ != nullptr);
  if (!originalString_ || !composedString_ || !hasRuntimeDependencies) {
    self = nil;
  } else {
    DLOG(INFO) << [[NSString
        stringWithFormat:@"initWithServer: %@ %@ %@", server, delegate, inputClient] UTF8String];
    if (mozcRenderer_ && !mozcRenderer_->Activate()) {
      LOG(ERROR) << "Cannot activate renderer";
      mozcRenderer_.reset();
    }
    [self setupClientBundle:inputClient];
    if (mozcClient_) {
      [self setupCapability];
    }
    RendererCommand::ApplicationInfo *applicationInfo = rendererCommand_.mutable_application_info();
    applicationInfo->set_process_id(::getpid());
    // thread_id and receiver_handle are not used currently in Mac but
    // set some values to prevent warning.
    applicationInfo->set_thread_id(0);
    applicationInfo->set_receiver_handle(0);
  }

  return self;
}

- (void)dealloc {
  [self cancelDelayedSessionCommand];
  [ghostCaretTimer_ invalidate];
  keyCodeMap_ = nil;
  originalString_ = nil;
  composedString_ = nil;
  imkClientForTest_ = nil;
  mozcRenderer_.reset();
  mozcClient_.reset();
  DLOG(INFO) << "dealloc server";
}

- (id)client {
  if (imkClientForTest_) {
    return imkClientForTest_;
  }
  return [super client];
}

- (NSMenu *)menu {
  return menu_;
}

#pragma mark IMKStateSetting Protocol
// Currently it just ignores the following methods:
//   Modes, showPreferences, valueForTag
// They are described at
// https://developer.apple.com/documentation/inputmethodkit/imkstatesetting?language=objc

- (void)activateServer:(id)sender {
  if (imkClientForTest_) {
    return;
  }
  [super activateServer:sender];
  [self setupClientBundle:sender];
  if (rendererCommand_.visible() && mozcRenderer_) {
    mozcRenderer_->ExecCommand(rendererCommand_);
  }
  [self handleConfig];

  // Sets this controller as the active controller to receive messages from the renderer process.
  [gRendererReceiver setCurrentController:self];

  std::string window_name, window_owner;
  if (mozc::MacUtil::GetFrontmostWindowNameAndOwner(&window_name, &window_owner)) {
    DLOG(INFO) << "frontmost window name: \"" << window_name << "\" " << "owner: \"" << window_owner
               << "\"";
    suppressSuggestion_ = mozc::MacUtil::IsSuppressSuggestionWindow(window_name, window_owner);
  }

  DLOG(INFO) << kProductNameInEnglish << " client (" << self << "): activated for " << sender;
  DLOG(INFO) << "sender bundleID: " << clientBundle_;
}

- (void)deactivateServer:(id)sender {
  if (imkClientForTest_) {
    return;
  }

  [self cancelDelayedSessionCommand];
  [self hideGhostText];

  RendererCommand clearCommand;
  clearCommand.set_type(RendererCommand::UPDATE);
  clearCommand.set_visible(false);
  clearCommand.clear_output();
  if (mozcRenderer_) {
    mozcRenderer_->ExecCommand(clearCommand);
  }
  DLOG(INFO) << kProductNameInEnglish << " client (" << self << "): deactivated";
  DLOG(INFO) << "sender bundleID: " << clientBundle_;
  [super deactivateServer:sender];
}

- (NSUInteger)recognizedEvents:(id)sender {
  // Because we want to handle single Shift key pressing later, now I
  // turned on NSFlagsChanged also.
  return NSEventMaskKeyDown | NSEventMaskFlagsChanged;
}

// This method is called when a user changes the input mode.
- (void)setValue:(id)value forTag:(long)tag client:(id)sender {
  if (imkClientForTest_) {
    return;
  }

  CompositionMode new_mode = [value isKindOfClass:[NSString class]]
                                 ? GetCompositionMode([value UTF8String])
                                 : mozc::commands::DIRECT;
  if (new_mode == mozc::commands::HALF_ASCII && [composedString_ length] == 0) {
    new_mode = mozc::commands::DIRECT;
  }

  [self switchMode:new_mode client:sender];
  [self handleConfig];
  [super setValue:value forTag:tag client:sender];
}

#pragma mark internal methods

- (void)handleConfig {
  // Get the config and set client-side behaviors
  Config config;
  if (!mozcClient_->GetConfig(&config)) {
    LOG(ERROR) << "Cannot obtain the current config";
    return;
  }

  InputMode input_mode = ASCII;
  if (config.preedit_method() == Config::KANA) {
    input_mode = KANA;
  }
  [keyCodeMap_ setInputMode:input_mode];
  yenSignCharacter_ = config.yen_sign_character();
  useLiveConversion_ =
      config.use_live_conversion() && !suppressLiveConversion_;
  // The input panel is shown for every composition and is placed under the
  // whole of it, so the renderer always gets the composition's bounds. Whether
  // the state tag is in the panel is the renderer's decision
  // (renderer::ApplyInputPanelDesign).
  useConversionStatusIndicator_ = true;
  // Avoid an extra TEST_SEND_KEY round trip for ordinary Mozc input. Zenz
  // also checks on Space when live conversion is off, so only its own setting
  // decides.
  useZenzContextAcquisition_ = config.use_zenz_live_correction();
  // A reconversion has no TEST_SEND_KEY round trip; the same rule as the
  // server's request for a key decides the length.
  zenzReconversionPrecedingLength_ = mozc::session::GetZenzPrecedingTextRequestLength(
      config, mozc::commands::Context::NORMAL, /*may_snapshot_client_context=*/true);

  if (config.use_japanese_layout()) {
    // Apple does not have "Japanese" layout actually -- here sets
    // "US" layout, which means US-ASCII layout or JIS layout
    // depending on which type of keyboard is actually connected.
    [[self client] overrideKeyboardWithKeyboardNamed:@"com.apple.keylayout.US"];
  }
}

- (void)setupClientBundle:(id)sender {
  NSString *bundleIdentifier = [sender bundleIdentifier];
  if (bundleIdentifier != nil && [bundleIdentifier length] > 0) {
    clientBundle_.assign([bundleIdentifier UTF8String]);
  }
}

- (void)setupCapability {
  Capability capability;
  // InputMethodKit creates one controller per client input session. Bind
  // this policy at capability setup, before the client creates its session.
  suppressLiveConversion_ = ShouldSuppressLiveConversion(clientBundle_);
  capability.set_suppress_live_conversion(suppressLiveConversion_);

  if (CanSelectedRange(clientBundle_)) {
    capability.set_text_deletion(Capability::DELETE_PRECEDING_TEXT);
  } else {
    capability.set_text_deletion(Capability::NO_TEXT_DELETION_CAPABILITY);
  }

  mozcClient_->set_client_capability(capability);
}

// Mode changes to direct and clean up the status.
- (void)switchModeToDirect:(id)sender {
  mode_ = mozc::commands::DIRECT;
  DLOG(INFO) << "Mode switch: HIRAGANA, KATAKANA, etc. -> DIRECT";
  KeyEvent keyEvent;
  Output output;
  keyEvent.set_special_key(mozc::commands::KeyEvent::OFF);
  mozcClient_->SendKey(keyEvent, &output);
  if (output.has_result()) {
    [self commitText:output.result().value().c_str() client:sender];
  }
  if ([composedString_ length] > 0) {
    [self updateComposedString:nullptr];
    [self clearCandidates];
  }
}

- (void)switchMode:(CompositionMode)new_mode client:(id)sender {
  if (mode_ == new_mode) {
    return;
  }

  if (new_mode == mozc::commands::DIRECT) {
    // Turn off the IME and commit the composing text.
    DLOG(INFO) << "Mode switch: HIRAGANA, KATAKANA, etc. -> DIRECT";
    KeyEvent keyEvent;
    Output output;
    keyEvent.set_special_key(mozc::commands::KeyEvent::OFF);
    mozcClient_->SendKey(keyEvent, &output);
    if (output.has_result()) {
      [self commitText:output.result().value().c_str() client:sender];
    }
    if ([composedString_ length] > 0) {
      [self updateComposedString:nullptr];
      [self clearCandidates];
    }
    mode_ = mozc::commands::DIRECT;
    return;
  }

  if (mode_ == mozc::commands::DIRECT) {
    // Turn on the IME as the mode is changed from DIRECT to an active mode.
    DLOG(INFO) << "Mode switch: DIRECT -> HIRAGANA, KATAKANA, etc.";
    KeyEvent keyEvent;
    Output output;
    keyEvent.set_special_key(mozc::commands::KeyEvent::ON);
    mozcClient_->SendKey(keyEvent, &output);
  }

  // Switch composition mode.
  DLOG(INFO) << "Switch composition mode.";
  SessionCommand command;
  command.set_type(mozc::commands::SessionCommand::SWITCH_COMPOSITION_MODE);
  command.set_composition_mode(new_mode);
  Output output;
  mozcClient_->SendCommand(command, &output);
  mode_ = new_mode;
}

- (void)switchDisplayMode {
  if (!CanDisplayModeSwitch(clientBundle_)) {
    return;
  }

  absl::string_view mode_id = GetModeId(mode_);
  [[self client] selectInputMode:[NSString stringWithUTF8String:mode_id.data()]];
}

- (void)commitText:(const char *)text client:(id)sender {
  if (text == nullptr) {
    return;
  }

  [sender insertText:[NSString stringWithUTF8String:text] replacementRange:replacementRange_];
  replacementRange_ = NSMakeRange(NSNotFound, 0);
}

- (void)launchWordRegisterTool:(id)client {
  ::setenv(mozc::kWordRegisterEnvironmentName, "", 1);
  if (CanSelectedRange(clientBundle_)) {
    NSRange selectedRange = [client selectedRange];
    if (selectedRange.location != NSNotFound && selectedRange.length != NSNotFound &&
        selectedRange.length > 0) {
      NSString *text = [[client attributedSubstringFromRange:selectedRange] string];
      if (text != nil) {
        ::setenv(mozc::kWordRegisterEnvironmentName, [text UTF8String], 1);
      }
    }
  }
  MacProcess::LaunchMozcTool("word_register_dialog");
}

- (void)invokeReconvert:(const SessionCommand *)command client:(id)sender {
  if (!CanSelectedRange(clientBundle_)) {
    return;
  }

  NSRange selectedRange = [sender selectedRange];
  if (selectedRange.location == NSNotFound || selectedRange.length == NSNotFound) {
    // the application does not support reconversion.
    return;
  }

  DLOG(INFO) << selectedRange.location << ", " << selectedRange.length;
  SessionCommand sending_command;
  Output output;
  sending_command = *command;

  if (selectedRange.length == 0) {
    // Currently no range is selected for reconversion.  Tries to
    // invoke UNDO instead.
    [self invokeUndo:sender];
    return;
  }

  if (!sending_command.has_text()) {
    NSString *text = [[sender attributedSubstringFromRange:selectedRange] string];
    if (!text) {
      return;
    }
    sending_command.set_text([text UTF8String]);
  }

  // The text before the selection goes with the reconversion, so neither
  // Mozc nor Zenz reads the text from where the user typed last.  The same
  // privacy rules and limits as for a key apply.
  mozc::commands::Context context;
  if ([self isSecureEventInputEnabledForContext]) {
    context.set_input_field_type(mozc::commands::Context::PASSWORD);
  } else if (CanSurroundingText(clientBundle_)) {
    [self fillSurroundingContext:&context client:sender];
    if (zenzReconversionPrecedingLength_ > 0) {
      [self fillZenzPrecedingContext:&context
                              client:sender
                     precedingLength:zenzReconversionPrecedingLength_];
    }
  }

  if (mozcClient_->SendCommandWithContext(sending_command, context, &output)) {
    replacementRange_ = selectedRange;
    [self processOutput:&output client:sender];
  }
}

- (void)invokeUndo:(id)sender {
  if (!CanSelectedRange(clientBundle_)) {
    return;
  }

  NSRange selectedRange = [sender selectedRange];
  if (selectedRange.location == NSNotFound || selectedRange.length == NSNotFound ||
      // Some applications such like iTunes does not return NSNotFound
      // range but (0, 0).  However, the range starting with negative
      // location has to be invalid, then we can reject such apps.
      selectedRange.location == 0) {
    return;
  }

  DLOG(INFO) << selectedRange.location << ", " << selectedRange.length;
  SessionCommand command;
  Output output;
  command.set_type(SessionCommand::UNDO);
  if (mozcClient_->SendCommand(command, &output)) {
    [self processOutput:&output client:sender];
  }
}

- (void)processOutput:(const mozc::commands::Output *)output client:(id)sender {
  if (output == nullptr) {
    return;
  }
  if (!output->consumed()) {
    return;
  }

  DLOG(INFO) << output->Utf8DebugString();
  if (output->has_url()) {
    NSString *url = [NSString stringWithUTF8String:output->url().c_str()];
    [self openLink:[NSURL URLWithString:url]];
  }

  if (output->has_result()) {
    [self commitText:output->result().value().c_str() client:sender];
  }

  // Handles deletion range.  We do not even handle it for some
  // applications to prevent application crashes.
  if (output->has_deletion_range() && CanSelectedRange(clientBundle_)) {
    if ([composedString_ length] == 0 && replacementRange_.location == NSNotFound) {
      NSRange selectedRange = [sender selectedRange];
      const mozc::commands::DeletionRange &deletion_range = output->deletion_range();
      if (selectedRange.location != NSNotFound || selectedRange.length != NSNotFound ||
          selectedRange.location + deletion_range.offset() > 0) {
        // The offset is a negative value.  See protocol/commands.proto for
        // the details.
        selectedRange.location += deletion_range.offset();
        selectedRange.length += deletion_range.length();
        replacementRange_ = selectedRange;
      }
    } else {
      // We have to consider the case that there is already
      // composition and/or we already set the position of the
      // composition by replacementRange_.  We do nothing here at this
      // time because we already found that it will involve several
      // buggy behaviors with Carbon apps and MS Office.
      // TODO(mukai): find the right behavior.
    }
  }

  [self updateComposedString:&(output->preedit())
                liveConversion:output->live_conversion()];
  [self updateCandidates:output];

  [NSObject cancelPreviousPerformRequestsWithTarget:self
                                           selector:@selector(delayedMeasureEndOfComposition)
                                             object:nil];
  if (output->has_result() && composedString_.length == 0 && output->has_zenz_continuation()) {
    [self showGhostText:[NSString stringWithUTF8String:output->zenz_continuation().c_str()]
                  after:[NSString stringWithUTF8String:output->result().value().c_str()]];
  } else if (composedString_.length &&
             (output->live_conversion() ||
              (useZenzContextAcquisition_ && !useLiveConversion_))) {
    // A continuation is offered after a live conversion, and with live
    // conversion off after Space's conversion. In the next event loop, as for
    // the candidates.
    [self performSelector:@selector(delayedMeasureEndOfComposition) withObject:nil afterDelay:0];
  } else {
    hasCompositionEnd_ = false;
    compositionEndText_ = nil;
  }

  if (output->has_mode()) {
    CompositionMode new_mode = output->mode();
    // Do not allow HALF_ASCII with empty composition.  This should be
    // handled in the converter, but just in case.
    if (new_mode == mozc::commands::HALF_ASCII &&
        (!output->has_preedit() || output->preedit().segment_size() == 0)) {
      new_mode = mozc::commands::DIRECT;
      [self switchMode:new_mode client:sender];
    }
    if (new_mode != mode_) {
      mode_ = new_mode;
      [self switchDisplayMode];
    }
  }

  if (output->has_launch_tool_mode()) {
    switch (output->launch_tool_mode()) {
      case mozc::commands::Output::CONFIG_DIALOG:
        MacProcess::LaunchMozcTool("config_dialog");
        break;
      case mozc::commands::Output::DICTIONARY_TOOL:
        MacProcess::LaunchMozcTool("dictionary_tool");
        break;
      case mozc::commands::Output::WORD_REGISTER_DIALOG:
        [self launchWordRegisterTool:sender];
        break;
      default:
        // do nothing
        break;
    }
  }

  // Handle callbacks.
  if (output->has_callback() && output->callback().has_session_command()) {
    const Output::Callback &callback = output->callback();
    const SessionCommand &callback_command = callback.session_command();
    if (callback.has_delay_millisec() && callback.delay_millisec() > 0) {
      [self cancelDelayedSessionCommand];
      delayedSessionCommand_ = std::make_unique<SessionCommand>(callback_command);
      delayedSessionCommandClient_ = sender;
      const NSTimeInterval delay =
          static_cast<NSTimeInterval>(callback.delay_millisec()) / 1000.0;
      delayedSessionCommandTimer_ =
          [NSTimer scheduledTimerWithTimeInterval:delay
                                           target:self
                                         selector:@selector(delayedInvokeSessionCommandFromTimer:)
                                         userInfo:nil
                                          repeats:NO];
    } else {
      [self dispatchSessionCommand:&callback_command client:sender];
    }
  }
}

- (void)cancelDelayedSessionCommand {
  [delayedSessionCommandTimer_ invalidate];
  delayedSessionCommandTimer_ = nil;
  delayedSessionCommand_.reset();
  delayedSessionCommandClient_ = nil;
}

- (void)delayedInvokeSessionCommandFromTimer:(NSTimer *)timer {
  if (timer != delayedSessionCommandTimer_) {
    return;
  }
  if (!delayedSessionCommand_) {
    return;
  }

  SessionCommand command = *delayedSessionCommand_;
  id sender = delayedSessionCommandClient_;
  [self cancelDelayedSessionCommand];
  [self dispatchSessionCommand:&command client:sender];
}

- (void)dispatchSessionCommand:(const SessionCommand *)command client:(id)sender {
  if (command->type() == SessionCommand::CONVERT_REVERSE) {
    [self invokeReconvert:command client:sender];
  } else if (command->type() == SessionCommand::UNDO) {
    [self invokeUndo:sender];
  } else {
    Output output_for_callback;
    if (mozcClient_->SendCommand(*command, &output_for_callback)) {
      [self processOutput:&output_for_callback client:sender];
    }
  }
}

#pragma mark Mozc Server methods

#pragma mark IMKServerInput Protocol
// Currently MozcImkInputController uses handleEvent:client:
// method to handle key events.  It does not support inputText:client:
// nor inputText:key:modifiers:client:.
// Because MozcImkInputController does not use IMKCandidates,
// the following methods are not needed to implement:
//   candidates
//
// The meaning of these methods are described at:
// https://developer.apple.com/documentation/inputmethodkit/imkserverinput?language=objc

- (id)originalString:(id)sender {
  return originalString_;
}

- (void)updateComposedString:(const Preedit *)preedit {
  [self updateComposedString:preedit liveConversion:false];
}

- (void)updateComposedString:(const Preedit *)preedit
              liveConversion:(bool)live_conversion {
  // If the last and the current composed string length is 0,
  // we don't update the composition.
  if (([composedString_ length] == 0) &&
      ((preedit == nullptr || preedit->segment_size() == 0))) {
    // No composition owns the cached writing direction at this point.  Clear
    // it even though there is no marked-text update to send to the client.
    [self resetWritingDirection];
    return;
  }

  [composedString_ deleteCharactersInRange:NSMakeRange(0, [composedString_ length])];
  cursorPosition_ = -1;
  useUnspecifiedSelectionRange_ = false;
  if (preedit != nullptr) {
    // The thick line has the color of the text, the thin one a lighter gray.
    NSDictionary *highlightAttributes = WithUnderlineColor(
        [self markForStyle:kTSMHiliteSelectedConvertedText atRange:NSMakeRange(NSNotFound, 0)],
        NSColor.textColor);
    NSDictionary *underlineAttributes = WithUnderlineColor(
        [self markForStyle:kTSMHiliteConvertedText atRange:NSMakeRange(NSNotFound, 0)],
        NSColor.tertiaryLabelColor);

    for (size_t i = 0; i < preedit->segment_size(); ++i) {
      const Preedit::Segment &seg = preedit->segment(static_cast<int32_t>(i));
      // Live conversion shows a thin underline under the whole text, so that
      // it is not taken for committed text. The thick one is for the part
      // the next key changes (a focused segment or prediction).
      NSDictionary *attributes =
          (!live_conversion && seg.annotation() == Preedit::Segment::HIGHLIGHT)
              ? highlightAttributes
              : underlineAttributes;
      NSString *seg_string = [NSString stringWithUTF8String:seg.value().c_str()];
      NSAttributedString *seg_attributed_string =
          [[NSAttributedString alloc] initWithString:seg_string attributes:attributes];
      [composedString_ appendAttributedString:seg_attributed_string];
    }

    if (live_conversion && [composedString_ length] > 0) {
      // Live conversion is a conversion preview, not a focused-clause
      // selection.  Leaving the selection unspecified lets AppKit keep its
      // native insertion caret instead of showing Mozc's focused-clause
      // boundary as the caret.
      useUnspecifiedSelectionRange_ = true;
    } else {
      cursorPosition_ = static_cast<int>(
          CodePointOffsetToUtf16Offset([composedString_ string], preedit->cursor()));
    }
  }
  if ([composedString_ length] == 0) {
    [originalString_ setString:@""];
    replacementRange_ = NSMakeRange(NSNotFound, 0);
    [self resetWritingDirection];
  }

  // Update the composed string of the client applications.
  [[self client] setMarkedText:composedString_
                selectionRange:[self selectionRange]
              replacementRange:replacementRange_];
  // The marked text now stands where replacementRange_ was (a reconverted
  // selection, a deletion range): later updates and the commit replace the
  // marked text itself, whatever its length has become.
  if ([composedString_ length] > 0) {
    replacementRange_ = NSMakeRange(NSNotFound, 0);
  }
}

- (void)commitComposition:(id)sender {
  if ([composedString_ length] == 0) {
    DLOG(INFO) << "Nothing is committed.";
    return;
  }
  SessionCommand command;
  Output output;
  command.set_type(SessionCommand::SUBMIT);
  // The converter commits what it would show: while Zenz checks the live
  // text, the checked text, as Enter does. Without an answer, what is shown.
  if (mozcClient_->SendCommand(command, &output) && output.has_result()) {
    [self commitText:output.result().value().c_str() client:sender];
  } else {
    [self commitText:[[composedString_ string] UTF8String] client:sender];
  }
  [self clearCandidates];
  [self updateComposedString:nullptr];
}

- (id)composedString:(id)sender {
  return composedString_;
}


// Remembers where the composition ends on the screen: the caret is there
// once it is committed. Asked while it is composed, as for the candidates and
// the ruby: every client tells where its marked text is, but what they tell
// about a caret with nothing marked differs (Zed: no rectangle).
- (BOOL)measureEndOfComposition:(NSString *)composition {
  hasCompositionEnd_ = false;
  compositionEndText_ = nil;
  if (!composition.length || composition.length > INT32_MAX) return NO;
  const NSRange last = [composition rangeOfComposedCharacterSequenceAtIndex:composition.length - 1];
  // The client tells where a character begins, not how wide it is. The last
  // one is as wide as the step between two characters next to each other on
  // one line: itself and the one before it, or else the two before it (it
  // may be the first of its line).
  constexpr int kNeighbours = 3;
  NSRect lines[kNeighbours] = {};
  NSValue *baselines[kNeighbours] = {};
  double width = 0;
  @try {
    id client = [self client];
    NSUInteger at = last.location;
    for (int i = 0; i < kNeighbours; ++i) {
      baselines[i] = [client attributesForCharacterIndex:static_cast<int>(at)
                                     lineHeightRectangle:&lines[i]][@"IMKBaseline"];
      if (!baselines[i]) break;
      if (i > 0) {
        const NSPoint from = baselines[i].pointValue, to = baselines[i - 1].pointValue;
        const double advance = to.x - from.x;
        if (from.y == to.y && advance >= 1 && advance <= 2 * NSHeight(lines[0])) {
          width = advance;
          break;
        }
      }
      if (at == 0) break;
      at = [composition rangeOfComposedCharacterSequenceAtIndex:at - 1].location;
    }
  } @catch (NSException *exception) {
    DLOG(WARNING) << "Cannot obtain the composition's IMK geometry";
    return NO;
  }
  if (!baselines[0]) return NO;
  const NSPoint point = baselines[0].pointValue;
  const double height = NSHeight(lines[0]);
  if (!std::isfinite(point.x) || !std::isfinite(point.y) || !std::isfinite(height) ||
      height < kMinLineHeight) {
    return NO;
  }
  // A composition of one character, or of one on each line: a character is
  // about as wide as its line is high.
  if (width == 0) width = height;
  const double left = point.x + width, top = point.y - height;
  if (left < INT32_MIN || top < INT32_MIN || left + 1 > INT32_MAX || point.y > INT32_MAX) return NO;
  compositionEnd_.set_left(std::floor(left));
  compositionEnd_.set_top(std::floor(top));
  compositionEnd_.set_right(std::floor(left) + 1);
  compositionEnd_.set_bottom(std::ceil(point.y));
  compositionEndText_ = [composition copy];
  hasCompositionEnd_ = true;
  return YES;
}

- (void)delayedMeasureEndOfComposition {
  [self measureEndOfComposition:[composedString_ string]];
}

// The client's selection when it is a caret: NO for a selected text, and
// when the client does not tell.
- (BOOL)caretSelection:(NSRange *)selection {
  if (!CanSelectedRange(clientBundle_)) return NO;
  @try {
    *selection = [[self client] selectedRange];
  } @catch (NSException *exception) {
    return NO;
  }
  return selection->location != NSNotFound && selection->length == 0;
}

// Offers |text| after |committed|, at the place remembered for it.
- (void)showGhostText:(NSString *)text after:(NSString *)committed {
  [self hideGhostText];
  const bool measured = hasCompositionEnd_ && [compositionEndText_ isEqualToString:committed];
  hasCompositionEnd_ = false;
  compositionEndText_ = nil;
  if (!text.length || !measured) return;
  ghostTextShown_ = true;
  pendingGhostText_ = [text copy];
  ghostCommittedLength_ = committed.length;
  // The client's selection is that of the committed text only in the next
  // event loop, as its answers for the candidates are.
  [self performSelector:@selector(delayedShowGhostText) withObject:nil afterDelay:0];
}

- (void)delayedShowGhostText {
  NSString *text = pendingGhostText_;
  pendingGhostText_ = nil;
  ghostTextShown_ = false;
  if (!text.length) return;
  if (!mozcRenderer_ || composedString_.length || (hasWritingDirection_ && verticalWriting_) ||
      [self isSecureEventInputEnabledForContext] || ![self caretSelection:&ghostSelection_]) {
    return;
  }
  auto *ghost = rendererCommand_.mutable_ghost_text();
  ghost->set_text(text.UTF8String);
  *ghost->mutable_caret_rectangle() = compositionEnd_;
  ghostTextShown_ = true;
  rendererCommand_.set_type(RendererCommand::UPDATE);
  mozcRenderer_->ExecCommand(rendererCommand_);
  // An input method is not told when a click moves the caret, nor of a key
  // that the application takes for itself (Zed: Tab and Return). The offer
  // would stay on the screen at a place it no longer belongs to.
  __weak MozcImkInputController *weakSelf = self;
  ghostCaretTimer_ = [NSTimer scheduledTimerWithTimeInterval:kGhostCaretWatchInterval
                                                     repeats:YES
                                                       block:^(NSTimer *timer) {
                                                         [weakSelf hideGhostTextIfCaretMoved];
                                                       }];
  // Tab, too, is such a key in some applications (Zed, Terminal). Where
  // macOS allows it, it is taken before the application while this is shown.
  [continuationKeyTap_ startWithHandler:^BOOL {
    return [weakSelf takeOfferedContinuation];
  }];
}

// Whether the caret is where the shown continuation was offered. Asked by
// the selection, not by a rectangle: every client that is offered one tells
// it, also while it handles a key.
- (BOOL)isCaretWhereGhostTextWasOffered {
  NSRange selection;
  if (!rendererCommand_.has_ghost_text() || ![self caretSelection:&selection]) return NO;
  if (NSEqualRanges(selection, ghostSelection_)) return YES;
  // A terminal has the committed text only once its shell has echoed it:
  // the caret was still before that text when the continuation was shown.
  if (ghostCommittedLength_ == 0 ||
      selection.location != ghostSelection_.location + ghostCommittedLength_) {
    return NO;
  }
  ghostSelection_ = selection;
  ghostCommittedLength_ = 0;
  return YES;
}

- (void)hideGhostTextIfCaretMoved {
  if (![self isCaretWhereGhostTextWasOffered]) {
    [self hideGhostText];
  } else if (![MozcContinuationKeyTap isAllowed]) {
    // The permission was taken away meanwhile.
    [continuationKeyTap_ stop];
  }
}

// It was never part of a composition, so it goes to the document as it is.
- (void)acceptGhostTextInto:(id)client {
  NSString *text = [NSString stringWithUTF8String:rendererCommand_.ghost_text().text().c_str()];
  [self hideGhostText];
  [client insertText:text replacementRange:NSMakeRange(NSNotFound, 0)];
  [self sendContinuationFeedback:true];
}

- (BOOL)takeOfferedContinuation {
  if (!rendererCommand_.has_ghost_text() || [self isSecureEventInputEnabledForContext] ||
      ![self isCaretWhereGhostTextWasOffered]) {
    return NO;
  }
  [self acceptGhostTextInto:[self client]];
  return YES;
}

// Tells the session what became of the continuation it offered, so that it
// is offered again, or not again, after the same text.
- (void)sendContinuationFeedback:(bool)accepted {
  SessionCommand command;
  command.set_type(SessionCommand::ZENZ_CONTINUATION_FEEDBACK);
  command.set_zenz_continuation_accepted(accepted);
  Output output;
  mozcClient_->SendCommand(command, &output);
}

- (void)hideGhostText {
  [ghostCaretTimer_ invalidate];
  ghostCaretTimer_ = nil;
  [continuationKeyTap_ stop];
  if (!ghostTextShown_) return;
  ghostTextShown_ = false;
  pendingGhostText_ = nil;
  [NSObject cancelPreviousPerformRequestsWithTarget:self
                                           selector:@selector(delayedShowGhostText)
                                             object:nil];
  if (!rendererCommand_.has_ghost_text()) return;
  rendererCommand_.clear_ghost_text();
  rendererCommand_.set_type(RendererCommand::UPDATE);
  if (mozcRenderer_) mozcRenderer_->ExecCommand(rendererCommand_);
}

- (void)clearCandidates {
  hasLiveConversionAnchorLeft_ = false;
  rendererCommand_.set_type(RendererCommand::UPDATE);
  rendererCommand_.set_visible(false);
  rendererCommand_.clear_output();
  if (mozcRenderer_) {
    mozcRenderer_->ExecCommand(rendererCommand_);
  }
}

// |selecrionRange| method is defined at IMKInputController class and
// means the position of cursor actually.
- (NSRange)selectionRange {
  if (useUnspecifiedSelectionRange_) {
    return NSMakeRange(NSNotFound, 0);
  }
  if (imkClientForTest_) {
    return NSMakeRange(cursorPosition_, 0);
  }

  return (cursorPosition_ == -1)
             ? [super selectionRange]  // default behavior defined at super class
             : NSMakeRange(cursorPosition_, 0);
}

- (void)resetWritingDirection {
  hasWritingDirection_ = false;
  verticalWriting_ = false;

  if (rendererCommand_.has_application_info() &&
      rendererCommand_.application_info().has_composition_target()) {
    rendererCommand_.mutable_application_info()
        ->mutable_composition_target()
        ->clear_vertical_writing();
  }
}

- (void)updateWritingDirectionFromAttributes:(NSDictionary *)attributes {
  // IMKTextOrientationName is returned by
  // attributesForCharacterIndex:lineHeightRectangle:.  Its NSNumber value is
  // YES for horizontal layout and NO for vertical layout.
  if (hasWritingDirection_ || attributes == nil) {
    return;
  }

  id orientation = attributes[IMKTextOrientationName];
  if (![orientation isKindOfClass:[NSNumber class]]) {
    return;
  }

  hasWritingDirection_ = true;
  verticalWriting_ = ![orientation boolValue];
  rendererCommand_.mutable_application_info()
      ->mutable_composition_target()
      ->set_vertical_writing(verticalWriting_);
}

// Use the actual host line fragment for the selected surface. The candidate
// anchor is frequently at the start of another line in a long composition.
- (void)updateCorrectionRectangleForValue:(const std::string &)value {
  id client = [self client];
  NSString *word = [NSString stringWithUTF8String:value.c_str()];
  NSString *composing = [composedString_ string];
  if (!word.length || ![composing hasSuffix:word]) return;

  const NSUInteger start = composing.length - word.length;
  @try {
    if ([client respondsToSelector:@selector(firstRectForCharacterRange:actualRange:)]) {
      const NSRange marked = [client markedRange];
      if (marked.location != NSNotFound && marked.length == composing.length &&
          marked.length <= NSUIntegerMax - marked.location) {
        NSRange target = NSMakeRange(marked.location + start, word.length);
        NSRange actual = NSMakeRange(NSNotFound, 0);
        NSRect rect = [client firstRectForCharacterRange:target actualRange:&actual];
        if (actual.location == target.location && actual.length && actual.length < target.length) {
          // The word itself wraps. Point at its last visible fragment so the
          // panel below the line cannot cover the remainder of the word.
          const NSRange last = [word rangeOfComposedCharacterSequenceAtIndex:word.length - 1];
          target = NSMakeRange(target.location + last.location, last.length);
          actual = NSMakeRange(NSNotFound, 0);
          rect = [client firstRectForCharacterRange:target actualRange:&actual];
        }
        NSScreen *primary = NSScreen.screens.firstObject;
        if (primary && NSEqualRanges(target, actual) && !NSIsEmptyRect(rect)) {
          const double screen_top = NSMaxY(primary.frame);
          const double x = NSMinX(rect), y = screen_top - NSMaxY(rect);
          const double right = NSMaxX(rect), bottom = screen_top - NSMinY(rect);
          if (x >= INT32_MIN && y >= INT32_MIN && right <= INT32_MAX && bottom <= INT32_MAX &&
              x < right && y < bottom) {
            auto *box = rendererCommand_.mutable_correction_rectangle();
            box->set_left(std::floor(x));
            box->set_top(std::floor(y));
            box->set_right(std::ceil(right));
            box->set_bottom(std::ceil(bottom));
            return;
          }
        }
      }
    }
  } @catch (NSException *exception) {
    // Some IMK clients expose only the character-index geometry API.
  } @
  try {
    const NSRange last = [word rangeOfComposedCharacterSequenceAtIndex:word.length - 1];
    if (start + last.location > INT32_MAX) return;
    NSRect line = NSZeroRect;
    NSDictionary *attributes =
        [client attributesForCharacterIndex:static_cast<int>(start + last.location)
                        lineHeightRectangle:&line];
    NSValue *baseline = attributes[@"IMKBaseline"];
    if (!baseline || NSIsEmptyRect(line)) return;
    const NSPoint point = baseline.pointValue;
    if (!std::isfinite(point.x) || !std::isfinite(point.y) || !std::isfinite(NSWidth(line)) ||
        !std::isfinite(NSHeight(line)) || point.x < INT32_MIN ||
        point.x + NSWidth(line) > INT32_MAX || point.y - NSHeight(line) < INT32_MIN ||
        point.y > INT32_MAX)
      return;
    SetRendererRectangle(line, point, rendererCommand_.mutable_correction_rectangle());
  } @catch (NSException *exception) {
    DLOG(WARNING) << "Cannot obtain the correction's IMK geometry";
  }
}

- (void)delayedUpdateCandidates {
  if (!mozcRenderer_) {
    return;
  }

  rendererCommand_.clear_correction_rectangle();
  if (!rendererCommand_.has_output() ||
      !ShouldDisplayRendererForOutput(rendererCommand_.output(),
                                      useConversionStatusIndicator_)) {
    hasLiveConversionAnchorLeft_ = false;
    rendererCommand_.set_visible(false);
    mozcRenderer_->ExecCommand(rendererCommand_);
    return;
  }

  if (!HasLiveConversionReading(rendererCommand_.output())) {
    hasLiveConversionAnchorLeft_ = false;
  }

  // The candidate window position is not recalculated if the
  // candidate already appears on the screen.  Therefore, if a user
  // moves client application window by mouse, candidate window won't
  // follow the move of window.  This is done because:
  //  - some applications like Emacs or Google Chrome don't return the
  //    cursor position correctly.  The candidate window moves
  //    frequently with those application, which irritates users.
  //  - Kotoeri does this too.
  if (!ShouldRecalculateRendererPosition(rendererCommand_,
                                         useConversionStatusIndicator_)) {
    // Call ExecCommand anyway to update other information like candidate words.
    mozcRenderer_->ExecCommand(rendererCommand_);
    return;
  }

  rendererCommand_.set_visible(true);
  rendererCommand_.clear_conversion_status_preedit_bounds();

  NSRect preeditRect = NSZeroRect;
  const Output &output = rendererCommand_.output();
  const int32_t position = GetRendererAnchorPosition(output);

  // Some applications throw an exception from
  // attributesForCharacterIndex:lineHeightRectangle:.
  DLOG(INFO) << "attributesForCharacterIndex: " << position;
  @try {
    NSDictionary *clientData =
        [[self client] attributesForCharacterIndex:position
                              lineHeightRectangle:&preeditRect];
    [self updateWritingDirectionFromAttributes:clientData];

    // IMKBaseline is the left-bottom coordinate of the requested character.
    const NSPoint baseline = [clientData[@"IMKBaseline"] pointValue];

    int candidate_left = baseline.x;
    if (HasLiveConversionReading(output)) {
      if (!hasLiveConversionAnchorLeft_) {
        liveConversionAnchorLeft_ = baseline.x;
        hasLiveConversionAnchorLeft_ = true;
      }
      candidate_left = liveConversionAnchorLeft_;
    }

    SetRendererRectangle(
        preeditRect, NSMakePoint(candidate_left, baseline.y),
        rendererCommand_.mutable_preedit_rectangle());

    rendererCommand_.clear_conversion_status_preedit_bounds();
    // A character-specific line-height rectangle is NOT the entire preedit.
    // Ask for line fragments of the marked range, keeping the established
    // candidate anchor untouched. Some IMK hosts do not implement reliable
    // full-range geometry, so failure is an optional-data path.
    if (useConversionStatusIndicator_ && output.has_preedit() &&
        [composedString_ length] > 0) {
      @try {
        const NSRange marked = [[self client] markedRange];
        const NSUInteger length = [composedString_ length];
        if (marked.location != NSNotFound && marked.length == length &&
            marked.location <= NSUIntegerMax - marked.length &&
            length <= 1024 && position >= 0 &&
            static_cast<NSUInteger>(position) < length) {
          const NSUInteger end = NSMaxRange(marked);
          const NSRange anchor_range = NSMakeRange(
              marked.location + static_cast<NSUInteger>(position), 1);
          NSRect reference = [[self client]
              firstRectForCharacterRange:anchor_range actualRange:nullptr];
          reference = NSRectFromCGRect(
              CGRectStandardize(NSRectToCGRect(reference)));
          if (!NSIsEmptyRect(reference)) {
            NSRect total = NSZeroRect;
            NSUInteger cursor = marked.location;
            bool complete = false;
            // Bounded by line fragments, not characters, on ordinary hosts.
            for (int fragment = 0; fragment < 64 && cursor < end;
                 ++fragment) {
              NSRange actual = NSMakeRange(NSNotFound, 0);
              NSRect part = [[self client]
                  firstRectForCharacterRange:NSMakeRange(cursor, end - cursor)
                  actualRange:&actual];
              part = NSRectFromCGRect(
                  CGRectStandardize(NSRectToCGRect(part)));
              if (NSIsEmptyRect(part) || actual.location == NSNotFound ||
                  actual.length == 0 || actual.location > cursor ||
                  NSMaxRange(actual) <= cursor || NSMaxRange(actual) > end) {
                break;
              }
              total = cursor == marked.location ? part : NSUnionRect(total, part);
              cursor = NSMaxRange(actual);
              complete = cursor == end;
            }
            if (complete && std::isfinite(NSMinX(total)) &&
                std::isfinite(NSMaxX(total)) &&
                std::isfinite(NSMinY(total)) &&
                std::isfinite(NSMaxY(total)) &&
                std::isfinite(NSMinX(reference)) &&
                std::isfinite(NSMaxY(reference))) {
              // Use the anchor to translate and invert the Cocoa Y-axis into
              // the same legacy host coordinates as preedit_rectangle.
              const auto& anchor = rendererCommand_.preedit_rectangle();
              const double x0 = baseline.x - NSMinX(reference);
              const double y0 = anchor.top() + NSMaxY(reference);
              const double left = x0 + NSMinX(total);
              const double right = x0 + NSMaxX(total);
              const double top = y0 - NSMaxY(total);
              const double bottom = y0 - NSMinY(total);
              if (left < right && top < bottom &&
                  left >= std::numeric_limits<int32_t>::min() &&
                  right <= std::numeric_limits<int32_t>::max() &&
                  top >= std::numeric_limits<int32_t>::min() &&
                  bottom <= std::numeric_limits<int32_t>::max()) {
                auto* box = rendererCommand_
                    .mutable_conversion_status_preedit_bounds();
                box->set_left(static_cast<int32_t>(std::floor(left)));
                box->set_top(static_cast<int32_t>(std::floor(top)));
                box->set_right(static_cast<int32_t>(std::ceil(right)));
                box->set_bottom(static_cast<int32_t>(std::ceil(bottom)));
              }
            }
          }
        }
      } @catch (NSException *exception) {
        // The main renderer command and its anchor remain usable.
        DLOG(WARNING) << "Cannot obtain complete IMK preedit bounds: "
                      << [[exception name] UTF8String];
      }
    }

    if (const auto *correction = mozc::renderer::mac::ActiveLiveCorrection(output)) {
      [self updateCorrectionRectangleForValue:correction->value()];
    }

    rendererCommand_.clear_ruby_preedit_rectangle();

    if (HasLiveConversionReading(output)) {
      if (position == 0) {
        rendererCommand_.mutable_ruby_preedit_rectangle()->CopyFrom(
            rendererCommand_.preedit_rectangle());
      } else {
        // A passive suggestion may be anchored partway through the
        // composition. Ruby represents the reading of the entire preedit and
        // therefore needs the geometry of character index zero.
        NSRect rubyPreeditRect = NSZeroRect;
        NSDictionary *rubyClientData =
            [[self client] attributesForCharacterIndex:0
                                  lineHeightRectangle:&rubyPreeditRect];
        [self updateWritingDirectionFromAttributes:rubyClientData];
        const NSPoint rubyBaseline =
            [rubyClientData[@"IMKBaseline"] pointValue];

        SetRendererRectangle(
            rubyPreeditRect, rubyBaseline,
            rendererCommand_.mutable_ruby_preedit_rectangle());
      }
    }

  } @catch (NSException *exception) {
    LOG(ERROR) << "Exception from [" << clientBundle_ << "] " << [[exception name] UTF8String]
               << "," << [[exception reason] UTF8String];
  }

  mozcRenderer_->ExecCommand(rendererCommand_);
}

- (void)updateCandidates:(const Output *)output {
  if (output == nullptr) {
    [self clearCandidates];
    return;
  }

  const bool suppress_candidate_window =
      ShouldSuppressCandidateWindowForLiveConversion(
          *output, useLiveConversion_);
  if (suppress_candidate_window &&
      !output->pre_live_conversion_reading()) {
    [self clearCandidates];
    return;
  }

  rendererCommand_.set_type(RendererCommand::UPDATE);
  *rendererCommand_.mutable_output() = *output;
  if (suppress_candidate_window) {
    // Keep the pre-live reading output, but preserve the existing behavior of
    // suppressing the unfocused ordinary suggestion while live conversion is
    // enabled.
    rendererCommand_.mutable_output()->clear_candidate_window();
  }

  // Runs delayedUpdateCandidates in the next event loop.
  // This is because some applications like Google Docs with Chrome returns
  // incorrect cursor position if we call attributesForCharacterIndex here.
  [self performSelector:@selector(delayedUpdateCandidates) withObject:nil afterDelay:0];
}

- (void)openLink:(NSURL *)url {
  // Open a link specified by |url|.  Any opening link behavior should
  // call this method because it checks the capability of application.
  // On some application like login window of screensaver, opening
  // link behavior should not happen because it can cause some
  // security issues.
  if (CanOpenLink(clientBundle_)) {
    [[NSWorkspace sharedWorkspace] openURL:url];
  }
}

- (BOOL)fillSurroundingContext:(mozc::commands::Context *)context client:(id<IMKTextInput>)client {
  NSInteger totalLength = [client length];
  if (totalLength == 0 || totalLength == NSNotFound ||
      totalLength > kGenericSurroundingTextClientLengthLimit) {
    return false;
  }
  NSRange selectedRange = [client selectedRange];
  if (selectedRange.location == NSNotFound || selectedRange.length == NSNotFound) {
    return false;
  }
  NSRange precedingRange = NSMakeRange(0, selectedRange.location);
  if (selectedRange.location > kMaxSurroundingLength) {
    precedingRange =
        NSMakeRange(selectedRange.location - kMaxSurroundingLength, kMaxSurroundingLength);
  }
  // As the Zenz reader: a client that throws gives no context.
  @try {
    NSString *precedingString = [[client attributedSubstringFromRange:precedingRange] string];
    const char *utf8 = precedingString == nil ? nullptr : [precedingString UTF8String];
    if (utf8 != nullptr) {
      context->set_preceding_text(utf8);
      DLOG(INFO) << "preceding_text: \"" << context->preceding_text() << "\"";
    }
  } @catch (NSException *exception) {
    LOG(ERROR) << "Exception while acquiring surrounding context from ["
               << clientBundle_ << "]: " << [[exception reason] UTF8String];
    context->clear_preceding_text();
    return false;
  }
  return true;
}

- (BOOL)fillZenzPrecedingContext:(mozc::commands::Context *)context
                          client:(id<IMKTextInput>)client
                 precedingLength:(uint32_t)precedingLength {
  if (context == nullptr || client == nil) {
    return false;
  }
  if (precedingLength == 0) {
    return true;
  }

  const NSUInteger totalLength = [client length];
  if (totalLength == NSNotFound) {
    return false;
  }
  const NSRange selectedRange = [client selectedRange];
  if (selectedRange.location == NSNotFound ||
      selectedRange.length == NSNotFound) {
    return false;
  }

  const std::optional<mozc::mac::ZenzContextNativeRange> range =
      mozc::mac::GetZenzPrecedingNativeRange(
          static_cast<size_t>(totalLength),
          static_cast<size_t>(selectedRange.location),
          static_cast<size_t>(selectedRange.length), precedingLength);
  if (!range.has_value()) {
    return false;
  }
  // The generic text already covers the request.
  if (context->has_preceding_text() &&
      mozc::Util::CharsLen(context->preceding_text()) >= precedingLength) {
    context->set_zenz_preceding_text(mozc::mac::TakeTrailingZenzContextCharacters(
        context->preceding_text(), precedingLength));
    return true;
  }

  if (range->length == 0) {
    context->set_zenz_preceding_text("");
    return true;
  }

  @try {
    NSString *nativeText =
        [[client attributedSubstringFromRange:NSMakeRange(
                     static_cast<NSUInteger>(range->location),
                     static_cast<NSUInteger>(range->length))] string];
    nativeText = TrimIncompleteZenzSurrogateEdges(nativeText);
    const char *utf8 = nativeText == nil ? nullptr : [nativeText UTF8String];
    if (utf8 == nullptr) {
      return false;
    }
    context->set_zenz_preceding_text(
        mozc::mac::TakeTrailingZenzContextCharacters(utf8, precedingLength));
  } @catch (NSException *exception) {
    LOG(ERROR) << "Exception while acquiring Zenz preceding context from ["
               << clientBundle_ << "]: " << [[exception reason] UTF8String];
    return false;
  }
  return true;
}

- (BOOL)isSecureEventInputEnabledForContext {
  if (secureEventInputStateForTest_ >= 0) {
    return secureEventInputStateForTest_ != 0;
  }
  return IsSecureEventInputEnabled();
}

- (BOOL)handleEvent:(NSEvent *)event client:(id)sender {
  if (event == nullptr || [event isEqual:[NSNull null]]) {
    return NO;
  }
  if ([event type] == NSEventTypeCursorUpdate) {
    [[self client] setMarkedText:composedString_
                  selectionRange:[self selectionRange]
                replacementRange:replacementRange_];
    return NO;
  }
  if ([event type] != NSEventTypeKeyDown && [event type] != NSEventTypeFlagsChanged) {
    return NO;
  }
  if ([event type] == NSEventTypeKeyDown) {
    const NSEventModifierFlags modifiers =
        [event modifierFlags] & (NSEventModifierFlagShift | NSEventModifierFlagControl |
                                 NSEventModifierFlagOption | NSEventModifierFlagCommand);
    bool offered = rendererCommand_.has_ghost_text() && modifiers == 0;
    // Tab takes the continuation, and so does the right arrow: some
    // applications (Zed) keep Tab for themselves.
    const bool takes = [event keyCode] == kVK_Tab || [event keyCode] == kVK_RightArrow;
    if (offered && (takes || [event keyCode] == kVK_Escape)) {
      // A click moves the caret without telling an input method. The
      // continuation belongs where it was offered, so elsewhere these keys
      // are the application's again.
      offered = [self isCaretWhereGhostTextWasOffered];
    }
    // As with a key seen before the application, a password field never
    // takes a continuation; the key goes on as any other.
    if (offered && takes && ![self isSecureEventInputEnabledForContext]) {
      [self acceptGhostTextInto:sender];
      return YES;
    }
    // Whatever else the key does, the text before the caret is no longer
    // what the continuation was predicted for. Escape only declines it.
    const bool declined = offered && [event keyCode] == kVK_Escape;
    [self hideGhostText];
    if (declined) {
      [self sendContinuationFeedback:false];
      return YES;
    }
  }

  // Handle KANA key and EISU key.  We explicitly handles this here
  // for mode switch because some text area such like iPhoto person
  // name editor does not call setValue:forTag:client: method.
  // see:
  // http://www.google.com/support/forum/p/ime/thread?tid=3aafb74ff71a1a69&hl=ja&fid=3aafb74ff71a1a690004aa3383bc9f5d
  if ([event type] == NSEventTypeKeyDown) {
    NSTimeInterval currentTime = [[NSDate date] timeIntervalSince1970];
    const NSTimeInterval elapsedTime = currentTime - lastKeyDownTime_;
    const bool isDoubleTap =
        ([event keyCode] == lastKeyCode_) && (elapsedTime < kDoubleTapInterval);
    lastKeyDownTime_ = currentTime;
    lastKeyCode_ = [event keyCode];

    // these calling of switchMode: can be duplicated if the
    // application sends the setValue:forTag:client: and handleEvent:
    // at the same key event, but that's okay because switchMode:
    // method does nothing if the new mode is same as the current
    // mode.
    if ([event keyCode] == kVK_JIS_Kana) {
      [self switchMode:mozc::commands::HIRAGANA client:sender];
      [self switchDisplayMode];
      if (isDoubleTap) {
        SessionCommand command;
        command.set_type(SessionCommand::CONVERT_REVERSE);
        [self invokeReconvert:&command client:sender];
      }
    } else if ([event keyCode] == kVK_JIS_Eisu) {
      if (isDoubleTap) {
        SessionCommand command;
        command.set_type(SessionCommand::COMMIT_RAW_TEXT);
        [self sendCommand:command];
      }
      CompositionMode new_mode =
          ([composedString_ length] == 0) ? mozc::commands::DIRECT : mozc::commands::HALF_ASCII;
      [self switchMode:new_mode client:sender];
      [self switchDisplayMode];
    }
  }

  if ([keyCodeMap_ isModeSwitchingKey:event]) {
    // Special hack for Eisu/Kana keys.  Sometimes those key events
    // come to this method but we should ignore them because some
    // applications like PhotoShop is stuck.
    return YES;
  }

  // Get the Mozc key event
  KeyEvent keyEvent;
  if (![keyCodeMap_ getMozcKeyCodeFromKeyEvent:event toMozcKeyEvent:&keyEvent]) {
    // Modifier flags change (not submitted to the server yet), or
    // unsupported key pressed.
    return NO;
  }

  // If the key event is turn on event, the key event has to be sent
  // to the server anyway.
  if (mode_ == mozc::commands::DIRECT && !mozcClient_->IsDirectModeCommand(keyEvent)) {
    // Yen sign special hack: although the current mode is DIRECT,
    // backslash is sent instead of yen sign for JIS yen key with no
    // modifiers.  This behavior is based on the configuration.
    if ([event keyCode] == kVK_JIS_Yen && [event modifierFlags] == 0 &&
        yenSignCharacter_ == mozc::config::Config::BACKSLASH) {
      [self commitText:"\\" client:sender];
      return YES;
    }
    return NO;
  }

  // Send the key event to the server actually
  Output output;

  if (isprint(keyEvent.key_code())) {
    [originalString_ appendFormat:@"%c", keyEvent.key_code()];
  }

  mozc::commands::Context context;
  if (suppressSuggestion_) {
    // TODO(komatsu, horo): Support Google Omnibox too.
    context.add_experimental_features("google_search_box");
  }
  if (hasWritingDirection_ && verticalWriting_) {
    context.set_vertical_writing(true);
  }
  keyEvent.set_mode(mode_);

  const bool secureEventInput =
      [self isSecureEventInputEnabledForContext];

  const bool canAcquireSurroundingContext =
      [composedString_ length] == 0 &&
      CanSelectedRange(clientBundle_) &&
      CanSurroundingText(clientBundle_);

  if (secureEventInput) {
    // Match the Windows password-scope privacy boundary. Do not inspect
    // application surrounding text while macOS Secure Event Input is active.
    context.set_input_field_type(mozc::commands::Context::PASSWORD);
  } else if (canAcquireSurroundingContext) {
    // Preserve the historical generic-context behavior as a best-effort path.
    [self fillSurroundingContext:&context client:sender];
  }

  // Zenz-specific acquisition is independently bounded, so a legacy generic
  // context failure (for example, a document longer than 1000 UTF-16 units)
  // must not suppress the TEST_SEND_KEY preflight.
  if (!secureEventInput && useZenzContextAcquisition_ &&
      canAcquireSurroundingContext) {
    Output testOutput;
    if (mozcClient_->TestSendKeyWithContext(keyEvent, context, &testOutput)) {
      const uint32_t precedingLength =
          testOutput.zenz_preceding_text_request_length();
      if (precedingLength > 0) {
        [self fillZenzPrecedingContext:&context
                                client:sender
                       precedingLength:precedingLength];
      }
    }
  }

  if (!mozcClient_->SendKeyWithContext(keyEvent, context, &output)) {
    return NO;
  }

  [self processOutput:&output client:sender];
  return output.consumed();
}

#pragma mark ControllerCallback
- (void)sendCommand:(const SessionCommand &)command {
  Output output;
  if (!mozcClient_->SendCommand(command, &output)) {
    return;
  }

  [self processOutput:&output client:[self client]];
}

- (void)outputResult:(const mozc::commands::Output &)output {
  if (!output.has_result()) {
    return;
  }
  [self commitText:output.result().value().c_str() client:[self client]];
}

#pragma mark callbacks
- (IBAction)reconversionClicked:(id)sender {
  SessionCommand command;
  command.set_type(SessionCommand::CONVERT_REVERSE);
  [self invokeReconvert:&command client:[self client]];
}

- (IBAction)configClicked:(id)sender {
  MacProcess::LaunchMozcTool("config_dialog");
}

- (IBAction)dictionaryToolClicked:(id)sender {
  MacProcess::LaunchMozcTool("dictionary_tool");
}

- (IBAction)registerWordClicked:(id)sender {
  [self launchWordRegisterTool:[self client]];
}

- (IBAction)aboutDialogClicked:(id)sender {
  MacProcess::LaunchMozcTool("about_dialog");
}

+ (void)setGlobalRendererReceiver:(RendererReceiver *)rendererReceiver {
  gRendererReceiver = rendererReceiver;
}
@end

// An alias of MozcImkInputController for backward compatibility.
@implementation GoogleJapaneseInputController
@end
