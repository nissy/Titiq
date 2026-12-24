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

#include "base/password_manager.h"

#include <sys/types.h>

#include <cstddef>
#include <string>
#include <utility>

#include "absl/base/const_init.h"
#include "absl/log/log.h"
#include "absl/status/status.h"
#include "absl/strings/string_view.h"
#include "absl/synchronization/mutex.h"
#include "base/file_util.h"
#include "base/random.h"
#include "base/stored_file.h"
#include "base/system_util.h"

#if defined(__APPLE__)
#include "base/encryptor.h"
#include "base/mac/mac_util.h"
#endif  // __APPLE__

namespace mozc {
namespace {

constexpr char kPasswordFile[] = ".encrypt_key.db";  // dot-file (hidden file)

constexpr size_t kPasswordSize = 32;

// Typical file size is 32 * 5 = 160byte.
constexpr size_t kMaxFileSize = 4096;

constinit absl::Mutex g_mutex(absl::kConstInit);

#if defined(__APPLE__)
// The password is encrypted with the serial number of the machine. When that
// is not available, nothing can be said about the file.
bool CanUnprotect() { return !MacUtil::GetSerialNumber().empty(); }
bool Protect(absl::string_view password, std::string* data) {
  return Encryptor::ProtectData(password, data);
}
bool Unprotect(absl::string_view data, std::string* password) {
  return Encryptor::UnprotectData(data, password);
}
#else   // __APPLE__
// We use plain text file for password storage on Linux. If you port this module
// to other Linux distro, you might want to implement a new password manager
// which adopts some secure mechanism such like gnome-keyring.
bool CanUnprotect() { return true; }
bool Protect(absl::string_view password, std::string* data) {
  *data = password;
  return true;
}
bool Unprotect(absl::string_view data, std::string* password) {
  *password = data;
  return true;
}
#endif  // __APPLE__

bool WritePassword(const std::string& filename, absl::string_view password,
                   mode_t mode) {
  std::string data;
  if (password.size() != kPasswordSize || !Protect(password, &data)) {
    LOG(ERROR) << "Cannot protect the password";
    return false;
  }
  if (absl::Status s = ReplaceStoredFile(filename, data, mode); !s.ok()) {
    LOG(ERROR) << "Cannot save password: " << s;
    return false;
  }
  return true;
}

}  // namespace

std::string PasswordManager::GetFileName() {
  return FileUtil::JoinPath(SystemUtil::GetUserProfileDirectory(),
                            kPasswordFile);
}

std::string PasswordManager::CreatePassword() {
  return Random().ByteString(kPasswordSize);
}

PasswordManager::StoredPassword PasswordManager::ReadPassword() {
  StoredPassword stored;
  stored.reading = ReadStoredFile(GetFileName(), kMaxFileSize);
  if (stored.reading.result != FileReading::kRead ||
      stored.reading.contents.empty()) {
    return stored;
  }
  if (!CanUnprotect()) {
    stored.reading.result = FileReading::kUnavailable;
    return stored;
  }
  std::string password;
  if (Unprotect(stored.reading.contents, &password) &&
      password.size() == kPasswordSize) {
    stored.password = std::move(password);
  }
  return stored;
}

bool PasswordManager::SavePassword(absl::string_view password) {
  absl::MutexLock l(g_mutex);
  return WritePassword(GetFileName(), password, 0400);
}

bool PasswordManager::SaveCopyForBrokenFile(absl::string_view password) {
  absl::MutexLock l(g_mutex);
  return WritePassword(BrokenFilePath(GetFileName()), password, 0600);
}

bool PasswordManager::InitPassword() {
  const StoredPassword stored = ReadPassword();
  if (!stored.password.empty()) return true;
  return stored.reading.result == FileReading::kMissing &&
         SavePassword(CreatePassword());
}

bool PasswordManager::GetPassword(std::string* password) {
  *password = ReadPassword().password;
  return !password->empty();
}

bool PasswordManager::RemovePassword() {
  absl::MutexLock l(g_mutex);
  if (absl::Status s = FileUtil::Unlink(GetFileName()); !s.ok()) {
    LOG(ERROR) << "Cannot unlink the password: " << s;
    return false;
  }
  return true;
}

}  // namespace mozc
