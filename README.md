# Snip It

A Mac app that cuts clips out of long recordings, from a file or a link.

## Set up

    brew install yt-dlp ffmpeg
    ./scripts/build-app.sh
    open "dist/Snip It.app"

Needs macOS 14 or later. yt-dlp and ffmpeg are used from Homebrew and are not bundled. If a site stops working, try `brew upgrade yt-dlp` first.

## How it works

- Files are cut in one pass with ffmpeg.
- For a link, yt-dlp downloads the whole recording once and the clip is cut from it on your Mac. Clips from the same link share the download, which is deleted when the queue no longer needs it.
- If the whole recording can't be downloaded, won't fit on the disk, or the site gives neither its size nor its length, the link is downloaded in 15-minute parts that overlap by 30 seconds. The cut goes in the middle of each overlap, then the parts are joined.
- A download that fails, stalls for 3 minutes or comes back too short is tried up to 4 times. If the connection drops or the Mac sleeps, Snip It waits for the connection and carries on without using up a try, at most 20 times.
- ffprobe measures every download and the final clip. A whole recording must be no more than 2 seconds shorter than the site says, because sites round the length. In the clip and in every part, the picture, the sound and the file must each be within half a second of the expected length. If the clip isn't, it is marked failed and nothing is saved.
- If a clip fails, "Try Again" reuses the parts that already passed.
- Clips are re-encoded (H.264 and AAC) so they start and end where you asked. Link downloads are capped at 1080p when the site offers it.

## Tests

    swift test --parallel

The media tests run the real ffmpeg and yt-dlp against recordings made on the spot and a small local web server. They skip themselves if a tool is missing.

## License

MIT. See [LICENSE](LICENSE). yt-dlp and ffmpeg are separate programs with their own licenses.
