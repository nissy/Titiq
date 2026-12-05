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

#include "gui/config_dialog/keymap_editor.h"

#include <QCoreApplication>
#include <QFile>
#include <QFileDialog>
#include <QItemSelectionModel>
#include <QMenu>
#include <QMessageBox>
#include <QtGui>
#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <istream>
#include <iterator>
#include <memory>
#include <sstream>
#include <string>
#include <utility>
#include <vector>

#include "absl/container/flat_hash_set.h"
#include "absl/log/check.h"
#include "absl/log/log.h"
#include "absl/strings/str_join.h"
#include "absl/strings/str_split.h"
#include "absl/strings/string_view.h"
#include "absl/types/span.h"
#include "base/config_file_stream.h"
#include "base/util.h"
#include "base/vlog.h"
#include "composer/key_event_util.h"
#include "composer/key_parser.h"
#include "config/keymap_table.h"
#include "gui/base/table_util.h"
#include "gui/base/util.h"
#include "gui/config_dialog/combobox_delegate.h"
#include "gui/config_dialog/generic_table_editor.h"
#include "gui/config_dialog/keybinding_editor_delegate.h"
#include "protocol/commands.pb.h"
#include "protocol/config.pb.h"
#include "session/keymap.h"

#if defined(__ANDROID__) || defined(__wasm__)
#error "This platform is not supported."
#endif  // __ANDROID__ || __wasm__

namespace mozc {
namespace gui {
namespace {

constexpr config::Config::SessionKeymap kKeyMaps[] = {
    config::Config::ATOK,
    config::Config::MSIME,
    config::Config::KOTOERI,
    config::Config::MACOS,
};

constexpr absl::string_view kKeyMapStatus[] = {
    "DirectInput", "Precomposition", "Composition",
    "Conversion",  "LiveConversion", "ZenzConversion",
    "Suggestion",  "Prediction",     "ZeroQuerySuggestion",
};

constexpr char kInsertCharacterCommand[] = "InsertCharacter";
constexpr char kDirectMode[] = "DirectInput";
constexpr char kReportBugCommand[] = "ReportBug";
// Old command name
constexpr char kEditInsertCommand[] = "EditInsert";

#if defined(__APPLE__)
constexpr char kIMEOnCommand[] = "IMEOn";
constexpr char kIMEOffCommand[] = "IMEOff";
#endif  // __APPLE__

enum {
  NEW_INDEX = 0,
  INSERT_ABOVE_INDEX = 1,
  INSERT_BELOW_INDEX = 2,
  REMOVE_INDEX = 3,
  IMPORT_FROM_FILE_INDEX = 4,
  EXPORT_TO_FILE_INDEX = 5,
  MENU_SIZE = 6
};

QString DisplayCommandSequenceForEditor(
    const std::string& command_sequence,
    const absl::flat_hash_map<std::string, std::string>&
        localized_command_map) {
  QStringList display_commands;

  for (const std::string& raw_command :
       keymap::KeyMapManager::ParseCommandSequence(command_sequence)) {
    const auto it = localized_command_map.find(raw_command);
    if (raw_command.starts_with("Delay(") && raw_command.ends_with(")")) {
      display_commands << QCoreApplication::translate(
          "mozc::gui::KeyMapEditorDialog", "Delay %1 ms").arg(
          QString::fromStdString(raw_command.substr(6, raw_command.size() - 7)));
    } else {
      display_commands << QString::fromStdString(
          it != localized_command_map.end() ? it->second : raw_command);
    }
  }

  return display_commands.join(QString::fromUtf8(" → "));
}

// Use the same overlap check for incoming files and manually edited rows.
class KeymapConflicts {
 public:
  struct Binding {
    std::string key;
    std::string command;
    commands::KeyEvent event;
    bool visible;
  };

