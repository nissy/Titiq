# renderer/

`renderer/` is the directory for the candidate window GUI process.

## Overview

The candidate window GUI process receives commands from the Mozc clients via
IPC. The commands are defined in
[`protocol/candidates.proto`](../protocol/candidates.proto).

## Locations of main function per platform

*   macOS: [`mac/mac_renderer_main.cc`](mac/mac_renderer_main.cc)
*   Windows: [`win32/win32_renderer_main.cc`](win32/win32_renderer_main.cc)
