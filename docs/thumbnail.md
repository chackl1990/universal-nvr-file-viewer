# Thumbnails

The worker looks for a cached JPEG at `/data/cams/<camera-name>/previews/<recording-id>.jpg` in the container. On the host, this file is under `./data/cams` next to `compose.yaml`. The recording ID depends on the camera ID, source configuration revision, relative file path, file size and modification time.

All recordings reach FFmpeg through a pipe, including small clips. The reader stops when FFmpeg closes its input after finding a usable frame. Neither previews nor compatibility playback require a temporary video file.

For standard MP4, MOV and M4V files with a trailing `moov` index, the viewer reads the metadata separately and sends a corrected index before the media payload. Only the decoder sees this reordered stream. Original playback and downloads always use the exact source bytes. Header probes are bounded to eight reads of at most 64 KiB each. The index must fit within 16 MiB and contain no more than one million chunk offsets. Unrecognized or oversized layouts pass through unchanged. A decoder that needs to seek within such a stream may fail to produce a preview or a compatibility stream.

## Background checks

At startup and every 30 minutes, the service checks the local JPEG for each indexed recording on each configured camera. An absent, truncated or invalid cache entry is queued for rendering. Existing valid entries are reused without opening the video. A manual scan does not postpone the scheduled retry or reset the order of outstanding work. The worker alternates cameras and prioritizes visible recordings. A large backlog can take more than one interval to finish. The next scan retries failed jobs after outstanding ones.

## Frame selection

FFmpeg uses the first video stream, excluding embedded cover art. Starting with the first decodable frame, it checks the first available frame in each 500 ms interval. At 25 frames per second, the first three samples are at 0, 520 and 1,000 ms. The viewer decodes the recording sequentially and stops at the first normally lit image.

- FFmpeg discards packets flagged as corrupt and continues after decoding errors once it can decode another frame. Visible artifacts can remain in frames that decode successfully.
- A frame counts as dark if at least 98% of its pixels have a luma value below 32. The worker keeps the brightest dark candidate in memory while it looks for a normally lit frame. A timestamp or small light can provide useful detail even in an otherwise dark scene.
- When the decoder finishes without a normally lit image, the worker lifts shadows in the best dark sample and encodes that single frame as a JPEG. This can reveal noise and compression artifacts. Playback and downloads are unaffected. Uniform black samples, unreadable frames and interrupted dark scans produce no cache entry.
- The JPEG preserves the original aspect ratio and fits within 640 × 640 pixels. A 16:9 recording produces a thumbnail of up to 640 × 360 pixels. Smaller frames retain their original size.

Decoded samples travel through a bounded pipe. The viewer keeps only the current sample and the best dark candidate. The JPEG encoder receives a single selected frame. The worker writes a temporary JPEG with permissions `0600`. After FFmpeg succeeds, it checks the file size and JPEG markers, then atomically renames the file in the same directory. It rechecks the camera revision and recording index and removes obsolete thumbnails.

The JPEGs are unencrypted. Protect `./data/cams` with disk encryption and restrictive permissions on the host.

## Operation and limits

The Docker image uses FFmpeg 7 with the `fd` protocol and GNU `timeout`. The worker passes the recording to the decoder by file descriptor and uses a separate, restricted FFmpeg process to encode the selected frame. Filenames, credentials and application environment variables stay out of the child process. The allowed input formats and decoders are listed in `app/lib/thumbnail.rb`. Common MP4 and MKV recordings using H.264 or HEVC are supported. Playlists and external network resources are blocked.

Each FFmpeg invocation has the following limits.

| Resource | Limit |
| --- | --- |
| JPEG output file | 512 KiB |
| Virtual address space | 1 GiB |
| Single FFmpeg allocation | 128 MiB |
| Pixels per input frame | 16,777,216 |
| Input streams | 32 |
| Decoder, filter and encoder | One thread each |
| Runtime | 300 seconds by default |

For recordings with long black sections, set `NVR_THUMBNAIL_TIMEOUT` to a value between 1 and 3,600 seconds. An interrupted run leaves no new thumbnail.

Inside the [test image](landlock.md#verification-and-limits), run `ruby -Ilib:test test/thumbnail_test.rb` from `/app` to generate synthetic recordings, deliberately damage a keyframe and verify the decoded thumbnail colors, cache behavior and rejection of a playlist disguised as a video.