  const Binding* Add(const std::string& mode, const std::string& key,
                     const std::string& command,
                     const commands::KeyEvent& event, bool visible) {
    auto steps = keymap::KeyMapManager::ParseCommandSequence(command);
    // Retired bindings do not execute. Keep their source lines, but they do
    // not reserve the key. Release builds also ignore ReportBug sequences.
    if (steps.size() == 1 && steps.front() == kEditInsertCommand) return nullptr;
#ifdef NDEBUG
    if (std::find(steps.begin(), steps.end(), kReportBugCommand) != steps.end())
      return nullptr;
#endif
    for (auto& step : steps) {
      step = std::string(keymap::KeyMapManager::CanonicalCommandName(step));
    }
    const std::string canonical = absl::StrJoin(steps, "|");
    auto& bindings = modes_[mode == "Direct" ? "DirectInput" : mode];
    for (const auto& binding : bindings) {
      if ((visible || binding.visible) && binding.command != canonical &&
          KeyEventUtil::KeyBindingPatternsOverlap(binding.event, event))
        return &binding;
    }
    bindings.push_back({key, canonical, event, visible});
    return nullptr;
  }

 private:
  absl::flat_hash_map<std::string, std::vector<Binding>> modes_;
};

}  // namespace

// Keymap validator for deciding that input is configurable
class KeyMapEditorDialog::KeyMapValidator {
 public:
  KeyMapValidator() {
    invisible_commands_.insert(kInsertCharacterCommand);
    invisible_commands_.insert(kReportBugCommand);
    // Old command name.
    invisible_commands_.insert(kEditInsertCommand);
#if defined(__APPLE__)
    // On Mac, we cannot customize keybindings for IME ON/OFF
    // So we do not show them.
    // TODO(toshiyuki): remove them after implementing IME ON/OFF for Mac
    invisible_commands_.insert(kIMEOnCommand);
    invisible_commands_.insert(kIMEOffCommand);
#endif  // __APPLE__

    invisible_modifiers_.insert(mozc::commands::KeyEvent::KEY_DOWN);
    invisible_modifiers_.insert(mozc::commands::KeyEvent::KEY_UP);

    invisible_key_events_.insert(mozc::commands::KeyEvent::KANJI);
    invisible_key_events_.insert(mozc::commands::KeyEvent::ON);
    invisible_key_events_.insert(mozc::commands::KeyEvent::OFF);
    invisible_key_events_.insert(mozc::commands::KeyEvent::TEXT_INPUT);
  }

  bool IsVisibleKey(const absl::string_view key) {
    mozc::commands::KeyEvent key_event;
    const bool parse_success = mozc::KeyParser::ParseKey(key, &key_event);
    if (!parse_success) {
      MOZC_VLOG(3) << "key parse failed";
      return false;
    }
    for (size_t i = 0; i < key_event.modifier_keys_size(); ++i) {
      if (invisible_modifiers_.find(key_event.modifier_keys(i)) !=
          invisible_modifiers_.end()) {
        MOZC_VLOG(3) << "invisible modifiers: " << key_event.modifier_keys(i);
        return false;
      }
    }
    if (key_event.has_special_key() &&
        (invisible_key_events_.find(key_event.special_key()) !=
         invisible_key_events_.end())) {
      MOZC_VLOG(3) << "invisible special key: " << key_event.special_key();
      return false;
    }
    return true;
  }

  bool IsVisibleStatus(const absl::string_view status) {
    // no validation for now.
    return true;
  }

  bool IsVisibleCommand(const absl::string_view command) {
    if (invisible_commands_.contains(command)) {
      MOZC_VLOG(3) << "invisible command: " << command;
      return false;
    }
    return true;
  }

  bool IsVisibleCommandSequence(const std::string& command_sequence) {
    const std::vector<std::string> commands =
        keymap::KeyMapManager::ParseCommandSequence(command_sequence);
    if (commands.empty()) {
      return false;
    }

    for (const std::string& command : commands) {
      if (!IsVisibleCommand(command)) {
        return false;
      }
    }

    return true;
  }

  // Returns true if the key map entry is valid
  bool IsValidEntry(absl::Span<const std::string> fields) {
    if (fields.size() < 3) {
      return false;
    }

#ifdef NDEBUG
    for (const std::string& command :
         keymap::KeyMapManager::ParseCommandSequence(fields[2])) {
      if (command == kReportBugCommand) {
        return false;
      }
    }
#endif  // NDEBUG
    return true;
  }

