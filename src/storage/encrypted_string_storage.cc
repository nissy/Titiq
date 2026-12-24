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

#include "storage/encrypted_string_storage.h"

#include <cstddef>
#include <string>
#include <utility>

#include "absl/functional/function_ref.h"
#include "absl/log/check.h"
#include "absl/log/log.h"
#include "absl/status/status.h"
#include "absl/strings/string_view.h"
#include "absl/synchronization/mutex.h"
#include "base/encryptor.h"
#include "base/file_util.h"
#include "base/password_manager.h"
#include "base/random.h"
#include "base/stored_file.h"
#include "base/vlog.h"

namespace mozc {
namespace storage {

namespace {
// Salt size for encryption
constexpr size_t kSaltSize = 32;

// Maximum file size (64Mbyte)
constexpr size_t kMaxFileSize = 64 * 1024 * 1024;
}  // namespace

bool EncryptedStringStorage::Load(std::string* output) {
  return Read(output, [](absl::string_view) { return true; }) == State::kLoaded;
}

void EncryptedStringStorage::ReadPassword() {
  {
    absl::MutexLock l(mutex_);
    if (!password_.empty()) return;
  }
  PasswordManager::StoredPassword stored = PasswordManager::ReadPassword();
  absl::MutexLock l(mutex_);
  if (!password_.empty()) return;
  password_unavailable_ = stored.reading.result == FileReading::kUnavailable;
  password_state_ =
      password_judge_.Judge(stored.reading, !stored.password.empty());
  password_ = std::move(stored.password);
}

EncryptedStringStorage::State EncryptedStringStorage::Read(
    std::string* output, absl::FunctionRef<bool(absl::string_view)> valid) {
  DCHECK(output);
  uint64_t changes;
  {
    absl::MutexLock l(mutex_);
    if (erased_) return State::kUnavailable;
    changes = changes_;
  }
  // The state of the password is recorded whatever the file is.
  ReadPassword();
  const FileReading reading = ReadStoredFile(filename_, kMaxFileSize);

  absl::MutexLock l(mutex_);
  if (changes != changes_) return State::kUnavailable;
  was_read_ = true;
  const State state = JudgeReading(reading, output, valid);
  if (!in_use_) state_ = state;
  in_use_ |= state == State::kLoaded;
  return state;
}

EncryptedStringStorage::State EncryptedStringStorage::JudgeReading(
    const FileReading& reading, std::string* output,
    absl::FunctionRef<bool(absl::string_view)> valid) {
  if (password_.empty() && password_unavailable_) return State::kUnavailable;

  std::string contents;
  if (reading.contents.size() >= kSaltSize && !password_.empty()) {
    contents = reading.contents.substr(kSaltSize);
    const absl::string_view salt =
        absl::string_view(reading.contents).substr(0, kSaltSize);
    if (!Decrypt(salt, &contents) || !valid(contents)) contents.clear();
  }
  // Without a password that can be used, the contents cannot be checked: they
  // are as good as broken, once the password itself is known to be so.
  const StoredFileJudge::State file = judge_.Judge(reading, !contents.empty());
  if (reading.result == FileReading::kUnavailable) {
    LOG(ERROR) << "The encrypted file cannot be read now";
    return State::kUnavailable;
  }
  if (password_state_ == StoredFileJudge::kUnavailable) {
    return State::kSuspected;
  }
  switch (file) {
    case StoredFileJudge::kGood:
      *output = std::move(contents);
      return State::kLoaded;
    case StoredFileJudge::kMissing:
      return State::kMissing;
    case StoredFileJudge::kBroken:
      LOG(ERROR) << "The encrypted file is broken";
      return State::kBroken;
    case StoredFileJudge::kUnavailable:
      return State::kSuspected;
  }
  return State::kUnavailable;
}

bool EncryptedStringStorage::PrepareForNew() {
  absl::MutexLock l(mutex_);
  if (state_ != State::kMissing && state_ != State::kBroken) return false;
  const std::string password_file = PasswordManager::GetFileName();
  if (state_ == State::kBroken) {
    if (absl::Status s = MoveBrokenFileAside(filename_); !s.ok()) {
      LOG(ERROR) << s;
      state_ = State::kUnavailable;
      return false;
    }
    // From here on, a crash leaves either the file or its other name.
    state_ = State::kMissing;
    // The other name must not go with the password of an earlier file.
    if (password_state_ != StoredFileJudge::kBroken &&
        (password_.empty() ||
         !PasswordManager::SaveCopyForBrokenFile(password_))) {
      FileUtil::UnlinkIfExists(BrokenFilePath(password_file)).IgnoreError();
    }
  }
  if (!PutBrokenPasswordAside()) {
    state_ = State::kUnavailable;
    return false;
  }
  in_use_ = true;
  return true;
}

bool EncryptedStringStorage::PutBrokenPasswordAside() {
  if (password_state_ != StoredFileJudge::kBroken) return true;
  if (absl::Status s = MoveBrokenFileAside(PasswordManager::GetFileName());
      !s.ok()) {
    LOG(ERROR) << s;
    return false;
  }
  password_state_ = StoredFileJudge::kMissing;
  return true;
}

bool EncryptedStringStorage::EraseBrokenPassword() {
  if (absl::Status s = RemoveStoredFile(PasswordManager::GetFileName());
      !s.ok()) {
    LOG(ERROR) << s;
    return false;
  }
  password_state_ = StoredFileJudge::kMissing;
  return true;
}

bool EncryptedStringStorage::Erase() {
  absl::MutexLock l(mutex_);
  ++changes_;
  erased_ = true;
  bool erased = true;
  for (const std::string& path :
       {filename_, TemporaryFilePath(filename_), BrokenFilePath(filename_),
        BrokenFilePath(PasswordManager::GetFileName())}) {
    if (absl::Status s = RemoveStoredFile(path); !s.ok()) {
      LOG(ERROR) << s;
      erased = false;
    }
  }
  // A broken password was only for what was erased. It is not left for the next
  // start, which would keep a copy of it (#509). Only the second of two
  // readings can tell that it is broken.
  StoredFileJudge judge;
  const auto read = [&judge] {
    const PasswordManager::StoredPassword stored =
        PasswordManager::ReadPassword();
    return judge.Judge(stored.reading, !stored.password.empty());
  };
  if (read() == StoredFileJudge::kUnavailable &&
      read() == StoredFileJudge::kBroken) {
    erased &= EraseBrokenPassword();
  }
  return erased;
}

bool EncryptedStringStorage::EraseBroken() {
  absl::MutexLock l(mutex_);
  bool erased = true;
  for (const std::string& path :
       {BrokenFilePath(filename_),
        BrokenFilePath(PasswordManager::GetFileName())}) {
    if (absl::Status s = RemoveStoredFile(path); !s.ok()) {
      LOG(ERROR) << s;
      erased = false;
    }
  }
  return erased;
}

bool EncryptedStringStorage::PreparePassword() {
  if (password_.empty()) {
    if (password_state_ != StoredFileJudge::kMissing) return false;
    std::string password = PasswordManager::CreatePassword();
    if (!PasswordManager::SavePassword(password)) return false;
    password_ = std::move(password);
    password_state_ = StoredFileJudge::kGood;
    return true;
  }
  // The password file may have been lost since it was read. Always write the
  // same password back: with a new one, a failure to save the file after it
  // would make the old file unreadable.
  const PasswordManager::StoredPassword stored =
      PasswordManager::ReadPassword();
  return stored.password == password_ ||
         stored.reading.result == FileReading::kUnavailable ||
         PasswordManager::SavePassword(password_);
}

bool EncryptedStringStorage::Save(absl::string_view input) {
  bool was_read;
  {
    absl::MutexLock l(mutex_);
    was_read = was_read_ || erased_;
  }
  if (!was_read) {
    std::string unused;
    Load(&unused);
  }
  ReadPassword();

  absl::MutexLock l(mutex_);
  if (erased_) {
    // It may not have been known to be broken when the file was erased.
    if (password_state_ == StoredFileJudge::kBroken && !EraseBrokenPassword()) {
      return false;
    }
  } else if (state_ != State::kLoaded && state_ != State::kMissing) {
    LOG(ERROR) << "Not saved: the current file is not loaded";
    return false;
  }
  if (!PreparePassword()) {
    LOG(ERROR) << "The password is not available";
    return false;
  }

  const std::string salt = mozc::Random().ByteString(kSaltSize);
  std::string output(input);
  if (!Encrypt(salt, &output)) {
    return false;
  }
  output.insert(0, salt);
  // A larger file would be taken for a broken one.
  if (output.size() > kMaxFileSize) {
    LOG(ERROR) << "Too large to save";
    return false;
  }

  MOZC_VLOG(1) << "Syncing user history to: " << filename_;
  ++changes_;
  if (absl::Status s = ReplaceStoredFile(filename_, output); !s.ok()) {
    LOG(ERROR) << "Can't save the encrypted file: " << s;
    return false;
  }
  state_ = State::kLoaded;
  in_use_ = true;
  erased_ = false;
  was_read_ = true;
  return true;
}

bool EncryptedStringStorage::Decrypt(absl::string_view salt,
                                     std::string* data) const {
  DCHECK(data);
  Encryptor::Key key;
  if (!key.DeriveFromPassword(password_, salt)) {
    LOG(ERROR) << "Encryptor::Key::DeriveFromPassword failed";
    return false;
  }

  if (!Encryptor::DecryptString(key, data)) {
    LOG(ERROR) << "Encryptor::DecryptString() failed";
    return false;
  }

  return true;
}

bool EncryptedStringStorage::Encrypt(absl::string_view salt,
                                     std::string* data) const {
  DCHECK(data);
  Encryptor::Key key;
  if (!key.DeriveFromPassword(password_, salt)) {
    LOG(ERROR) << "Encryptor::Key::DeriveFromPassword() failed";
    return false;
  }

  if (!Encryptor::EncryptString(key, data)) {
    LOG(ERROR) << "Encryptor::EncryptString() failed";
    return false;
  }

  return true;
}

}  // namespace storage
}  // namespace mozc
