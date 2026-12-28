# Thumbnails

The worker looks for a cached JPEG at `/data/cams/<camera-name>/previews/<recording-id>.jpg` in the container. On the host, this file is under `./data/cams` next to `compose.yaml`. The recording ID depends on the camera ID, configuration revision, relative file path, file size and modification time.

For files larger than 4 MiB or above the local copy limit, the worker first pipes the recording directly to FFmpeg. The network transfer stops as soon as FFmpeg finds a usable frame. For smaller files, the app uses a temporary copy in `/tmp`. It can also fall back to a temporary copy when the decoder needs to seek, for example when an MP4 file has its index at the end. If such a file exceeds `NVR_TEMP_BYTES`, the worker may be unable to generate a thumbnail. In that case, increase both the copy limit and the space available on tmpfs.

## Frame selection

FFmpeg uses the first video stream, excluding embedded cover art. Starting with the first decodable frame, it checks the first available frame in each 500 ms interval. At 25 frames per second, the first three samples are at 0, 520 and 1,000 ms. FFmpeg decodes the recording sequentially and stops at the first usable image.

- FFmpeg discards packets flagged as corrupt and continues after decoding errors once it can decode another frame. Visible artifacts can remain in frames that decode successfully.
- The worker considers a frame black if at least 98% of its pixels have a luma value below 32. Very dark night scenes can meet this threshold.
- If the entire recording is black or unreadable, the cache stays empty for that recording. The worker can try again on a later scan.
- The JPEG preserves the original aspect ratio and fits within 640 × 640 pixels. A 16:9 recording produces a thumbnail of up to 640 × 360 pixels. Smaller frames retain their original size.

The worker writes a temporary JPEG with permissions `0600`. After FFmpeg succeeds, it checks the file size and JPEG markers, then atomically renames the file in the same directory. It rechecks the camera revision and recording index and removes obsolete thumbnails. The worker deletes any temporary video copy after processing.

The JPEGs are unencrypted. Protect `./data/cams` with disk encryption and restrictive permissions on the host.

## Operation and limits

The Docker image uses FFmpeg 7 with the `fd` protocol and GNU `timeout`. The worker passes an open file descriptor to FFmpeg. Filenames, credentials and application environment variables stay out of the child process. The allowed input formats and decoders are listed in `app/lib/thumbnail.rb`. Common MP4 and MKV recordings using H.264 or HEVC are supported. Playlists and external network resources are blocked.

Each FFmpeg invocation has the following limits.

| Resource | Limit |
| --- | --- |
| Output file | 512 KiB |
| Virtual address space | 1 GiB |
| Single FFmpeg allocation | 128 MiB |
| Pixels per input frame | 16,777,216 |
| Input streams | 32 |
| Decoder, filter and encoder | One thread each |
| Runtime | 300 seconds by default |

Allow additional space for the temporary video copy. For recordings with long black sections, set `NVR_THUMBNAIL_TIMEOUT` to a value between 1 and 3,600 seconds. An interrupted run leaves no new thumbnail.

Inside the [test image](landlock.md#verification-and-limits), run `ruby -Ilib:test test/thumbnail_test.rb` from `/app` to generate synthetic recordings, deliberately damage a keyframe and verify the decoded thumbnail colors, cache behavior and rejection of a playlist disguised as a video.
