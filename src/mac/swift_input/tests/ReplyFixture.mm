// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#import "mac/swift_input/tests/ReplyFixture.h"

#include "protocol/commands.pb.h"

using mozc::commands::Output;
using mozc::commands::SessionCommand;

TitiqKeyReply *TitiqCorrectionReply(NSString *reading) {
  Output output;
  output.set_consumed(true);
  auto *callback = output.mutable_callback();
  callback->set_delay_millisec(10);
  auto *command = callback->mutable_session_command();
  command->set_type(SessionCommand::APPLY_ZENZ_LIVE_CORRECTION);
  command->set_live_conversion_generation(7);
  command->set_live_conversion_key(reading.UTF8String);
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

@implementation TitiqMarkRaisingClient {
  id _target;
  BOOL (^_raises)(void);
}

- (instancetype)initWithTarget:(id)target raises:(BOOL (^)(void))raises {
  if ((self = [super init])) {
    _target = target;
    _raises = [raises copy];
  }
  return self;
}

- (NSRange)markedRange {
  if (_raises()) {
    [NSException raise:NSInternalInconsistencyException format:@"mark query failed"];
  }
  id target = _target;
  return [target markedRange];
}

- (BOOL)respondsToSelector:(SEL)selector {
  return [super respondsToSelector:selector] || [_target respondsToSelector:selector];
}

- (id)forwardingTargetForSelector:(SEL)selector {
  return [_target respondsToSelector:selector] ? _target : [super forwardingTargetForSelector:selector];
}

@end
