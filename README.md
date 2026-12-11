# Span

A tiny macOS menu bar app that makes two (or more) side-by-side monitors act as one wide display.
Two 2560×1440 monitors become one 5120×1440 screen: full-screen apps, the menu bar and the Dock span both.

macOS has no built-in way to do this (no equivalent of NVIDIA Surround or AMD Eyefinity), and "Displays have
separate Spaces" only lets a window stretch across screens, not full-screen apps. Span does the real thing,
in under 500 lines of Swift, with no dependencies.

## How it works

1. Span creates a virtual display as wide as all physical displays together (private `CGVirtualDisplay` API).
2. It makes that virtual display the main display and moves your windows onto it. Full-screen windows are
   taken out of full screen, moved, and put back in full screen, so they fill the whole wide display.
3. It captures the virtual display with ScreenCaptureKit and shows each physical monitor its own slice,
   in a full-screen window that ignores the mouse.
4. The cursor lives on the virtual display. The physical displays only touch its corner, and Span pulls the
   cursor back if it ever slips off.

Stopping undoes all of it: windows go back to the monitor they were on, the virtual display goes away, and the
monitors return to their original arrangement.

## Requirements

- macOS 14 or later on Apple Silicon
- Xcode or the Command Line Tools (for `swiftc`)
- Two or more monitors side by side; identical monitors work best

## Build and run

```bash
./build.sh
open build/Span.app
```

Click the split-rectangle icon in the menu bar and choose **Start span**, or press **⌃⌥⌘S** anywhere.
Press **⌃⌥⌘S** again to stop. That hotkey also works when the screens are black, so it is always the way out.

The first time, macOS asks for:

- **Screen Recording** (required): to show the virtual display on your monitors. Reopen Span after allowing it.
- **Accessibility** (optional): to move your windows onto the wide display and back.

`build.sh` signs the app with your first "Apple Development" certificate if you have one, so macOS keeps those
permissions across rebuilds. Without one it signs ad-hoc, and macOS may ask again after each rebuild.

## Limits

- What you see is one or two frames behind (capture + redraw), the cursor included.
- The wide display runs at 60 Hz. Set your monitors to 60 Hz too.
- `CGVirtualDisplay` is private Apple API: a macOS update can break it.
- Monitors of different heights are top-aligned; only identical monitors are tested.

## Credits

The virtual display trick is the one [DeskPad](https://github.com/Stengo/DeskPad) and
[BetterDisplay](https://github.com/waydabber/BetterDisplay) use.

## License

[MIT](LICENSE)
