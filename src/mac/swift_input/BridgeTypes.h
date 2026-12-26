// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#ifndef MOZC_MAC_SWIFT_INPUT_BRIDGE_TYPES_H_
#define MOZC_MAC_SWIFT_INPUT_BRIDGE_TYPES_H_

#import <AppKit/AppKit.h>

#ifdef __cplusplus
#ifdef TITIQ_VERIFY_INSTANCE
#include <memory>
namespace mozc::renderer {
class RendererInterface;
}
#endif
namespace mozc::commands {
class Output;
}
#endif

NS_ASSUME_NONNULL_BEGIN

// The values that cross to Swift, named by the bridge (#345, #356). Each is
// this file's own enum, never a protobuf number: the bridge maps the protobuf
// enums by name (BridgeNames.h), and Swift maps these by name. They are
// closed, so a case added here fails every switch that misses it.

// commands::CompositionMode, without NUM_OF_COMPOSITIONS.
typedef NS_CLOSED_ENUM(int32_t, TitiqInputMode) {
  TitiqInputModeDirect, TitiqInputModeHiragana, TitiqInputModeFullKatakana,
  TitiqInputModeHalfASCII, TitiqInputModeFullASCII, TitiqInputModeHalfKatakana,
};

// commands::Category.
typedef NS_CLOSED_ENUM(int32_t, TitiqCandidateCategory) {
  TitiqCandidateCategoryConversion, TitiqCandidateCategoryPrediction,
  TitiqCandidateCategorySuggestion, TitiqCandidateCategoryTransliteration,
  TitiqCandidateCategoryUsage,
};

// Output::ErrorCode. A code this bridge does not know is Other, a failure:
// it never reads as success.
typedef NS_CLOSED_ENUM(int32_t, TitiqReplyError) {
  TitiqReplyErrorSuccess, TitiqReplyErrorFailure, TitiqReplyErrorRestoreFailed,
  TitiqReplyErrorOther,
};

// Scalar fields that are optional on the wire use NSNumber to keep presence.
// An enum field holds one of the enums above, or nil when it is absent or its
// protobuf value has no name here.
@interface TitiqStatus : NSObject
- (instancetype)init NS_UNAVAILABLE;
@property(nonatomic, readonly, strong, nullable) NSNumber *activated;
@property(nonatomic, readonly, strong, nullable) NSNumber *mode;
@property(nonatomic, readonly, strong, nullable) NSNumber *comebackMode;
@property(nonatomic, readonly, strong, nullable) NSNumber *undoAvailable;
@end

@interface TitiqPreeditSegment : NSObject
- (instancetype)init NS_UNAVAILABLE;
// Whether the segment is highlighted (Preedit::Segment::HIGHLIGHT), named
// by the bridge.
@property(nonatomic, readonly) BOOL highlighted;
@property(nonatomic, readonly, copy) NSString *value;
@property(nonatomic, readonly) uint32_t valueLength;
@property(nonatomic, readonly, copy, nullable) NSString *key;
@property(nonatomic, readonly, strong, nullable) NSNumber *pendingRoman;
@property(nonatomic, readonly, copy, nullable) NSString *correctedReading;
@end

@interface TitiqCandidateRow : NSObject
- (instancetype)init NS_UNAVAILABLE;
@property(nonatomic, readonly) uint32_t index;
@property(nonatomic, readonly, strong, nullable) NSNumber *candidateID;
@property(nonatomic, readonly, copy) NSString *value;
@property(nonatomic, readonly, strong, nullable) NSNumber *pinned;
@property(nonatomic, readonly, strong, nullable) NSNumber *pinEligible;
@end

@interface TitiqCandidatePage : NSObject
- (instancetype)init NS_UNAVAILABLE;
@property(nonatomic, readonly, strong, nullable) NSNumber *category;
@property(nonatomic, readonly, strong, nullable) NSNumber *focusedIndex;
@property(nonatomic, readonly) uint32_t size;
@property(nonatomic, readonly) uint32_t position;
@property(nonatomic, readonly, strong, nullable) NSNumber *pageSize;
@property(nonatomic, readonly, copy) NSArray<TitiqCandidateRow *> *rows;
@end

// What Swift does with a callback command. The bridge maps the protobuf
// command types by name, so Swift never compares their numbers. Every other
// command, e.g. RESUME_COMMAND_SEQUENCE, is forwarded unchanged as Other.
typedef NS_CLOSED_ENUM(int32_t, TitiqCallbackAction) {
  TitiqCallbackActionOther, TitiqCallbackActionCorrection, TitiqCallbackActionReconvert,
  TitiqCallbackActionUndo,
};

