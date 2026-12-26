/* Renders PDFs through NSImage to bitmaps, for comparing with a reference.

   gspdficon-render [-scale S] [-size WxH] -out DIR file.pdf ...

   For each file it writes DIR/<name>.rgba: the width and height as two
   32-bit little-endian numbers, then premultiplied RGBA rows from the top,
   and DIR/<name>.png. It prints one line per file: "name ok WxH class" or
   "name rejected: reason". -size sets the bitmap's size, for one file. */

#import <AppKit/AppKit.h>
#import "GSPDFIcons/GSPDFIconImageRep.h"
#include <math.h>

extern BOOL initialize_gnustep_backend(void);

static BOOL writeRaw(NSBitmapImageRep *rep, NSString *path)
{
  NSMutableData *data = [NSMutableData data];
  uint32_t header[2] = { (uint32_t)[rep pixelsWide], (uint32_t)[rep pixelsHigh] };
  NSInteger y;
  [data appendBytes: header length: sizeof(header)];
  for (y = 0; y < [rep pixelsHigh]; y++)
    [data appendBytes: [rep bitmapData] + y * [rep bytesPerRow]
               length: 4 * [rep pixelsWide]];
  return [data writeToFile: path atomically: YES];
}

int main(int argc, char **argv)
{
  NSAutoreleasePool *pool = [NSAutoreleasePool new];
  NSArray *args = [[NSProcessInfo processInfo] arguments];
  NSString *outDir = nil;
  double scale = 1;
  NSSize forced = NSZeroSize;
  NSMutableArray *files = [NSMutableArray array];
  NSUInteger i;
  int failures = 0;

  [[NSUserDefaults standardUserDefaults] registerDefaults:
    [NSDictionary dictionaryWithObject: @"libgnustep-back" forKey: @"GSBackend"]];
  for (i = 1; i < [args count]; i++)
    {
      NSString *a = [args objectAtIndex: i];
      if ([a isEqualToString: @"-scale"] && i + 1 < [args count])
        scale = [[args objectAtIndex: ++i] doubleValue];
      else if ([a isEqualToString: @"-out"] && i + 1 < [args count])
        outDir = [args objectAtIndex: ++i];
      else if ([a isEqualToString: @"-size"] && i + 1 < [args count])
        {
          NSArray *wh = [[args objectAtIndex: ++i] componentsSeparatedByString: @"x"];
          if ([wh count] == 2)
            forced = NSMakeSize([[wh objectAtIndex: 0] doubleValue],
                                [[wh objectAtIndex: 1] doubleValue]);
        }
      else if ([a isEqualToString: @"-GSBackend"] && i + 1 < [args count])
        i++;
      else
        [files addObject: a];
    }
  if (outDir == nil || [files count] == 0)
    {
      fprintf(stderr, "usage: gspdficon-render [-scale S] [-size WxH] -out DIR file.pdf ...\n");
      return 2;
    }
  initialize_gnustep_backend();
  [[NSFileManager defaultManager] createDirectoryAtPath: outDir
                            withIntermediateDirectories: YES attributes: nil error: NULL];
  for (NSString *file in files)
    {
      NSAutoreleasePool *inner = [NSAutoreleasePool new];
      NSData *data = [NSData dataWithContentsOfFile: file];
      NSString *name = [[file lastPathComponent] stringByDeletingPathExtension];
      NSString *reason = data ? [GSPDFIconImageRep reasonForRejectingData: data] : @"unreadable";
      NSImage *image;
      NSImageRep *rep;
      NSBitmapImageRep *bitmap;
      NSGraphicsContext *ctxt;
      NSInteger w, h;

      if (reason != nil)
        {
          printf("%s rejected: %s\n", [name UTF8String], [reason UTF8String]);
          failures++;
          [inner release];
          continue;
        }
      image = [[[NSImage alloc] initWithData: data] autorelease];
      rep = [[image representations] count] ? [[image representations] objectAtIndex: 0] : nil;
      if (forced.width > 0)
        {
          w = (NSInteger)forced.width;
          h = (NSInteger)forced.height;
        }
      else
        {
          w = (NSInteger)ceil([image size].width * scale - 1e-6);
          h = (NSInteger)ceil([image size].height * scale - 1e-6);
        }
      if (w <= 0 || h <= 0)
        {
          printf("%s rejected: empty\n", [name UTF8String]);
          failures++;
          [inner release];
          continue;
        }
      bitmap = [[[NSBitmapImageRep alloc] initWithBitmapDataPlanes: NULL
        pixelsWide: w pixelsHigh: h bitsPerSample: 8 samplesPerPixel: 4
        hasAlpha: YES isPlanar: NO colorSpaceName: NSDeviceRGBColorSpace
        bytesPerRow: 0 bitsPerPixel: 32] autorelease];
      memset([bitmap bitmapData], 0, [bitmap bytesPerRow] * h);
      ctxt = [NSGraphicsContext graphicsContextWithBitmapImageRep: bitmap];
      [NSGraphicsContext saveGraphicsState];
      [NSGraphicsContext setCurrentContext: ctxt];
      [image drawInRect: NSMakeRect(0, 0, w, h) fromRect: NSZeroRect
              operation: NSCompositeSourceOver fraction: 1];
      [ctxt flushGraphics];
      [NSGraphicsContext restoreGraphicsState];
      writeRaw(bitmap, [outDir stringByAppendingPathComponent:
        [name stringByAppendingPathExtension: @"rgba"]]);
      [[bitmap representationUsingType: NSPNGFileType properties: nil]
        writeToFile: [outDir stringByAppendingPathComponent:
          [name stringByAppendingPathExtension: @"png"]] atomically: YES];
      printf("%s ok %ldx%ld %s\n", [name UTF8String], (long)w, (long)h,
        [NSStringFromClass([rep class]) UTF8String]);
      [inner release];
    }
  [pool release];
  return failures ? 1 : 0;
}