  // Returns true if the key map entry is configurable and
  // we want to show them.
  bool IsVisibleEntry(absl::Span<const std::string> fields) {
    if (fields.size() < 3) {
      return false;
    }
    const std::string &key = fields[1];
    const std::string &command = fields[2];
    if (!IsVisibleKey(key)) {
      return false;
    }
    if (!IsVisibleCommandSequence(command)) {
      return false;
    }

    return true;
  }

 private:
  absl::flat_hash_set<uint32_t> invisible_modifiers_;
  absl::flat_hash_set<uint32_t> invisible_key_events_;
  absl::flat_hash_set<std::string> invisible_commands_;
};

namespace {

class KeyMapTableLoader {
 public:
  explicit KeyMapTableLoader(KeyMapEditorDialog::KeyMapValidator &validator) {
    absl::flat_hash_set<std::string> commands;

    // get all command names
    absl::flat_hash_set<std::string> command_names;
    mozc::keymap::KeyMapManager manager;
    manager.AppendAvailableCommandNameDirect(command_names);
    manager.AppendAvailableCommandNamePrecomposition(command_names);
    manager.AppendAvailableCommandNameComposition(command_names);
    manager.AppendAvailableCommandNameConversion(command_names);
    manager.AppendAvailableCommandNameZeroQuerySuggestion(command_names);
    manager.AppendAvailableCommandNameSuggestion(command_names);
    manager.AppendAvailableCommandNamePrediction(command_names);
    for (auto it = std::make_move_iterator(command_names.begin());
         it != std::make_move_iterator(command_names.end()); ++it) {
      if (validator.IsVisibleCommand(*it)) {
        commands.insert(*it);  // implied move
      }
    }
    for (const std::string &command : commands) {
      commands_ << QString::fromStdString(command);
    }
    commands_ << QStringLiteral("Delay");

    for (const absl::string_view status : kKeyMapStatus) {
      status_ << QString::fromUtf8(status.data(), status.size());
    }
  }

  const QStringList &status() { return status_; }
  const QStringList &commands() { return commands_; }