// The tools a reply or the input menu opens, mapped from Output::ToolMode by
// name. The values are this enum's own, never the protobuf numbers.
typedef NS_CLOSED_ENUM(int32_t, TitiqTool) {
  TitiqToolConfig, TitiqToolDictionary, TitiqToolWordRegister,
};

@interface TitiqCallback : NSObject
- (instancetype)init NS_UNAVAILABLE;
// nil when the callback carries no command.
@property(nonatomic, readonly, strong, nullable) NSNumber *action;
// Commands are opaque across the Swift boundary. Preserve the generation
// and all other fields even for commands the controller does not interpret.
@property(nonatomic, readonly, copy, nullable) NSData *commandData;
@property(nonatomic, readonly, strong, nullable) NSNumber *generation;
@property(nonatomic, readonly, copy, nullable) NSString *reading;
@property(nonatomic, readonly, strong, nullable) NSNumber *delayMillisec;
// Absent for an unknown origin. Explicit conversion is a distinct NO.
@property(nonatomic, readonly, strong, nullable) NSNumber *automaticLiveCorrection;
@end

// Snapshot of one synchronous Client call. A missing field stays nil, even
// when its protobuf default would be false, zero or the empty string.
@interface TitiqKeyReply : NSObject
- (instancetype)init NS_UNAVAILABLE;
#ifdef __cplusplus
- (instancetype)initWithOutput:(const mozc::commands::Output &)output sent:(BOOL)sent;
#endif
@property(nonatomic, readonly) BOOL sent;
@property(nonatomic, readonly, strong, nullable) NSNumber *sessionID;
@property(nonatomic, readonly, strong, nullable) NSNumber *errorCode;
@property(nonatomic, readonly, strong, nullable) NSNumber *consumed;
@property(nonatomic, readonly, strong, nullable) NSNumber *privateInput;
@property(nonatomic, readonly, strong, nullable) NSNumber *mode;
@property(nonatomic, readonly, strong, nullable) TitiqStatus *status;
@property(nonatomic, readonly, copy, nullable) NSString *result;
@property(nonatomic, readonly, copy, nullable) NSString *resultKey;
@property(nonatomic, readonly, strong, nullable) NSNumber *resultCursorOffset;
@property(nonatomic, readonly, strong, nullable) NSNumber *undoID;
// nil for an omitted preedit, [] for an explicitly empty preedit.
@property(nonatomic, readonly, copy, nullable) NSArray<TitiqPreeditSegment *> *segments;
// Unicode scalar offset within preedit.
@property(nonatomic, readonly, strong, nullable) NSNumber *cursor;
@property(nonatomic, readonly, strong, nullable) NSNumber *highlightedPosition;
@property(nonatomic, readonly, strong, nullable) NSNumber *toggleable;
@property(nonatomic, readonly, strong, nullable) NSNumber *replayKeyAfterCommit;
@property(nonatomic, readonly) BOOL hasDeletion;
@property(nonatomic, readonly, strong, nullable) NSNumber *deletionOffset;
@property(nonatomic, readonly, strong, nullable) NSNumber *deletionLength;
@property(nonatomic, readonly, strong, nullable) TitiqCandidatePage *candidates;
@property(nonatomic, readonly, strong, nullable) TitiqCallback *callback;
// A TitiqTool. nil for NO_TOOL and for a tool this controller cannot open.
@property(nonatomic, readonly, strong, nullable) NSNumber *launchTool;
@property(nonatomic, readonly, copy, nullable) NSString *url;
@property(nonatomic, readonly, strong, nullable) NSNumber *liveConversion;
@property(nonatomic, readonly, strong, nullable) NSNumber *liveConversionPending;
@property(nonatomic, readonly, strong, nullable) NSNumber *preLiveConversionReading;
@property(nonatomic, readonly, strong, nullable) NSNumber *zenzLiveCorrectionPending;
@property(nonatomic, readonly, strong, nullable) NSNumber *zenzPrecedingTextRequestLength;
// Only the display fields, including nested pages and renderer annotations.
@property(nonatomic, readonly, copy, nullable) NSData *renderData;
@end

typedef NS_CLOSED_ENUM(int32_t, TitiqKeyFamily) {
  TitiqKeyFamilyCharacter, TitiqKeyFamilyShiftCharacter, TitiqKeyFamilySpace,
  TitiqKeyFamilyEnter, TitiqKeyFamilyDelete, TitiqKeyFamilyEscape,
  TitiqKeyFamilyKana, TitiqKeyFamilyEisu, TitiqKeyFamilyTab, TitiqKeyFamilyArrow,
  TitiqKeyFamilyBackslash, TitiqKeyFamilyDirectCommand, TitiqKeyFamilyOther,
};

