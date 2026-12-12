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

#import <Cocoa/Cocoa.h>
#import <InputMethodKit/InputMethodKit.h>

#import "mac/KeyCodeMap.h"
#import "mac/common.h"
#import "mac/renderer_receiver.h"

#include <cstdint>
#include <memory>
#include <string>

// For mozc::commands::CompositionMode
#include "client/client_interface.h"
#include "protocol/commands.pb.h"
#include "protocol/config.pb.h"
#include "protocol/renderer_command.pb.h"
#include "renderer/renderer_interface.h"

/** MozcImkInputController is a subclass of |IMKInputController|, which holds a connection
 * from a client application to the mozc server (Japanese IME server) on the machine.
 *
 * For the detail of IMKInputController itself, see the ADC document
 * http://developer.apple.com/documentation/Cocoa/Reference/IMKInputController_Class/
 */
@interface MozcImkInputController : IMKInputController <ControllerCallback> {
 @private
  /** Instance variables are all strong references. */

  /** |composedString_| stores the current preedit text */
  NSMutableAttributedString *composedString_;

  /** |originalString_| stores original key strokes. */
  NSMutableString *originalString_;

  /** |cursorPosition_| is the position of cursor in the preedit.  If no cursor is found, its value
   * should be -1. */
  int cursorPosition_;

  /** True when AppKit should choose the native marked-text selection. */
  bool useUnspecifiedSelectionRange_;

  /** |mode_| stores the current input mode (Direct or conversion). */
  mozc::commands::CompositionMode mode_;

  /** |yenSignCharacter_| holds the character for the YEN_SIGN key in JIS keyboard.  This config is
   * separated from |keyCodeMap_| because it is for DIRECT mode. */
  mozc::config::Config::YenSignCharacter yenSignCharacter_;

  /** |suppressSuggestion_| indicates whether to suppress the suggestion. */
  bool suppressSuggestion_;

  /** |keyCodeMap_| manages the mapping between Mac key code and mozc key events. */
  KeyCodeMap *keyCodeMap_;

  /** |clientBundle_| is the Bundle ID of the client application which the controller communicates
   * with. */
  std::string clientBundle_;

  NSRange replacementRange_;

  /** |lastKeyDownTime_| and |lastKeyCode_| are used to handle double tapping. */
  NSTimeInterval lastKeyDownTime_;
  uint16_t lastKeyCode_;

  /** |mozcRenderer_| controls the candidate windows. */
  std::unique_ptr<mozc::renderer::RendererInterface> mozcRenderer_;

  /** |rendererCommand_| stores the command sent to |mozcRenderer_| */
  mozc::commands::RendererCommand rendererCommand_;

  /** Writing-direction snapshot reported by InputMethodKit for the active composition. */
  bool hasWritingDirection_;
  bool verticalWriting_;

  /** Frozen left edge of the live-conversion ruby anchor while composition stays active. */
  int liveConversionAnchorLeft_;
  bool hasLiveConversionAnchorLeft_;

  /** Session-local opt-out for the packaged dictionary tools. */
  bool suppressLiveConversion_;
  /** True when live conversion is enabled for this input session. */
  bool useLiveConversion_;
  /** True once the config is read: the input panel is shown for every
   *  composition, under the whole of it. */
  bool showPreeditPanel_;
  /** True when a Zenz context-length preflight is useful for this config. */
  bool useZenzContextAcquisition_;
  /** How much text before a reconversion Zenz reads; 0 when Zenz is off. */
  uint32_t zenzReconversionPrecedingLength_;
  /** -1 uses Carbon; 0/1 are deterministic test overrides. */
  int secureEventInputStateForTest_;
  /** Context::revision sent to the converter. It changes when the input field
   *  changes, a key goes to the application, a click is seen or the
   *  application ends the input (commitComposition:), so that the converter
   *  forgets what Titiq committed before: that text may no longer precede the
   *  cursor. */
  int32_t contextRevision_;

  /** Latest delayed callback requested by Output::Callback. */
  std::unique_ptr<mozc::commands::SessionCommand> delayedSessionCommand_;
  __weak id delayedSessionCommandClient_;
  NSTimer *delayedSessionCommandTimer_;

  /** |mozcClient_| manages connection to the mozc server. */
  std::unique_ptr<mozc::client::ClientInterface> mozcClient_;

  /** |imkClientForTest_| holds the reference to the client object for unit test. */
  id imkClientForTest_;

  /** |menu_| is the NSMenu to be shown in the pulldown menu-list of the IME. */
  IBOutlet NSMenu *menu_;
}

/** These are externally accessible to achieve tests. */
@property(readonly) mozc::client::ClientInterface *mozcClient;
@property(readwrite, retain, nonatomic) KeyCodeMap *keyCodeMap;
@property(readonly) mozc::renderer::RendererInterface *renderer;
@property(readonly) mozc::config::Config::YenSignCharacter yenSignCharacter;
@property(readwrite, assign) mozc::commands::CompositionMode mode;
@property(readonly) const mozc::commands::RendererCommand &rendererCommand;
@property(readwrite, assign) NSRange replacementRange;
@property(readwrite, retain) id imkClientForTest;
@property(readwrite, assign) bool useLiveConversionForTest;
@property(readwrite, assign) bool useZenzContextAcquisitionForTest;
@property(readwrite, assign) int secureEventInputStateForTest;
@property(readonly) int32_t contextRevision;

/** Sets the RendererReceiver used by all instances of the controller.
 * the RendererReceiver is a singleton object used as a proxy to receive messages from
 * the renderer process and propage it to the active controller instance.
 *
 * @param rendererReceiver The RendererReceiver object referred by all instances of the controller.
 */
