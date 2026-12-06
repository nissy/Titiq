// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause
#include <QAction>
#include <QApplication>
#include <QCheckBox>
#include <QComboBox>
#include <QDialogButtonBox>
#include <QInputDialog>
#include <QKeyEvent>
#include <QLineEdit>
#include <QMenu>
#include <QMessageBox>
#include <QPushButton>
#include <QSpinBox>
#include <QTabWidget>
#include <QTableWidget>
#include <QTimer>
#include <algorithm>
#include <memory>
#include <string>
#include <utility>

#include "client/client.h"
#include "config/config_handler.h"
#include "gui/config_dialog/config_dialog.h"
#include "gui/config_dialog/keybinding_editor.h"
#include "gui/config_dialog/keymap_editor.h"
#include "gui/config_dialog/roman_table_editor.h"
#include "gui/dictionary_tool/dictionary_tool.h"
#include "testing/gunit.h"
#include "testing/mozctest.h"

namespace mozc::gui {
using Config = config::Config;

// Use the real controls and their normal load and serialization paths, with
// an isolated profile and without changing any operating-system preferences.
class ConfigDialogPersistenceTest : public testing::TestWithTempUserProfile {
 protected:
  class LocalClient : public client::Client {
   public:
    commands::Output::ConfigUpdateResult CompareAndSetConfig(
        const Config& expected, const Config& requested,
        Config* saved) override {
      using Result = config::ConfigHandler::UpdateResult;
      switch (config::ConfigHandler::CompareAndSetConfig(expected, requested,
                                                         saved)) {
        case Result::kSuccess:
          return commands::Output::CONFIG_UPDATE_SUCCESS;
        case Result::kConflict:
          return commands::Output::CONFIG_UPDATE_CONFLICT;
        default:
          return commands::Output::CONFIG_UPDATE_FAILED;
      }
    }
    bool CheckVersionOrRestartServer() override { return true; }
    bool GetConfig(Config* config) override {
      *config = config::ConfigHandler::GetCopiedConfig();
      return true;
    }
  };
  class LocalFactory : public client::ClientFactoryInterface {
   public:
    std::unique_ptr<client::ClientInterface> NewClient() override {
      return std::make_unique<LocalClient>();
    }
  };
  static void SetUpTestSuite() {
    static int argc = 1;
    static char name[] = "config_dialog_persistence_test";
    static char* argv[] = {name, nullptr};
    qputenv("QT_QPA_PLATFORM", "offscreen");
    app_ = std::make_unique<QApplication>(argc, argv);
  }
  static void TearDownTestSuite() { app_.reset(); }
  void SetUp() override {
    config::ConfigHandler::Reload();
    client::ClientFactory::SetClientFactory(&factory_);
  }
  void TearDown() override { client::ClientFactory::SetClientFactory(nullptr); }
  static bool Apply(ConfigDialog& dialog) { return dialog.Update(); }
  static Config ReadControls(const ConfigDialog& dialog) {
    Config config;
    dialog.ConvertToProto(&config);
    return config;
  }
  static bool UpdateSystemCheckbox(QCheckBox* checkbox, bool initial,
                                   bool actual, bool (*apply)(bool)) {
    return ConfigDialog::UpdateSystemCheckbox(checkbox, initial, actual, apply);
  }
#ifdef __APPLE__
  static bool UpdateLoginItem(ConfigDialog& dialog, bool actual,
                              bool (*apply)(bool)) {
    return ConfigDialog::UpdateSystemCheckbox(
        dialog.startupCheckBox, dialog.initial_startup_enabled_, actual, apply);
  }
  static void MarkApplied(ConfigDialog& dialog) {
    dialog.RecordCurrentStateAsApplied();
  }
#endif

