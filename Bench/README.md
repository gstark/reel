# Benchmarks and tests

ReelBench builds the Reel sources into a separate macOS command line tool. It uses the same libmpv player, window controller, slider, and frame strip. It does not start the installed app.

## Run

Use a Mac with a logged-in desktop. Install the Reel build tools. Install Homebrew FFmpeg with `brew install ffmpeg`. The clip generator uses `ffmpeg`, `ffprobe`, and the Python 3 standard library from the Xcode tools. The export check also uses `ffmpeg`.

Run these commands from the project root.

```sh
just bench-clips
just test
just test --clip phone-rotated
just bench-memory 4k-long-gop
just bench --quick --label smoke
just bench --label baseline
just bench --runs 5 --clip screen-vfr --scenario fine-paused --label candidate
just bench-compare build/bench/A.json build/bench/B.json
```

- Use `just bench-clips --force` to replace all clips and their JSON files.
- Use `just test` to run the regression checks. The small clips run at the same time, and then the 4K clip runs alone. Each clip prints its own summary. A failure gives a nonzero exit status. Frame indices and picture IDs start at zero. Strip numbers start at one.
- Use `just bench` to run three trials per case. The tool prints Markdown. It saves the summary and JSON under `build/bench/`. Each name includes the UTC start time and label.
- Use `--quick` for one short trial. Use `--clip` with a file name or its stem.
- Use `--scenario` with `strip`, `skim`, `steps`, `sweep`, `bursts`, `reversals`, or `fine`. Add `-paused` or `-playing` to select a start state. The strip and the skim require a pause and take no suffix.
- Replace A and B in the example with the two report names. The comparison uses B minus A. The percentage uses A as the base. A dash means that the value is unavailable.

The test and benchmark recipes build Release into `build/`. They make missing clips. The executable is `build/Build/Products/Release/ReelBench`. Its commands are `test`, `memory`, `bench`, and `compare`.

## Memory

`just bench-memory` measures one clip in its own process and prints a Markdown table. It reads the physical footprint of ReelBench. The decoder service has a separate footprint.

The first sample follows a pause at frame 24. The tool advances by one strip at a time. For Matroska it advances by half a strip to keep one run of frames. Each seek must finish and fill the strip. Travel stops at or after frame 420. The tool samples the peak every 25 ms. The image count and cache size in the travel row are from the end of travel. Each image costs its row stride times its height, plus the size of its change signature.

The tool waits for the idle interval. It then expands the window to the visible screen bounds and opens two more windows. The last sample comes one second after all three windows close. The memory command can run with a locked screen because it reads thumbnails directly. Compare results with the same screen lock state and display scale. Use the strip benchmark to measure the response to wheel input.

## Clips

| Clip | Workload |
|---|---|
| screen-vfr.mp4 | Variable frame rate (VFR), 8 to 500 ms between frames, silent stereo audio |
| 4k-long-gop.mp4 | Moving detail at 3840 × 2160 and 30 frames per second, one keyframe every 10 seconds, silent stereo audio |
| repeats.mp4 | Static runs with changes at indices 90, 230, 310, and 490. The first change moves a 24 × 24 white square by its width. |
| phone-rotated.mov | Landscape frames with a 90 degree display transform |
| bframes.mkv | H.264 B-frames in Matroska |

Each sidecar contains frame start times and keyframe times in seconds from ffprobe. The generator specifies the picture IDs and change indices before encoding. The 8 by 4 grid has 16 black and white pairs. The low 12 bits encode the picture ID. The high four bits must equal 13. Both halves of each pair must pass the brightness thresholds. A bad pair or pattern gives an unreadable result.

## What the tool observes

