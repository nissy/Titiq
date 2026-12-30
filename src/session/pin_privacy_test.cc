// Copyright 2026 Titiq contributors.
#include <memory>
#include <string>
#include <string_view>
#include <utility>

#include "absl/cleanup/cleanup.h"
#include "absl/synchronization/notification.h"
#include "absl/time/time.h"
#include "base/file/temp_dir.h"
#include "base/file_util.h"
#include "base/system_util.h"
#include "composer/table.h"
#include "engine/engine.h"
#include "engine/engine_factory.h"
#include "engine/modules.h"
#include "engine/pinned_candidate_store.h"
#include "prediction/user_history_storage.h"
#include "protocol/candidate_window.pb.h"
#include "protocol/commands.pb.h"
#include "protocol/config.pb.h"
#include "session/session.h"
#include "session/zenz_live_corrector.h"
#include "session/zenz_test_peer.h"
#include "testing/gunit.h"
#include "testing/mozctest.h"

namespace mozc::session {

namespace {

using commands::KeyEvent;
using commands::SessionCommand;
using engine::PinnedCandidateStore;

constexpr char kReading[] = "かんじ";
constexpr char kValue[] = "漢字";
constexpr char kDefault[] = "感じ";

struct Privacy {
  const char* name;
  bool config;
  bool request;
  bool allow_pin;
};

constexpr Privacy kModes[] = {
    {"normal", false, false, true},
    {"config", true, false, false},
    {"request", false, true, false},
    {"both", true, true, false},
};

class PinPrivacyTest : public ::testing::Test {
 protected:
  void SetUp() override {
    // The singleton captures its profile once, including across --gtest_repeat.
    static const TempDirectory profile = testing::MakeTempDirectoryOrDie();
    SystemUtil::SetUserProfileDirectory(profile.path());
    path_ = FileUtil::JoinPath(profile.path(), "pinned_candidates.tsv");
    // Verify the private marker before any mutation through the singleton.
    ASSERT_TRUE(PinnedCandidateStore(path_).Pin("profile", profile.path()));
    ASSERT_EQ(PinnedCandidateStore::Instance().Lookup("profile"),
              profile.path());
    auto engine = EngineFactory::Create();
    ASSERT_TRUE(engine.ok()) << engine.status();
    engine_ = std::move(*engine);
    engine_->GetModulesForTesting().GetUserHistoryStorage().Wait();
  }