 private:
  inline static std::unique_ptr<QApplication> app_;
  LocalFactory factory_;
};

TEST_F(ConfigDialogPersistenceTest,
       UnrelatedApplyPreservesLegacyValuesAndPresence) {
  Config profile;
  profile.set_suggestions_size(16);
  profile.set_zenz_live_correction_profile(std::string(135, 'a'));
  profile.set_external_dictionary_path("/legacy.tsv");
  profile.set_enable_external_dictionary(true);
  profile.set_candidate_ruby_font_name("Legacy font");
  ASSERT_TRUE(config::ConfigHandler::SetConfig(profile));
  Config expected = config::ConfigHandler::GetCopiedConfig();
  ConfigDialog dialog;
  EXPECT_TRUE(ReadControls(dialog).SerializeAsString() ==
              expected.SerializeAsString());
  auto* history = dialog.findChild<QCheckBox*>("historySuggestCheckBox");
  ASSERT_NE(history, nullptr);
  history->toggle();
  expected.set_use_history_suggest(history->isChecked());
  EXPECT_TRUE(ReadControls(dialog).SerializeAsString() ==
              expected.SerializeAsString());
  ASSERT_TRUE(Apply(dialog));
  config::ConfigHandler::Reload();
  ConfigDialog reopened;
  const Config saved = ReadControls(reopened);
  EXPECT_EQ(saved.suggestions_size(), 16);
  EXPECT_EQ(saved.zenz_live_correction_profile(), std::string(135, 'a'));
  EXPECT_EQ(saved.external_dictionary_path(), "/legacy.tsv");
  EXPECT_EQ(saved.external_dictionary_paths_size(), 0);
  EXPECT_FALSE(saved.has_ruby_window_font_name());
  EXPECT_EQ(saved.use_history_suggest(), expected.use_history_suggest());
}

TEST_F(ConfigDialogPersistenceTest, CleanOkAfterApplyKeepsNewerSettings) {
  ASSERT_TRUE(config::ConfigHandler::SetConfig(Config()));
  ConfigDialog dialog;
  auto* history = dialog.findChild<QCheckBox*>("historySuggestCheckBox");
  ASSERT_NE(history, nullptr);
  history->toggle();
  ASSERT_TRUE(Apply(dialog));
  Config latest = config::ConfigHandler::GetCopiedConfig();
  latest.set_suggestions_size(7);
  ASSERT_TRUE(config::ConfigHandler::SetConfig(latest));
  history->toggle();
  bool warned = false;
  QTimer::singleShot(0, &dialog, [&] {
    if (auto* box = qobject_cast<QMessageBox*>(QApplication::activeModalWidget())) {
      warned = true;
      box->accept();
    }
  });
  EXPECT_FALSE(Apply(dialog));
  EXPECT_TRUE(warned);
  history->toggle();
  auto* buttons = dialog.findChild<QDialogButtonBox*>("configDialogButtonBox");
  ASSERT_NE(buttons, nullptr);
  ASSERT_FALSE(buttons->button(QDialogButtonBox::Apply)->isEnabled());
  dialog.show();
  QTimer::singleShot(0, &dialog, [] {
    if (auto* box = qobject_cast<QMessageBox*>(QApplication::activeModalWidget())) {
      ADD_FAILURE() << "Closing with no pending changes must not report a conflict";
      box->accept();
    }
  });
  buttons->button(QDialogButtonBox::Ok)->click();
  EXPECT_FALSE(dialog.isVisible());
  config::ConfigHandler::Reload();
  EXPECT_EQ(config::ConfigHandler::GetCopiedConfig().suggestions_size(), 7);
  EXPECT_EQ(config::ConfigHandler::GetCopiedConfig().use_history_suggest(),
            history->isChecked());
}

TEST_F(ConfigDialogPersistenceTest, DictionaryToolOnlySavesEditedSettings) {
  Config initial;
  initial.set_external_dictionary_path("/legacy.tsv");
  ASSERT_TRUE(config::ConfigHandler::SetConfig(initial));
  const Config before = config::ConfigHandler::GetCopiedConfig();
  ConfigDialog settings;
  DictionaryTool tool;
  ASSERT_TRUE(tool.IsAvailable());
  QPushButton* manage = nullptr;
  for (auto* button : tool.findChildren<QPushButton*>()) {
    if (button->text() == QStringLiteral("外部辞書の設定")) manage = button;
  }
  ASSERT_NE(manage, nullptr);
  const auto edit = [&](auto change,
                        QDialogButtonBox::StandardButton action = QDialogButtonBox::Ok,
                        bool expect_warning = false) {
    QObject context;
    bool warned = false;
    QTimer::singleShot(0, &context, [&] {
      QWidget* modal = QApplication::activeModalWidget();
      ASSERT_NE(modal, nullptr);
      change(modal);
      auto* buttons = modal->findChild<QDialogButtonBox*>();
      ASSERT_NE(buttons, nullptr);
      QTimer::singleShot(0, &context, [&] {
        if (auto* box = qobject_cast<QMessageBox*>(QApplication::activeModalWidget())) {
          warned = true;
          box->accept();
        }
      });
      buttons->button(action)->click();
    });
    manage->click();
    EXPECT_EQ(warned, expect_warning);
  };
  edit([](QWidget*) {});
  config::ConfigHandler::Reload();
  EXPECT_EQ(config::ConfigHandler::GetCopiedConfig().SerializeAsString(),
            before.SerializeAsString());

  // An unchanged dictionary dialog must not make the open settings editor stale.
  auto* history = settings.findChild<QCheckBox*>("historySuggestCheckBox");
  ASSERT_NE(history, nullptr);
  history->toggle();
  QTimer::singleShot(0, &settings, [] {
    if (auto* box = qobject_cast<QMessageBox*>(QApplication::activeModalWidget())) box->accept();
  });
  EXPECT_TRUE(Apply(settings));

  edit([](QWidget* modal) {
    modal->findChild<QCheckBox*>()->setChecked(true);
    Config other = config::ConfigHandler::GetCopiedConfig();
    auto* source = other.add_external_dictionary_source_options();
    source->set_path("/legacy.tsv");
    source->set_display_name("別の画面で変更");
    ASSERT_TRUE(config::ConfigHandler::SetConfig(other));
  });
  config::ConfigHandler::Reload();
  const Config saved = config::ConfigHandler::GetCopiedConfig();
  EXPECT_TRUE(saved.enable_external_dictionary());
  EXPECT_TRUE(saved.external_dictionary_paths().empty());
  ASSERT_EQ(saved.external_dictionary_source_options_size(), 1);
  EXPECT_EQ(saved.external_dictionary_source_options(0).display_name(), "別の画面で変更");

  edit([](QWidget* modal) {
    modal->findChild<QCheckBox*>()->setChecked(false);
  }, QDialogButtonBox::Cancel);
  EXPECT_EQ(config::ConfigHandler::GetCopiedConfig().SerializeAsString(),
            saved.SerializeAsString());

  // Deleting a registration must not discard a concurrent rename of that row.
  edit([](QWidget* modal) {
    modal->findChild<QCheckBox*>()->setChecked(false);
    modal->findChild<QTableWidget*>()->selectRow(0);
    for (auto* button : modal->findChildren<QPushButton*>()) {
      if (button->text() == QStringLiteral("削除")) button->click();
    }
    Config other = config::ConfigHandler::GetCopiedConfig();
    other.mutable_external_dictionary_source_options(0)->set_display_name("更新済");
    ASSERT_TRUE(config::ConfigHandler::SetConfig(other));
  }, QDialogButtonBox::Ok, true);
  config::ConfigHandler::Reload();
  Config renamed = config::ConfigHandler::GetCopiedConfig();
  ASSERT_EQ(renamed.external_dictionary_source_options_size(), 1);
  EXPECT_EQ(renamed.external_dictionary_source_options(0).display_name(), "更新済");
  EXPECT_TRUE(renamed.enable_external_dictionary());

  // Enabling and concurrently removing the last file cannot be combined.
  renamed.set_enable_external_dictionary(false);
  ASSERT_TRUE(config::ConfigHandler::SetConfig(renamed));
  edit([](QWidget* modal) {
    modal->findChild<QCheckBox*>()->setChecked(true);
    Config other = config::ConfigHandler::GetCopiedConfig();
    other.clear_external_dictionary_path();
    other.clear_external_dictionary_source_options();
    ASSERT_TRUE(config::ConfigHandler::SetConfig(other));
  }, QDialogButtonBox::Ok, true);
  config::ConfigHandler::Reload();
  const Config empty = config::ConfigHandler::GetCopiedConfig();
  EXPECT_FALSE(empty.enable_external_dictionary());
  EXPECT_FALSE(empty.has_external_dictionary_path());
}

TEST_F(ConfigDialogPersistenceTest, AppearanceWindowIsSavedOnlyOnApply) {
  Config profile;
  profile.set_appearance_editor_window(Config::APPEARANCE_EDITOR_SUGGESTION);
  ASSERT_TRUE(config::ConfigHandler::SetConfig(profile));
  {
    ConfigDialog dialog;
    auto* tabs = dialog.findChild<QTabWidget*>("rendererWindowAppearanceTabs");
    ASSERT_NE(tabs, nullptr);
    auto* categories = dialog.findChild<QTabWidget*>("configDialogTabWidget");
    ASSERT_NE(categories, nullptr);
    categories->setCurrentWidget(
        dialog.findChild<QWidget*>("inputAppearanceTab"));
    EXPECT_EQ(tabs->currentIndex(), Config::APPEARANCE_EDITOR_SUGGESTION);
    tabs->setCurrentIndex(Config::APPEARANCE_EDITOR_RUBY);
    EXPECT_EQ(
        config::ConfigHandler::GetCopiedConfig().appearance_editor_window(),
        Config::APPEARANCE_EDITOR_SUGGESTION);
    ASSERT_TRUE(Apply(dialog));
    tabs->setCurrentIndex(Config::APPEARANCE_EDITOR_CANDIDATE);
  }
  config::ConfigHandler::Reload();
  ConfigDialog reopened;
  auto* tabs = reopened.findChild<QTabWidget*>("rendererWindowAppearanceTabs");
  ASSERT_NE(tabs, nullptr);
  EXPECT_EQ(tabs->currentIndex(), Config::APPEARANCE_EDITOR_RUBY);
  EXPECT_EQ(
      reopened.findChild<QTabWidget*>("configDialogTabWidget")->currentWidget(),
      reopened.findChild<QWidget*>("inputAppearanceTab"));
}

TEST_F(ConfigDialogPersistenceTest,
       CharacterFormEditPreservesOtherFieldsAndGroups) {
  Config profile;
  auto* rule = profile.add_character_form_rules();
  rule->set_group("Numbers");
  rule->set_preedit_character_form(Config::NO_CONVERSION);
  rule->GetReflection()->MutableUnknownFields(rule)->AddVarint(19000, 41);
  ASSERT_TRUE(config::ConfigHandler::SetConfig(profile));
  ConfigDialog dialog;
  auto* table = dialog.findChild<QTableWidget*>("characterFormEditor");
  ASSERT_NE(table, nullptr);
  ASSERT_EQ(table->rowCount(), 1);
  table->item(0, 2)->setText(QObject::tr("Halfwidth"));
  EXPECT_TRUE(dialog.findChild<QDialogButtonBox*>("configDialogButtonBox")
                  ->button(QDialogButtonBox::Apply)
                  ->isEnabled());
  rule->set_conversion_character_form(Config::HALF_WIDTH);
  const Config saved = ReadControls(dialog);
  ASSERT_EQ(saved.character_form_rules_size(), 1);
  EXPECT_EQ(saved.character_form_rules(0).SerializeAsString(),
            rule->SerializeAsString());
}

TEST_F(ConfigDialogPersistenceTest, KeyCapturePreservesLongAndKeypadBindings) {
  KeyBindingEditor editor(nullptr, nullptr);
  const QString imported = QStringLiteral("LeftCtrl RightCtrl LeftShift RightShift PageDown");
  editor.SetBinding(imported);
  EXPECT_EQ(editor.GetBinding(), imported);
#ifdef _WIN32
  editor.SetBinding(QStringLiteral("leftCTRL RIGHTCTRL LeftShift PageDown"));
  auto* ctrl = editor.findChild<QComboBox*>("CtrlSideComboBox");
  auto* shift = editor.findChild<QComboBox*>("ShiftSideComboBox");
  ASSERT_NE(ctrl, nullptr);
  ASSERT_NE(shift, nullptr);
  EXPECT_FALSE(ctrl->isEnabled());
  EXPECT_TRUE(shift->isEnabled());
  shift->setCurrentIndex(0);
  EXPECT_EQ(editor.GetBinding(), QStringLiteral("leftCTRL RIGHTCTRL Shift PageDown"));
  editor.SetBinding(QStringLiteral("Control F2"));
  ASSERT_TRUE(ctrl->isEnabled());
  ctrl->setCurrentIndex(2);
  EXPECT_EQ(editor.GetBinding(), QStringLiteral("RightCtrl F2"));
#endif
  auto* edit = editor.findChild<QLineEdit*>("KeyBindingLineEdit");
  auto* buttons = editor.findChild<QDialogButtonBox*>();
  ASSERT_NE(edit, nullptr);
  ASSERT_NE(buttons, nullptr);
  auto* ok = buttons->button(QDialogButtonBox::Ok);
  ASSERT_NE(ok, nullptr);
  EXPECT_TRUE(ok->isEnabled());

  auto key = [&](QEvent::Type type, Qt::Key code, Qt::KeyboardModifiers flags) {
    QKeyEvent event(type, code, flags);
    QApplication::sendEvent(edit, &event);
  };
  for (const auto& [code, binding] : {
           std::pair{Qt::Key_0, "Numpad0"}, std::pair{Qt::Key_9, "Numpad9"},
           std::pair{Qt::Key_Plus, "Add"}, std::pair{Qt::Key_Period, "Decimal"},
#ifdef __APPLE__
           std::pair{Qt::Key_Enter, "Separator"}
#else
           std::pair{Qt::Key_Enter, "Enter"}
#endif
       }) {
    key(QEvent::KeyPress, code, Qt::KeypadModifier);
    EXPECT_TRUE(ok->isEnabled()) << binding;
    EXPECT_EQ(editor.GetBinding(), QString::fromLatin1(binding));
    key(QEvent::KeyRelease, code, Qt::KeypadModifier);
  }
  key(QEvent::KeyPress, Qt::Key_Return, Qt::NoModifier);
  EXPECT_EQ(editor.GetBinding(), QStringLiteral("Enter"));
  key(QEvent::KeyRelease, Qt::Key_Return, Qt::NoModifier);
  key(QEvent::KeyPress, Qt::Key_Alt, Qt::AltModifier);
  key(QEvent::KeyPress, Qt::Key_F2, Qt::AltModifier);
#ifdef _WIN32
  EXPECT_FALSE(ok->isEnabled());
#elif defined(__APPLE__)
  EXPECT_EQ(editor.GetBinding(), QStringLiteral("Option F2"));
#else
  EXPECT_TRUE(ok->isEnabled());
  EXPECT_EQ(editor.GetBinding(), QStringLiteral("Alt F2"));
  key(QEvent::KeyRelease, Qt::Key_F2, Qt::AltModifier);
  key(QEvent::KeyRelease, Qt::Key_Alt, Qt::NoModifier);
  key(QEvent::KeyPress, Qt::Key_Hiragana_Katakana, Qt::ShiftModifier);
  EXPECT_EQ(editor.GetBinding(), QStringLiteral("Katakana"));
#endif
}

class KeymapProbe : public KeyMapEditorDialog {
 public:
  KeymapProbe() : KeyMapEditorDialog(nullptr) {}
  using KeyMapEditorDialog::InsertItem;
  using KeyMapEditorDialog::LoadImport;
  using KeyMapEditorDialog::mutable_table_widget;
  using KeyMapEditorDialog::Update;
};

class RomanProbe : public RomanTableEditorDialog {
 public:
  RomanProbe() : RomanTableEditorDialog(nullptr) {}
  using RomanTableEditorDialog::LoadImport;
  using RomanTableEditorDialog::mutable_table_widget;
  using RomanTableEditorDialog::Update;
};

TEST_F(ConfigDialogPersistenceTest, KeymapWithBomSurvivesImportAndEditing) {
  const std::string bom = "\xEF\xBB\xBF";
  const std::string header = "status\tkey\tcommand\r\n";
  const std::string rules = "Composition\tF1\tCancel\r\n# memo\r\n";
  const std::string tail = "Composition\tF2\tCommit";
  KeymapProbe editor;
  ASSERT_TRUE(editor.LoadImport(bom + header + rules + tail));
  ASSERT_TRUE(editor.Update());
  EXPECT_EQ(editor.table(), bom + header + rules + tail);
  ASSERT_TRUE(editor.LoadFromString(bom + header + rules + tail));
  const auto found = editor.mutable_table_widget()->findItems("F2", Qt::MatchExactly);
  ASSERT_EQ(found.size(), 1);
  found.front()->setText("F3");
  ASSERT_TRUE(editor.Update());
  EXPECT_EQ(editor.table(), bom + header + rules + "Composition\tF3\tCommit");
  EXPECT_FALSE(editor.LoadImport(header + rules + "status\tkey\tcommand"));
  EXPECT_FALSE(editor.LoadImport(header + rules + "status\tF4\tEditInsert"));
  EXPECT_FALSE(editor.LoadImport(header + rules + "unknown\tF4\tReportBug"));
  const std::string direct_off = "Direct\tCtrl F7\t IMEOff \r\n";
  ASSERT_TRUE(editor.LoadImport(bom + direct_off + rules + tail));
  ASSERT_TRUE(editor.Update());
  EXPECT_EQ(editor.table(), bom + "status\tkey\tcommand\n" + direct_off + rules + tail);
  ASSERT_TRUE(editor.LoadImport(bom + rules + tail));
  ASSERT_TRUE(editor.Update());
  EXPECT_EQ(editor.table(), bom + "status\tkey\tcommand\n" + rules + tail);
}

TEST_F(ConfigDialogPersistenceTest, RomanTableWithBomKeepsFirstMappingAndComments) {
  const std::string bom = "\xEF\xBB\xBF";
  const std::string rules = "ka\tか\r\n# memo\r\nki\tき\t\t";
  RomanProbe editor;
  QString error;
  bool conflicts = false;
  EXPECT_TRUE(editor.CheckPersonalTable(QByteArray::fromStdString(bom + rules + "\nka\tカ"),
                                        &error, &conflicts));
  EXPECT_TRUE(conflicts);
  ASSERT_TRUE(editor.LoadImport(bom + rules));
  ASSERT_TRUE(editor.Update());
  EXPECT_EQ(editor.table(), bom + rules);
  ASSERT_TRUE(editor.LoadFromString(bom + rules));
  auto* table = editor.mutable_table_widget();
  ASSERT_EQ(table->rowCount(), 2);
  EXPECT_EQ(table->item(0, 0)->text(), "ka");
  table->item(0, 1)->setText(QStringLiteral("カ"));
  ASSERT_TRUE(editor.Update());
  EXPECT_EQ(editor.table(), bom + "ka\tカ\r\n# memo\r\nki\tき\t\t");
}

TEST_F(ConfigDialogPersistenceTest, RomanEditKeepsLiteralCharactersAndOptionalColumns) {
  const std::string first = "# memo\r\n";
  RomanProbe editor;
  ASSERT_TRUE(editor.LoadFromString(first + "ka\t\uFEFFか\t\t\r"));
  auto* table = editor.mutable_table_widget();
  EXPECT_EQ(table->item(0, 1)->text().toStdString(), "\uFEFFか");
  table->item(0, 0)->setText("ki");
  ASSERT_TRUE(editor.Update());
  EXPECT_EQ(editor.table(), first + "ki\t\uFEFFか\t\t\r");
}

TEST_F(ConfigDialogPersistenceTest,
       KeymapSortAndEditKeepSourceOrderAndHiddenRules) {
  const std::string prefix =
      "status\tkey\tcommand\r\n# saved layout\r\n"
      "Conversion\tEnter\tCommit\r\n"
      "Composition\tTextInput\tInsertCharacter\r\n";
  const std::string suffix = "\nZeroQuerySuggestion\tDown\tPredictAndConvert";
  const std::string input = prefix + "Composition\tEscape\tCancel" + suffix;
  KeymapProbe editor;
  auto* table = editor.mutable_table_widget();
  table->sortItems(0, Qt::AscendingOrder);
  ASSERT_TRUE(editor.LoadFromString(input));
  ASSERT_EQ(table->rowCount(), 3);
  table->sortItems(1, Qt::DescendingOrder);
  ASSERT_TRUE(editor.Update());
  EXPECT_EQ(editor.table(), input);
  auto cells = table->findItems("Escape", Qt::MatchExactly);
  ASSERT_EQ(cells.size(), 1);
  cells[0]->setText("F1");
  ASSERT_TRUE(editor.Update());
  EXPECT_EQ(editor.table(), prefix + "Composition\tF1\tCancel" + suffix);
}

TEST_F(ConfigDialogPersistenceTest,
       RomanEditKeepsCommentsEmptyColumnsAndLineEndings) {
  const std::string prefix = "# my mappings\r\na\tあ\t\t\r\n\r\n";
  RomanProbe editor;
  ASSERT_TRUE(editor.LoadFromString(prefix + "ka\tか"));
  ASSERT_TRUE(editor.Update());
  EXPECT_EQ(editor.table(), prefix + "ka\tか");
  editor.mutable_table_widget()->item(1, 1)->setText(QStringLiteral("カ"));
  ASSERT_TRUE(editor.Update());
  EXPECT_EQ(editor.table(), prefix + "ka\tカ");
}

TEST_F(ConfigDialogPersistenceTest,
       InvalidKeymapImportKeepsDraftAndHeaderlessImportKeepsFirstRule) {
  KeymapProbe editor;
  const std::string original =
      "status\tkey\tcommand\nComposition\tEnter\tCommit";
  ASSERT_TRUE(editor.LoadFromString(original));
  for (const auto& invalid :
       {"Composition\tEnter\tCommit\ninvalid line",
        "Precomposition\tF1\tUnknownCommand",
        "Composition\tF1\tCommit\nComposition\tF1\tCancel", "# no bindings"}) {
    EXPECT_FALSE(editor.LoadImport(invalid));
    ASSERT_TRUE(editor.Update());
    EXPECT_EQ(editor.table(), original);
  }
  ASSERT_TRUE(editor.LoadImport("Composition\tEscape\tCancel"));
  ASSERT_TRUE(editor.Update());
  EXPECT_EQ(editor.table(),
            "status\tkey\tcommand\nComposition\tEscape\tCancel");
}

TEST_F(ConfigDialogPersistenceTest, KeymapChecksHiddenBindingsAfterManualEdit) {
  const std::string header = "status\tkey\tcommand\n";
  const std::string hidden = "Composition\tF1\tInsertCharacter\n";
  KeymapProbe editor;
  ASSERT_TRUE(editor.LoadImport(header + hidden + "Composition\tF2\tCancel"));
  ASSERT_TRUE(editor.Update());
  const std::string before = editor.table();
  auto* table = editor.mutable_table_widget();
  ASSERT_EQ(table->rowCount(), 1);
  table->item(0, 1)->setText("F1");
  QTimer::singleShot(0, &editor, [] {
    if (auto* box =
            qobject_cast<QMessageBox*>(QApplication::activeModalWidget())) {
      box->accept();
    }
  });
  EXPECT_FALSE(editor.Update());
  EXPECT_EQ(editor.table(), before);
  table->item(0, 1)->setText("F3");
  ASSERT_TRUE(editor.Update());
  EXPECT_EQ(editor.table(), header + hidden + "Composition\tF3\tCancel");
}

TEST_F(ConfigDialogPersistenceTest, HiddenBindingsCountTowardTheEditorLimit) {
  class LimitedEditor : public KeymapProbe {
   public:
    using KeymapProbe::mutable_edit_menu;
    size_t max_entry_size() const override { return 2; }
  } editor;
  const std::string text =
      "status\tkey\tcommand\nComposition\tF1\tInsertCharacter\nComposition\tF2"
      "\tCancel";
  ASSERT_TRUE(editor.LoadImport(text));
  QAction* add = editor.mutable_edit_menu()->actions().front();
  EXPECT_FALSE(add->isEnabled());
  EXPECT_FALSE(editor.LoadImport(text + "\nComposition\tF3\tCommit"));
  ASSERT_TRUE(editor.LoadImport("Composition\tF2\tCancel"));
  EXPECT_TRUE(add->isEnabled());
  ASSERT_TRUE(editor.Update());
}

TEST_F(ConfigDialogPersistenceTest, EquivalentKeymapCommandSpellingsRoundTrip) {
  const std::string text =
      "status\tkey\tcommand\r\n"
      "Direct\tControl F1\tInputModeHiragana | Delay(20) | "
      "InputModeHiragana\r\n"
      "DirectInput\tCtrl "
      "F1\tCompositionModeHiragana|Delay(20)|CompositionModeHiragana";
  KeymapProbe editor;
  ASSERT_TRUE(editor.LoadImport(text));
  ASSERT_TRUE(editor.Update());
  EXPECT_EQ(editor.table(), text);
  EXPECT_FALSE(editor.LoadImport(text + "\nDirectInput\tCtrl F1\tReconvert"));
}

TEST_F(ConfigDialogPersistenceTest,
       StandardRomanTableCanBecomeCustomFromSettings) {
  ASSERT_TRUE(config::ConfigHandler::SetConfig(
      config::ConfigHandler::GetProductDefaultConfig()));
  ConfigDialog dialog;
  auto* presets = dialog.findChild<QComboBox*>("romanTablePresetComboBox");
  ASSERT_NE(presets, nullptr);
  ASSERT_EQ(presets->currentData().toString(), "default");
  presets->setCurrentIndex(presets->findData("custom"));
  EXPECT_EQ(presets->currentData().toString(), "custom");
  const std::string staged = ReadControls(dialog).custom_roman_table();
  EXPECT_FALSE(staged.empty());
  EXPECT_EQ(staged, RomanTableEditorDialog::ReadDefaultRomanTable());
  EXPECT_TRUE(
      config::ConfigHandler::GetCopiedConfig().custom_roman_table().empty());
  ASSERT_TRUE(Apply(dialog));
  config::ConfigHandler::Reload();
  ConfigDialog reopened;
  EXPECT_EQ(reopened.findChild<QComboBox*>("romanTablePresetComboBox")
                ->currentData()
                .toString(),
            "custom");
  EXPECT_EQ(ReadControls(reopened).custom_roman_table(), staged);
}

TEST_F(ConfigDialogPersistenceTest,
       AcceptingBuiltinKeymapKeepsPresetAndCustomBackup) {
  for (const auto preset : {Config::ATOK, Config::MSIME, Config::KOTOERI,
                            Config::MOBILE, Config::CHROMEOS,
                            Config::MACOS}) {
    SCOPED_TRACE(preset);
    Config profile;
    profile.set_session_keymap(preset);
    profile.set_custom_keymap_table(
        "status\tkey\tcommand\nComposition\tF1\tCancel");
    ASSERT_TRUE(config::ConfigHandler::SetConfig(profile));
    ConfigDialog dialog;
    auto* combo = dialog.findChild<QComboBox*>("keymapSettingComboBox");
    ASSERT_NE(combo, nullptr);
    EXPECT_EQ(combo->currentIndex(), preset);
    QTimer::singleShot(0, [] {
      auto* modal = QApplication::activeModalWidget();
      ASSERT_NE(modal, nullptr);
      modal->findChild<QDialogButtonBox*>()
          ->button(QDialogButtonBox::Ok)
          ->click();
    });
    dialog.findChild<QPushButton*>("editKeymapButton")->click();
    EXPECT_EQ(ReadControls(dialog).session_keymap(), preset);
    EXPECT_EQ(ReadControls(dialog).custom_keymap_table(),
              profile.custom_keymap_table());
  }
}

TEST_F(ConfigDialogPersistenceTest,
       InvalidPersonalRomanPresetLeavesSelectionAndTableIntact) {
  Config profile;
  auto* preset = profile.add_user_roman_table_presets();
  preset->set_id("bad");
  preset->set_name("Invalid");
  preset->set_table("ka\t\tka\n");
  ASSERT_TRUE(config::ConfigHandler::SetConfig(profile));
  ConfigDialog dialog;
  auto* presets = dialog.findChild<QComboBox*>("romanTablePresetComboBox");
  ASSERT_NE(presets, nullptr);
  const int selected = presets->currentIndex();
  bool warned = false;
  QTimer::singleShot(0, &dialog, [&] {
    if (auto* box =
            qobject_cast<QMessageBox*>(QApplication::activeModalWidget())) {
      warned = true;
      box->accept();
    }
  });
  const int bad = presets->findData("user:bad");
  ASSERT_GE(bad, 0);
  presets->setCurrentIndex(bad);
  EXPECT_TRUE(warned);
  EXPECT_EQ(presets->currentIndex(), selected);
  EXPECT_TRUE(ReadControls(dialog).custom_roman_table().empty());
}

TEST_F(ConfigDialogPersistenceTest, PersonalPresetChangesCommitOnlyOnApply) {
  const std::string old = "# memo\r\nqa\t旧\r\n";
  const std::string edited = "# memo\r\nqa\t新\r\n";
  Config initial;
  auto* preset = initial.add_user_roman_table_presets();
  preset->set_id("mine");
  preset->set_name("Original");
  preset->set_table(old);
  for (const auto& [id, name] :
       {std::pair{"voiced", "が"}, std::pair{"legacy", "  予備  "}}) {
    auto* other = initial.add_user_roman_table_presets();
    other->set_id(id);
    other->set_name(name);
    other->set_table("a\tあ");
  }
  ASSERT_TRUE(config::ConfigHandler::SetConfig(initial));
  ConfigDialog settings;
  auto* picker = settings.findChild<QComboBox*>("romanTablePresetComboBox");
  picker->setCurrentIndex(picker->findData("user:mine"));
  ASSERT_TRUE(Apply(settings));
  auto click = [](QWidget* window, const char* label) {
    for (auto* button : window->findChildren<QPushButton*>()) {
      if (button->text() == RomanTableEditorDialog::tr(label)) {
        button->click();
        return;
      }
    }
    FAIL() << "Missing button: " << label;
  };
  auto finish = [](QWidget* window, QDialogButtonBox::StandardButton choice) {
    window->findChild<QDialogButtonBox*>()->button(choice)->click();
  };
  auto edit = [&](auto action, QDialogButtonBox::StandardButton choice) {
    QTimer::singleShot(0, &settings, [&] {
      auto* editor = QApplication::activeModalWidget();
      action(editor);
      finish(editor, choice);
    });
    settings.findChild<QPushButton*>("editRomanTableButton")->click();
  };
  auto manage = [&](QWidget* editor, auto action,
                    QDialogButtonBox::StandardButton choice) {
    QTimer::singleShot(0, editor, [&] {
      auto* manager = QApplication::activeModalWidget();
      action(manager);
      finish(manager, choice);
    });
    click(editor, "Manage presets...");
  };
  auto confirm = [] {
    QTimer::singleShot(0, [] {
      auto* box = qobject_cast<QMessageBox*>(QApplication::activeModalWidget());
      ASSERT_NE(box, nullptr);
      box->button(QMessageBox::Yes)->click();
    });
  };
  auto rename = [&](QWidget* manager, QString name, bool expect_warning) {
    QTimer::singleShot(0, manager, [=] {
      auto* input =
          qobject_cast<QInputDialog*>(QApplication::activeModalWidget());
      ASSERT_NE(input, nullptr);
      input->setTextValue(name);
      if (expect_warning) {
        QTimer::singleShot(0, manager, [] {
          if (auto* box =
                  qobject_cast<QMessageBox*>(QApplication::activeModalWidget()))
            box->accept();
        });
      }
      input->accept();
    });
    click(manager, "Rename...");
  };
  for (const auto& duplicate :
       {QStringLiteral("か\u3099"), QStringLiteral("予備")}) {
    edit(
        [&](QWidget* editor) {
          manage(
              editor,
              [&](QWidget* manager) { rename(manager, duplicate, true); },
              QDialogButtonBox::Ok);
        },
        QDialogButtonBox::Ok);
    EXPECT_EQ(ReadControls(settings).user_roman_table_presets(0).name(),
              "Original");
  }
  auto renameAndOverwrite = [&](QWidget* editor) {
    manage(
        editor, [&](QWidget* manager) { rename(manager, "Renamed", false); },
        QDialogButtonBox::Ok);
    editor->findChild<QTableWidget*>()->item(0, 1)->setText(
        QStringLiteral("新"));
    confirm();
    click(editor, "Overwrite preset...");
  };
  edit(renameAndOverwrite, QDialogButtonBox::Cancel);
  EXPECT_EQ(ReadControls(settings).user_roman_table_presets(0).name(),
            "Original");
  EXPECT_EQ(ReadControls(settings).custom_roman_table(), old);
  edit(renameAndOverwrite, QDialogButtonBox::Ok);
  EXPECT_EQ(config::ConfigHandler::GetCopiedConfig().custom_roman_table(), old);
  ASSERT_TRUE(Apply(settings));
  config::ConfigHandler::Reload();
  const auto saved = config::ConfigHandler::GetCopiedConfig();
  EXPECT_EQ(saved.roman_table_preset_id(), "user:mine");
  EXPECT_EQ(saved.user_roman_table_presets(0).name(), "Renamed");
  EXPECT_EQ(saved.user_roman_table_presets(0).table(), edited);
  EXPECT_EQ(saved.custom_roman_table(), edited);

  auto remove = [&](QWidget* manager) {
    confirm();
    click(manager, "Delete...");
  };
  edit(
      [&](QWidget* editor) {
        manage(editor, remove, QDialogButtonBox::Cancel);
      },
      QDialogButtonBox::Ok);
  EXPECT_EQ(ReadControls(settings).user_roman_table_presets_size(), 3);
  edit([&](QWidget* editor) { manage(editor, remove, QDialogButtonBox::Ok); },
       QDialogButtonBox::Ok);
  ASSERT_TRUE(Apply(settings));
  config::ConfigHandler::Reload();
  ConfigDialog reopened;
  const auto detached = ReadControls(reopened);
  ASSERT_EQ(detached.user_roman_table_presets_size(), 2);
  EXPECT_EQ(detached.user_roman_table_presets(0).name(), "が");
  EXPECT_EQ(detached.user_roman_table_presets(1).name(), "  予備  ");
  EXPECT_TRUE(detached.roman_table_preset_id().empty());
  EXPECT_EQ(detached.custom_roman_table(), edited);
}

TEST_F(ConfigDialogPersistenceTest, EnglishEditorPreservesRowMetadata) {
  Config profile = config::ConfigHandler::GetProductDefaultConfig();
  auto* custom = profile.add_english_input_exceptions();
  custom->set_input("sample");
  custom->set_preferred("Sample");
  custom->GetReflection()->MutableUnknownFields(custom)->AddVarint(19000, 42);
  ASSERT_TRUE(config::ConfigHandler::SetConfig(profile));
  ConfigDialog dialog;
  QTimer::singleShot(0, [] {
    auto* modal = QApplication::activeModalWidget();
    ASSERT_NE(modal, nullptr);
    auto* table = modal->findChild<QTableWidget*>();
    const auto cells =
        table->findItems("sample", Qt::MatchExactly | Qt::MatchCaseSensitive);
    ASSERT_EQ(cells.size(), 1);
    table->item(cells[0]->row(), 1)->setText("SAMPLE");
    modal->findChild<QDialogButtonBox*>()
        ->button(QDialogButtonBox::Ok)
        ->click();
  });
  dialog.findChild<QPushButton*>("editEnglishExceptionsButton")->click();
  custom->set_preferred("SAMPLE");
  const Config saved = ReadControls(dialog);
  for (const auto& row : saved.english_input_exceptions()) {
    if (row.input() == "sample") {
      EXPECT_EQ(row.SerializeAsString(), custom->SerializeAsString());
      return;
    }
  }
  FAIL() << "Missing custom English entry";
}

TEST_F(ConfigDialogPersistenceTest,
       ResetEnglishPresetsThenDeleteKeepsEntrySuppressed) {
  ASSERT_TRUE(config::ConfigHandler::SetConfig(
      config::ConfigHandler::GetProductDefaultConfig()));
  ConfigDialog dialog;
  std::string removed;
  QTimer::singleShot(0, [&] {
    auto* modal = QApplication::activeModalWidget();
    ASSERT_NE(modal, nullptr);
    auto* table = modal->findChild<QTableWidget*>();
    for (auto* button : modal->findChildren<QPushButton*>()) {
      if (button->text() != QStringLiteral("英字表記辞書を完全に初期化"))
        continue;
      QTimer::singleShot(0, [] {
        auto* box =
            qobject_cast<QMessageBox*>(QApplication::activeModalWidget());
        ASSERT_NE(box, nullptr);
        box->button(QMessageBox::Yes)->click();
      });
      button->click();
      break;
    }
    ASSERT_GT(table->rowCount(), 0);
    removed = table->item(0, 0)->data(Qt::UserRole).toString().toStdString();
    table->selectRow(0);
    for (auto* button : modal->findChildren<QPushButton*>()) {
      if (button->text() == QStringLiteral("選択行を削除")) button->click();
    }
    modal->findChild<QDialogButtonBox*>()
        ->button(QDialogButtonBox::Ok)
        ->click();
  });
  dialog.findChild<QPushButton*>("editEnglishExceptionsButton")->click();
  ASSERT_FALSE(removed.empty());
  ASSERT_TRUE(Apply(dialog));
  config::ConfigHandler::Reload();
  const Config saved = config::ConfigHandler::GetCopiedConfig();
  EXPECT_NE(std::find(saved.suppressed_english_preset_ids().begin(),
                      saved.suppressed_english_preset_ids().end(), removed),
            saved.suppressed_english_preset_ids().end());
  for (const auto& row : saved.english_input_exceptions())
    EXPECT_NE(row.input(), removed);
}

TEST_F(ConfigDialogPersistenceTest,
       RomanSearchScopeIsStagedOnlyWhenEditorIsAccepted) {
  Config profile;
  profile.set_custom_roman_table("ka\tか");
  profile.set_roman_editor_search_scope(Config::ROMAN_SEARCH_OUTPUT);
  ASSERT_TRUE(config::ConfigHandler::SetConfig(profile));
  ConfigDialog dialog;
  auto edit = [&](int expected, int chosen,
                  QDialogButtonBox::StandardButton action) {
    QTimer::singleShot(0, [=] {
      auto* modal = QApplication::activeModalWidget();
      ASSERT_NE(modal, nullptr);
      auto* scope = modal->findChild<QComboBox*>("romanTableSearchScope");
      ASSERT_NE(scope, nullptr);
      EXPECT_EQ(scope->currentIndex(), expected);
      scope->setCurrentIndex(chosen);
      modal->findChild<QDialogButtonBox*>()->button(action)->click();
    });
    dialog.findChild<QPushButton*>("editRomanTableButton")->click();
  };
  edit(Config::ROMAN_SEARCH_OUTPUT, Config::ROMAN_SEARCH_INPUT,
       QDialogButtonBox::Cancel);
  edit(Config::ROMAN_SEARCH_OUTPUT, Config::ROMAN_SEARCH_INPUT,
       QDialogButtonBox::Ok);
  EXPECT_EQ(
      config::ConfigHandler::GetCopiedConfig().roman_editor_search_scope(),
      Config::ROMAN_SEARCH_OUTPUT);
  ASSERT_TRUE(Apply(dialog));
  config::ConfigHandler::Reload();
  const Config saved = config::ConfigHandler::GetCopiedConfig();
  EXPECT_EQ(saved.roman_editor_search_scope(), Config::ROMAN_SEARCH_INPUT);
  EXPECT_EQ(saved.custom_roman_table(), "ka\tか");
}

TEST_F(ConfigDialogPersistenceTest,
       EditingAndLeavingUnknownFormWithoutSelectingKeepsIt) {
  Config profile;
  auto* rule = profile.add_character_form_rules();
  rule->set_group("A");
  rule->set_preedit_character_form(Config::NO_CONVERSION);
  ASSERT_TRUE(config::ConfigHandler::SetConfig(profile));
  ConfigDialog dialog;
  auto* table = dialog.findChild<QTableWidget*>("characterFormEditor");
  ASSERT_NE(table, nullptr);
  const auto index = table->model()->index(0, 1);
  auto* delegate = table->itemDelegateForIndex(index);
  QStyleOptionViewItem option;
  std::unique_ptr<QWidget> editor(delegate->createEditor(table, option, index));
  delegate->setEditorData(editor.get(), index);
  delegate->setModelData(editor.get(), table->model(), index);
  EXPECT_EQ(
      ReadControls(dialog).character_form_rules(0).preedit_character_form(),
      Config::NO_CONVERSION);
}

#if defined(__APPLE__) || defined(_WIN32)
TEST_F(ConfigDialogPersistenceTest,
       NestedEditsPreserveInheritedFontsAndStyleFields) {
  Config profile;
  profile.set_candidate_ruby_font_name("Inherited");
  auto* style = profile.mutable_conversion_status_indicator_style();
  style->set_width(999);
  style->GetReflection()->MutableUnknownFields(style)->AddVarint(19000, 42);
  ASSERT_TRUE(config::ConfigHandler::SetConfig(profile));
  ConfigDialog dialog;
  auto* font = dialog.findChild<QComboBox*>("candidateRubyFontComboBox");
  ASSERT_NE(font, nullptr);
  font->setCurrentIndex(0);
  const Config changed = ReadControls(dialog);
  EXPECT_TRUE(changed.candidate_ruby_font_name().empty());
  EXPECT_EQ(changed.suggest_window_font_name(), "Inherited");
  EXPECT_EQ(changed.ruby_window_font_name(), "Inherited");
  auto* height = dialog.findChild<QSpinBox*>("conversionStatusHeightSpinBox");
  ASSERT_NE(height, nullptr);
  height->setValue(height->minimum() + 1);
  style->set_height(height->value());
  EXPECT_EQ(ReadControls(dialog)
                .conversion_status_indicator_style()
                .SerializeAsString(),
            style->SerializeAsString());
  ASSERT_TRUE(Apply(dialog));
  EXPECT_TRUE(ReadControls(dialog).SerializeAsString() ==
              config::ConfigHandler::GetCopiedConfig().SerializeAsString());
}

TEST_F(ConfigDialogPersistenceTest, ExplicitCustomIndicatorSurvivesReopening) {
  Config profile;
  ASSERT_TRUE(config::ConfigHandler::SetConfig(profile));
  ConfigDialog dialog;
  auto* preset = dialog.findChild<QComboBox*>("conversionStatusPresetComboBox");
  auto* apply =
      dialog.findChild<QPushButton*>("conversionStatusApplyPresetButton");
  ASSERT_NE(preset, nullptr);
  ASSERT_NE(apply, nullptr);
  preset->setCurrentIndex(preset->findData(0));
  apply->click();
  preset->setCurrentIndex(preset->findData(-1));
  ASSERT_TRUE(Apply(dialog));
  config::ConfigHandler::Reload();
  ConfigDialog reopened;
  preset = reopened.findChild<QComboBox*>("conversionStatusPresetComboBox");
  ASSERT_NE(preset, nullptr);
  EXPECT_EQ(preset->currentData().toInt(), -1);
  EXPECT_TRUE(ReadControls(reopened).indicator_preset_explicitly_custom());
  preset->setCurrentIndex(preset->findData(1));
  reopened.findChild<QPushButton*>("conversionStatusApplyPresetButton")
      ->click();
  EXPECT_FALSE(ReadControls(reopened).indicator_preset_explicitly_custom());
}
#endif

TEST_F(ConfigDialogPersistenceTest, GlobalResetAndSecondApplyUseNewBaseline) {
  Config profile;
  profile.set_suggestions_size(20);
  profile.set_appearance_editor_window(Config::APPEARANCE_EDITOR_RUBY);
  auto* personal = profile.add_user_roman_table_presets();
  personal->set_id("saved");
  personal->set_name("Saved");
  personal->set_table("ka\tか");
  ASSERT_TRUE(config::ConfigHandler::SetConfig(profile));
  ConfigDialog dialog;
  QTimer::singleShot(0, [] {
    auto* box = qobject_cast<QMessageBox*>(QApplication::activeModalWidget());
    ASSERT_NE(box, nullptr);
    box->button(QMessageBox::Ok)->click();
  });
  dialog.findChild<QPushButton*>("resetToDefaultsButton")->click();
  EXPECT_EQ(config::ConfigHandler::GetCopiedConfig().suggestions_size(), 20);
  const auto defaults = config::ConfigHandler::GetProductDefaultConfig();
  EXPECT_EQ(ReadControls(dialog).suggestions_size(),
            defaults.suggestions_size());
  ASSERT_TRUE(Apply(dialog));
  auto* history = dialog.findChild<QCheckBox*>("historySuggestCheckBox");
  history->toggle();
  ASSERT_TRUE(Apply(dialog));
  config::ConfigHandler::Reload();
  const Config saved = config::ConfigHandler::GetCopiedConfig();
  EXPECT_EQ(saved.suggestions_size(), defaults.suggestions_size());
  EXPECT_EQ(saved.appearance_editor_window(),
            Config::APPEARANCE_EDITOR_CANDIDATE);
  EXPECT_EQ(saved.use_history_suggest(), history->isChecked());
  ASSERT_EQ(saved.user_roman_table_presets_size(), 1);
  EXPECT_EQ(saved.user_roman_table_presets(0).id(), "saved");
}

TEST_F(ConfigDialogPersistenceTest,
       ExternalDictionaryNameEditKeepsUnknownMatchMode) {
  Config profile;
  profile.set_external_dictionary_path("/legacy.tsv");
  auto* source = profile.add_external_dictionary_source_options();
  source->set_path("/legacy.tsv");
  source->GetReflection()->MutableUnknownFields(source)->AddVarint(
      source->kMatchModeFieldNumber, 42);
  ASSERT_TRUE(config::ConfigHandler::SetConfig(profile));
  ConfigDialog dialog;
  QTimer::singleShot(0, [] {
    auto* management = QApplication::activeModalWidget();
    ASSERT_NE(management, nullptr);
    QTimer::singleShot(0, [] {
      auto* edit = QApplication::activeModalWidget();
      ASSERT_NE(edit, nullptr);
      edit->findChild<QLineEdit*>()->setText("New name");
      edit->findChild<QDialogButtonBox*>()
          ->button(QDialogButtonBox::Ok)
          ->click();
    });
    for (auto* button : management->findChildren<QPushButton*>()) {
      if (button->text() == QStringLiteral("編集…")) {
        button->click();
        break;
      }
    }
    management->findChild<QDialogButtonBox*>()
        ->button(QDialogButtonBox::Ok)
        ->click();
  });
  for (auto* button : dialog.findChildren<QPushButton*>()) {
    if (button->text() == QStringLiteral("外部辞書の設定…")) {
      button->click();
      break;
    }
  }
  source->set_display_name("New name");
  const Config saved = ReadControls(dialog);
  ASSERT_EQ(saved.external_dictionary_source_options_size(), 1);
  EXPECT_EQ(saved.external_dictionary_source_options(0).SerializeAsString(),
            source->SerializeAsString());
}

TEST_F(ConfigDialogPersistenceTest,
       InsertingBelowSortedBindingUsesItsSourcePosition) {
  KeymapProbe editor;
  const std::string header = "status\tkey\tcommand\n";
  const std::string later = "Composition\tF9\tCancel\n";
  const std::string first = "Composition\tF1\tCancel\n";
  ASSERT_TRUE(editor.LoadFromString(header + later + first));
  auto* table = editor.mutable_table_widget();
  table->sortItems(1, Qt::AscendingOrder);
  table->setCurrentCell(0, 0);
  ASSERT_EQ(table->item(0, 1)->text(), "F1");
  editor.InsertItem();
  const int row = table->currentRow();
  table->item(row, 0)->setText("Composition");
  table->item(row, 1)->setText("F3");
  table->item(row, 2)->setText("Commit");
  ASSERT_TRUE(editor.Update());
  EXPECT_EQ(editor.table(),
            header + later + first + "Composition\tF3\tCommit\n");
  table->removeRow(row);
  ASSERT_TRUE(editor.Update());
  EXPECT_EQ(editor.table(), header + later + first);
}

TEST_F(ConfigDialogPersistenceTest,
       SystemCheckboxKeepsExternalChangesAndRetriesFailedWrites) {
  QCheckBox checkbox;
  constexpr auto unexpected = [](bool) {
    ADD_FAILURE() << "No operating-system write was expected";
    return false;
  };
  EXPECT_TRUE(UpdateSystemCheckbox(&checkbox, false, true, unexpected));
  EXPECT_TRUE(checkbox.isChecked());
  checkbox.setChecked(false);
  EXPECT_FALSE(
      UpdateSystemCheckbox(&checkbox, true, true, [](bool) { return false; }));
  EXPECT_TRUE(UpdateSystemCheckbox(&checkbox, true, true,
                                   [](bool requested) { return !requested; }));
  EXPECT_TRUE(UpdateSystemCheckbox(&checkbox, true, false, unexpected));
}

TEST_F(ConfigDialogPersistenceTest, RevertingRomanEditsKeepsBundledPreset) {
  Config library;
  std::string output;
  std::string id;
  QTimer::singleShot(0, [] {
    auto* modal = QApplication::activeModalWidget();
    ASSERT_NE(modal, nullptr);
    auto* cell = modal->findChild<QTableWidget*>()->item(0, 1);
    const auto original = cell->text();
    cell->setText(QStringLiteral("仮"));
    cell->setText(original);
    modal->findChild<QDialogButtonBox*>()
        ->button(QDialogButtonBox::Ok)
        ->click();
  });
  ASSERT_TRUE(RomanTableEditorDialog::Show(
      nullptr, "ka\tか\r\n", "simplified_azik", &library, &output, &id));
  EXPECT_EQ(output, "ka\tか\r\n");
  EXPECT_EQ(id, "simplified_azik");
}

TEST_F(ConfigDialogPersistenceTest,
       InvalidLegacyDictionaryDoesNotBlockUnrelatedApply) {
  Config profile;
  profile.set_enable_external_dictionary(true);
  ASSERT_TRUE(config::ConfigHandler::SetConfig(profile));
  ConfigDialog dialog;
  auto* history = dialog.findChild<QCheckBox*>("historySuggestCheckBox");
  ASSERT_NE(history, nullptr);
  history->toggle();
  auto dismiss_warning = [&dialog] {
    QTimer::singleShot(0, &dialog, [] {
      if (auto* box =
              qobject_cast<QMessageBox*>(QApplication::activeModalWidget()))
        box->accept();
    });
  };
  dismiss_warning();
  EXPECT_TRUE(Apply(dialog));
  EXPECT_EQ(config::ConfigHandler::GetCopiedConfig().use_history_suggest(),
            history->isChecked());
  QCheckBox* enabled = nullptr;
  for (auto* box : dialog.findChildren<QCheckBox*>()) {
    if (box->text() == QStringLiteral("外部 TSV 辞書を使用する")) enabled = box;
  }
  ASSERT_NE(enabled, nullptr);
  enabled->setChecked(false);
  ASSERT_TRUE(Apply(dialog));
  enabled->setChecked(true);
  dismiss_warning();
  EXPECT_FALSE(Apply(dialog));
  EXPECT_FALSE(
      config::ConfigHandler::GetCopiedConfig().enable_external_dictionary());
}

TEST_F(ConfigDialogPersistenceTest, ModeSwitchKeepsBothSetsOfTriggerKeys) {
  Config profile = config::ConfigHandler::GetCopiedConfig();
  constexpr uint32_t kFutureBit = 1u << 24;
  profile.set_use_auto_conversion(true);
  profile.set_auto_conversion_key(kFutureBit |
                                  Config::AUTO_CONVERSION_QUESTION_MARK);
  profile.set_direct_commit_key(kFutureBit | Config::DIRECT_COMMIT_MIDDLE_DOT);
  ASSERT_TRUE(config::ConfigHandler::SetConfig(profile));
  ConfigDialog dialog;
  auto* direct = dialog.findChild<QCheckBox*>("useDirectCommit");
  ASSERT_NE(direct, nullptr);
  const Config before = ReadControls(dialog);
  EXPECT_EQ(before.auto_conversion_key(), profile.auto_conversion_key());
  EXPECT_EQ(before.direct_commit_key(), profile.direct_commit_key());
  direct->setChecked(true);
  const Config switched = ReadControls(dialog);
  EXPECT_TRUE(switched.use_direct_commit());
  EXPECT_FALSE(switched.use_auto_conversion());
  EXPECT_EQ(switched.auto_conversion_key(), profile.auto_conversion_key());
  EXPECT_EQ(switched.direct_commit_key(), profile.direct_commit_key());
  ASSERT_TRUE(config::ConfigHandler::SetConfig(switched));
  config::ConfigHandler::Reload();
  ConfigDialog reopened;
  const Config saved = ReadControls(reopened);
  EXPECT_EQ(saved.auto_conversion_key(), profile.auto_conversion_key());
  EXPECT_EQ(saved.direct_commit_key(), profile.direct_commit_key());
}
#ifdef __APPLE__
TEST_F(ConfigDialogPersistenceTest, ExternalLoginItemChangeAndExplicitRetry) {
  ConfigDialog dialog;
  auto* startup = dialog.findChild<QCheckBox*>("startupCheckBox");
  ASSERT_NE(startup, nullptr);
  startup->setChecked(false);
  MarkApplied(dialog);
  // Another application enabled the login item while the dialog was open.
  EXPECT_TRUE(UpdateLoginItem(dialog, true, [](bool) {
    ADD_FAILURE() << "An unrelated apply must preserve the external change";
    return false;
  }));
  EXPECT_TRUE(startup->isChecked());
  MarkApplied(dialog);
  startup->setChecked(false);
  EXPECT_FALSE(UpdateLoginItem(dialog, true, [](bool requested) {
    EXPECT_FALSE(requested);
    return false;
  }));
  EXPECT_FALSE(startup->isChecked());
  EXPECT_TRUE(UpdateLoginItem(dialog, true, [](bool requested) {
    EXPECT_FALSE(requested);
    return true;
  }));
}
#endif
}  // namespace mozc::gui
