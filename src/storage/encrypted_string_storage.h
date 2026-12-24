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

#ifndef MOZC_STORAGE_ENCRYPTED_STRING_STORAGE_H_
#define MOZC_STORAGE_ENCRYPTED_STRING_STORAGE_H_

#include <cstdint>
#include <string>

#include "absl/base/thread_annotations.h"
#include "absl/functional/function_ref.h"
#include "absl/strings/string_view.h"
#include "absl/synchronization/mutex.h"
#include "base/stored_file.h"

namespace mozc {
namespace storage {

// An encrypted file and its password. Keep one instance for as long as the
// contents are in use: it remembers what was found, so that a file or a
// password that cannot be read now is neither replaced nor lost (#492).
class EncryptedStringStorage {
 public:
  enum class State {
    kLoaded,
    // Certainly nothing to load. Save() makes the file.
    kMissing,
    // Can never be read. PrepareForNew() keeps it under another name.
    kBroken,
    // Looked broken or empty this time. Reading again at once can settle it.
    // Until then nothing may be written.
    kSuspected,
    // Cannot be read now. Nothing may be written.
    kUnavailable,
  };

  explicit EncryptedStringStorage(absl::string_view filename)
      : filename_(filename) {}
  EncryptedStringStorage(const EncryptedStringStorage&) = delete;
  EncryptedStringStorage& operator=(const EncryptedStringStorage&) = delete;
  virtual ~EncryptedStringStorage() = default;

  // `valid` checks the decrypted contents. A file is broken only when it is
  // found so twice in a row; until then it is suspected. Does not make other
  // functions wait while the disk does not respond. Once Save() is allowed, it
  // stays so whatever is read later: the contents in use are the latest.
  State Read(std::string* output,
             absl::FunctionRef<bool(absl::string_view)> valid);
  // Returns true when loaded. Any contents are valid.
  bool Load(std::string* output);

  // After Read() returned kMissing or kBroken: puts what is broken aside, the
  // file before its password. Returns false, and nothing may be written, if
  // that fails.
  bool PrepareForNew();

  // Fails unless the current file was loaded, is missing, was put aside, or
  // is no longer wanted.
  bool Save(absl::string_view input);

  // Removes the file and what was kept of broken ones, with the copy of their
  // password, and the password itself if it is broken. Returns false if
  // something is left. Even then the file is not read again, and the next
  // Save() replaces it.
  bool Erase();
  // Removes only what was kept of broken files.
  bool EraseBroken();

  absl::string_view filename() const { return filename_; }

 protected:
  virtual bool Encrypt(absl::string_view salt, std::string* data) const;
  virtual bool Decrypt(absl::string_view salt, std::string* data) const;

 private:
  State JudgeReading(const FileReading& reading, std::string* output,
                     absl::FunctionRef<bool(absl::string_view)> valid)
      ABSL_EXCLUSIVE_LOCKS_REQUIRED(mutex_);
  // Reads the password file unless the password is known.
  void ReadPassword() ABSL_LOCKS_EXCLUDED(mutex_);
  // Leaves a usable password in `password_` and in its file.
  bool PreparePassword() ABSL_EXCLUSIVE_LOCKS_REQUIRED(mutex_);
  bool PutBrokenPasswordAside() ABSL_EXCLUSIVE_LOCKS_REQUIRED(mutex_);
  bool EraseBrokenPassword() ABSL_EXCLUSIVE_LOCKS_REQUIRED(mutex_);

  const std::string filename_;
  absl::Mutex mutex_;
  StoredFileJudge judge_;
  StoredFileJudge password_judge_;
  StoredFileJudge::State password_state_ = StoredFileJudge::kUnavailable;
  State state_ = State::kUnavailable;
  // The file was loaded, saved or prepared. Readings do not change `state_`.
  bool in_use_ = false;
  bool was_read_ = false;
  // The user erased the file. It must not come back.
  bool erased_ = false;
  // Counts the changes made to the file here. A reading that began before one
  // tells nothing.
  uint64_t changes_ = 0;
  bool password_unavailable_ = false;
  // Kept once read. The file may be lost while the server runs.
  std::string password_;
};

}  // namespace storage
}  // namespace mozc

#endif  // MOZC_STORAGE_ENCRYPTED_STRING_STORAGE_H_
