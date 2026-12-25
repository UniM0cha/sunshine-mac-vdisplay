# NOTICE

sunshine-mac-vdisplay is licensed under the GNU General Public License, version 3 (see LICENSE).

## Code adapted from Lumen

`src/vdisplay.m` contains code adapted from Lumen, a fork of LizardByte/Sunshine, licensed under GPL-3.0.

- Source: https://github.com/lumaaaaaa/Lumen
- Commit: 5c3bd0f4109eb4069d10ee1a8201b9bf3a328018 (2026-02-16)
- Files: `src/platform/macos/vd_helper.m`, `src/platform/macos/virtual_display.m`

What was taken and modified (2026-12-25):

- The Objective-C interface declarations for the private classes `CGVirtualDisplay`, `CGVirtualDisplayDescriptor`, `CGVirtualDisplayMode` and `CGVirtualDisplaySettings`, and the `SLS*DisplayConfiguration` function prototypes.
- The sequence: create the display in a separate holder process, enable it through SkyLight, un-mirror it, select a display mode, keep it alive until a signal arrives.
- The descriptor values (physical size, white point, primaries).

What is new here: making the virtual display the main display, hiding physical displays (mirror + black gamma, or disabling them), restoring the layout on exit, watching the Sunshine log for disconnects, the command-line interface, and recovery.

## Sunshine

This tool runs next to the unmodified official Sunshine (https://github.com/LizardByte/Sunshine, GPL-3.0) and contains no Sunshine code.
