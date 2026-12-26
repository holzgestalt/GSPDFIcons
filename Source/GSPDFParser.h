/* A PDF reader for vector artwork: the file structure, objects, streams
   and content streams of the PDFs that applications use as icons. */

#import <Foundation/Foundation.h>

/* PDF objects are Foundation objects: numbers are NSNumber, booleans
   NSNumber with a BOOL, null is NSNull, strings NSData, arrays NSArray and
   dictionaries NSDictionary with NSString keys. Names, references, streams
   and content stream operators have their own classes. */

@interface GSPDFName : NSObject <NSCopying>
{
  NSString *_string;
}
+ (GSPDFName *) nameWithString: (NSString *)string;
- (NSString *) string;
@end

@interface GSPDFRef : NSObject <NSCopying>
{
@public
  NSUInteger number;
  NSUInteger generation;
}
@end

@interface GSPDFStream : NSObject
{
  NSDictionary *_dictionary;
  NSData *_raw;
}
- (id) initWithDictionary: (NSDictionary *)dictionary data: (NSData *)raw;
- (NSDictionary *) dictionary;
/* The bytes between "stream" and "endstream", still encoded. */
- (NSData *) rawData;
@end

@interface GSPDFOperator : NSObject
{
  NSString *_name;
}
+ (GSPDFOperator *) operatorWithName: (NSString *)name;
- (NSString *) name;
@end

/* One operator of a content stream with its operands. An inline image
   (BI ... ID ... EI) is the operator "BI" with two operands: the image's
   dictionary, its keys expanded, and its data. */
@interface GSPDFOperation : NSObject
{
@public
  NSString *op;
  NSArray *operands;
}
@end

/* Whether object is the name string. */
BOOL GSPDFIsName(id object, NSString *string);
/* The string of a name, or nil when object is no name. */
NSString *GSPDFNameString(id object);
/* The value of a number object, or fallback. */
double GSPDFNumber(id object, double fallback);
BOOL GSPDFIsNumber(id object);

@interface GSPDFDocument : NSObject
{
  NSData *_data;
  const unsigned char *_bytes;
  NSUInteger _length;
  NSMutableDictionary *_offsets;    /* object number -> file offset */
  NSMutableDictionary *_compressed; /* object number -> [stream number, index] */
  NSMutableDictionary *_objects;    /* object number -> parsed object */
  NSMutableSet *_resolving;
  NSMutableDictionary *_objectStreams;
  NSDictionary *_trailer;
  NSArray *_pages;
}
/* Nil if data isn't a PDF, is encrypted, or has no page. */
- (id) initWithData: (NSData *)data;
- (NSDictionary *) trailer;
- (id) objectForNumber: (NSUInteger)number;
/* Follows references to the object they name; other objects as they are. */
- (id) resolve: (id)object;
/* The value for key in dictionary, resolved. */
- (id) get: (NSDictionary *)dictionary key: (NSString *)key;
/* The decoded data of the stream, or nil for an unknown filter. JPEG data
   (DCTDecode, last in the filters) is returned undecoded and reported in
   isJPEG. */
- (NSData *) dataOfStream: (GSPDFStream *)stream isJPEG: (BOOL *)isJPEG;
- (NSData *) dataOfStream: (GSPDFStream *)stream;
/* The pages, each a dictionary with Resources, MediaBox, CropBox and
   Rotate inherited from the page tree. */
- (NSArray *) pages;
/* The operations of a page's content, or nil if it can't be read. */
- (NSArray *) contentOfPage: (NSDictionary *)page;
/* The operations of a content stream's data. */
+ (NSArray *) operationsOfContent: (NSData *)content;
@end
