#import "GSPDFIcons/GSPDFIconImageRep.h"
#import "GSPDFParser.h"
#import "GSPDFRenderer.h"
#import <AppKit/AppKit.h>
#import <GNUstepBase/NSDebug+GNUstepBase.h>
#include <stdlib.h>

/* One page, drawn as vectors at the size of its visible box. */
@interface GSPDFIconPageRep : NSImageRep
{
  GSPDFDocument *_document;
  NSDictionary *_page;
  NSArray *_operations;
  NSDictionary *_resources;
  NSRect _box;
  int _rotation;
  GSPDFRenderer *_renderer;
}
- (id) initWithDocument: (GSPDFDocument *)document
                   page: (NSDictionary *)page
             operations: (NSArray *)operations;
@end

@implementation GSPDFIconPageRep

- (id) initWithDocument: (GSPDFDocument *)document
                   page: (NSDictionary *)page
             operations: (NSArray *)operations
{
  if ((self = [super init]) != nil)
    {
      NSSize size;
      _document = [document retain];
      _page = [page retain];
      _operations = [operations retain];
      _resources = [[document get: page key: @"Resources"] retain];
      _box = [GSPDFRenderer boxOfPage: page document: document];
      _rotation = [GSPDFRenderer rotationOfPage: page document: document];
      size = _box.size;
      if (_rotation == 90 || _rotation == 270)
        size = NSMakeSize(size.height, size.width);
      [self setSize: size];
      [self setPixelsWide: NSImageRepMatchesDevice];
      [self setPixelsHigh: NSImageRepMatchesDevice];
      [self setBitsPerSample: 8];
      [self setColorSpaceName: NSDeviceRGBColorSpace];
      [self setAlpha: YES];
      [self setOpaque: NO];
    }
  return self;
}

- (void) dealloc
{
  [_document release];
  [_page release];
  [_operations release];
  [_resources release];
  [_renderer release];
  [super dealloc];
}

- (id) copyWithZone: (NSZone *)zone
{
  GSPDFIconPageRep *copy = [super copyWithZone: zone];
  copy->_document = [_document retain];
  copy->_page = [_page retain];
  copy->_operations = [_operations retain];
  copy->_resources = [_resources retain];
  copy->_renderer = nil;
  return copy;
}

- (BOOL) draw
{
  NSGraphicsContext *ctxt = [NSGraphicsContext currentContext];
  NSSize size = [self size];
  NSAffineTransform *t = [NSAffineTransform transform];
  NSAffineTransformStruct m = {1, 0, 0, 1, 0, 0};
  double x0 = NSMinX(_box), y0 = NSMinY(_box), x1 = NSMaxX(_box), y1 = NSMaxY(_box);

  if (ctxt == nil || size.width <= 0 || size.height <= 0)
    return NO;
  /* The page box, turned by the page's rotation, at (0, 0). */
  switch (_rotation)
    {
      case 90:
        m.m11 = 0; m.m21 = 1; m.tX = -y0;
        m.m12 = -1; m.m22 = 0; m.tY = x1;
        break;
      case 180:
        m.m11 = -1; m.tX = x1;
        m.m22 = -1; m.tY = y1;
        break;
      case 270:
        m.m11 = 0; m.m21 = -1; m.tX = y1;
        m.m12 = 1; m.m22 = 0; m.tY = -x0;
        break;
      default:
        m.tX = -x0;
        m.tY = -y0;
    }
  [t setTransformStruct: m];
  if (_renderer == nil)
    _renderer = [[GSPDFRenderer alloc] initWithDocument: _document];
  [ctxt saveGraphicsState];
  [t concat];
  [_renderer drawContent: _operations resources: _resources inRect: _box];
  [ctxt restoreGraphicsState];
  return YES;
}
@end

@implementation GSPDFIconImageRep

/* NSImageRep draws a part of a representation through a cache window,
   in pixels; this draws the vectors, scaled, in the destination. Other
   compositing operations and fractions still go through the cache. */
- (BOOL) drawInRect: (NSRect)dstRect
           fromRect: (NSRect)srcRect
          operation: (NSCompositingOperation)op
           fraction: (CGFloat)fraction
     respectFlipped: (BOOL)respectFlipped
              hints: (NSDictionary *)hints
{
  NSGraphicsContext *ctxt = [NSGraphicsContext currentContext];
  NSSize size = [self size];
  NSAffineTransform *t = [NSAffineTransform transform];

  if (op != NSCompositeSourceOver || fraction < 1)
    return [super drawInRect: dstRect fromRect: srcRect operation: op
                    fraction: fraction respectFlipped: respectFlipped hints: hints];
  if (NSIsEmptyRect(srcRect))
    srcRect = NSMakeRect(0, 0, size.width, size.height);
  if (NSIsEmptyRect(dstRect) || NSIsEmptyRect(srcRect) || ctxt == nil)
    return YES;
  [ctxt saveGraphicsState];
  NSRectClip(dstRect);
  [t translateXBy: NSMinX(dstRect) yBy: NSMinY(dstRect)];
  if (respectFlipped && [ctxt isFlipped])
    {
      [t translateXBy: 0 yBy: NSHeight(dstRect)];
      [t scaleXBy: 1 yBy: -1];
    }
  [t scaleXBy: NSWidth(dstRect) / NSWidth(srcRect) yBy: NSHeight(dstRect) / NSHeight(srcRect)];
  [t translateXBy: -NSMinX(srcRect) yBy: -NSMinY(srcRect)];
  [t concat];
  [self draw];
  [ctxt restoreGraphicsState];
  return YES;
}

