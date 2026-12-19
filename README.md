# Dynamic Racing Line – lightweight edit

A modified version of **Dynamic Racing Line** by **[sidepunch_976](https://www.overtake.gg/downloads/dynamic-racing-line.89948/)**, a CSP Lua app for Assetto Corsa that draws a racing line with brake, coast and throttle markers calculated live for your speed.

All credit for the app and its racing line calculation goes to sidepunch_976. This version only changes how the markers are drawn, and adds a few display options.

![Demo](demo.gif)

## What's different

**Performance**
- About 4× fewer draw calls (around 900 per frame instead of 3,800 in testing).
- Shapes and colours are reused every frame instead of created again, so there are no garbage collection spikes.
- Markers beyond 50 m use sharp corners instead of rounded ones. The rounding is too small to see at that distance.
- Calibration is saved to disk every 15 seconds instead of every 2 seconds.

**Fixes**
- The line no longer blinks out for a frame whenever calibration updates.
- Marker colours blend over about 0.1 s, so small speed changes from bumps don't make them flicker between brake and coast. This also reduces TAA shimmer.
- Markers sit slightly higher above the road with distance, so the road surface can't flicker through them.

**New options** (behind the gear icon)
- Contrast slider
- Colour presets: Classic, Classic Blue, Vivid, Colour-blind, Monochrome
- Show lap timer toggle. When it's off, the lap prediction isn't calculated at all.
- New white outline icon that matches the CSP app bar

![New icon in the app bar](app-bar.png)

The racing line, braking points and car calibration are calculated exactly as in the original.

## Install

1. Back up your existing `assettocorsa\apps\lua\DynamicRacingLine` folder if you have one.
2. Copy the `DynamicRacingLine` folder into `assettocorsa\apps\lua`.
3. Start a session and open **Dynamic Racing Line** from the app bar.

Requires Custom Shaders Patch and a track with an AI line (`ai/fast_lane.ai`).

## Changes

Every change to the original code is in [`CHANGES.diff`](CHANGES.diff). The loader script and `manifest.ini` are unchanged.

## Credits

- Original app: **[sidepunch_976](https://www.overtake.gg/members/sidepunch_976.6299548/)** on Overtake
- Edits made with AI assistance
