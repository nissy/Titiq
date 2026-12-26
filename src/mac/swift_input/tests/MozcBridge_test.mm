// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#import <AppKit/AppKit.h>
#import <Carbon/Carbon.h>
#import <Foundation/Foundation.h>

#include <memory>
#include <string>
#include <utility>

#include "absl/time/time.h"
#include "client/client.h"
#include "client/client_mock.h"
#import "mac/swift_input/BridgeTypes.h"
#include "protocol/commands.pb.h"
#include "protocol/config.pb.h"
#include "testing/gunit.h"

// The settings each field reads (handleConfig and
// SuppressLiveConversionForDictionaryTools in the integrated version).
namespace {

using ::mozc::client::ClientFactory;
using ::mozc::client::ClientMock;
using ::mozc::commands::Capability;
using ::mozc::config::Config;
using ::testing::_;
using ::testing::DoAll;
using ::testing::NiceMock;
using ::testing::NotNull;
using ::testing::Return;
using ::testing::SaveArg;
using ::testing::SetArgPointee;

class NextClient : public mozc::client::ClientFactoryInterface {
 public:
  std::unique_ptr<mozc::client::ClientInterface> NewClient() override {
    return std::move(next);
  }
  std::unique_ptr<NiceMock<ClientMock>> next;
};

class SwiftMozcBridgeTest : public ::testing::Test {
 protected:
  void SetUp() override {
    auto client = std::make_unique<NiceMock<ClientMock>>();
    mock_ = client.get();
    factory_.next = std::move(client);
    ClientFactory::SetClientFactory(&factory_);
    bridge_ = [[TitiqMozcBridge alloc] init];
  }
  void TearDown() override {
    bridge_ = nil;
    ClientFactory::SetClientFactory(nullptr);
  }

  // Reads the settings once with the given stored config.
  Capability Configure(const Config &config, BOOL deletion, BOOL suppress) {
    Capability capability;
    EXPECT_CALL(*mock_, set_client_capability(_)).WillOnce(SaveArg<0>(&capability));
    EXPECT_CALL(*mock_, GetConfig(NotNull())).WillOnce(DoAll(SetArgPointee<0>(config), Return(true)));
    __block int bindings = 0;
    const BOOL expected = config.use_japanese_layout();
    const BOOL configured = [bridge_ configureDeletion:deletion suppressLive:suppress bind:^BOOL(BOOL layout) {
      ++bindings;
      EXPECT_EQ(layout, expected);
      return YES;
    }];
    EXPECT_TRUE(configured);
    EXPECT_EQ(bindings, 1);
    testing::Mock::VerifyAndClearExpectations(mock_);
    return capability;
  }

  // What the A key sends in hiragana: its kana with kana input, else nothing.
  std::string KanaOfTheAKey() { return KanaSent([bridge_ mapEvent:AKey() direct:NO]); }

  NSEvent *AKey() {
    return [NSEvent keyEventWithType:NSEventTypeKeyDown
                            location:NSZeroPoint
                       modifierFlags:0
                           timestamp:0
                        windowNumber:0
                             context:nil
                          characters:@"a"
         charactersIgnoringModifiers:@"a"
                           isARepeat:NO
                             keyCode:kVK_ANSI_A];
  }

  std::string KanaSent(TitiqMappedKey *key) {
    EXPECT_TRUE(key != nil);
    if (!key) return "";
    mozc::commands::KeyEvent sent;
    EXPECT_CALL(*mock_, SendKeyWithContext(_, _, NotNull()))
        .WillOnce(DoAll(SaveArg<0>(&sent), Return(true)));
    TitiqKeyContext *context = [[TitiqKeyContext alloc] initWithRevision:0
                                                 revisionAfterDelegation:nil
                                                                  secure:NO
                                                               preceding:nil
                                                              correction:nil
                                                            privateInput:nil
                                                                vertical:NO
                                                 immediateLiveConversion:NO
                                                      suppressSuggestion:NO];
    [bridge_ key:key test:NO mode:TitiqInputModeHiragana context:context];
    testing::Mock::VerifyAndClearExpectations(mock_);
    EXPECT_EQ(sent.key_code(), 'a');
    return sent.key_string();
  }

