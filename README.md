# Buried Anchor

A menu-bar volume mixer for macOS that sets each app's volume separately, from 0% to 150%.
Turn down a noisy browser tab or chat app, mute one app completely, or boost a quiet one, without
touching the system volume. No audio driver, no kernel extension, no admin install.

Requires macOS 26 or later.

## Install

Building needs one of your own code-signing identities:

```
make identities                                  # list what you have
echo 'IDENTITY = <40-char hash>' > local.mk
make install                                     # release build into /Applications
```

On first use, macOS asks for permission to capture system audio. Grant it, or no app can be
controlled.

## Use

Click the menu-bar icon. Every app that is playing or played in the last few minutes gets a row
with a slider, and so does a running app with a saved volume. Apps that are not running are
hidden; their saved volume applies again when they play.

- Drag the slider to set the app's volume. Double-click it to return to 100%. Lower volumes apply at
  once; an increase can take a moment, for example when you first boost an app or switch outputs.
- The mute button mutes the app and later restores its previous volume.
- Click × on a row that is not playing, or right-click a row and choose Reset, to forget the app's
  saved setting and remove the row.
- A warning icon means the app is waiting for audio, plays through an unsupported output, or could
  not be controlled.

Settings are remembered per app. iOS Simulator apps are remembered by bundle ID, so a setting
survives reinstalling the app. Settings also offers launch at login, optional soft saturation
for the controlled mix, and hiding the menu-bar icon. While the icon is hidden, open Buried Anchor
again from Finder or Spotlight to bring it back.

**Limit peaks when boosting**, on by default, turns the controlled mix down briefly when a boosted
peak would clip. It acts only while an app is above 100%, and then delays all controlled apps by a
few milliseconds. Turn it off in Settings to boost without the delay; loud peaks can then distort.

## Short notification sounds

Use **Hook sounds** in the mixer to set the volume of short audio files before playback.
To play a clip from a script, use this command.

```sh
open -g -a /Applications/BuriedAnchor.app "$clip"
```

This starts Buried Anchor if necessary. The slider initially uses the saved standalone
`afplay` volume, capped at 100%. After that, it keeps its own setting. Mute skips playback.
Requests for the same file while it plays are ignored. Use local files up to 30 seconds
and 10 MB. Direct playback does not require system audio recording permission.

## Limitations

- Only apps playing through the default output with a mono or stereo device are controlled. Others
  are shown as unsupported and left alone.
- Changing which apps are controlled, or switching output devices, can cause a brief audio
  interruption, and the very start of a sound can slip through before control takes over.
  The mixer waits before capturing new helper processes to prevent system audio freezes.
  A short sound from an external player can finish during this wait.
- If control fails, an app set above 0% plays at its normal volume rather than the requested one. If
  the mixer stops delivering sound, it restarts by itself a few times first, so the app can be silent
  for a few seconds. If that does not help, move the app's slider to try again.
- The peak limiter acts only while an app is boosted. Several apps at 100% or below can still clip
  together, and apps the mixer does not control are never limited.

## Troubleshooting

The app keeps a diagnostic journal at `~/Library/Logs/BuriedAnchor/events.jsonl` (reachable from
Settings → Diagnostics). If a sound leaks through a mute, keep that file and its numbered archives
and note when it happened and which app played it.
