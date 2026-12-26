// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#import "mac/swift_input/tests/ReplyFixture.h"

#include <cstdlib>

#include "protocol/commands.pb.h"

using mozc::commands::Output;
using mozc::commands::SessionCommand;

namespace {
void AttachCorrection(Output &output, uint32_t generation, const char *reading) {
  auto *callback = output.mutable_callback();
  callback->set_delay_millisec(10);
  auto *command = callback->mutable_session_command();
  command->set_type(SessionCommand::APPLY_ZENZ_LIVE_CORRECTION);
  command->set_live_conversion_generation(generation);
  command->set_live_conversion_key(reading);
}
}  // namespace

TitiqKeyReply *TitiqCorrectionReply(NSString *reading) {
  Output output;
  output.set_consumed(true);
  AttachCorrection(output, 7, reading.UTF8String);
  output.mutable_callback()->set_automatic_live_correction(true);
  return [[TitiqKeyReply alloc] initWithOutput:output sent:YES];
}

BOOL TitiqMatchesCorrectionCommand(NSData *data, NSString *reading) {
  SessionCommand command;
  return command.ParseFromArray(data.bytes, static_cast<int>(data.length)) &&
         command.type() == SessionCommand::APPLY_ZENZ_LIVE_CORRECTION &&
         command.live_conversion_generation() == 7 &&
         command.live_conversion_key() == reading.UTF8String;
}

// Session::ExecuteCommandSequence attaches the generation of the remaining
// commands, distinct from a live conversion's generation.
TitiqKeyReply *TitiqResumeReply(uint32_t delay) {
  Output output;
  output.set_consumed(true);
  auto *callback = output.mutable_callback();
  callback->set_delay_millisec(delay);
  auto *command = callback->mutable_session_command();
  command->set_type(SessionCommand::RESUME_COMMAND_SEQUENCE);
  command->set_command_sequence_generation(4321);
  return [[TitiqKeyReply alloc] initWithOutput:output sent:YES];
}

BOOL TitiqMatchesResumeCommand(NSData *data) {
  SessionCommand command;
  return command.ParseFromArray(data.bytes, static_cast<int>(data.length)) &&
         command.type() == SessionCommand::RESUME_COMMAND_SEQUENCE &&
         command.command_sequence_generation() == 4321;
}

TitiqKeyReply *TitiqImmediateReply(BOOL reconvert) {
  Output output;
  output.set_consumed(true);
  auto *callback = output.mutable_callback();
  if (reconvert) callback->set_delay_millisec(0);
  callback->mutable_session_command()->set_type(reconvert ? SessionCommand::CONVERT_REVERSE
                                                         : SessionCommand::UNDO);
  output.set_launch_tool_mode(Output::WORD_REGISTER_DIALOG);
  output.set_url("https://example.invalid/");
  return [[TitiqKeyReply alloc] initWithOutput:output sent:YES];
}

TitiqKeyReply *TitiqLaunchReply(int32_t mode) {
  Output output;
  output.set_consumed(true);
  output.set_launch_tool_mode(static_cast<Output::ToolMode>(mode));
  return [[TitiqKeyReply alloc] initWithOutput:output sent:YES];
}

TitiqKeyReply *TitiqEnumReply(int32_t mode, int32_t error, int32_t category) {
  // Each value as a varint field on the wire: a setter refuses a value the
  // protobuf does not name, the parser keeps it apart.
  Output written;
  written.set_consumed(true);
  if (mode >= 0) {
    written.mutable_unknown_fields()->AddVarint(Output::kModeFieldNumber, mode);
    auto *status = written.mutable_status()->mutable_unknown_fields();
    status->AddVarint(mozc::commands::Status::kModeFieldNumber, mode);
    status->AddVarint(mozc::commands::Status::kComebackModeFieldNumber, mode);
  }
  if (error >= 0) written.mutable_unknown_fields()->AddVarint(Output::kErrorCodeFieldNumber, error);
  if (category >= 0) {
    auto *window = written.mutable_candidate_window();
    window->set_size(0);
    window->set_position(0);
    window->mutable_unknown_fields()->AddVarint(
        mozc::commands::CandidateWindow::kCategoryFieldNumber, category);
  }
  Output output;
  if (!output.ParseFromString(written.SerializeAsString())) abort();
  return [[TitiqKeyReply alloc] initWithOutput:output sent:YES];
}