  TitiqMappedKey *DirectYen() {
    NSEvent *event = [NSEvent keyEventWithType:NSEventTypeKeyDown
                                      location:NSZeroPoint
                                 modifierFlags:0
                                     timestamp:0
                                  windowNumber:0
                                       context:nil
                                    characters:@"¥"
                   charactersIgnoringModifiers:@"¥"
                                     isARepeat:NO
                                       keyCode:kVK_JIS_Yen];
    return [bridge_ mapEvent:event direct:YES];
  }

  NextClient factory_;
  NiceMock<ClientMock> *mock_ = nullptr;
  TitiqMozcBridge *bridge_ = nil;
};

// The client asks again right before it sends (#478).
TEST_F(SwiftMozcBridgeTest, ClientCanAskAboutProtection) {
  ASSERT_TRUE(mock_->protection_probe);
  EXPECT_EQ(mock_->protection_probe(), IsSecureEventInputEnabled() != 0);
}

TEST_F(SwiftMozcBridgeTest, ReadsEverySettingFromOneConfig) {
  Config config;
  config.set_preedit_method(Config::KANA);
  config.set_yen_sign_character(Config::BACKSLASH);
  config.set_use_japanese_layout(true);
  config.set_use_live_conversion(true);
  config.set_use_zenz_live_correction(true);
  const Capability capability = Configure(config, YES, NO);
  EXPECT_EQ(capability.text_deletion(), Capability::DELETE_PRECEDING_TEXT);
  EXPECT_FALSE(capability.suppress_live_conversion());
  EXPECT_TRUE(bridge_.liveConversion);
  EXPECT_TRUE(bridge_.correctionContext);
  EXPECT_TRUE(bridge_.yenAsBackslash);

  // The next read replaces every value; none is kept from the previous one.
  const Capability next = Configure(Config(), NO, NO);
  EXPECT_EQ(next.text_deletion(), Capability::NO_TEXT_DELETION_CAPABILITY);
  EXPECT_FALSE(bridge_.liveConversion);
  EXPECT_FALSE(bridge_.correctionContext);
  EXPECT_FALSE(bridge_.yenAsBackslash);
}

// The input method setting decides what a key sends, and a new owner keeps it.
TEST_F(SwiftMozcBridgeTest, KanaInputFollowsTheSetting) {
  Config kana;
  kana.set_preedit_method(Config::KANA);
  Configure(kana, YES, NO);
  EXPECT_EQ(KanaOfTheAKey(), "\xE3\x81\xA1");  // ち
  EXPECT_TRUE([bridge_ prepare]);
  EXPECT_EQ(KanaOfTheAKey(), "\xE3\x81\xA1");
  Configure(Config(), YES, NO);
  EXPECT_EQ(KanaOfTheAKey(), "");
}

// A key held before the settings were read is sent as they say (#478).
TEST_F(SwiftMozcBridgeTest, AKeyIsMappedAgain) {
  Config kana;
  kana.set_preedit_method(Config::KANA);
  Configure(Config(), YES, NO);
  TitiqMappedKey *roman = [bridge_ mapEvent:AKey() direct:NO];
  EXPECT_FALSE(bridge_.kanaInput);
  Configure(kana, YES, NO);
  EXPECT_TRUE(bridge_.kanaInput);
  TitiqMappedKey *typed = [bridge_ remap:roman];
  EXPECT_EQ(KanaSent(typed), "\xE3\x81\xA1");  // ち
  Configure(Config(), YES, NO);
  EXPECT_EQ(KanaSent([bridge_ remap:typed]), "");
}

TEST_F(SwiftMozcBridgeTest, ReadsWhatEndsAWord) {
  EXPECT_EQ(bridge_.wordEnds.length, 0);
  Config config;
  config.set_auto_conversion_key(Config::AUTO_CONVERSION_KUTEN |
                                 Config::AUTO_CONVERSION_QUESTION_MARK);
  Configure(config, YES, NO);
  EXPECT_EQ(bridge_.wordEnds.length, 0);
  config.set_use_auto_conversion(true);
  Configure(config, YES, NO);
  EXPECT_TRUE([bridge_.wordEnds isEqualToString:@".。．?？"]);
}

TEST_F(SwiftMozcBridgeTest, FieldWithoutDeletionSaysSo) {
  const Capability capability = Configure(Config(), NO, NO);
  EXPECT_EQ(capability.text_deletion(), Capability::NO_TEXT_DELETION_CAPABILITY);
}

// Repeated config reads never undo the field's own suppression, and the
// correction still reads its context: it checks on Space too.
TEST_F(SwiftMozcBridgeTest, SuppressionOutlastsRepeatedConfigReads) {
  for (const BOOL suppress : {NO, YES}) {
    for (const bool live : {true, false, true}) {
      SCOPED_TRACE(testing::Message() << "suppress=" << static_cast<bool>(suppress) << " live=" << live);
      Config config;
      config.set_use_live_conversion(live);
      config.set_use_zenz_live_correction(true);
      const Capability capability = Configure(config, YES, suppress);
      EXPECT_EQ(capability.suppress_live_conversion(), static_cast<bool>(suppress));
      EXPECT_EQ(capability.text_deletion(), Capability::DELETE_PRECEDING_TEXT);
      EXPECT_EQ(bridge_.liveConversion, live && !suppress);
      EXPECT_TRUE(bridge_.correctionContext);
    }
  }
}

// What the bridge sends for each of its own values, by the protobuf name
// (#356): each direction on its own, so a mix-up made the same way both
// ways cannot pass.
TitiqKeyContext *EmptyContext(NSNumber *next = nil, BOOL immediate = NO) {
  return [[TitiqKeyContext alloc] initWithRevision:0
                           revisionAfterDelegation:next
                                            secure:NO
                                         preceding:nil
                                        correction:nil
                                      privateInput:nil
                                          vertical:NO
                           immediateLiveConversion:immediate
                                suppressSuggestion:NO];
}

TEST_F(SwiftMozcBridgeTest, LivePolicyBelongsToOneKey) {
  TitiqMappedKey *key = [bridge_ mapEvent:AKey() direct:NO];
  for (bool immediate : {true, false}) {
    mozc::commands::Context sent;
    EXPECT_CALL(*mock_, SendKeyWithContext(_, _, NotNull()))
        .WillOnce(DoAll(SaveArg<1>(&sent), Return(true)));
    [bridge_ key:key test:NO mode:TitiqInputModeHiragana context:EmptyContext(nil, immediate)];
    EXPECT_EQ(sent.immediate_live_conversion(), immediate);
  }
}

// The timing matrix lives in RecommitTests. Check the real key-code
// boundary once, including the command shortcut that must reach the host.
TEST_F(SwiftMozcBridgeTest, JapaneseModeKeysAreClassifiedBeforePairing) {
  for (unsigned short code : {kVK_JIS_Kana, kVK_JIS_Eisu}) {
    for (bool shortcut : {false, true}) {
      NSEvent *event = [NSEvent keyEventWithType:NSEventTypeKeyDown
                                        location:NSZeroPoint
                                   modifierFlags:shortcut ? NSEventModifierFlagCommand : 0
                                       timestamp:1
                                    windowNumber:0
                                         context:nil
                                      characters:@""
                     charactersIgnoringModifiers:@""
                                       isARepeat:NO
                                         keyCode:code];
      TitiqMappedKey *key = [bridge_ mapEvent:event direct:NO];
      if (shortcut) {
        EXPECT_TRUE(key == nil);
      } else {
        ASSERT_TRUE(key != nil);
        EXPECT_EQ(key.family, code == kVK_JIS_Kana ? TitiqKeyFamilyKana : TitiqKeyFamilyEisu);
      }
    }
  }
}

// A selection for explicit reconversion is distinct from surrounding text.
// Use the current protection state without changing Secure Input on the Mac.
TEST_F(SwiftMozcBridgeTest, ReverseConversionDefersOnlyTheRequestedSelection) {
  using mozc::commands::SessionCommand;
  const BOOL secure = IsSecureEventInputEnabled() != 0;
  TitiqKeyContext *context = [[TitiqKeyContext alloc] initWithRevision:1
                                             revisionAfterDelegation:nil
                                                              secure:secure
                                                           preceding:nil
                                                          correction:nil
                                                        privateInput:nil
                                                            vertical:NO
                                             immediateLiveConversion:NO
                                                  suppressSuggestion:NO];
  SessionCommand command;
  EXPECT_CALL(*mock_, SendCommandWithContext(_, _, NotNull()))
      .WillOnce(DoAll(SaveArg<0>(&command), Return(true)));
  [bridge_ reconvert:@"あ\nい" callback:nil context:context];
  EXPECT_EQ(command.type(), SessionCommand::CONVERT_REVERSE);
  EXPECT_EQ(command.text(), "あ\nい");
  EXPECT_TRUE(command.defer_reconversion());
}

// Even a caller holding stale text must not put it into either context
// field when sending the command under protection (#226, 5594 and 5609).
TEST_F(SwiftMozcBridgeTest, ProtectedActionsDropBothPrefixes) {
  using mozc::commands::Context;
  using mozc::commands::SessionCommand;
  TitiqKeyContext *context = [[TitiqKeyContext alloc] initWithRevision:1
                                             revisionAfterDelegation:nil
                                                              secure:YES
                                                           preceding:@"前"
                                                          correction:@"前の文"
                                                        privateInput:nil
                                                            vertical:NO
                                             immediateLiveConversion:NO
                                                  suppressSuggestion:NO];
  for (auto type : {SessionCommand::SELECT_CANDIDATE, SessionCommand::TOGGLE_HIRAGANA_KATAKANA,
                    SessionCommand::COMMIT_RAW_TEXT}) {
    Context sent;
    SessionCommand command;
    EXPECT_CALL(*mock_, SendCommandWithContext(_, _, NotNull()))
        .WillOnce(DoAll(SaveArg<0>(&command), SaveArg<1>(&sent), Return(true)));
    if (type == SessionCommand::SELECT_CANDIDATE) {
      [bridge_ candidate:TitiqRowActionSelect category:TitiqCandidateCategoryConversion
              identifier:1 value:@"候補" reading:nil context:context];
    } else {
      const auto action = type == SessionCommand::COMMIT_RAW_TEXT ? TitiqActionCommitRaw : TitiqActionToggleKana;
      [bridge_ action:action mode:TitiqInputModeHiragana context:context];
    }
    testing::Mock::VerifyAndClearExpectations(mock_);
    EXPECT_EQ(command.type(), type);
    EXPECT_EQ(sent.input_field_type(), Context::PASSWORD);
    EXPECT_FALSE(sent.has_preceding_text());
    EXPECT_FALSE(sent.has_zenz_preceding_text());
  }
}

// The restored mark and the following Return are covered by UndoPreviewTests.
TEST_F(SwiftMozcBridgeTest, CtrlKReachesTheConverterAsAControlShortcut) {
  using mozc::commands::KeyEvent;
  NSEvent *event = [NSEvent keyEventWithType:NSEventTypeKeyDown
                                    location:NSZeroPoint
                               modifierFlags:NSEventModifierFlagControl
                                   timestamp:0
                                windowNumber:0
                                     context:nil
                                  characters:@"\x0b"
                 charactersIgnoringModifiers:@"k"
                                   isARepeat:NO
                                     keyCode:kVK_ANSI_K];
  TitiqMappedKey *key = [bridge_ mapEvent:event direct:NO];
  ASSERT_TRUE(key != nil);
  KeyEvent sent;
  EXPECT_CALL(*mock_, SendKeyWithContext(_, _, NotNull())).WillOnce(DoAll(SaveArg<0>(&sent), Return(true)));
  [bridge_ key:key test:NO mode:TitiqInputModeHiragana context:EmptyContext()];
  EXPECT_EQ(sent.key_code(), 'k');
  ASSERT_EQ(sent.modifier_keys_size(), 1);
  EXPECT_EQ(sent.modifier_keys(0), KeyEvent::CTRL);
}

TEST_F(SwiftMozcBridgeTest, ForwardsOptionalDelegationRevision) {
  NSEvent *event = [NSEvent keyEventWithType:NSEventTypeKeyDown
                                    location:NSZeroPoint
                               modifierFlags:0
                                   timestamp:0
                                windowNumber:0
                                     context:nil
                                  characters:@"\x7f"
                 charactersIgnoringModifiers:@"\x7f"
                                   isARepeat:NO
                                     keyCode:kVK_Delete];
  TitiqMappedKey *key = [bridge_ mapEvent:event direct:NO];
  ASSERT_TRUE(key != nil);
  EXPECT_EQ(key.family, TitiqKeyFamilyDelete);
  mozc::commands::Context absent;
  mozc::commands::Context supplied;
  EXPECT_CALL(*mock_, SendKeyWithContext(_, _, NotNull()))
      .WillOnce(DoAll(SaveArg<1>(&absent), Return(true)))
      .WillOnce(DoAll(SaveArg<1>(&supplied), Return(true)));
  [bridge_ key:key test:NO mode:TitiqInputModeHiragana context:EmptyContext()];
  [bridge_ key:key test:NO mode:TitiqInputModeHiragana context:EmptyContext(@42)];
  EXPECT_FALSE(absent.has_revision_after_delegation());
  EXPECT_EQ(supplied.revision(), 0);
  EXPECT_EQ(supplied.revision_after_delegation(), 42);
}

TEST_F(SwiftMozcBridgeTest, ModesAreSentByName) {
  const std::pair<TitiqInputMode, mozc::commands::CompositionMode> modes[] = {
      {TitiqInputModeDirect, mozc::commands::DIRECT},
      {TitiqInputModeHiragana, mozc::commands::HIRAGANA},
      {TitiqInputModeFullKatakana, mozc::commands::FULL_KATAKANA},
      {TitiqInputModeHalfASCII, mozc::commands::HALF_ASCII},
      {TitiqInputModeFullASCII, mozc::commands::FULL_ASCII},
      {TitiqInputModeHalfKatakana, mozc::commands::HALF_KATAKANA},
  };
  TitiqMappedKey *key = [bridge_ mapEvent:[NSEvent keyEventWithType:NSEventTypeKeyDown
                                                           location:NSZeroPoint
                                                      modifierFlags:0
                                                          timestamp:0
                                                       windowNumber:0
                                                            context:nil
                                                         characters:@"a"
                                        charactersIgnoringModifiers:@"a"
                                                          isARepeat:NO
                                                            keyCode:kVK_ANSI_A]
                                   direct:NO];
  ASSERT_TRUE(key != nil);
  for (const auto &[mode, expected] : modes) {
    mozc::commands::KeyEvent sent;
    EXPECT_CALL(*mock_, SendKeyWithContext(_, _, NotNull()))
        .WillOnce(DoAll(SaveArg<0>(&sent), Return(true)));
    [bridge_ key:key test:NO mode:mode context:EmptyContext()];
    testing::Mock::VerifyAndClearExpectations(mock_);
    EXPECT_EQ(sent.mode(), expected) << mode;
    mozc::commands::SessionCommand command;
    // Direct input is turning off, never a composition mode to switch to.
    if (mode == TitiqInputModeDirect) {
      EXPECT_CALL(*mock_, SendCommandWithContext(_, _, _)).Times(0);
    } else {
      EXPECT_CALL(*mock_, SendCommandWithContext(_, _, NotNull()))
          .WillOnce(DoAll(SaveArg<0>(&command), Return(true)));
    }
    [bridge_ action:TitiqActionMode mode:mode context:EmptyContext()];
    testing::Mock::VerifyAndClearExpectations(mock_);
    if (mode != TitiqInputModeDirect) {
      EXPECT_EQ(command.type(), mozc::commands::SessionCommand::SWITCH_COMPOSITION_MODE);
      EXPECT_EQ(command.composition_mode(), expected) << mode;
    }
  }
}

TEST_F(SwiftMozcBridgeTest, CandidateCategoriesAreSentByName) {
  const std::pair<TitiqCandidateCategory, mozc::commands::Category> categories[] = {
      {TitiqCandidateCategoryConversion, mozc::commands::CONVERSION},
      {TitiqCandidateCategoryPrediction, mozc::commands::PREDICTION},
      {TitiqCandidateCategorySuggestion, mozc::commands::SUGGESTION},
      {TitiqCandidateCategoryTransliteration, mozc::commands::TRANSLITERATION},
      {TitiqCandidateCategoryUsage, mozc::commands::USAGE},
  };
  for (const auto &[category, expected] : categories) {
    mozc::commands::SessionCommand command;
    EXPECT_CALL(*mock_, SendCommandWithContext(_, _, NotNull()))
        .WillOnce(DoAll(SaveArg<0>(&command), Return(true)));
    [bridge_ candidate:TitiqRowActionSelect
              category:category
            identifier:3
                 value:@"候補"
               reading:nil
               context:EmptyContext()];
    testing::Mock::VerifyAndClearExpectations(mock_);
    EXPECT_EQ(command.type(), mozc::commands::SessionCommand::SELECT_CANDIDATE);
    EXPECT_EQ(command.candidate_category(), expected) << category;
  }
}

// What an event may wait for reaches the client as it is (#478).
TEST_F(SwiftMozcBridgeTest, PatienceIsHandedOver) {
  using mozc::client::Patience;
  const std::pair<TitiqPatience, Patience::Answer> answers[] = {
      {TitiqPatienceWait, Patience::kWait},
      {TitiqPatienceAsk, Patience::kAsk},
      {TitiqPatienceLeave, Patience::kLeave},
  };
  for (const auto &[answer, expected] : answers) {
    for (const BOOL flag : {NO, YES}) {
      [bridge_ allow:answer
               until:5'000'000'000
            cutShort:!flag
                full:flag
               typed:flag
          newSession:!flag
            replaces:flag];
      ASSERT_TRUE(mock_->patience.has_value());
      EXPECT_EQ(mock_->patience->answer, expected);
      EXPECT_EQ(mock_->patience->deadline, absl::UnixEpoch() + absl::Seconds(5));
      EXPECT_EQ(mock_->patience->cut_short, !flag);
      EXPECT_EQ(mock_->patience->full, static_cast<bool>(flag));
      EXPECT_EQ(mock_->patience->typed, static_cast<bool>(flag));
      EXPECT_EQ(mock_->patience->new_session, !flag);
      EXPECT_EQ(mock_->patience->replaces, static_cast<bool>(flag));
    }
  }
  EXPECT_EQ([TitiqMozcBridge limit:TitiqLimitKey], 1'000'000'000);
  EXPECT_EQ([TitiqMozcBridge limit:TitiqLimitBrief], 200'000'000);
  EXPECT_EQ([TitiqMozcBridge limit:TitiqLimitEvent], 1'500'000'000);
  EXPECT_EQ([TitiqMozcBridge limit:TitiqLimitMarkedWrite], 2'000'000'000);
  EXPECT_EQ([TitiqMozcBridge limit:TitiqLimitWrite], 2'500'000'000);
}

// The converter is told that it stays off, never switched to a mode.
TEST_F(SwiftMozcBridgeTest, StayingOffTurnsTheConverterOff) {
  mozc::commands::SessionCommand command;
  EXPECT_CALL(*mock_, SendCommandWithContext(_, _, NotNull()))
      .WillOnce(DoAll(SaveArg<0>(&command), Return(true)));
  [bridge_ action:TitiqActionStayOff mode:TitiqInputModeDirect context:EmptyContext()];
  EXPECT_EQ(command.type(), mozc::commands::SessionCommand::TURN_OFF_IME);
}

// Read before a key, and once more after the converter was started: the key
// is mapped with these settings, and the field is not touched.
TEST_F(SwiftMozcBridgeTest, SettingsAreReadBeforeAKeyWithoutTheField) {
  Config config;
  config.set_preedit_method(Config::KANA);
  config.set_yen_sign_character(Config::BACKSLASH);
  config.set_use_japanese_layout(true);
  EXPECT_CALL(*mock_, GetConfig(NotNull()))
      .WillOnce(Return(false))
      .WillOnce(DoAll(SetArgPointee<0>(config), Return(true)));
  EXPECT_CALL(*mock_, EnsureConnection()).WillOnce(Return(true));
  EXPECT_CALL(*mock_, set_client_capability(_));
  EXPECT_TRUE([bridge_ configureDeletion:YES suppressLive:NO bind:nil]);
  EXPECT_TRUE(bridge_.japaneseLayout);
  EXPECT_EQ(DirectYen().family, TitiqKeyFamilyBackslash);
  EXPECT_EQ(KanaOfTheAKey(), "ち");
}

TEST_F(SwiftMozcBridgeTest, UnreadableConfigFails) {
  EXPECT_CALL(*mock_, GetConfig(NotNull())).WillOnce(Return(false));
  EXPECT_CALL(*mock_, set_client_capability(_)).Times(0);
  __block int bindings = 0;
  const BOOL configured = [bridge_ configureDeletion:YES suppressLive:NO bind:^BOOL(BOOL layout) {
    ++bindings;
    EXPECT_FALSE(layout);
    return YES;
  }];
  EXPECT_FALSE(configured);
  EXPECT_EQ(bindings, 1);
}

// While the host tries the layout, keys still use the last accepted settings.
TEST_F(SwiftMozcBridgeTest, RejectedLayoutKeepsBothKeyMappingsUntilSuccess) {
  Config old;
  old.set_preedit_method(Config::KANA);
  old.set_yen_sign_character(Config::BACKSLASH);
  old.set_use_live_conversion(true);
  old.set_use_zenz_live_correction(true);
  old.set_zenz_live_correction_left_context_length(23);
  Configure(old, YES, NO);
  Config next;
  next.set_use_japanese_layout(true);
  EXPECT_CALL(*mock_, GetConfig(NotNull())).WillOnce(DoAll(SetArgPointee<0>(next), Return(true)));
  EXPECT_CALL(*mock_, set_client_capability(_)).Times(0);
  __block int bindings = 0;
  const BOOL accepted = [bridge_ configureDeletion:NO suppressLive:YES bind:^BOOL(BOOL layout) {
    ++bindings;
    EXPECT_TRUE(layout);
    EXPECT_EQ(DirectYen().family, TitiqKeyFamilyBackslash);
    return NO;
  }];
  EXPECT_FALSE(accepted);
  EXPECT_EQ(bindings, 1);
  EXPECT_TRUE(bridge_.liveConversion);
  EXPECT_TRUE(bridge_.correctionContext);
  EXPECT_EQ(bridge_.reconversionLength, 23);
  EXPECT_TRUE(bridge_.yenAsBackslash);
  EXPECT_EQ(DirectYen().family, TitiqKeyFamilyBackslash);
  EXPECT_EQ(KanaOfTheAKey(), "ち");

  Configure(next, NO, YES);
  EXPECT_FALSE(bridge_.liveConversion);
  EXPECT_FALSE(bridge_.correctionContext);
  EXPECT_EQ(bridge_.reconversionLength, 0);
  EXPECT_FALSE(bridge_.yenAsBackslash);
  EXPECT_TRUE(DirectYen() == nil);
  EXPECT_EQ(KanaOfTheAKey(), "");
}

// Losing the field cannot undo a newer field's successful configuration.
TEST_F(SwiftMozcBridgeTest, InterruptedLayoutKeepsTheNewOwnersMapping) {
  Configure(Config(), YES, NO);
  Config outer;
  outer.set_use_japanese_layout(true);
  Config inner;
  inner.set_preedit_method(Config::KANA);
  inner.set_yen_sign_character(Config::BACKSLASH);
  EXPECT_CALL(*mock_, GetConfig(NotNull()))
      .WillOnce(DoAll(SetArgPointee<0>(outer), Return(true)))
      .WillOnce(DoAll(SetArgPointee<0>(inner), Return(true)));
  Capability capability;
  EXPECT_CALL(*mock_, set_client_capability(_)).WillOnce(SaveArg<0>(&capability));
  const BOOL accepted = [bridge_ configureDeletion:YES suppressLive:NO bind:^BOOL(BOOL layout) {
    EXPECT_TRUE(layout);
    const BOOL nested = [bridge_ configureDeletion:NO suppressLive:YES bind:^BOOL(BOOL nestedLayout) {
      EXPECT_FALSE(nestedLayout);
      return YES;
    }];
    EXPECT_TRUE(nested);
    return NO;
  }];
  EXPECT_FALSE(accepted);
  EXPECT_EQ(capability.text_deletion(), Capability::NO_TEXT_DELETION_CAPABILITY);
  EXPECT_TRUE(capability.suppress_live_conversion());
  EXPECT_EQ(DirectYen().family, TitiqKeyFamilyBackslash);
  EXPECT_EQ(KanaOfTheAKey(), "ち");
}

}  // namespace
