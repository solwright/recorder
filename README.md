<img src="docs/icon.png" width="96" alt="">

# Recorder

A Mac app for filming yourself talking. Your script sits right under the camera, one line at a time, and moves on when you pause. Every line gets its own clip, so if you fluff one you only film that line again.

![Filming a line, with the words at the top of the screen under the camera](docs/filming.png)

## What it does

- **Keeps your eyes on the camera.** The words are small and in a narrow column at the top of the screen, so nobody can see you reading.
- **Moves on by itself.** It listens for you to finish a line, then shows the next one. You can turn that off and use the arrow keys.
- **Films upright or wide**, in 1080p, with your Mac's own camera or one you plug in.
- **Takes your script** from Word, a text file, or pasted in. Put what to do, not say, in [square brackets].
- **Tells you before you start** if it can't hear you, if a video effect is on, or if the picture will look soft.
- **Stays on your Mac.** There's no account, and the app never goes online.

![The screen before you film, with the script on the left and your picture in the middle](docs/ready.png)

## Get it

There's no download yet, so you build it yourself with one command.

You need macOS 14 or newer, and Apple's command line tools. If you haven't got those, run this first:

```bash
xcode-select --install
```

Then run these one at a time:

```bash
git clone https://github.com/solwright/recorder.git
```

```bash
cd recorder && ./make.sh
```

Drag `build/Recorder.app` into your Applications folder and open it. It asks for your camera and microphone the first time you open a film. If you build it again later, it'll ask again.

## Keys

| Key | Before filming | While filming |
| --- | --- | --- |
| Return | Film | Stop |
| Space | Play or pause the clip | Pause or carry on |
| Left and right | Go through your clips | Go back or on a line |
| Delete | Delete the clip | |
| Esc | Back to all your films | Stop |

## Where your films go

They go in `Movies/Recorder`, with a folder for each film. To keep them somewhere else, press "Where they're kept" on the first page.

In each folder, `film.json` is the script and `takes` has the video. Each time you film, that's one video, even if it covers a few lines. The small file next to it says when each line was said, and that's how the app finds your clips. One minute of video is roughly 300 to 450 MB.

Deleting a clip hides it. The video only goes in the Bin once every clip in it has been deleted, and you can undo either straight after.

## Load a script in from another program

This adds a film without opening the app, so a script or an AI assistant can do it for you. Try it with the sample:

```bash
build/Recorder.app/Contents/MacOS/Recorder --add sample.json --title "A proper cup of tea"
```

It takes Word and text files too. Add `--wide` for a wide film, or `--replace` to change the script of a film you've already got. The old script is kept next to it, in `film-before.json`.

## Good to know

- Some Macs have a camera that can film upright. On the rest, Recorder cuts the middle out of the wide picture, which looks a bit softer.
- With a plugged-in camera, set it to 4K if you can, so there's enough picture to cut from.
- It keeps a small log of what it's done in `Library/Logs/Recorder.log`, with the names of your films, cameras and clips. It stays on your Mac, and you can delete it.
- The version before this one has been used for real on one MacBook with an Apple chip. This one has only been tested with a made-up camera so far. The Intel version passes its checks, but nobody has filmed with it on an Intel Mac yet.

## Changing it

It's plain Swift with nothing else to install. The colours and sizes are all in `Sources/Tokens.swift`.

Run the checks, which never touch the camera:

```bash
build/Recorder.app/Contents/MacOS/Recorder --test
```

You can also rehearse the whole app with a made-up camera. It runs off the side of the screen and saves a picture of each step. Add `home`, `cams` or `clips` to the end to rehearse those parts:

```bash
mkdir -p build/rehearsal && build/Recorder.app/Contents/MacOS/Recorder --rehearse build/rehearsal 1710 980
```

## Licence

Free to use, change and share, under the [MIT licence](LICENSE).
