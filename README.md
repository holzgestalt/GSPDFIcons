# GSPDFIcons

Draws PDF icons in GNUstep apps without poppler. It reads the PDFs that
icon tools and Xcode export: shapes, gradients, transparency, soft masks and
small embedded bitmaps. It doesn't read text. It draws through AppKit
(NSBezierPath, NSGradient, NSBitmapImageRep), so it works with any backend.

Poppler is GPL. With this library, an app can drop libs-gui's poppler-based
NSPDFImageRep for its icons, or keep that rep for the PDFs this one refuses.

## Use

Link `libGSPDFIcons` into the app, or load it before images are first read.
Its `+load` registers `GSPDFIconImageRep` ahead of `NSPDFImageRep`, and
`NSImage` then picks it for `.pdf` files and PDF data. For a PDF it can't
draw, `canInitWithData:` answers NO, so the next registered rep gets the
file. `-initWithData:` called on the class directly returns an
`NSPDFImageRep` in that case.

`+reasonForRejectingData:` says why a PDF is refused. To list the PDFs an app
loads, and how each one is drawn, set `GSPDFICONS_LOG` in the environment
or pass `--GNU-Debug=GSPDFIconsLoad`.

```
make
LD_LIBRARY_PATH=obj obj/gspdficon-render -scale 2 -out /tmp/out icon.pdf
```

`gspdficon-render` draws PDFs into bitmaps (`.png`, plus `.rgba` with
premultiplied pixels) and prints why it refuses the ones it can't draw.

## What it reads

- Files: classic and stream cross references, object streams, and damaged
  cross references, which it rebuilds by scanning the file. Encrypted files
  are refused.
- Filters: Flate (with PNG and TIFF predictors), LZW, ASCIIHex, ASCII85,
  RunLength, and DCT for images.
- Graphics: every path, clipping, painting and graphics state operator, and
  form XObjects, transparency groups and marked content.
- Colour: Gray, RGB and CMYK; ICCBased (matrix/TRC profiles are converted to
  sRGB, others fall back to their device space); Lab; Indexed; Separation
  and DeviceN with any function type, including PostScript calculators.
- Transparency: constant alpha and luminosity or alpha soft masks, with
  transfer functions and backdrops. Blend modes other than Normal are drawn
  as Normal.
- Shadings: axial and radial, with or without extension, through `sh` or a
  shading pattern.
- Images: 1 to 16 bits per component, decode arrays, colour key masks,
  SMask and Mask images, stencil masks, inline images, and JPEG.

Text, tiling patterns, shading types 1 and 4 to 7, and strokes with a
pattern are refused.

## Tests

`Tests/run.sh` renders every PDF in a folder and compares the results with
poppler's `pdftocairo`. It needs poppler-utils and python3, but nothing it
needs is linked into the library.

The folder defaults to `Tests/samples`, three icons drawn for these tests
by `Tests/samples/make-samples.py`:

- `template.pdf`: a gray icon in the layout of a common icon template that
  isn't valid PDF (the page inside `/Kids`, the catalog inside the trailer,
  `/Size` one short). poppler refuses it, so the test renders a repaired copy
  for the comparison.
- `cmyk.pdf`: DeviceCMYK, a Separation colour with a PostScript calculator
  tint transform, axial and radial shadings with and without Extend, alpha.
- `images.pdf`: PDF 1.5 with an object stream and a cross-reference stream,
  an ICC-profiled RGB image with a PNG predictor and a soft mask, a stencil
  mask, an inline image, a luminosity soft mask and a transparency group.

`Tests/pdfs` is ignored by git, for testing icons of your own.

```
. /path/to/GNUstep.sh
make
Tests/run.sh                      # the samples at 2x
Tests/run.sh -scale 3.5 -report /tmp/report Tests/pdfs
```

A file passes when the mean difference of its premultiplied channels is at
most 2 of 255 and no more than 1% of its pixels differ by more than 64.
The samples, and the 190 icons of an app the library was written for, pass
at 2x and at 3.5x. At 1x some 16 point icons go over the limit, because the
two rasterizers antialias edges and corners differently.

The cairo backend of libs-back draws dashes 1.4 times as long as they are
(`-[CairoGState DPSsetdash:::]`), so dashed strokes differ from poppler's
until that is fixed there; the samples have none.

## License

MIT, see [LICENSE](LICENSE).
