# NatAmbio Alpha for Lyrion

Server-side stereo NAE and XTC processing for Lyrion Music Server 9 on Linux x86-64. The browser page recreates NatAmbio's Radar2 editor. Audio plays on the selected Lyrion player.

## Install

1. Open **Settings → Manage Plugins** and paste this URL into **Additional Repositories**.

   `https://github.com/DexiTheOne/NatAmbio-Lyrion/releases/latest/download/repo.xml`

2. Enable **NatAmbio Alpha**, apply, and restart Lyrion when prompted.
3. In **Manage Plugins**, click **Settings** on the **NatAmbio Alpha** entry. You can also open **NatAmbio Alpha** from the Lyrion web interface's plugins section. Select a player and turn on **Enable Routing**. Start a new track to apply the routing change.

The player needs to accept lossless FLAC, and the server needs Lyrion's bundled SoX or a compatible SoX on its path. Keep the target player independent of sync groups for the initial release. The dashboard shows whether the helper is rendering.

## Sources

With routing on, NatAmbio picks its own route each time a stream opens. This covers local files, internet radio, AirPlay through ShairTunes2, SpotOn, PlayHLS, and other plugins that stream through Lyrion. The player's preferred format order and Lyrion's File Types settings for other conversions don't affect it.

- **FLAC, WAV, AIFF, MP3, Ogg Vorbis, Opus, DSF, DFF, raw PCM:** decoded by SoX. Support follows the server's SoX build.
- **AAC, Ogg FLAC:** decoded by Lyrion's FAAD and FLAC binaries.
- **MP4/M4A, ALAC, WavPack, Monkey's Audio:** local files only, because their decoders need a seekable file.
- **Musepack, WMA:** need `mppdec` or `wmadec` on the server, which Lyrion does not always include.
- **Other types:** NatAmbio uses any FLAC conversion that Lyrion or a plugin provides.

DSD and PCM above 192 kHz are resampled to 176.4 or 192 kHz. Multichannel audio is mixed to stereo. NatAmbio always sends FLAC, so a player's bitrate limit has no effect while routing is on. Audio that never passes through Lyrion, such as a player's own AirPlay receiver or line input, can't be processed. When a stream has no usable route it plays without NatAmbio, and the server log names the player and content type.

NatAmbio replaces SqueezeDSP on players that have routing turned on. SqueezeDSP continues to work on the other players.

For SpotOn with Soloist, select **FLAC** as the streaming format in SpotOn's settings for the target player.

## Controls

The dashboard fills the browser viewport and keeps the PCA field and technical readouts visible. The NAE and XTC sections each have a bypass switch, and the NAE section includes Preamp. Output Trim acts on the processed path and the master Bypass crossfades to delay-aligned dry audio. Window Blocks applies at the next stream because it changes latency.

**Reset DSP history on new track** starts each track with a cold DSP state. With the toggle off, the helper replays up to one second of the previous same-rate track into the new engine before emitting audio. The replay preserves block alignment and warms covariance and convolution history. Each track is independently latency-compensated and drained, so exact gapless parity with a single continuous VST render is outside this initial implementation. A seek, stop, or change of sample rate starts fresh.

CPU is the DSP thread's compute time as a share of the audio block budget, averaged over about one second. XRUN counts helper blocks whose elapsed time exceeded their budget. The peak readout follows the processed signal and turns red if the track clips. RESPONSE adjusts the PCA field while the speaker halos follow their own faster level envelope.

Changing Bypass, NAE Bypass, XTC Bypass, or another live DSP control reopens seekable NatAmbio streams at the current playhead on independent players. Playback briefly cuts while the player refills its buffer with freshly processed audio. On streams that cannot be reopened this way, changes take effect as the queued audio plays out.

Radar2 selects recorded DSP snapshots using the player's Lyrion playhead. The page shows the estimated render lead and indicates when live settings are queued behind buffered audio. Once the player reaches the revised audio, the status shows the track position where the settings applied. Exact display alignment depends on the timing reported by the player.

Meter collection runs while at least one visible dashboard is polling the player. It stops within a few seconds after the last dashboard closes, becomes hidden, or switches players. When you return, the meters wait for newly measured audio to reach the playhead. Audio playback continues throughout.

On Linux, NatAmbio uses a private directory under `/dev/shm` for transient files when the helper verifies that the directory is writable tmpfs. This includes meter timelines, viewer leases, DSP history, and the helper's working copy of its settings. Lyrion continues to store saved preferences in its regular preferences directory. If tmpfs is unavailable at startup, NatAmbio logs the fallback and uses `NatAmbioAlpha` under Lyrion's cache directory.

## Disk writes

To see what a player's pipeline is doing, send Lyrion this JSON-RPC query while it plays:

```sh
curl -s http://SERVER:9000/jsonrpc.js -d '{"id":1,"method":"slim.request","params":["PLAYER_MAC",["natambioalpha","io","?"]]}'
```

- `pipeline` lists each process in the player's DSP pipelines, and `server` is the Lyrion server process. `diskWritten` and `diskRead` are the bytes Linux sent to or fetched from storage since that process started. Memory-backed files and pipes are not counted.
- `runtimeInMemory` is 1 when NatAmbio's working files are in tmpfs. `runtimeBytes` is the space they take up.

For a running record, set **plugin.natambioalpha** to **Info** under **Settings → Advanced → Logging**. Lyrion then logs one summary line a minute for each playing NatAmbio player. The default level is Warn, which logs none of this.

## Build and package

```sh
cmake -S . -B build -DCMAKE_BUILD_TYPE=Release
cmake --build build --parallel
ctest --test-dir build --output-on-failure
perl tests/routing.pl /path/to/slimserver build/natambio-alpha
python3 tools/package.py build/natambio-alpha https://example.org/releases/download/v0.1.15
```

The routing test runs Lyrion's own conversion code from a [slimserver](https://github.com/LMS-Community/slimserver) checkout.

The package script writes a versioned ZIP and Lyrion repository XML with its SHA-1 checksum. Tagging a commit with the version in `plugin/install.xml` builds and publishes both release assets on GitHub.

## Provenance

The JUCE-free core comes from the [NatAmbio VST3 project](https://github.com/digitalfrost84/NatAmbio-VST3), based on commit `9c01017` with the local DSP changes present when this port started. NatAmbio's NAE and XTC algorithms originate in [Raul Fernández Ortega's NatAmbio](https://github.com/raul-fernandez-ortega/natambio), pinned in the VST project at `6723da8807807aacc71b5d60610dc4f6b808a120`. See [LICENSE](LICENSE) and the font licenses shipped with the web page.
