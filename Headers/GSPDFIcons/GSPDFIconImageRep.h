/* GSPDFIcons: NSImage support for PDFs of vector artwork, such as icons.

   GSPDFIconImageRep reads PDFs whose pages are drawn with paths, colours,
   gradients, images and transparency, and draws them as vectors through
   AppKit, in any graphics context: on screen at any scale, in a bitmap, in
   a PDF or for print. It has no other dependency than zlib.

   Linking the library is enough: the class registers itself ahead of
   NSPDFImageRep, so NSImage uses it for the PDFs it can draw. A PDF it
   can't draw, such as one with text, goes to NSPDFImageRep. */

#import <AppKit/NSPDFImageRep.h>

@interface GSPDFIconImageRep : NSPDFImageRep

/* Whether data is a PDF that this class draws. */
+ (BOOL) canInitWithData: (NSData *)data;

/* Why the PDF in data can't be drawn, or nil if it can. */
+ (NSString *) reasonForRejectingData: (NSData *)data;

/* Returns a GSPDFIconImageRep, or an NSPDFImageRep for a PDF this class
   can't draw. */
- (id) initWithData: (NSData *)data;

@end
