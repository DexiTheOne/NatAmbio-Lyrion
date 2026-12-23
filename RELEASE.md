NatAmbio Alpha 0.1.19 can report what it writes to disk. The `natambioalpha io ?` query returns the disk, CPU, and memory counters for a player's pipeline and for the Lyrion server process. Setting the plugin's log category to INFO records a summary each minute during playback. Logging is off by default.

NatAmbio Alpha 0.1.18 routes every source that Lyrion can decode, including AirPlay through ShairTunes2 and internet radio. It chooses its route as each stream opens, so SqueezeDSP and other plugins that remove conversion rules no longer switch it off. On players with routing turned on, NatAmbio now replaces SqueezeDSP. DSD and PCM above 192 kHz are resampled for the DSP. The server log names any stream that plays without NatAmbio.

NatAmbio Alpha 0.1.17 routes AAC and MP3 radio from PlayHLS through the DSP on FLAC-capable players. For PlayHLS the plugin prefers FLAC even when the player lists PCM first.

NatAmbio Alpha 0.1.16 corrects the radar cloud's left and right direction, steadies the cloud for diffuse and out-of-phase audio, and fades it for very quiet signals. The default RESPONSE for new player settings is 100 ms.

NatAmbio Alpha 0.1.15 uses verified tmpfs for temporary playback state when available. It skips DSP history saves when reset is enabled and avoids rewriting identical helper settings.

NatAmbio Alpha 0.1.14 colors the normal peak and buffer meter ranges green and gives Firefox slider and fader thumbs the same center stripe and shading as Chrome and Safari.

NatAmbio Alpha 0.1.13 collects radar and meter data only while a dashboard is polling. Collection and timeline writes stop after the viewer timeout. When a viewer returns, the meters resume as freshly measured audio reaches the playhead. Audio processing continues with the dashboard closed.

If NatAmbio Alpha is already installed, use Lyrion's Manage Plugins page to apply the update.