 private:
  QStringList status_;
  QStringList commands_;
};

}  // namespace

KeyMapEditorDialog::KeyMapEditorDialog(QWidget *parent)
    : GenericTableEditorDialog(parent, 3),
      actions_(MENU_SIZE),
      import_actions_(std::size(kKeyMaps)),
      status_delegate_(std::make_unique<ComboBoxDelegate>()),
      command_sequence_delegate_(std::make_unique<CommandSequenceDelegate>()),
      keybinding_delegate_(std::make_unique<KeyBindingEditorDelegate>()),
      validator_(std::make_unique<KeyMapValidator>()) {
  actions_[NEW_INDEX] = mutable_edit_menu()->addAction(tr("New entry"));
  actions_[INSERT_ABOVE_INDEX] =
      mutable_edit_menu()->addAction(tr("Insert entry above"));
  actions_[INSERT_BELOW_INDEX] =
      mutable_edit_menu()->addAction(tr("Insert entry below"));
  actions_[REMOVE_INDEX] =
      mutable_edit_menu()->addAction(tr("Remove selected entries"));
  mutable_edit_menu()->addSeparator();

  QMenu *sub_menu =
      mutable_edit_menu()->addMenu(tr("Import predefined mapping"));
  DCHECK(sub_menu);

  // Make sure that the order should be the same as kKeyMapTableFiles
  import_actions_[0] = sub_menu->addAction(tr("ATOK"));
  import_actions_[1] = sub_menu->addAction(tr("MS-IME"));
  import_actions_[2] = sub_menu->addAction(tr("Kotoeri"));
  import_actions_[3] = sub_menu->addAction(tr("macOS"));

  mutable_edit_menu()->addSeparator();
  actions_[IMPORT_FROM_FILE_INDEX] =
      mutable_edit_menu()->addAction(tr("Import from file..."));
  actions_[EXPORT_TO_FILE_INDEX] =
      mutable_edit_menu()->addAction(tr("Export to file..."));

  // expand the last "Command" column
  mutable_table_widget()->setColumnWidth(
      0, static_cast<int>(mutable_table_widget()->columnWidth(0) * 1.5));
  mutable_table_widget()->setColumnWidth(
      1, static_cast<int>(mutable_table_widget()->columnWidth(1) * 1.1));
  mutable_table_widget()->horizontalHeader()->setStretchLastSection(true);

  KeyMapTableLoader loader(*validator_);

  // Generate i18n status list
  const QStringList &statuses = loader.status();
  QStringList i18n_statuses;
  for (size_t i = 0; i < statuses.size(); ++i) {
    const QString i18n_status = tr(statuses[i].toStdString().data());
    i18n_statuses.append(i18n_status);
    normalized_status_map_.insert(
        std::make_pair(i18n_status.toStdString(), statuses[i].toStdString()));
  }
  status_delegate_->SetItemList(i18n_statuses);

  // Generate i18n command list.
  const QStringList &commands = loader.commands();
  QStringList raw_commands;
  QHash<QString, QString> raw_to_display_commands;

  for (size_t i = 0; i < commands.size(); ++i) {
    const QString raw_command = commands[i];
    const QString i18n_command = tr(raw_command.toStdString().data());

    raw_commands.append(raw_command);
    raw_to_display_commands.insert(raw_command, i18n_command);

    normalized_command_map_.insert(
        std::make_pair(i18n_command.toStdString(), raw_command.toStdString()));
    localized_command_map_.insert(
        std::make_pair(raw_command.toStdString(), i18n_command.toStdString()));
  }

  raw_commands.sort();
  command_sequence_delegate_->SetCommandList(raw_commands,
                                             raw_to_display_commands);

  mutable_table_widget()->setItemDelegateForColumn(0, status_delegate_.get());
  mutable_table_widget()->setItemDelegateForColumn(1,
                                                   keybinding_delegate_.get());
  mutable_table_widget()->setItemDelegateForColumn(
      2, command_sequence_delegate_.get());

  setWindowTitle(tr("[ProductName] keymap editor"));
  GuiUtil::ReplaceWidgetLabels(this);

  CHECK(mutable_table_widget());
  CHECK_EQ(mutable_table_widget()->columnCount(), 3);
  QStringList headers;
  headers << tr("Mode") << tr("Key") << tr("Command");
  mutable_table_widget()->setHorizontalHeaderLabels(headers);
  connect(mutable_table_widget(), &QTableWidget::itemSelectionChanged, this,
          &KeyMapEditorDialog::UpdateMenuStatus);

  resize(500, 350);

  UpdateMenuStatus();
}

KeyMapEditorDialog::~KeyMapEditorDialog() = default;

bool KeyMapEditorDialog::LoadImport(const std::string& text) {
  if (!QByteArray::fromRawData(text.data(), text.size()).isValidUtf8() ||
      text.find('\0') != std::string::npos)
    return false;
  std::istringstream stream(text);
  keymap::KeyMapManager validator;
  std::string line;
  size_t bindings = 0;
  KeymapConflicts conflicts;
  config::KeymapTableReader reader(stream);
  while (reader.Read(line)) {
    const std::vector<std::string> cells = absl::StrSplit(line, '\t');
    commands::KeyEvent event;
    if (++bindings > max_entry_size() || cells.size() != 3 ||
        (cells[0] != "Direct" &&
         std::find(std::begin(kKeyMapStatus), std::end(kKeyMapStatus),
                   cells[0]) == std::end(kKeyMapStatus)) ||
        !KeyParser::ParseKey(cells[1], &event) ||
        (!validator.AddCommand(cells[0], cells[1], cells[2]) &&
         cells[2] != kEditInsertCommand) ||
        conflicts.Add(cells[0], cells[1], cells[2], event,
                      validator_->IsVisibleEntry(cells))) {
      return false;
    }
  }
  return bindings > 0 && LoadFromString(text);
}

bool KeyMapEditorDialog::LoadFromStream(std::istream* is) {
  if (is == nullptr || !*is) return false;
  std::ostringstream source;
  source << is->rdbuf();
  if (source.bad() || is->bad()) return false;
  std::string text = source.str();
  const absl::string_view body = Util::StripUtf8Bom(text);
  const absl::string_view first_line = body.substr(0, body.find('\n'));
  if (first_line != "status\tkey\tcommand" && first_line != "status\tkey\tcommand\r") {
    text.insert(text.size() - body.size(), "status\tkey\tcommand\n");
  }
  std::istringstream stream(text);
  std::string line;
  std::getline(stream, line);
  SetSourceText(text);
  const bool sorting = mutable_table_widget()->isSortingEnabled();
  mutable_table_widget()->setSortingEnabled(false);
  size_t physical_line = 0;
  int row = 0;
  mutable_table_widget()->setRowCount(0);
  mutable_table_widget()->verticalHeader()->hide();

  hidden_bindings_.clear();
  direct_mode_commands_.clear();
  while (std::getline(stream, line)) {
    ++physical_line;
    if (line.empty() || line[0] == '#') {
      continue;
    }
    Util::ChopReturns(&line);

    std::vector<std::string> fields = absl::StrSplit(line, '\t');
    if (fields.size() != 3) {
      MOZC_VLOG(3) << "Expected three keymap columns";
      continue;
    }

    const std::string &status = fields[0];
    const std::string &key = fields[1];
    const std::string &command = fields[2];

    const std::string mode = status == "Direct" ? "DirectInput" : status;
    // Preserve unavailable and future bindings in their original positions.
    if (!validator_->IsValidEntry(fields) ||
        !validator_->IsVisibleEntry(fields) ||
        !normalized_status_map_.contains(tr(mode.c_str()).toStdString())) {
      hidden_bindings_.push_back({mode, key, command});
      continue;
    }

    if (mode == kDirectMode) {
      direct_mode_commands_.insert(key);
    }

    QTableWidgetItem* status_item = new QTableWidgetItem(tr(mode.c_str()));
    QTableWidgetItem *key_item =
        new QTableWidgetItem(QString::fromStdString(key));
    QTableWidgetItem *command_item = new QTableWidgetItem(
        DisplayCommandSequenceForEditor(command, localized_command_map_));
    command_item->setData(Qt::UserRole, QString::fromStdString(command));

    mutable_table_widget()->insertRow(row);
    mutable_table_widget()->setItem(row, 0, status_item);
    mutable_table_widget()->setItem(row, 1, key_item);
    mutable_table_widget()->setItem(row, 2, command_item);
    BindSourceRow(physical_line, row, mode + "\t" + key + "\t" + command);
    ++row;
  }
  mutable_table_widget()->setSortingEnabled(sorting);
  UpdateMenuStatus();

  return true;
}

bool KeyMapEditorDialog::Update() {
  if (mutable_table_widget()->rowCount() == 0 && hidden_bindings_.empty()) {
    QMessageBox::warning(this, windowTitle(),
                         tr("Current keymap table is empty. "
                            "You might want to import a pre-defined "
                            "keymap table first."));
    return false;
  }

  absl::flat_hash_set<std::string> new_direct_mode_commands;

  KeymapConflicts conflicts;
  std::vector<std::string> displayed;
  keymap::KeyMapManager validator;

  for (const auto& [mode, key, command] : hidden_bindings_) {
    commands::KeyEvent event;
    if (KeyParser::ParseKey(key, &event) && validator.AddCommand(mode, key, command)) {
      conflicts.Add(mode, key, command, event, false);
    }
  }

  for (int i = 0; i < mutable_table_widget()->rowCount(); ++i) {
    const std::string &i18n_status =
        TableUtil::SafeGetItemText(mutable_table_widget(), i, 0).toStdString();
    const std::string &key =
        TableUtil::SafeGetItemText(mutable_table_widget(), i, 1).toStdString();
    std::string command;
    QTableWidgetItem *command_item = mutable_table_widget()->item(i, 2);
    if (command_item != nullptr &&
        command_item->data(Qt::UserRole).isValid() &&
        !command_item->data(Qt::UserRole).toString().isEmpty()) {
      command = command_item->data(Qt::UserRole).toString().toStdString();
    } else {
      const std::string i18n_command =
          TableUtil::SafeGetItemText(mutable_table_widget(), i, 2)
              .toStdString();

      const auto command_it = normalized_command_map_.find(i18n_command);
      if (command_it != normalized_command_map_.end()) {
        command = command_it->second;
      } else {
        command = i18n_command;
      }
    }

    const auto status_it = normalized_status_map_.find(i18n_status);
    if (status_it == normalized_status_map_.end()) {
      QMessageBox::warning(this, windowTitle(),
                           tr("Invalid mode on row %1.").arg(i + 1));
      return false;
    }
    const std::string &status = status_it->second;

    if (!validator_->IsVisibleCommandSequence(command) ||
        !validator.AddCommand(status, key, command)) {
      QMessageBox::warning(this, windowTitle(),
                           tr("Invalid key assignment on row %1.").arg(i + 1));
      return false;
    }

    if (!validator_->IsVisibleKey(key)) {
      QMessageBox::warning(
          this, windowTitle(),
          (tr("Invalid key:\n%1")
               .arg(QString::fromUtf8(key.data(), key.size()))));
      return false;
    }

    commands::KeyEvent parsed_key_event;
    if (!KeyParser::ParseKey(key, &parsed_key_event)) {
      QMessageBox::warning(
          this, windowTitle(),
          (tr("Invalid key:\n%1")
               .arg(QString::fromUtf8(key.data(), key.size()))));
      return false;
    }

    if (const auto* existing =
            conflicts.Add(status, key, command, parsed_key_event, true)) {
      QMessageBox::warning(
          this, windowTitle(),
          tr("Conflicting key assignments:\n"
             "%1 -> %2\n"
             "%3 -> %4\n\n"
             "These assignments can match the same physical key input. "
             "Choose non-overlapping left/right conditions.")
              .arg(QString::fromStdString(existing->key))
              .arg(QString::fromStdString(existing->command))
              .arg(QString::fromStdString(key))
              .arg(QString::fromStdString(command)));
      return false;
    }

    displayed.push_back(status + "\t" + key + "\t" + command);

    if (status == kDirectMode) {
      new_direct_mode_commands.insert(key);
    }
  }
  *mutable_table() = RenderRows(displayed);

  if (new_direct_mode_commands != direct_mode_commands_) {
#if defined(_WIN32) || defined(__linux__)
    QMessageBox::information(
        this, windowTitle(),
        tr("Changes of keymaps for direct input mode will apply only to "
           "applications that are launched after making your "
           "modifications."));
#endif  // _WIN32 || __linux__
    direct_mode_commands_ = std::move(new_direct_mode_commands);
  }

  return true;
}

void KeyMapEditorDialog::UpdateMenuStatus() {
  QTableWidget *table = mutable_table_widget();
  const bool has_rows = table->rowCount() > 0;
  const bool can_insert =
      hidden_bindings_.size() + table->rowCount() < max_entry_size();
  const bool has_current = table->currentItem() != nullptr;
  actions_[NEW_INDEX]->setEnabled(can_insert);
  actions_[INSERT_ABOVE_INDEX]->setEnabled(has_current && can_insert);
  actions_[INSERT_BELOW_INDEX]->setEnabled(has_current && can_insert);
  actions_[REMOVE_INDEX]->setEnabled(has_rows);
  actions_[EXPORT_TO_FILE_INDEX]->setEnabled(has_rows || !hidden_bindings_.empty());
  UpdateOKButton(has_rows || !hidden_bindings_.empty());
}

bool KeyMapEditorDialog::InsertKeyMapEntry(int row, bool below) {
  QTableWidget *table = mutable_table_widget();
  if (row < 0 || row > table->rowCount()) {
    return false;
  }
  if (hidden_bindings_.size() + table->rowCount() >= max_entry_size()) {
    QMessageBox::warning(
        this, windowTitle(),
        tr("You can't have more than %1 entries").arg(max_entry_size()));
    return false;
  }

  // This temporarily suspends table sorting while inserting a complete row.
  // Do not change existing key bindings or the user-selected sort behavior.
  InsertEmptyItem(row, below);
  return true;
}

void KeyMapEditorDialog::OnContextMenuRequested(const QPoint &pos) {
  QTableWidget *table = mutable_table_widget();
  QTableWidgetItem *item = table->itemAt(pos);
  if (item == nullptr) {
    return;
  }
  const int row = item->row();
  // Anchor insertion to the right-clicked row rather than a prior selection.
  if (item->isSelected()) {
    table->setCurrentItem(item, QItemSelectionModel::NoUpdate);
  } else {
    table->setCurrentItem(item, QItemSelectionModel::ClearAndSelect);
  }

  QMenu menu(this);
  QAction *edit_action = nullptr;
  if (table->selectedItems().size() == 1) {
    edit_action = menu.addAction(GenericTableEditorDialog::tr("Edit entry"));
  }
  QAction *new_action = menu.addAction(tr("New entry"));
  QAction *above_action = menu.addAction(tr("Insert entry above"));
  QAction *below_action = menu.addAction(tr("Insert entry below"));
  QAction *remove_action =
      menu.addAction(GenericTableEditorDialog::tr("Remove entry"));
  const bool can_insert =
      hidden_bindings_.size() + table->rowCount() < max_entry_size();
  new_action->setEnabled(can_insert);
  above_action->setEnabled(can_insert);
  below_action->setEnabled(can_insert);

  QAction *selected_action = menu.exec(table->viewport()->mapToGlobal(pos));
  if (edit_action != nullptr && selected_action == edit_action) {
    table->editItem(item);
  } else if (selected_action == new_action) {
    InsertKeyMapEntry(table->rowCount());
  } else if (selected_action == above_action) {
    InsertKeyMapEntry(row);
  } else if (selected_action == below_action) {
    InsertKeyMapEntry(row, true);
  } else if (selected_action == remove_action) {
    DeleteSelectedItems();
  }
}

void KeyMapEditorDialog::OnEditMenuAction(QAction *action) {
  int import_index = -1;
  for (size_t i = 0; i < std::size(kKeyMaps); ++i) {
    if (import_actions_[i] == action) {
      import_index = i;
      break;
    }
  }

  if (action == actions_[NEW_INDEX]) {
    InsertKeyMapEntry(mutable_table_widget()->rowCount());
  } else if (action == actions_[INSERT_ABOVE_INDEX] ||
             action == actions_[INSERT_BELOW_INDEX]) {
    const int row = mutable_table_widget()->currentRow();
    if (row >= 0) {
      InsertKeyMapEntry(row, action == actions_[INSERT_BELOW_INDEX]);
    }
  } else if (action == actions_[REMOVE_INDEX]) {
    DeleteSelectedItems();
  } else if (import_index != -1 || action == actions_[IMPORT_FROM_FILE_INDEX]) {
    if (mutable_table_widget()->rowCount() > 0 &&
        QMessageBox::Ok !=
            QMessageBox::question(
                this, windowTitle(),
                tr("Do you want to overwrite the current keymaps?"),
                QMessageBox::Ok | QMessageBox::Cancel, QMessageBox::Cancel)) {
      return;
    }

    // import_category_index means Import from file
    if (action == actions_[IMPORT_FROM_FILE_INDEX]) {
      Import();
      // otherwise, load from predefined tables
    } else if (import_index >= 0 && import_index < std::size(kKeyMaps)) {
      const char *keymap_file =
          keymap::KeyMapManager::GetKeyMapFileName(kKeyMaps[import_index]);
      std::unique_ptr<std::istream> ifs(
          ConfigFileStream::LegacyOpen(keymap_file));
      CHECK(ifs.get() != nullptr);  // should never happen
      CHECK(LoadFromStream(ifs.get()));
    }
  } else if (action == actions_[EXPORT_TO_FILE_INDEX]) {
    Export();
  }
}

// static
bool KeyMapEditorDialog::Show(QWidget *parent,
                              const std::string &current_keymap,
                              std::string *new_keymap) {
  KeyMapEditorDialog window(parent);
  window.LoadFromString(current_keymap);

  // open modal mode
  const bool result = (QDialog::Accepted == window.exec());
  new_keymap->clear();
  if (result) {
    *new_keymap = window.table();
  }
  return result;
}
}  // namespace gui
}  // namespace mozc
