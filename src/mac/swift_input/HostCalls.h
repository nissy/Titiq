// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#ifndef MOZC_MAC_SWIFT_INPUT_HOST_CALLS_H_
#define MOZC_MAC_SWIFT_INPUT_HOST_CALLS_H_

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

#ifdef __cplusplus
extern "C" {
#endif

BOOL TitiqSecureInput(void);
NSString *_Nullable TitiqFieldBundle(id client);
BOOL TitiqSuppressSuggestion(void);
NSString *TitiqBundlePrefix(void);
BOOL TitiqSupportsReplacement(id client);
NSArray<NSValue *> *TitiqPrecedingReads(NSUInteger position, uint32_t correctionLength);
NSUInteger TitiqOrdinaryContextLimit(void);

// YES means the call returned normally. The host may still report no mark
// or apply a change asynchronously. Only read outRange on success.
BOOL TitiqReadMark(id client, NSRange *outRange);
BOOL TitiqReadSelection(id client, NSRange *outRange);
NSInteger TitiqDocumentLength(id client);
NSString *_Nullable TitiqReadText(id client, NSRange range, BOOL preceding);
BOOL TitiqInsertText(id client, NSString *text, NSRange replacement);
void TitiqConfigureMarkStyles(id controller);
BOOL TitiqSetMarkedText(id client, NSString *text, NSRange selection, NSRange replacement,
                        NSArray<NSValue *> *highlights);

#ifdef __cplusplus
}  // extern "C"
#endif

NS_ASSUME_NONNULL_END

#endif  // MOZC_MAC_SWIFT_INPUT_HOST_CALLS_H_
