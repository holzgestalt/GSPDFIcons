/* PDF functions: sampled (type 0), exponential (2), stitching (3) and
   PostScript calculator (4), as gradients and colour spaces use them. */

#import <Foundation/Foundation.h>

@class GSPDFDocument;

#define GSPDF_MAX_COMPONENTS 32

@interface GSPDFFunction : NSObject
{
@public
  NSUInteger inputs;
  NSUInteger outputs;
  double domain[2 * GSPDF_MAX_COMPONENTS];
  double range[2 * GSPDF_MAX_COMPONENTS];
  BOOL hasRange;
}
/* A function object, or an array of functions with one output each, as a
   shading's Function may be. Nil if it can't be read. */
+ (GSPDFFunction *) functionWithObject: (id)object document: (GSPDFDocument *)doc;
/* Writes outputs values to output. */
- (void) evaluate: (const double *)input output: (double *)output;
- (NSUInteger) outputs;
@end