@implementation TitiqRaisingTextClient {
  NSMutableArray<NSValue *> *_reads;
}

- (instancetype)init {
  if ((self = [super init])) {
    _document = @"";
    _limit = NSUIntegerMax;
    _reads = [NSMutableArray array];
  }
  return self;
}

- (NSArray<NSValue *> *)reads {
  return [_reads copy];
}

- (NSRange)selectedRange {
  ++_selectionReads;
  return _selection;
}

- (NSUInteger)length {
  ++_lengthReads;
  return _document.length;
}

- (NSString *)stringFromRange:(NSRange)range actualRange:(NSRangePointer)actualRange {
  [_reads addObject:[NSValue valueWithRange:range]];
  if (_onRead) _onRead();
  if (range.length > _limit) {
    [NSException raise:NSRangeException format:@"read of %lu units", static_cast<unsigned long>(range.length)];
  }
  if (NSMaxRange(range) > _document.length) return nil;
  if (actualRange) *actualRange = range;
  return [_document substringWithRange:range];
}

@end

@protocol TitiqFaultTarget <NSObject>
- (NSRange)markedRange;
- (void)insertText:(id)text replacementRange:(NSRange)replacement;
- (void)setMarkedText:(id)text selectionRange:(NSRange)selection replacementRange:(NSRange)replacement;
@end

@implementation TitiqFaultClient {
  id<TitiqFaultTarget> _target;
}

- (instancetype)initWithTarget:(id)target {
  if ((self = [super init])) _target = target;
  return self;
}

- (NSRange)markedRange {
  if (_marksRaise && _marksRaise()) {
    [NSException raise:NSInternalInconsistencyException format:@"mark query failed"];
  }
  return [_target markedRange];
}

- (void)raiseIfWriteFails {
  if (_writesRaise && _writesRaise()) {
    [NSException raise:NSInternalInconsistencyException format:@"edit call failed"];
  }
}

- (void)insertText:(id)text replacementRange:(NSRange)replacement {
  [_target insertText:text replacementRange:replacement];
  [self raiseIfWriteFails];
}

- (void)setMarkedText:(id)text selectionRange:(NSRange)selection replacementRange:(NSRange)replacement {
  [_target setMarkedText:text selectionRange:selection replacementRange:replacement];
  [self raiseIfWriteFails];
}

- (BOOL)respondsToSelector:(SEL)selector {
  return [super respondsToSelector:selector] || [_target respondsToSelector:selector];
}

- (id)forwardingTargetForSelector:(SEL)selector {
  return [_target respondsToSelector:selector] ? _target : [super forwardingTargetForSelector:selector];
}

@end

TitiqKeyReply *TitiqPendingSuggestion(uint64_t session, uint32_t generation,
                                     BOOL changed, BOOL live) {
  Output output;
  output.set_id(session);
  output.set_consumed(true);
  output.set_live_conversion(live);
  output.set_zenz_live_correction_pending(true);
  auto *preedit = output.mutable_preedit();
  preedit->set_cursor(2);
  auto *segment = preedit->add_segment();
  segment->set_annotation(mozc::commands::Preedit::Segment::UNDERLINE);
  segment->set_value("はし");
  segment->set_value_length(2);
  auto *window = output.mutable_candidate_window();
  window->set_category(mozc::commands::SUGGESTION);
  window->set_position(0);
  window->set_size(2);
  for (int i = 0; i < 2; ++i) {
    auto *row = window->add_candidate();
    row->set_index(i);
    row->set_id(i);
    row->set_value(i == 1 ? "橋" : (changed ? "端" : "箸"));
  }
  AttachCorrection(output, generation, "はし");
  return [[TitiqKeyReply alloc] initWithOutput:output sent:YES];
}
