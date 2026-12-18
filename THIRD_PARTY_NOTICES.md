# Third-party notices

## Yogurt

Radio Operator's call detection and auto-stop port ideas and code from Yogurt
(https://github.com/FrigadeHQ/yogurt), read at commit 49caa55 on 2026-12-18:

- `app/native/yogurt-mac/main.swift` (`watchMic`, `audioProcesses`, `audioApps`,
  `enclosingAppId`): Core Audio process-object reads and the event-driven
  per-process `kAudioProcessPropertyIsRunningInput` listener →
  `Sources/RadioOperator/Audio/MicActivityMonitor.swift`.
- `app/src/main/detect.ts` (`MAC_APPS`, `MAC_HELPERS`, `ALSO_OWNED_BY`,
  `WEB_CALL`, `decide`, `ended`, `CALL_SILENCE_MS`) and
  `app/src/main/detectSignals.ts` (`ownerOf`): the call-app list, helper
  ownership, browser-title rule and the 30 s off-mic / 60 s quiet end rule →
  `Sources/RadioOperator/Audio/ConferencingApps.swift`,
  `Sources/RadioOperator/Audio/CallEndTracker.swift`.

### Echo sweep

The echo sweep (`Sources/RadioOperator/Speech/EchoSweep.swift`) and the echo
evidence detector (`Sources/RadioOperator/Audio/EchoDetector.swift`) are Swift
ports of Yogurt's `app/src/main/asr/echo.ts` and `app/src/main/asr/echoDetect.ts`
(https://github.com/FrigadeHQ/yogurt, commit 49caa55), with their thresholds and
rules kept.

Yogurt is distributed under the MIT License:

```
MIT License

Copyright (c) 2026 Frigade

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```