@interface TitiqMappedKey : NSObject
- (instancetype)init NS_UNAVAILABLE;
@property(nonatomic, readonly) TitiqKeyFamily family;
// The Kana this key types with Kana input, or nil.
@property(nonatomic, readonly, nullable) NSString *kana;
@end

@interface TitiqKeyContext : NSObject
- (instancetype)init NS_UNAVAILABLE;
- (instancetype)initWithRevision:(uint32_t)revision
         revisionAfterDelegation:(nullable NSNumber *)revisionAfterDelegation
                          secure:(BOOL)secure
                       preceding:(nullable NSString *)preceding
                      correction:(nullable NSString *)correction
                    privateInput:(nullable NSNumber *)privateInput
                        vertical:(BOOL)vertical
         immediateLiveConversion:(BOOL)immediateLiveConversion
              suppressSuggestion:(BOOL)suppressSuggestion;
@end

typedef NS_CLOSED_ENUM(int32_t, TitiqAction) {
  TitiqActionTurnOn,
  TitiqActionTurnOff,
  TitiqActionMode,
  TitiqActionStayOff,
  TitiqActionSubmit,
  TitiqActionReset,
  TitiqActionCommitRaw,
  TitiqActionToggleKana,
};

typedef NS_CLOSED_ENUM(int32_t, TitiqRowAction) {
  TitiqRowActionSelect, TitiqRowActionHighlight, TitiqRowActionSubmit,
  TitiqRowActionPin, TitiqRowActionUnpin,
};

// What the person did to a row of the list on screen. The renderer bridge
// makes one only after it matched the row to that list; for a highlight it
// matches the list's category, not the row.
@interface TitiqCandidateAction : NSObject
- (instancetype)init NS_UNAVAILABLE;
@property(nonatomic, readonly) uint64_t list;
@property(nonatomic, readonly) TitiqRowAction kind;
@property(nonatomic, readonly) TitiqCandidateCategory category;
@property(nonatomic, readonly) int32_t identifier;
@property(nonatomic, readonly, copy) NSString *value;
@end

// client::Patience::Answer.
typedef NS_CLOSED_ENUM(int32_t, TitiqPatience) {
  TitiqPatienceWait,
  TitiqPatienceAsk,
  TitiqPatienceLeave,
};

// The times of client/wait_limits.h.
typedef NS_CLOSED_ENUM(int32_t, TitiqLimit) {
  TitiqLimitKey,
  TitiqLimitBrief,
  TitiqLimitEvent,
  TitiqLimitWrite,
  TitiqLimitMarkedWrite,
  TitiqLimitStart,
  TitiqLimitHold,
};

// One instance per IMK controller. nil means no Client call was made.
@interface TitiqMozcBridge : NSObject
@property(nonatomic, readonly) BOOL liveConversion;
@property(nonatomic, readonly) BOOL correctionContext;
@property(nonatomic, readonly) BOOL yenAsBackslash;
@property(nonatomic, readonly) BOOL kanaInput;
// The punctuation that starts a conversion by itself, or "".
@property(nonatomic, readonly) NSString *wordEnds;
@property(nonatomic, readonly) uint32_t reconversionLength;
@property(nonatomic, readonly) BOOL japaneseLayout;
// In nanoseconds.
+ (uint64_t)limit:(TitiqLimit)limit NS_SWIFT_NAME(limit(_:));
// The clock of those deadlines, in nanoseconds: it runs only while a converter
// is started, waited for or asked.
+ (uint64_t)converterTime NS_SWIFT_NAME(converterTime());
// Holds for every call below, until the next one.
- (void)allow:(TitiqPatience)answer
         until:(uint64_t)deadline
      cutShort:(BOOL)cutShort
          full:(BOOL)full
         typed:(BOOL)typed
    newSession:(BOOL)newSession
      replaces:(BOOL)replaces
    NS_SWIFT_NAME(allow(_:until:cutShort:full:typed:newSession:replaces:));
- (BOOL)prepare NS_SWIFT_NAME(prepare());
// Whether the converter can be called now, as far as is known without asking
// one that answered last.
- (BOOL)connect NS_SWIFT_NAME(connect());
// Whether one that does not answer may still do so.
- (BOOL)mayAnswerLater NS_SWIFT_NAME(mayAnswerLater());
// What was typed meanwhile is shown converted.
- (void)heldEditShown NS_SWIFT_NAME(heldEditShown());
// Without `bind` only the settings are read, and the field is not touched.
- (BOOL)configureDeletion:(BOOL)deletion
             suppressLive:(BOOL)suppress
                     bind:(nullable BOOL(NS_NOESCAPE ^)(BOOL japaneseLayout))bind
    NS_SWIFT_NAME(configure(deletion:suppressLive:bind:));
