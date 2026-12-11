# gainmap-avif

Turns the HDR photos an iPhone takes into gain-map AVIFs (ISO 21496-1) for the web: one file that glows on an HDR display and is an ordinary 10-bit AVIF everywhere else.

```sh
gainmap-avif encode IMG_4821.HEIC --widths 420,640,900,1160 --output public/photos
# public/photos/IMG_4821-420.avif … IMG_4821-1160.avif
# prints "hdr", or "sdr" for a photo without a gain map
```

macOS only. It renders with CoreImage and encodes with libavif's command-line tools, so the files are made on a Mac and committed; a Linux build machine only serves them.

## Install

Needs macOS 15, Xcode 26 (Swift 6.2) and libavif.

```sh
brew install libavif
git clone https://github.com/esenmx/gainmap-avif && cd gainmap-avif
make install            # builds, then copies the binary to ~/.local/bin
```

`make install PREFIX=/usr/local` puts it elsewhere. `make test` runs the tests, which encode synthetic photos through the installed libavif.

## Commands

### encode

```sh
gainmap-avif encode <input> --widths <w,w,…> --output <dir>
    [--name <stem>] [--quality 60] [--gain-map-quality 55] [--crop cx,cy,side]
```

Writes `<dir>/<name>-<width>.avif` for every width; the name defaults to the input's. A photo with a gain map, the ISO one or Apple's older kind, becomes a gain-map AVIF. A photo without one becomes a plain AVIF, encoded the same way.

- Widths are pixel widths, the `w` of `srcset`. A source narrower than the largest one is refused, never upscaled.
- Quality is libavif's 0–100 scale, where 100 is lossless. It is not the JPEG-like scale other encoders use.
- `--crop` cuts a square first: `cx,cy` is its centre as fractions of the upright image from the top-left, `side` a fraction of the short edge.
- Every width is encoded and checked in a temporary directory first. Nothing is written to the output directory until all of them have passed.
- Nothing of when or where the photo was taken survives: the only EXIF left in a file is its pixel dimensions.

### meta

```sh
gainmap-avif meta <input>
# {"date":"2024:05:12 18:04:33","lat":-33.8568,"lon":151.2153}
```

The capture date as EXIF has it and the GPS position in signed degrees, `null` for what the photo does not carry. Read it before encoding if you want it.

### check

```sh
gainmap-avif check photos/*.avif          # fails if a file's SDR base claims HDR headroom
gainmap-avif check --fix photos/*.avif    # sets it to zero in place
```

For gain-map AVIFs made some other way; see the first finding below. `encode` already does this to its own output. The fix rewrites eight bytes of metadata and no pixel.

## On the page

A plain `<img>`, and no image optimizer in between: sharp, and so Astro's `<Image>` and most build-time image pipelines, re-encode the file and drop the gain map (sharp 0.35 keeps gain maps for JPEG only).

```html
<img
  src="/photos/IMG_4821-1160.avif"
  srcset="/photos/IMG_4821-420.avif 420w, /photos/IMG_4821-640.avif 640w,
          /photos/IMG_4821-900.avif 900w, /photos/IMG_4821-1160.avif 1160w"
  sizes="(min-width: 46rem) 31vw, 100vw"
  width="1160" height="1547" alt="…" />
```

```css
img { dynamic-range-limit: no-limit; }
```

## What it does

1. CoreImage renders the photo twice at each width: an SDR rendition in Display P3, and an HDR one, the gain map applied, in BT.2100 PQ. Both are 16-bit, upright, and stripped of metadata.
2. `avifgainmaputil combine` muxes each pair into one AVIF: a 10-bit Display P3 base and a gain map at half resolution. A photo without a gain map goes through `avifenc` instead.
3. The base image's HDR headroom in the gain-map metadata is set to exactly zero.
4. `avifgainmaputil printmetadata` has to accept the file, and `avifdec` has to find no alpha plane in it.

The colour spaces, the bit depth, the half-resolution gain map and encoder speed 4 are fixed. The two qualities are the only knobs.

## Findings

Two things this tool works around. Both are observations from late 2026, not specifications, and I could not find an upstream bug report for either.

**Safari may draw a gain-map AVIF as plain SDR when its base image claims HDR headroom.** `avifgainmaputil combine` computes a headroom for the base image too, and for some photos it comes out a sliver over zero, around 0.0001, where an SDR base has none. In Safari 27.2 on an HDR display, the six files I saw drawn as SDR all had that sliver, and the three of them I set to zero came out HDR. Not every file with the sliver was drawn SDR, but none with a zero was. Chrome drew both alike. libavif 1.4.2 still writes the sliver.

**libavif does the muxing, not ImageIO.** ImageIO can write a gain-map AVIF itself, but when I built this, Chrome, which decodes AVIF with libavif, refused those files over a `pasp` property on the gain map's `tmap` item. Not re-tested since.

## License

MIT