  std::unique_ptr<Engine> engine_;
  std::string path_;
};

config::Config MakeConfig(bool live, bool check) {
  config::Config config;
  config.set_use_live_conversion(live);
  config.set_use_auto_conversion(false);
  config.set_use_zenz_live_correction(check);
  config.set_live_conversion_min_key_length(3);
  config.set_zenz_live_correction_min_key_length(3);
  config.set_show_candidate_window_on_initial_conversion(true);
  return config;
}

void Type(Session& session, const config::Config& config,
          const commands::Request& request, std::string_view raw,
          commands::Command& command) {
  session.SetConfig(config);
  session.SetRequest(request);
  auto table = std::make_shared<composer::Table>();
  ASSERT_TRUE(table->InitializeWithRequestAndConfig(request, config));
  session.SetTable(table);
  for (char key : raw) {
    command.Clear();
    command.mutable_input()->set_type(commands::Input::SEND_KEY);
    command.mutable_input()->mutable_key()->set_key_code(key);
    ASSERT_TRUE(session.SendKey(&command));
  }
  ASSERT_EQ(command.output().live_conversion(), config.use_live_conversion());
}

bool Press(Session& session, KeyEvent::SpecialKey key, commands::Command& out) {
  out.Clear();
  out.mutable_input()->set_type(commands::Input::SEND_KEY);
  out.mutable_input()->mutable_key()->set_special_key(key);
  return session.SendKey(&out);
}

void SwitchMode(Session& session, config::Config config,
                commands::Request request, Privacy mode) {
  if (mode.config != config.incognito_mode()) {
    config.set_incognito_mode(mode.config);
    session.SetConfig(config);
  }
  if (mode.request != request.is_incognito_mode()) {
    request.set_is_incognito_mode(mode.request);
    session.SetRequest(request);
  }
}

int CheckWindow(const commands::CandidateWindow& window, Privacy mode,
                bool has_pin) {
  EXPECT_EQ(window.category(), commands::CONVERSION);
  EXPECT_EQ(window.has_pin_reading(), mode.allow_pin);
  if (mode.allow_pin) {
    EXPECT_EQ(window.pin_reading(), kReading);
  }
  for (const auto& row : window.candidate()) {
    if (row.has_id() && row.value() == kValue) {
      EXPECT_EQ(row.pin_eligible(), mode.allow_pin);
      EXPECT_EQ(row.pinned(), mode.allow_pin && has_pin);
      return row.id();
    }
  }
  ADD_FAILURE() << "Missing candidate " << kValue;
  return -1;
}

void CheckAction(Engine& engine, const std::string& path, bool live,
                 Privacy shown, Privacy current, SessionCommand::CommandType op,
                 bool move = false) {
  const bool had_pin = op == SessionCommand::UNPIN_CANDIDATE;
  auto& store = PinnedCandidateStore::Instance();
  if (had_pin) {
    ASSERT_TRUE(store.Pin(kReading, kValue));
  } else if (store.Lookup(kReading).has_value()) {
    ASSERT_TRUE(store.Unpin(kReading, kValue));
  }
  ASSERT_EQ(PinnedCandidateStore(path).Lookup(kReading).value_or(""),
            had_pin ? kValue : "");

  Session session(engine);
  config::Config config = MakeConfig(live, /*check=*/false);
  config.set_incognito_mode(shown.config);
  commands::Request request;
  request.set_is_incognito_mode(shown.request);
  commands::Command space;
  ASSERT_NO_FATAL_FAILURE(Type(session, config, request, "kanji", space));
  ASSERT_TRUE(Press(session, KeyEvent::SPACE, space));
  const int id = CheckWindow(space.output().candidate_window(), shown, had_pin);
  ASSERT_GE(id, 0);
  const auto& first = space.output().candidate_window().candidate(0).value();
  EXPECT_EQ(first, shown.allow_pin && had_pin ? kValue : kDefault);

  // Replay the original row even if the client has a stale menu or sends a
  // command that the current window does not offer.
  SwitchMode(session, config, request, current);
  if (move) {
    commands::Command next;
    ASSERT_TRUE(Press(session, KeyEvent::DOWN, next));
    ASSERT_EQ(CheckWindow(next.output().candidate_window(), current, had_pin),
              id);
  }
  commands::Command command;
  command.mutable_input()->set_type(commands::Input::SEND_COMMAND);
  auto* action = command.mutable_input()->mutable_command();
  action->set_type(op);
  action->set_id(id);
  action->set_pin_reading(kReading);
  action->set_text(kValue);
  ASSERT_TRUE(session.SendCommand(&command));

  const bool expected_pin = current.allow_pin ? !had_pin : had_pin;
  const auto& after = command.output().candidate_window();
  ASSERT_GE(CheckWindow(after, current, expected_pin), 0);
  // Pinning promotes the chosen row. Unpinning or rejecting a stale command
  // leaves the visible order intact until the next conversion.
  const bool promote = current.allow_pin && op == SessionCommand::PIN_CANDIDATE;
  EXPECT_EQ(after.candidate(0).value(), promote ? kValue : first);
  // A new instance reads the persisted record independently of the cache.
  PinnedCandidateStore disk(path);
  EXPECT_EQ(disk.Lookup(kReading).value_or(""), expected_pin ? kValue : "");
  EXPECT_EQ(disk.Lookup("profile"), SystemUtil::GetUserProfileDirectory());
}

TEST_F(PinPrivacyTest, ExplicitPinAfterLeavingIncognitoAndMovingFocus) {
  for (auto op :
       {SessionCommand::PIN_CANDIDATE, SessionCommand::UNPIN_CANDIDATE}) {
    CheckAction(*engine_, path_, false, kModes[1], kModes[0], op, true);
  }
}

TEST_F(PinPrivacyTest, PinAndUnpinUsePrivacyAtCommandTime) {
  for (bool live : {false, true}) {
    SCOPED_TRACE(live ? "live" : "manual");
    for (Privacy shown : kModes) {
      SCOPED_TRACE(shown.name);
      for (Privacy current : kModes) {
        SCOPED_TRACE(current.name);
        for (auto op : {SessionCommand::PIN_CANDIDATE,
                        SessionCommand::UNPIN_CANDIDATE}) {
          SCOPED_TRACE(op == SessionCommand::PIN_CANDIDATE ? "pin" : "unpin");
          CheckAction(*engine_, path_, live, shown, current, op);
        }
      }
    }
  }
}

std::string Preedit(const commands::Command& command) {
  std::string text;
  for (const auto& segment : command.output().preedit().segment()) {
    text += segment.value();
  }
  return text;
}

bool SendCallback(Session& session, commands::Command& command) {
  const auto callback = command.output().callback().session_command();
  command.Clear();
  command.mutable_input()->set_type(commands::Input::SEND_COMMAND);
  *command.mutable_input()->mutable_command() = callback;
  return session.SendCommand(&command);
}

void CheckPrivateConversion(const commands::Command& command) {
  const auto& window = command.output().candidate_window();
  ASSERT_EQ(window.category(), commands::CONVERSION);
  ASSERT_GT(window.candidate_size(), 0);
  EXPECT_EQ(window.candidate(0).value(), kDefault);
  EXPECT_EQ(Preedit(command), kDefault);
  EXPECT_FALSE(window.has_pin_reading());
  for (const auto& row : window.candidate()) {
    EXPECT_FALSE(row.pinned());
    EXPECT_FALSE(row.pin_eligible());
  }
}

enum class Action {
  kVisibleEnter,
  kHeldEnter,
  kCallback,
  kCallbackEnter,
  kSpace,
  kDeleteSpace,
  kDeleteEnter,
};

void CheckLiveSwitch(Engine& engine, Privacy current, Action action) {
  const bool deleting = action == Action::kDeleteSpace ||
                        action == Action::kDeleteEnter;
  const bool checking = action != Action::kVisibleEnter && !deleting;
  Session session(engine);
  SessionTestPeer::SetScorer(session, nullptr);
  const auto config = MakeConfig(/*live=*/true, checking);
  commands::Command command;
  ASSERT_NO_FATAL_FAILURE(
      Type(session, config, {}, deleting ? "kanjiru" : "kanji", command));
  if (deleting) {
    ASSERT_TRUE(Press(session, KeyEvent::BACKSPACE, command));
  }
  const std::string shown = Preedit(command);
  ASSERT_FALSE(shown.empty());
  ASSERT_EQ(command.output().has_callback(), checking);
  if (action == Action::kVisibleEnter) {
    ASSERT_EQ(shown, kValue);
  } else {
    ASSERT_TRUE(command.output().live_conversion_pending());
    ASSERT_NE(shown, kValue);
  }

  SwitchMode(session, config, {}, current);
  if (action == Action::kVisibleEnter || action == Action::kHeldEnter ||
      action == Action::kDeleteEnter) {
    ASSERT_TRUE(Press(session, KeyEvent::ENTER, command));
    EXPECT_EQ(command.output().result().value(), shown);
    return;
  }
  if (action == Action::kCallback || action == Action::kCallbackEnter) {
    ASSERT_TRUE(SendCallback(session, command));
    EXPECT_EQ(Preedit(command), shown);
    EXPECT_FALSE(command.output().has_callback());
    if (action == Action::kCallbackEnter) {
      ASSERT_TRUE(Press(session, KeyEvent::ENTER, command));
      EXPECT_EQ(command.output().result().value(), shown);
      return;
    }
  }
  ASSERT_TRUE(Press(session, KeyEvent::SPACE, command));
  CheckPrivateConversion(command);
}

TEST_F(PinPrivacyTest, EnterKeepsShownTextAndPendingPinsStayHidden) {
  ASSERT_TRUE(PinnedCandidateStore::Instance().Pin(kReading, kValue));
  for (Privacy current : kModes) {
    if (current.allow_pin) continue;
    SCOPED_TRACE(current.name);
    for (Action action : {Action::kVisibleEnter, Action::kHeldEnter,
                          Action::kCallback, Action::kCallbackEnter,
                          Action::kSpace, Action::kDeleteSpace,
                          Action::kDeleteEnter}) {
      SCOPED_TRACE(static_cast<int>(action));
      CheckLiveSwitch(*engine_, current, action);
    }
  }
}

TEST_F(PinPrivacyTest, CancelCheckUsesCurrentRankingThenCommitsThatText) {
  ASSERT_TRUE(PinnedCandidateStore::Instance().Pin(kReading, kValue));
  const auto config = MakeConfig(/*live=*/true, /*check=*/true);
  for (Privacy current : kModes) {
    SCOPED_TRACE(current.name);
    Session session(*engine_);
    SessionTestPeer::SetScorer(session, nullptr);
    commands::Command command;
    ASSERT_NO_FATAL_FAILURE(Type(session, config, {}, "kanji", command));
    ASSERT_TRUE(command.output().live_conversion_pending());
    SwitchMode(session, config, {}, current);
    command.Clear();
    command.mutable_input()->set_type(commands::Input::SEND_KEY);
    auto* key = command.mutable_input()->mutable_key();
    key->set_special_key(KeyEvent::DEL);
    key->add_modifier_keys(KeyEvent::CTRL);
    ASSERT_TRUE(session.SendKey(&command));
    const std::string expected = current.allow_pin ? kValue : kDefault;
    EXPECT_EQ(Preedit(command), expected);
    EXPECT_FALSE(command.output().live_conversion_pending());
    ASSERT_TRUE(Press(session, KeyEvent::ENTER, command));
    EXPECT_EQ(command.output().result().value(), expected);
  }
}

struct HeldInput {
  const char* phase;
  bool deleting;
  bool checking;
  const char* with_consonant;
};

// Without a check the new reading is converted immediately after deletion.
constexpr HeldInput kHeldInputs[] = {
    {"waiting for a check", false, true, "かんじk"},
    {"after deletion with checks", true, true, "かんじk"},
    {"after deletion without checks", true, false, "感じk"},
};

void CheckPendingConsonant(Session& session, const char* expected) {
  commands::Command command;
  command.mutable_input()->set_type(commands::Input::SEND_KEY);
  command.mutable_input()->mutable_key()->set_key_code('k');
  ASSERT_TRUE(session.SendKey(&command));
  EXPECT_FALSE(command.output().has_result());
  EXPECT_EQ(Preedit(command), expected);
}

TEST_F(PinPrivacyTest, UndoRestoresEditableReadingAfterPrivacySwitch) {
  ASSERT_TRUE(PinnedCandidateStore::Instance().Pin(kReading, kValue));
  for (const auto& [phase, deleting, checking, expected] : kHeldInputs) {
    SCOPED_TRACE(phase);
    const auto config = MakeConfig(/*live=*/true, checking);
    for (Privacy current : kModes) {
      if (current.allow_pin) continue;
      SCOPED_TRACE(current.name);
      Session session(*engine_);
      SessionTestPeer::SetScorer(session, nullptr);
      commands::Capability capability;
      capability.set_text_deletion(commands::Capability::DELETE_PRECEDING_TEXT);
      session.set_client_capability(capability);

      commands::Command typed;
      ASSERT_NO_FATAL_FAILURE(
          Type(session, config, {}, deleting ? "kanjiru" : "kanji", typed));
      ASSERT_EQ(typed.output().has_callback(), checking);
      commands::Command command;
      if (deleting) {
        ASSERT_TRUE(Press(session, KeyEvent::BACKSPACE, command));
      }
      const auto& held = deleting ? command : typed;
      ASSERT_TRUE(held.output().live_conversion_pending());
      ASSERT_EQ(Preedit(held), kReading);
      SwitchMode(session, config, {}, current);
      ASSERT_TRUE(Press(session, KeyEvent::ENTER, command));
      ASSERT_EQ(command.output().result().value(), kReading);

      command.Clear();
      command.mutable_input()->set_type(commands::Input::SEND_COMMAND);
      command.mutable_input()->mutable_command()->set_type(
          SessionCommand::UNDO);
      ASSERT_TRUE(session.SendCommand(&command));
      EXPECT_EQ(command.output().deletion_range().offset(), -3);
      EXPECT_EQ(command.output().deletion_range().length(), 3);
      EXPECT_FALSE(command.output().has_result());
      EXPECT_EQ(Preedit(command), kReading);
      if (checking) {
        ASSERT_TRUE(SendCallback(session, typed));
        EXPECT_EQ(Preedit(typed), kReading);
        EXPECT_FALSE(typed.output().has_result());
        EXPECT_FALSE(typed.output().has_callback());
      }

      // Edit the restored reading and convert it again under the current mode.
      ASSERT_NO_FATAL_FAILURE(CheckPendingConsonant(session, expected));
      ASSERT_TRUE(Press(session, KeyEvent::BACKSPACE, command));
      ASSERT_TRUE(Press(session, KeyEvent::SPACE, command));
      CheckPrivateConversion(command);
    }
  }
}

TEST_F(PinPrivacyTest, ReturningToNormalRestoresPinsOnUnseenConversion) {
  ASSERT_TRUE(PinnedCandidateStore::Instance().Pin(kReading, kValue));
  for (Privacy initial : kModes) {
    if (initial.allow_pin) continue;
    SCOPED_TRACE(initial.name);
    Session session(*engine_);
    SessionTestPeer::SetScorer(session, nullptr);
    auto config = MakeConfig(/*live=*/true, /*check=*/true);
    config.set_incognito_mode(initial.config);
    commands::Request request;
    request.set_is_incognito_mode(initial.request);
    commands::Command command;
    ASSERT_NO_FATAL_FAILURE(Type(session, config, request, "kanji", command));
    ASSERT_TRUE(command.output().live_conversion_pending());
    SwitchMode(session, config, request, kModes[0]);
    ASSERT_TRUE(Press(session, KeyEvent::SPACE, command));
    const auto& window = command.output().candidate_window();
    ASSERT_GT(window.candidate_size(), 0);
    EXPECT_EQ(window.candidate(0).value(), kValue);
    EXPECT_TRUE(window.candidate(0).pinned());
    EXPECT_EQ(Preedit(command), kValue);
  }
}

TEST_F(PinPrivacyTest, PendingConsonantExtendsTheDisplayBeforeTheSwitch) {
  ASSERT_TRUE(PinnedCandidateStore::Instance().Pin(kReading, kValue));
  for (const auto& [phase, deleting, checking, expected] : kHeldInputs) {
    SCOPED_TRACE(phase);
    const auto config = MakeConfig(/*live=*/true, checking);
    // The normal row is the same edit without an intervening mode switch.
    for (Privacy current : kModes) {
      SCOPED_TRACE(current.name);
      Session session(*engine_);
      SessionTestPeer::SetScorer(session, nullptr);
      commands::Command command;
      ASSERT_NO_FATAL_FAILURE(
          Type(session, config, {}, deleting ? "kanjiru" : "kanji", command));
      if (deleting) {
        ASSERT_TRUE(Press(session, KeyEvent::BACKSPACE, command));
      }
      ASSERT_TRUE(command.output().live_conversion_pending());
      ASSERT_EQ(command.output().has_callback(), !deleting);
      ASSERT_EQ(Preedit(command), kReading);

      SwitchMode(session, config, {}, current);
      CheckPendingConsonant(session, expected);
    }
  }
}

TEST_F(PinPrivacyTest, PrivacyMovesBetweenSourcesBeforeRedraw) {
  ASSERT_TRUE(PinnedCandidateStore::Instance().Pin(kReading, kValue));
  enum class Change { kConfigToRequest, kRequestToConfig, kDisableCheck };
  for (Change change : {Change::kConfigToRequest, Change::kRequestToConfig,
                        Change::kDisableCheck}) {
    SCOPED_TRACE(static_cast<int>(change));
    Session session(*engine_);
    SessionTestPeer::SetScorer(session, nullptr);
    auto config = MakeConfig(/*live=*/true, /*check=*/true);
    config.set_incognito_mode(change == Change::kConfigToRequest);
    commands::Request request;
    request.set_is_incognito_mode(change == Change::kRequestToConfig);
    commands::Command command;
    ASSERT_NO_FATAL_FAILURE(Type(session, config, request, "kanji", command));
    ASSERT_TRUE(command.output().live_conversion_pending());
    ASSERT_TRUE(command.output().has_callback());
    ASSERT_NE(Preedit(command), kValue);

    // The two updates arrive separately, with no key or redraw in between.
    // No pin from the intermediate normal mode may reach the next display.
    config.set_incognito_mode(change == Change::kRequestToConfig);
    config.set_use_zenz_live_correction(change != Change::kDisableCheck);
    request.set_is_incognito_mode(change != Change::kRequestToConfig);
    if (change == Change::kRequestToConfig) {
      session.SetRequest(request);
      session.SetConfig(config);
    } else {
      session.SetConfig(config);
      session.SetRequest(request);
    }
    ASSERT_TRUE(SendCallback(session, command));
    EXPECT_FALSE(Preedit(command).empty());
    EXPECT_NE(Preedit(command), kValue);
    ASSERT_TRUE(Press(session, KeyEvent::SPACE, command));
    CheckPrivateConversion(command);
  }
}

// Hold the answer until the session has handled the original Space callback.
class PausedScorer : public ZenzClient {
 public:
  struct Check {
    absl::Notification started;
    absl::Notification resume;
    std::string target;
  };