The tool prohibits activation. It orders a transparent window behind other windows before the controller can activate it. AppKit can keep a small part of the transparent window inside the screen bounds. The window ignores pointer input. ReelBench mutes the player. The generated audio contains only silence. macOS draws no windows while the screen is locked. The tool keeps the display awake. If the screen locks, the benchmark waits and repeats the interrupted trial. The checks wait before each clip, and they stop if the screen locks during a clip. The tool uses its own bundle identifier. It writes temporary exports and PNG files under `build/`. It never calls the clipboard commands.

The probe exchanges the video layer draw method in the tool process. It calls the original method first. It reads only the grid rectangle from the OpenGL framebuffer. The wall clock uses system uptime in seconds. A draw records the time after readback, the picture ID when readable, and the probe cost. This measures a rendered picture before desktop composition. The probe can stall the GPU. Compare runs with the same probe and display settings.

The slider receives a mouse down directly. A serial queue schedules drag and release events at 60 Hz. The tracking loop posts them to the window. It skips obsolete moves if the main thread blocks. It always sends the last move and release. A forwarding target records the requested slider time before each real action. The log also records the last mpv position for diagnosis. It never uses that position as a picture ID. The fine drag moves 240 points away from the slider. Bursts use seed 731. Full drags schedule 120 moves in 2 seconds. Quick drags schedule 36. A skim moves the pointer over the strip to the last slot and back to the first with the same counts. It starts near the end of the first keyframe span, where an exact seek decodes the most frames.

## Metrics

Tables give the median and the minimum and maximum across trials. A partial count shows how many trials had a value. JSON also contains the raw trials, draws, and slider requests.

| Metric | Measurement |
|---|---|
| updates, updatesPerSecond | Changes of readable picture ID during the drag and changes per second |
| inputHz | Slider actions per second during the drag. A busy main thread can reduce the rate. |
| errorSeconds, errorFrames | Absolute distance from each request to the last rendered picture. Seconds use frame start times. Frames use the last start at or before the request. The suffix gives the median, 90th percentile, or maximum. |
| stallMS | Longest time in milliseconds with pointer motion and no picture change. Holds end a stall. A skim has no value, because the pointer rests on each slot. |
| hit, exactMS, held | A hit means the requested picture appeared by one second after release. Time starts at release and is zero if the picture was already visible. A miss has no time. Held is one if the picture is correct at one second. Drags from playback have no held value, because playback continues after the release. |
| draws, unreadableDraws, unreadableInputs | Draw count, draws with no valid ID, and requests with no readable picture. Error statistics omit unreadable samples. |
| probeMS, probeP90MS | Median and 90th percentile of the readback and ID decode time in milliseconds |
| travelFrames, middleMS, filledMS, filled | Requested wheel steps, then milliseconds from the last input to the correct middle time and picture, and to a complete strip. Filled is one on success. The timeout is two seconds, or one for quick runs. |
| thumbnails | Indexed reads count small images that Core Image creates on worker threads. Matroska counts the images that are new in the decoded run at each sample. The count includes the rest interval. |
| steps, endTime | Frame actions in both directions and the final reported time in seconds for steps and drags |
| activeSeconds, CPU%, EnergyJ | Input and observation interval, CPU time divided by elapsed time times 100, and change in process energy in joules. One busy core gives 100%. |
| BeforeMiB, PeakMiB, AfterMiB | Physical footprint in MiB before playback or input, sampled every 25 ms during the active interval, and at rest. The rest sample is two seconds after the last input or the final pause. Quick runs use 0.2 seconds. |

The app and decoder columns use separate process counters from `proc_pid_rusage`. Energy uses `ri_energy_nj`. The tool checks for one new VideoToolbox decoder service with the same responsible process. This is an estimate. A shared launcher can also start another decoder. The tool omits unavailable or ambiguous service readings.

## Limits and checks

