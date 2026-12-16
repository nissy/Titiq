// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
#include "mac/swift_input_candidate/MacPeerReleaseSpec.h"

#include <fcntl.h>
#include <limits.h>
#include <sys/stat.h>
#include <unistd.h>

#include <algorithm>
#include <array>
#include <cstdlib>
#include <memory>
#include <type_traits>

namespace mozc::client {
namespace {

struct CfRelease {
  void operator()(CFTypeRef value) const { CFRelease(value); }
};
template <typename T>
using ScopedCF = std::unique_ptr<std::remove_pointer_t<T>, CfRelease>;

ScopedCF<SecRequirementRef> ParseRequirementText(CFStringRef text) {
  SecRequirementRef value = nullptr;
  if (!text) return {};
  const auto result = SecRequirementCreateWithString(text, kSecCSDefaultFlags, &value);
  ScopedCF<SecRequirementRef> requirement(value);
  if (result != errSecSuccess) return {};
  return requirement;
}

}  // namespace

SecRequirementRef MacPeerAdmission::ReleaseSpec::ParseRequirement(std::string_view text) {
  ScopedCF<CFStringRef> string(CFStringCreateWithBytes(
      nullptr, reinterpret_cast<const UInt8*>(text.data()), text.size(), kCFStringEncodingUTF8,
      false));
  return ParseRequirementText(string.get()).release();
}

namespace {

constexpr std::string_view kHelperRelative = "XPCServices/TitiqSwiftCandidateIPCConverter.xpc";
constexpr SecCSFlags kReleaseValidation = kSecCSNoNetworkAccess | kSecCSConsiderExpiration |
    kSecCSStrictValidate | kSecCSCheckNestedCode | kSecCSCheckAllArchitectures |
    kSecCSRestrictSymlinks;

std::string ReleaseRequirement(std::string_view id, std::string_view approved_team) {
  // Developer ID Application only. The Developer ID CA and application leaf
  // markers identify the class, not our Team; the independent pin does that.
  return "anchor apple generic and identifier \"" + std::string(id) +
      "\" and certificate 1[field.1.2.840.113635.100.6.2.6] exists"
      " and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
      " and certificate leaf[subject.OU] = \"" + std::string(approved_team) + "\"";
}

ScopedCF<SecStaticCodeRef> StaticCodeAt(const std::string& path) {
  const ScopedCF<CFURLRef> url(CFURLCreateFromFileSystemRepresentation(
      nullptr, reinterpret_cast<const UInt8*>(path.data()), path.size(), true));
  if (!url) return {};
  SecStaticCodeRef code = nullptr;
  const auto result = SecStaticCodeCreateWithPath(url.get(), kSecCSDefaultFlags, &code);
  ScopedCF<SecStaticCodeRef> owned(code);
  if (result != errSecSuccess) return {};
  return owned;
}

bool ValidClosedPolicy(std::string_view id, std::string_view team) {
  return team.size() == 10 &&
      std::all_of(team.begin(), team.end(), [](char c) {
        return (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9');
      }) && id.size() <= 200 && id.ends_with(".SwiftCandidateIPC") &&
      std::all_of(id.begin(), id.end(), [](char c) {
        return (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') ||
            (c >= '0' && c <= '9') || c == '.' || c == '-';
      });
}

bool IsPhysicalDirectory(const std::string& path) {
  std::array<char, PATH_MAX> resolved{};
  struct stat node{};
  return !path.empty() && path.front() == '/' && realpath(path.c_str(), resolved.data()) &&
      path == resolved.data() && lstat(path.c_str(), &node) == 0 && S_ISDIR(node.st_mode);
}

// Read the explicit nested-code entry, not mere existence under XPCServices.
// The caller validates the outer's signed resource envelope with Security.
ScopedCF<CFPropertyListRef> ReadCodeResources(const std::string& contents) {
  const std::string signature = contents + "/_CodeSignature";
  if (!IsPhysicalDirectory(signature)) return {};
  const int fd = open((signature + "/CodeResources").c_str(),
                      O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK);
  if (fd < 0) return {};
  auto read = [fd]() -> ScopedCF<CFDataRef> {
    struct stat status{};
    if (fstat(fd, &status) != 0 || !S_ISREG(status.st_mode) ||
        status.st_size <= 0 || status.st_size > 1024 * 1024) return {};
    std::string bytes(static_cast<size_t>(status.st_size), '\0');
    size_t done = 0;
    while (done < bytes.size()) {
      const auto n = ::read(fd, bytes.data() + done, bytes.size() - done);
      if (n <= 0) return {};
      done += static_cast<size_t>(n);
    }
    char extra = 0;
    if (::read(fd, &extra, 1) != 0) return {};
    return ScopedCF<CFDataRef>(CFDataCreate(
        nullptr, reinterpret_cast<const UInt8*>(bytes.data()), bytes.size()));
  };
  const auto bytes = read();
  if (close(fd) != 0 || !bytes) return {};
  return ScopedCF<CFPropertyListRef>(
      CFPropertyListCreateWithData(nullptr, bytes.get(), kCFPropertyListImmutable, nullptr, nullptr));
}

CFTypeRef Field(CFTypeRef value, CFStringRef key) {
  if (!value || CFGetTypeID(value) != CFDictionaryGetTypeID()) return nullptr;
  return CFDictionaryGetValue(static_cast<CFDictionaryRef>(value), key);
}

bool HasExpectedHelperSeal(const std::string& contents, SecStaticCodeRef helper) {
  const auto envelope = ReadCodeResources(contents);
  ScopedCF<CFStringRef> key(CFStringCreateWithBytes(
      nullptr, reinterpret_cast<const UInt8*>(kHelperRelative.data()), kHelperRelative.size(),
      kCFStringEncodingUTF8, false));
  if (!envelope || !key) return false;
  const auto entry = Field(Field(envelope.get(), CFSTR("files2")), key.get());
  if (Field(entry, CFSTR("optional")) || Field(entry, CFSTR("symlink"))) return false;
  const auto requirement = Field(entry, CFSTR("requirement"));
  const auto cdhash = Field(entry, CFSTR("cdhash"));
  if (!requirement || CFGetTypeID(requirement) != CFStringGetTypeID() ||
      !cdhash || CFGetTypeID(cdhash) != CFDataGetTypeID() ||
      CFDataGetLength(static_cast<CFDataRef>(cdhash)) != 20) return false;
  const auto text = static_cast<CFStringRef>(requirement);
  if (CFStringGetLength(text) == 0 || CFStringGetLength(text) > 4096) return false;
  const auto seal = ParseRequirementText(text);
  if (!seal || SecStaticCodeCheckValidity(helper, kReleaseValidation, seal.get()) != errSecSuccess) {
    return false;
  }
  CFDictionaryRef info = nullptr;
  const auto result = SecCodeCopySigningInformation(helper, kSecCSDefaultFlags, &info);
  const ScopedCF<CFDictionaryRef> signing(info);
  const auto hashes = Field(signing.get(), kSecCodeInfoCdHashes);
  if (result != errSecSuccess || !hashes || CFGetTypeID(hashes) != CFArrayGetTypeID()) return false;
  const auto array = static_cast<CFArrayRef>(hashes);
  for (CFIndex i = 0; i < CFArrayGetCount(array); ++i) {
    const auto actual = CFArrayGetValueAtIndex(array, i);
    if (actual && CFGetTypeID(actual) == CFDataGetTypeID() && CFEqual(actual, cdhash)) return true;
  }
  return false;
}

}  // namespace

std::optional<MacPeerAdmission::ReleaseSpec>
MacPeerAdmission::ReleaseSpec::FromCurrentBundle(std::string_view outer_id,
                                                 std::string_view pinned_team,
                                                 LocalRole local_role) {
  if (!ValidClosedPolicy(outer_id, pinned_team)) return {};
  const bool running_helper = local_role == LocalRole::kHelper;
  std::string app_text = ReleaseRequirement(outer_id, pinned_team);
  std::string helper_text = ReleaseRequirement(std::string(outer_id) + ".Converter", pinned_team);
  const ScopedCF<SecRequirementRef> app_requirement(ParseRequirement(app_text));
  const ScopedCF<SecRequirementRef> helper_requirement(ParseRequirement(helper_text));
  if (!app_requirement || !helper_requirement) return {};

  SecCodeRef running = nullptr;
  const auto copied_self = SecCodeCopySelf(kSecCSDefaultFlags, &running);
  const ScopedCF<SecCodeRef> self(running);
  if (copied_self != errSecSuccess || !self) return {};
  const auto own_requirement = running_helper ? helper_requirement.get() : app_requirement.get();
  if (SecCodeCheckValidity(self.get(), kSecCSNoNetworkAccess | kSecCSConsiderExpiration,
                           own_requirement) != errSecSuccess) return {};

  SecStaticCodeRef running_static = nullptr;
  const auto copied_static = SecCodeCopyStaticCode(self.get(), kSecCSUseAllArchitectures, &running_static);
  ScopedCF<SecStaticCodeRef> self_static(running_static);
  if (copied_static != errSecSuccess || !self_static) return {};
  CFURLRef url = nullptr;
  const auto copied_path = SecCodeCopyPath(self_static.get(), kSecCSDefaultFlags, &url);
  const ScopedCF<CFURLRef> app_url(url);
  if (copied_path != errSecSuccess || !app_url) return {};
  std::array<UInt8, PATH_MAX> path{};
  if (!CFURLGetFileSystemRepresentation(app_url.get(), true, path.data(), path.size())) return {};
  const std::string running_path(reinterpret_cast<const char*>(path.data()));
  const std::string helper_suffix = "/Contents/" + std::string(kHelperRelative);
  std::string app_path = running_path;
  if (running_helper) {
    if (!running_path.ends_with(helper_suffix)) return {};
    app_path.resize(app_path.size() - helper_suffix.size());
  }
  const std::string helper_path = app_path + helper_suffix;
  if (!app_path.ends_with("/TitiqSwiftCandidateIPC.app") || !IsPhysicalDirectory(app_path) ||
      !IsPhysicalDirectory(helper_path)) return {};

  // Use the checked running code's own static object for its role. Its
  // paired role is identified only by the fixed physical location.
  const auto outer = running_helper ? StaticCodeAt(app_path) : std::move(self_static);
  const auto helper = running_helper ? std::move(self_static) : StaticCodeAt(helper_path);
  if (!outer || !helper ||
      SecStaticCodeCheckValidity(outer.get(), kReleaseValidation, app_requirement.get()) != errSecSuccess ||
      SecStaticCodeCheckValidity(helper.get(), kReleaseValidation, helper_requirement.get()) != errSecSuccess ||
      !HasExpectedHelperSeal(app_path + "/Contents", helper.get())) return {};

  // Static file proof is valid only for the unchanged bundle. The other
  // role requirement must still be applied to the real connection.
  return ReleaseSpec(local_role, running_helper ? std::move(app_text) : std::move(helper_text));
}

__attribute__((visibility("hidden")))
bool InspectClosedCandidateRelease(std::string_view outer_id, std::string_view pinned_team) {
  using Spec = MacPeerAdmission::ReleaseSpec;
  return Spec::FromCurrentBundle(outer_id, pinned_team, Spec::LocalRole::kOuter).has_value();
}

}  // namespace mozc::client
