// Copyright 2026, Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause
#include "config/roman_table_rules.h"

#include <string>
#include <unordered_map>
#include <utility>
#include <vector>

#include "base/strings/unicode.h"
#include "base/util.h"
#include "composer/table.h"

namespace mozc::roman_table_rules {

bool IsValidRule(const Rule& rule) {
  if (rule.input.empty() || (rule.output.empty() && rule.pending.empty()))
    return false;
  for (const auto* cell :
       {&rule.input, &rule.output, &rule.pending, &rule.attributes}) {
    if (cell->find_first_of("\t\r\n\0", 0, 4) != std::string::npos)
      return false;
  }
  return true;
}

ParseResult Parse(std::istream& input, std::size_t max_rules) {
  ParseResult result;
  composer::Table table;
  std::string line;
  std::size_t physical_line = 0;
  while (std::getline(input, line)) {
    ++physical_line;
    if (physical_line == 1) line = Util::StripUtf8Bom(line);
    if (!line.empty() && line.back() == '\r') line.pop_back();
    if (line.empty()) continue;
    if (line.find('\0') != std::string::npos || !strings::IsValidUtf8(line)) {
      result.error = ParseError::kInvalidRule;
      result.error_line = physical_line;
      return result;
    }
    std::vector<std::string> columns;
    std::size_t start = 0;
    while (true) {
      const std::size_t end = line.find('\t', start);
      columns.push_back(line.substr(start, end - start));
      if (end == std::string::npos) break;
      start = end + 1;
    }
    if (columns.size() < 2 || columns.size() > 4) {
      // As in composer::Table, a hash-prefixed TSV rule is a mapping.
      if (line.front() == '#') continue;
      result.error = ParseError::kInvalidRule;
      result.error_line = physical_line;
      return result;
    }
    Rule rule{columns[0], columns[1],
              columns.size() >= 3 ? columns[2] : "",
              columns.size() >= 4 ? columns[3] : ""};
    rule.source_line = physical_line;
    if (!IsValidRule(rule)) {
      result.error = ParseError::kInvalidRule;
      result.error_line = physical_line;
      return result;
    }
    if (result.rules.size() >= max_rules) {
      result.error = ParseError::kTooManyRules;
      result.error_line = physical_line;
      return result;
    }
    if (!table.AddRuleFromTsv(rule.input, rule.output, rule.pending,
                              rule.attributes)) {
      result.error = ParseError::kUnusableRule;
      result.error_line = physical_line;
      return result;
    }
    result.rules.push_back(std::move(rule));
  }
  if (input.bad()) {
    result.error = ParseError::kIoError;
  } else if (result.rules.empty()) {
    result.error = ParseError::kNoRules;
  }
  return result;
}

std::string SerializeRow(const Rule& rule) {
  std::string text = rule.input + "\t" + rule.output;
  if (!rule.pending.empty() || !rule.attributes.empty())
    text += "\t" + rule.pending;
  if (!rule.attributes.empty()) text += "\t" + rule.attributes;
  return text;
}

std::string Serialize(const std::vector<Rule>& rules) {
  std::string text;
  for (const auto& rule : rules) {
    text += SerializeRow(rule);
    text += '\n';
  }
  return text;
}

bool HasConflictingInputKeys(const std::vector<Rule>& rules) {
  std::unordered_map<std::string, Rule> first;
  for (const Rule& rule : rules) {
    const auto [it, inserted] = first.try_emplace(rule.input, rule);
    if (!inserted && (it->second.output != rule.output ||
                      it->second.pending != rule.pending ||
                      it->second.attributes != rule.attributes)) {
      return true;
    }
  }
  return false;
}

}  // namespace mozc::roman_table_rules