+ (void)setGlobalRendererReceiver:(RendererReceiver *)rendererReceiver;

/** reconversionClicked: is called when the user clicks "Reconversion" menu item.
 *
 * @param sender The sender of this request (unused).
 */
- (IBAction)reconversionClicked:(id)sender;

/** configClicked: is called when the user clicks "Configure Mozc..." menu item.
 *
 * @param sender The sender of this request (unused).
 */
- (IBAction)configClicked:(id)sender;

/** dictionaryToolClicked: is called when the user clicks "Dictionary Tool..."  menu item.
 *
 * @param sender The sender of this request (unused).
 */
- (IBAction)dictionaryToolClicked:(id)sender;

/** registerWordClicked: is called when the user clicks "Add a word..." menu item.
 *
 * @param sender The sender of this request (unused).
 */
- (IBAction)registerWordClicked:(id)sender;

/** aboutDialogClicked: is called when the user clicks "About Mozc..." menu item.
 *
 * @param sender The sender of this request (unused).
 */
- (IBAction)aboutDialogClicked:(id)sender;

/** Sets the ClientInterface to use in the controller.
 *
 * @param newMozcClient The client object to communicate with the Mozc server process.
 */
- (void)setMozcClient:(std::unique_ptr<mozc::client::ClientInterface>)newMozcClient;

/** Sets the RendererInterface to use in the controller.
 *
 * @param newRenderer The client object to communicate with the candidate renderer process.
 */
- (void)setRenderer:(std::unique_ptr<mozc::renderer::RendererInterface>)newRenderer;

/** Updates |composedString_| from the result of a key event and puts the updated composed string to
 * the client application.
 *
 * @param preedit The protobuf data representing the composed string.
 */
- (void)updateComposedString:(const mozc::commands::Preedit *)preedit;

/** Updates the composed string with the display semantics of live conversion. */
- (void)updateComposedString:(const mozc::commands::Preedit *)preedit
              liveConversion:(bool)liveConversion;

/** Updates |candidates_| from the result of a key event.
 *
 * @param output The protobuf data that contains the data of candidate words.
 */
- (void)updateCandidates:(const mozc::commands::Output *)output;

/** Clears all candidate data in |candidates_|. */
- (void)clearCandidates;

/** Opens a link specified by the URL.
 *
 * @param url The URL information.
 */
- (void)openLink:(NSURL *)url;

/** Switches to a new mode and sync the current mode with the converter.
 *
 * @param new_mode The protobuf enum of the new input mode.
 * @param sender The sender of this request.
 */
- (void)switchMode:(mozc::commands::CompositionMode)new_mode client:(id)sender;

/** Switches the mode icon in the task bar according to |mode_|. */
- (void)switchDisplayMode;

/** Commits the specified text to the current client.
 *
 * @param text The text to be committed.
 * @param sender The sender of this request.
 */
- (void)commitText:(const char *)text client:(id)sender;

/** Conducts the reconvert event.  It could have several tricks such like invoking UNDO instead if
 * nothing is selected.  |sender| has to be the proxy object to the client application, which might
 * not be same as the sender of the click event itself when the user clicks the menu item.
 *
 * @param command The protobuf data to send to the Mozc server process.
 * @param sender The sender of this request.
 */
- (void)invokeReconvert:(const mozc::commands::SessionCommand *)command client:(id)sender;

/** Conducts the undo command.
 *
 * @param sender The sender of this request.
 */
- (void)invokeUndo:(id)sender;

/** Turns the text composed to hiragana or katakana in turn, as the Kana key pressed twice does.
 *
 * @param sender The sender of this request.
 */
- (void)toggleHiraganaKatakana:(id)sender;

/** Processes output fields such as preedit, output text, candidates, and modes and calls methods
 * above.
 *
 * @param output The protobuf of the output data.
 * @param sender The sender of this request.
 */
- (void)processOutput:(const mozc::commands::Output *)output client:(id)sender;

/** Obtains the current configuration from the server and update client-specific configurations. */
- (void)handleConfig;

/** Sets up the client capability */
- (void)setupCapability;

/** Sets up the client bundle for the sender.
 *
 * @param sender The sender of this request.
 */
- (void)setupClientBundle:(id)sender;

/** Launches the word register tool with the current selection range.
 *
 * @param client The host application. The selection data in this client is used as an input.
 */
- (void)launchWordRegisterTool:(id)client;

/** Reads the text before the cursor once, for Mozc's own conversion and for
 * Zenz, from the cursor position alone (applications built on web views answer
 * 0 for the document length).
 *
 * The application answered: preceding_text gets the last 20 UTF-16 units and,
 * when zenzLength > 0, zenz_preceding_text the last zenzLength characters.
 * At cursor position 0 both are set empty: there is nothing before it.
 * The application could not answer (no position, nothing read, an exception):
 * neither is set, and the server uses what Titiq itself committed.
 *
 * @return YES when the application answered.
 */
/** Changes Context::revision: what Titiq committed before may no longer be
 * right before the cursor. */
- (void)advanceContextRevision;

- (BOOL)fillPrecedingContext:(mozc::commands::Context *)context
                      client:(id<IMKTextInput>)client
                  zenzLength:(uint32_t)zenzLength;

@end

/** GoogleJapaneseInputController is an alias of MozcImkInputController for backward compatibility.
 * This will be removed in the future when all clients are migrated to the new name and performed
 * relogin at least once.
 */
@interface GoogleJapaneseInputController : MozcImkInputController {
}
@end
