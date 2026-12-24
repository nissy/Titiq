// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

// The manager opens its file once per process, so this needs its own.

#include <string>

#include "base/file_util.h"
#include "base/system_util.h"
#include "config/character_form_manager.h"
#include "protocol/config.pb.h"
#include "testing/gmock.h"
#include "testing/gunit.h"
#include "testing/mozctest.h"

namespace mozc {
namespace config {
namespace {

class CharacterFormManagerClosedStorageTest
    : public testing::TestWithTempUserProfile {};

// A directory in the place of the file: it can be neither opened nor made
// (#496).
TEST_F(CharacterFormManagerClosedStorageTest, WorksWithoutItsFile) {
  ASSERT_OK(FileUtil::CreateDirectory(
      FileUtil::JoinPath(SystemUtil::GetUserProfileDirectory(), "cform.db")));
  CharacterFormManager* manager =
      CharacterFormManager::GetCharacterFormManager();
  manager->SetDefaultRule();
  manager->AddConversionRule("0", Config::LAST_FORM);
  manager->AddConversionRule("A", Config::LAST_FORM);
  const Config::CharacterForm before = manager->GetConversionCharacterForm("0");
  manager->SetCharacterForm("0", Config::HALF_WIDTH);
  manager->SetCharacterForm("A", Config::HALF_WIDTH);
  manager->GuessAndSetCharacterForm("１２３");
  EXPECT_EQ(manager->GetConversionCharacterForm("0"), before);
  manager->ClearHistory();
}

}  // namespace
}  // namespace config
}  // namespace mozc
