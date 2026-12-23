// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#ifndef MOZC_MAC_SWIFT_INPUT_HOST_CALLS_H_
#define MOZC_MAC_SWIFT_INPUT_HOST_CALLS_H_

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

#ifdef __cplusplus
extern "C" {
#endif

// Each call asks the client once, catches what it throws and returns the
// result: Swift cannot catch an NSException (#302). Input decisions are made
// in Swift. TitiqReadText still classifies the answered range with the raw
// text, before bridging to Swift could repair a split surrogate; moving that
// classification to Swift is left to #302.
NSString *_Nullable TitiqFieldBundle(id client);
BOOL TitiqSupportsReplacement(id client);
// The client window's level (IMKTextInput windowLevel). NO when the client
// does not answer. It reads no text, but callers ask only while input is not
// protected.
BOOL TitiqClientWindowLevel(id client, int32_t *outLevel);

// YES means the call returned normally. The host may still report no mark
// or apply a change asynchronously. Only read outRange on success.
BOOL TitiqReadMark(id client, NSRange *outRange);
BOOL TitiqReadSelection(id client, NSRange *outRange);
NSInteger TitiqDocumentLength(id client);
// How the application answered the range of a read (stringFromRange:
// actualRange:). Matched: the requested range, or for a preceding read one
// inside it with the same end. Unanswered: the range was left unset, and only
// the text's length vouches for it; also any answer without text, whatever
// range it names (#435): with no text nothing can stand for another range, and
// Chrome names {0, 0} for a mark it shows but cannot read. Partial: a part of
// the request, as an application that shortens reads at a limit or at the
// document's end answers, with text that fills it; the read fails as a short
// one did before. Contradicted: text with a range that leaves the request, or
// text of another length than the range it is answered for, so the field is
// not where the caller thinks.
typedef NS_ENUM(NSInteger, TitiqReadAnswer) {
  TitiqReadAnswerMatched,
  TitiqReadAnswerUnanswered,
  TitiqReadAnswerPartial,
  TitiqReadAnswerContradicted,
};
// A preceding read may answer a shorter range that ends where the request
// ends (an edge surrogate); an exact read must answer the range itself.
NSString *_Nullable TitiqReadText(id client, NSRange range, BOOL preceding,
                                  TitiqReadAnswer *_Nullable outAnswer);
BOOL TitiqInsertText(id client, NSString *text, NSRange replacement);
BOOL TitiqSetMarkedText(id client, NSAttributedString *mark, NSRange selection,
                        NSRange replacement);

#ifdef __cplusplus
}  // extern "C"
#endif

NS_ASSUME_NONNULL_END

#endif  // MOZC_MAC_SWIFT_INPUT_HOST_CALLS_H_