+ (void) load
{
  NSAutoreleasePool *pool = [NSAutoreleasePool new];
  NSArray *registered = [NSImageRep registeredImageRepClasses];
  Class pdf = [NSPDFImageRep class];

  /* Ahead of NSPDFImageRep, which takes any PDF. */
  if ([registered containsObject: pdf])
    {
      [NSImageRep unregisterImageRepClass: pdf];
      [NSImageRep registerImageRepClass: self];
      [NSImageRep registerImageRepClass: pdf];
    }
  else
    [NSImageRep registerImageRepClass: self];
  [pool release];
}

/* The document and each page's operations, or nil with a reason. */
+ (GSPDFDocument *) documentWithData: (NSData *)data
                          operations: (NSArray **)operations
                              reason: (NSString **)reason
{
  GSPDFDocument *document;
  NSMutableArray *all = [NSMutableArray array];
  GSPDFRenderer *renderer;

  if ([data length] < 5 || memcmp([data bytes], "%PDF", 4) != 0)
    {
      if (reason) *reason = @"not a PDF";
      return nil;
    }
  document = [[[GSPDFDocument alloc] initWithData: data] autorelease];
  if (document == nil)
    {
      if (reason) *reason = @"unreadable, encrypted or without pages";
      return nil;
    }
  renderer = [[[GSPDFRenderer alloc] initWithDocument: document] autorelease];
  for (NSDictionary *page in [document pages])
    {
      NSArray *content = [document contentOfPage: page];
      NSString *why = nil;
      if (content == nil)
        {
          if (reason) *reason = @"page content filter";
          return nil;
        }
      if (![renderer checkContent: content
                        resources: [document get: page key: @"Resources"]
                           reason: &why])
        {
          if (reason) *reason = why;
          return nil;
        }
      [all addObject: content];
    }
  if (operations)
    *operations = all;
  if (reason)
    *reason = nil;
  return document;
}

+ (BOOL) canInitWithData: (NSData *)data
{
  return [self documentWithData: data operations: NULL reason: NULL] != nil;
}

+ (NSString *) reasonForRejectingData: (NSData *)data
{
  NSString *reason = nil;
  [self documentWithData: data operations: NULL reason: &reason];
  return reason;
}

+ (id) imageRepWithData: (NSData *)data
{
  return [[[self alloc] initWithData: data] autorelease];
}

+ (NSArray *) imageRepsWithData: (NSData *)data
{
  id rep = [self imageRepWithData: data];
  return rep != nil ? [NSArray arrayWithObject: rep] : [NSArray array];
}

- (id) initWithData: (NSData *)data
{
  NSArray *operations = nil;
  NSString *reason = nil;
  GSPDFDocument *document = [GSPDFIconImageRep documentWithData: data
                                                     operations: &operations
                                                         reason: &reason];
  NSMutableArray *pages;
  NSArray *pageDicts;
  NSUInteger i;

  /* --GNU-Debug=GSPDFIconsLoad, or GSPDFICONS_LOG in the environment for
     programs that don't pass their arguments on, lists what is drawn here
     and what is left to NSPDFImageRep. */
  if (GSDebugSet(@"GSPDFIconsLoad") || getenv("GSPDFICONS_LOG") != NULL)
    NSLog(@"GSPDFIcons: %lu bytes: %@", (unsigned long)[data length],
          document != nil ? @"vectors" : reason);
  if (document == nil)
    {
      [self release];
      return (id)[[NSPDFImageRep alloc] initWithData: data];
    }
  if ((self = [super init]) == nil)
    return nil;
  pages = [NSMutableArray array];
  pageDicts = [document pages];
  for (i = 0; i < [pageDicts count]; i++)
    {
      GSPDFIconPageRep *page = [[GSPDFIconPageRep alloc]
        initWithDocument: document page: [pageDicts objectAtIndex: i]
              operations: [operations objectAtIndex: i]];
      [pages addObject: page];
      [page release];
    }
  _pageReps = [pages copy];
  _currentPage = 0;
  _pdfRepresentation = [data copy];
  [self setSize: [[_pageReps objectAtIndex: 0] size]];
  [self setPixelsWide: NSImageRepMatchesDevice];
  [self setPixelsHigh: NSImageRepMatchesDevice];
  [self setBitsPerSample: 8];
  [self setColorSpaceName: NSDeviceRGBColorSpace];
  [self setAlpha: YES];
  [self setOpaque: NO];
  return self;
}

@end
