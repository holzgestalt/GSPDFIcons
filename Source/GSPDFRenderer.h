/* Draws PDF page content with AppKit: NSBezierPath, NSColor, NSGradient
   and NSBitmapImageRep, so that the drawing stays vector in any context. */

#import <AppKit/AppKit.h>

@class GSPDFDocument;

@interface GSPDFRenderer : NSObject
{
  GSPDFDocument *_document;
  BOOL _drawing;
  NSString *_failure;
  NSMutableArray *_stack;
  id _state;
  NSBezierPath *_path;
  int _pendingClip;           /* 0 none, 1 nonzero, 2 even-odd */
  NSRect _pageRect;
  CGFloat _scale;             /* device pixels per unit of page space */
  int _formDepth;
  int _compatibility;         /* nesting of BX ... EX */
  NSMutableDictionary *_images;
}

- (id) initWithDocument: (GSPDFDocument *)document;

/* The rectangle of the page that is visible: the crop box within the media
   box, in default user space. */
+ (NSRect) boxOfPage: (NSDictionary *)page document: (GSPDFDocument *)document;
/* The page's rotation in degrees: 0, 90, 180 or 270. */
+ (int) rotationOfPage: (NSDictionary *)page document: (GSPDFDocument *)document;

/* Runs the content without drawing. Returns NO, with a reason, if it uses
   something this renderer can't draw, such as text. */
- (BOOL) checkContent: (NSArray *)operations
            resources: (NSDictionary *)resources
               reason: (NSString **)reason;

/* Draws the content in the current graphics context, whose user space is
   the page's default user space, and box the page's visible rectangle. */
- (void) drawContent: (NSArray *)operations
           resources: (NSDictionary *)resources
              inRect: (NSRect)box;
@end