  explicit PausedScorer(Check& check) : check_(check) {}

  bool IsAvailable() const override { return true; }

  ZenzLiveResponse Convert(const ZenzLiveRequest& request) override {
    if (!check_.started.HasBeenNotified()) {
      check_.target = request.verify_target;
      check_.started.Notify();
      EXPECT_TRUE(
          check_.resume.WaitForNotificationWithTimeout(absl::Seconds(2)));
    }
    ZenzLiveResponse response;
    response.generation = request.generation;
    response.key = request.key;
    return response;
  }

 private:
  Check& check_;
};

TEST_F(PinPrivacyTest, PendingSpaceSurvivesPrivacyChangeWithoutLiveConversion) {
  ASSERT_TRUE(PinnedCandidateStore::Instance().Pin(kReading, kValue));
  const auto config = MakeConfig(/*live=*/false, /*check=*/true);
  for (Privacy current : kModes) {
    if (current.allow_pin) continue;
    SCOPED_TRACE(current.name);
    PausedScorer::Check check;
    Session session(*engine_);
    absl::Cleanup resume = [&] { check.resume.Notify(); };
    SessionTestPeer::SetScorer(session, std::make_unique<PausedScorer>(check));
    commands::Command command;
    ASSERT_NO_FATAL_FAILURE(Type(session, config, {}, "kanji", command));
    ASSERT_TRUE(Press(session, KeyEvent::SPACE, command));
    ASSERT_TRUE(command.output().zenz_live_correction_pending());
    ASSERT_TRUE(command.output().has_callback());
    ASSERT_EQ(Preedit(command), kReading);
    ASSERT_TRUE(check.started.WaitForNotificationWithTimeout(absl::Seconds(2)));
    EXPECT_EQ(check.target, kValue);
    SwitchMode(session, config, {}, current);
    ASSERT_TRUE(SendCallback(session, command));
    ASSERT_FALSE(command.output().has_callback());
    EXPECT_FALSE(command.output().zenz_live_correction_pending());
    CheckPrivateConversion(command);
  }
}

}  // namespace
}  // namespace mozc::session