- (nullable TitiqMappedKey *)mapEvent:(NSEvent *)event direct:(BOOL)direct
    NS_SWIFT_NAME(map(_:direct:));
// The same key as the settings read since map it.
- (TitiqMappedKey *)remap:(TitiqMappedKey *)key NS_SWIFT_NAME(remap(_:));
- (nullable TitiqKeyReply *)key:(TitiqMappedKey *)key test:(BOOL)test mode:(TitiqInputMode)mode
                        context:(TitiqKeyContext *)context NS_SWIFT_NAME(key(_:test:mode:context:));
- (nullable TitiqKeyReply *)action:(TitiqAction)action mode:(TitiqInputMode)mode
                           context:(TitiqKeyContext *)context NS_SWIFT_NAME(action(_:mode:context:));
- (nullable TitiqKeyReply *)candidate:(TitiqRowAction)action category:(TitiqCandidateCategory)category
                           identifier:(int32_t)identifier value:(NSString *)value
                              reading:(nullable NSString *)reading context:(TitiqKeyContext *)context
    NS_SWIFT_NAME(candidate(_:category:identifier:value:reading:context:));
- (nullable TitiqKeyReply *)callback:(NSData *)data context:(TitiqKeyContext *)context
    NS_SWIFT_NAME(callback(_:context:));
- (nullable TitiqKeyReply *)reconvert:(NSString *)text callback:(nullable NSData *)data
                              context:(TitiqKeyContext *)context
    NS_SWIFT_NAME(reconvert(_:callback:context:));
- (nullable TitiqKeyReply *)undo:(uint64_t)identifier prepare:(BOOL)prepare
                         context:(TitiqKeyContext *)context NS_SWIFT_NAME(undo(_:prepare:context:));
@end

@protocol TitiqRendererSink <NSObject>
- (void)receiveToolResult:(TitiqKeyReply *)reply client:(id)client;
- (void)receiveCandidate:(TitiqCandidateAction *)action client:(id)client;
@end

@class RendererReceiver;
@interface TitiqRendererBridge : NSObject
#if defined(TITIQ_VERIFY_INSTANCE) && defined(__cplusplus)
- (void)setRenderer:(std::unique_ptr<mozc::renderer::RendererInterface>)renderer;
#endif
+ (void)setReceiver:(RendererReceiver *)receiver;
// A TitiqInputMode, or nil for an identifier that is not one of the modes.
+ (BOOL)mode:(TitiqInputMode *)mode forIdentifier:(id)value;
- (instancetype)initWithSink:(id<TitiqRendererSink>)sink NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;
// Whether the input driver currently holds `client` for this bridge. The
// driver keeps that fact; this layer cannot see the driver, so it asks.
@property(nonatomic, copy, nullable) BOOL (^owner)(id client);
// The driver lost the field: forget what this bridge shows and measured.
- (void)releaseClaim NS_SWIFT_NAME(releaseClaim());
- (BOOL)bind:(id)client japaneseLayout:(BOOL)japaneseLayout NS_SWIFT_NAME(bind(_:japaneseLayout:));
- (BOOL)selectMode:(TitiqInputMode)mode client:(id)client NS_SWIFT_NAME(selectMode(_:client:));
// `edit` names the edit the display belongs to, or nil for none. The
// writing direction an application states is kept for that edit only.
// `held` counts the UTF-16 units of the mark shown ahead of the preedit
// (#211): every position in the output is measured after them.
- (BOOL)show:(nullable NSData *)data list:(uint64_t)list edit:(nullable NSNumber *)edit held:(uint32_t)held
      client:(id)client suppressWindow:(BOOL)suppressWindow
    NS_SWIFT_NAME(show(_:list:edit:held:client:suppressWindow:));
- (BOOL)hide:(uint64_t)list edit:(nullable NSNumber *)edit client:(id)client
    NS_SWIFT_NAME(hide(_:edit:client:));
- (void)deactivate:(id)client NS_SWIFT_NAME(deactivate(_:));
- (nullable NSString *)pinReading:(uint64_t)list NS_SWIFT_NAME(pinReading(_:));
- (BOOL)verticalForEdit:(nullable NSNumber *)edit NS_SWIFT_NAME(vertical(forEdit:));
@end

NS_ASSUME_NONNULL_END

#endif  // MOZC_MAC_SWIFT_INPUT_BRIDGE_TYPES_H_