- Identical pictures share an ID. The benchmark uses the nearest matching frame in the run. Picture hits cannot distinguish two copies. The tests also check the reported time and frame number.
- Matroska has no exact Reel index. Its navigation checks cover times and estimates. The strip benchmark uses the current reported time as its reference. Rapid steps can coalesce. The travel count measures requested steps.
- The indexed step checks wait for the picture and check it again one second later. A drag check from a pause requires the target picture at one second. A drag check from playback requires the target picture after the release, and then playback must continue from it.
- The mark check reads the current frame directly after each release, before mpv shows it.
- The moving checks count pictures during a 4 second fine drag and a 4 second skim. They run on clips with more than 5 seconds between keyframes, because an exact seek is slow there. Matroska gets the fine drag, and a sweep that counts slider inputs.
- The travel check compares each slot, each change tick, and the picture after rapid travel with reversals. On indexed clips, a short travel after a rest must show no empty slot.
- The memory checks use a 2560-point window on screen-vfr and bframes. They check the 16 MiB budget after long travel. They check the pictures and change ticks again after a return trip. On Matroska, quick turns during a read must not leave a gap in the run of frames. An open strip must keep all nearby frames after 10 idle seconds. Playback must trim the cache when the strip closes. After another 10 seconds, the cache and the hidden slots must be empty. A pause must load the strip again.
- The window check opens and closes eight phone-rotated windows. It checks ten weak references per window. It compares the median footprint after closes 3 to 5 with the median after closes 6 to 8. Growth must stay below 64 MiB. The check also closes windows during file loading, a strip read, and a change search.
- The jump check leaves a 4K strip that still loads. The count of thumbnails shows if the abandoned frames were still decoded.
- The end check drags to the end of the file and back.
- The rate check compares the first and last new picture over a sample of at least 1.6 seconds after warmup. Slow rates use a longer sample. Redraws of the same picture do not count. After a seek and a resume, mpv can drop pictures while the audio output starts. The check samples up to three times until the rate settles. It permits 15% error for frame quantization and draw timing. It uses clips with unique IDs.
- The preview checks send pointer moves to the slider and read the panel. The panel is transparent. For the place checks, the transparent window moves to the edges of the screens. The checks do not enter full screen. They send the notification for it.
- The preview must show the exact picture, time, and number after a rest. The check then clicks at the same place and compares the picture in the video. The clip data gives the expected frame. A click can go to a frame that starts up to 0.5 ms after the pointer time, or up to 5 ms on Matroska, because mpv has that tolerance. Each result prints the time to the first near picture and to the exact picture. The exact time includes the rest of 100 ms.
- A fast hover while paused must keep the text and the picture of the preview together. It must not change the seek count, the position, the video, the strip, or the time label.
- The preview rate check plays screen-vfr and the 4K clip at 1x for 3 seconds, without and with a hover. The pointer moves for half a second and rests for half a second. The rate permits 15% error. At least 85% of the frames must reach the screen.
- The preview budget check rests at 40 places. The pictures must fit in 8 MiB. The pictures, the reader, and the hidden mpv instance must be gone after 10 seconds without a hover, and after the window closes. The window check also covers the preview objects.
- The audio check makes two short audio files under `build/`, one with a cover. They must show no preview.
- The copy checks read PNGs from FrameGrabber. The export check adds the asset offset to both marked range boundaries. It decodes the exported clip with FFmpeg to check the first and last visible IDs.
- Each trial group opens a new player for each clip. Scenarios share the player and thumbnail cache within that group. A filtered run can have a different cache state. Use the same filters, clips, build, power mode, and display for both reports. Repeat the baseline to measure variation before you interpret small changes.

## Extend the suite

Add a `make` call in `make-clips.sh`. Keep the coded aspect ratio at 16:9. Use fewer than 4096 distinct IDs. Provide enough frames for the largest travel and export ranges. The tool discovers the JSON sidecars.

Add a timeline path to `Gesture` in `Sources/Driver.swift`. For a different input, add its name and action to `Sources/Scenarios.swift`. Add a column in `Sources/Report.swift` for a new metric. The comparison discovers metrics from the JSON.
