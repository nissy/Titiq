// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#ifndef MOZC_MAC_SWIFT_INPUT_TRACE_H_
#define MOZC_MAC_SWIFT_INPUT_TRACE_H_

#import <Foundation/Foundation.h>

FOUNDATION_EXPORT void TitiqTrace(NSString *_Nonnull line);

// #285 measurement: the client's answer to -supportsProperty: for a TSM
// document property tag. 1 yes, 0 no, -1 no such method or it raised.
FOUNDATION_EXPORT int TitiqTraceSupportsProperty(id _Nonnull client, uint32_t tag);

#endif  // MOZC_MAC_SWIFT_INPUT_TRACE_H_
