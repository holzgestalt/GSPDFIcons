#import "GSPDFParser.h"
#include <zlib.h>
#include <string.h>
#include <stdlib.h>

@implementation GSPDFName
+ (GSPDFName *) nameWithString: (NSString *)string
{
  GSPDFName *name = [[self alloc] init];
  name->_string = [string copy];
  return [name autorelease];
}
- (void) dealloc
{
  [_string release];
  [super dealloc];
}
- (NSString *) string { return _string; }
- (id) copyWithZone: (NSZone *)zone { return [self retain]; }
- (BOOL) isEqual: (id)other
{
  return [other isKindOfClass: [GSPDFName class]]
    && [_string isEqualToString: [other string]];
}
- (NSUInteger) hash { return [_string hash]; }
- (NSString *) description { return [@"/" stringByAppendingString: _string]; }
@end

@implementation GSPDFRef
- (id) copyWithZone: (NSZone *)zone { return [self retain]; }
- (BOOL) isEqual: (id)other
{
  return [other isKindOfClass: [GSPDFRef class]]
    && ((GSPDFRef *)other)->number == number
    && ((GSPDFRef *)other)->generation == generation;
}
- (NSUInteger) hash { return number; }
- (NSString *) description
{
  return [NSString stringWithFormat: @"%lu %lu R",
    (unsigned long)number, (unsigned long)generation];
}
@end

@implementation GSPDFStream
- (id) initWithDictionary: (NSDictionary *)dictionary data: (NSData *)raw
{
  if ((self = [super init]) != nil)
    {
      _dictionary = [dictionary retain];
      _raw = [raw retain];
    }
  return self;
}
- (void) dealloc
{
  [_dictionary release];
  [_raw release];
  [super dealloc];
}
- (NSDictionary *) dictionary { return _dictionary; }
- (NSData *) rawData { return _raw; }
- (NSString *) description
{
  return [NSString stringWithFormat: @"stream %@ (%lu bytes)", _dictionary,
    (unsigned long)[_raw length]];
}
@end

@implementation GSPDFOperator
+ (GSPDFOperator *) operatorWithName: (NSString *)name
{
  GSPDFOperator *op = [[self alloc] init];
  op->_name = [name copy];
  return [op autorelease];
}
- (void) dealloc
{
  [_name release];
  [super dealloc];
}
- (NSString *) name { return _name; }
- (NSString *) description { return _name; }
@end

@implementation GSPDFOperation
- (void) dealloc
{
  [op release];
  [operands release];
  [super dealloc];
}
- (NSString *) description
{
  return [NSString stringWithFormat: @"%@ %@", operands, op];
}
@end

BOOL GSPDFIsName(id object, NSString *string)
{
  return [object isKindOfClass: [GSPDFName class]]
    && [[object string] isEqualToString: string];
}

NSString *GSPDFNameString(id object)
{
  return [object isKindOfClass: [GSPDFName class]] ? [object string] : nil;
}

BOOL GSPDFIsNumber(id object)
{
  return [object isKindOfClass: [NSNumber class]];
}

double GSPDFNumber(id object, double fallback)
{
  return [object isKindOfClass: [NSNumber class]] ? [object doubleValue] : fallback;
}

/* The lexer. */

typedef struct {
  const unsigned char *bytes;
  NSUInteger length;
  NSUInteger pos;
} Lexer;

typedef enum {
  TokEOF, TokNumber, TokName, TokString, TokArrayStart, TokArrayEnd,
  TokDictStart, TokDictEnd, TokProcStart, TokProcEnd, TokKeyword
} TokenKind;

typedef struct {
  TokenKind kind;
  NSUInteger start;     /* the token's first byte */
  NSUInteger end;
  BOOL isInteger;
  long long integer;
  double real;
  id value;             /* names, strings and keywords, autoreleased */
} Token;

static inline BOOL isWhite(unsigned char c)
{
  return c == ' ' || c == '\t' || c == '\r' || c == '\n' || c == '\f' || c == 0;
}

static inline BOOL isDelimiter(unsigned char c)
{
  return c == '(' || c == ')' || c == '<' || c == '>' || c == '[' || c == ']'
    || c == '{' || c == '}' || c == '/' || c == '%';
}

static inline BOOL isRegular(unsigned char c)
{
  return !isWhite(c) && !isDelimiter(c);
}

static int hexValue(unsigned char c)
{
  if (c >= '0' && c <= '9') return c - '0';
  if (c >= 'a' && c <= 'f') return c - 'a' + 10;
  if (c >= 'A' && c <= 'F') return c - 'A' + 10;
  return -1;
}

static void skipWhite(Lexer *lx)
{
  while (lx->pos < lx->length)
    {
      unsigned char c = lx->bytes[lx->pos];
      if (isWhite(c))
        lx->pos++;
      else if (c == '%')
        {
          while (lx->pos < lx->length
            && lx->bytes[lx->pos] != '\r' && lx->bytes[lx->pos] != '\n')
            lx->pos++;
        }
      else
        break;
    }
}

static NSData *literalString(Lexer *lx)
{
  NSMutableData *out = [NSMutableData data];
  int depth = 1;

  lx->pos++; /* ( */
  while (lx->pos < lx->length)
    {
      unsigned char c = lx->bytes[lx->pos++];
      if (c == '\\' && lx->pos < lx->length)
        {
          unsigned char e = lx->bytes[lx->pos++];
          unsigned char v;
          switch (e)
            {
              case 'n': v = '\n'; break;
              case 'r': v = '\r'; break;
              case 't': v = '\t'; break;
              case 'b': v = '\b'; break;
              case 'f': v = '\f'; break;
              case '\r':
                if (lx->pos < lx->length && lx->bytes[lx->pos] == '\n')
                  lx->pos++;
                continue;
              case '\n':
                continue;
              default:
                if (e >= '0' && e <= '7')
                  {
                    int n = e - '0', i;
                    for (i = 0; i < 2 && lx->pos < lx->length
                      && lx->bytes[lx->pos] >= '0' && lx->bytes[lx->pos] <= '7'; i++)
                      n = n * 8 + lx->bytes[lx->pos++] - '0';
                    v = (unsigned char)n;
                  }
                else
                  v = e;
            }
          [out appendBytes: &v length: 1];
          continue;
        }
      if (c == '(')
        depth++;
      else if (c == ')' && --depth == 0)
        break;
      [out appendBytes: &c length: 1];
    }
  return out;
}

static NSData *hexString(Lexer *lx)
{
  NSMutableData *out = [NSMutableData data];
  int high = -1;

  lx->pos++; /* < */
  while (lx->pos < lx->length)
    {
      unsigned char c = lx->bytes[lx->pos++];
      int v;
      if (c == '>')
        break;
      if ((v = hexValue(c)) < 0)
        continue;
      if (high < 0)
        high = v;
      else
        {
          unsigned char b = (unsigned char)(high * 16 + v);
          [out appendBytes: &b length: 1];
          high = -1;
        }
    }
  if (high >= 0)
    {
      unsigned char b = (unsigned char)(high * 16);
      [out appendBytes: &b length: 1];
    }
  return out;
}

static BOOL nextToken(Lexer *lx, Token *t)
{
  unsigned char c;

  skipWhite(lx);
  memset(t, 0, sizeof(*t));
  t->start = lx->pos;
  if (lx->pos >= lx->length)
    {
      t->kind = TokEOF;
      t->end = lx->pos;
      return NO;
    }
  c = lx->bytes[lx->pos];
  if (c == '(')
    {
      t->kind = TokString;
      t->value = literalString(lx);
    }
  else if (c == '<' && lx->pos + 1 < lx->length && lx->bytes[lx->pos + 1] == '<')
    {
      t->kind = TokDictStart;
      lx->pos += 2;
    }
  else if (c == '<')
    {
      t->kind = TokString;
      t->value = hexString(lx);
    }
  else if (c == '>' && lx->pos + 1 < lx->length && lx->bytes[lx->pos + 1] == '>')
    {
      t->kind = TokDictEnd;
      lx->pos += 2;
    }
  else if (c == '[' || c == ']' || c == '{' || c == '}')
    {
      t->kind = c == '[' ? TokArrayStart : c == ']' ? TokArrayEnd
        : c == '{' ? TokProcStart : TokProcEnd;
      lx->pos++;
    }
  else if (c == '/')
    {
      NSMutableData *name = [NSMutableData data];
      lx->pos++;
      while (lx->pos < lx->length && isRegular(lx->bytes[lx->pos]))
        {
          unsigned char b = lx->bytes[lx->pos++];
          if (b == '#' && lx->pos + 1 < lx->length
            && hexValue(lx->bytes[lx->pos]) >= 0
            && hexValue(lx->bytes[lx->pos + 1]) >= 0)
            {
              b = (unsigned char)(hexValue(lx->bytes[lx->pos]) * 16
                + hexValue(lx->bytes[lx->pos + 1]));
              lx->pos += 2;
            }
          [name appendBytes: &b length: 1];
        }
      t->kind = TokName;
      t->value = [GSPDFName nameWithString: [[[NSString alloc]
        initWithData: name encoding: NSISOLatin1StringEncoding] autorelease]];
    }
  else if (isDelimiter(c))
    {
      /* A stray ) or >: skip it as a keyword nobody knows. */
      t->kind = TokKeyword;
      t->value = [NSString stringWithFormat: @"%c", c];
      lx->pos++;
    }
  else
    {
      NSUInteger start = lx->pos, i;
      BOOL number = YES, dot = NO, digits = NO;

      while (lx->pos < lx->length && isRegular(lx->bytes[lx->pos]))
        lx->pos++;
      for (i = start; i < lx->pos; i++)
        {
          unsigned char b = lx->bytes[i];
          if ((b == '+' || b == '-') && i == start)
            continue;
          if (b == '.' && !dot)
            {
              dot = YES;
              continue;
            }
          if (b >= '0' && b <= '9')
            {
              digits = YES;
              continue;
            }
          number = NO;
          break;
        }
      if (number && digits)
        {
          char buffer[64];
          NSUInteger n = MIN(lx->pos - start, sizeof(buffer) - 1);
          memcpy(buffer, lx->bytes + start, n);
          buffer[n] = 0;
          t->kind = TokNumber;
          t->isInteger = !dot;
          t->real = strtod(buffer, NULL);
          t->integer = dot ? (long long)t->real : strtoll(buffer, NULL, 10);
        }
      else
        {
          t->kind = TokKeyword;
          t->value = [[[NSString alloc] initWithBytes: lx->bytes + start
            length: lx->pos - start encoding: NSISOLatin1StringEncoding]
            autorelease];
        }
    }
  t->end = lx->pos;
  return YES;
}

static id numberOf(Token *t)
{
  return t->isInteger ? [NSNumber numberWithLongLong: t->integer]
    : [NSNumber numberWithDouble: t->real];
}

/* Parses the object that starts with token t. Keywords other than true,
   false and null come back as GSPDFOperator, and nil means nothing. */
static id parseFrom(Lexer *lx, Token *t, int depth);

static id parseObject(Lexer *lx, int depth)
{
  Token t;
  if (!nextToken(lx, &t))
    return nil;
  return parseFrom(lx, &t, depth);
}

static id parseFrom(Lexer *lx, Token *t, int depth)
{
  if (depth > 64)
    return nil;
  switch (t->kind)
    {
      case TokNumber:
        if (t->isInteger && t->integer >= 0)
          {
            /* Maybe a reference: number generation R. */
            NSUInteger save = lx->pos;
            Token g, r;
            if (nextToken(lx, &g) && g.kind == TokNumber && g.isInteger
              && g.integer >= 0 && nextToken(lx, &r) && r.kind == TokKeyword
              && [r.value isEqualToString: @"R"])
              {
                GSPDFRef *ref = [[[GSPDFRef alloc] init] autorelease];
                ref->number = (NSUInteger)t->integer;
                ref->generation = (NSUInteger)g.integer;
                return ref;
              }
            lx->pos = save;
          }
        return numberOf(t);
      case TokName:
      case TokString:
        return t->value;
      case TokArrayStart:
      case TokProcStart:
        {
          NSMutableArray *array = [NSMutableArray array];
          TokenKind end = t->kind == TokArrayStart ? TokArrayEnd : TokProcEnd;
          Token n;
          while (nextToken(lx, &n) && n.kind != end)
            {
              id o = parseFrom(lx, &n, depth + 1);
              if (o != nil)
                [array addObject: o];
            }
          return array;
        }
      case TokDictStart:
        {
          NSMutableDictionary *dict = [NSMutableDictionary dictionary];
          Token k;
          while (nextToken(lx, &k) && k.kind != TokDictEnd)
            {
              id value;
              if (k.kind != TokName)
                {
                  /* Not a key: skip the object, as readers do. */
                  parseFrom(lx, &k, depth + 1);
                  continue;
                }
              value = parseObject(lx, depth + 1);
              if (value != nil && ![value isKindOfClass: [NSNull class]])
                [dict setObject: value forKey: [k.value string]];
            }
          return dict;
        }
      case TokKeyword:
        if ([t->value isEqualToString: @"true"])
          return [NSNumber numberWithBool: YES];
        if ([t->value isEqualToString: @"false"])
          return [NSNumber numberWithBool: NO];
        if ([t->value isEqualToString: @"null"])
          return [NSNull null];
        return [GSPDFOperator operatorWithName: t->value];
      default:
        return nil;
    }
}

/* Filters. */

static NSData *inflateData(NSData *input)
{
  z_stream z;
  NSMutableData *out = [NSMutableData dataWithLength: MAX([input length] * 4, 1024)];
  int status;

  memset(&z, 0, sizeof(z));
  if (inflateInit(&z) != Z_OK)
    return nil;
  z.next_in = (Bytef *)[input bytes];
  z.avail_in = (uInt)[input length];
  do
    {
      if (z.total_out >= [out length])
        [out setLength: [out length] * 2];
      z.next_out = (Bytef *)[out mutableBytes] + z.total_out;
      z.avail_out = (uInt)([out length] - z.total_out);
      status = inflate(&z, Z_NO_FLUSH);
    }
  while (status == Z_OK && (z.avail_in > 0 || z.avail_out == 0));
  [out setLength: z.total_out];
  inflateEnd(&z);
  /* Keep what was decoded from a stream that is cut short or followed by
     junk, as other readers do. */
  if (status != Z_STREAM_END && z.total_out == 0)
    return nil;
  return out;
}

static NSData *asciiHexDecode(NSData *input)
{
  const unsigned char *b = [input bytes];
  NSUInteger i, n = [input length];
  NSMutableData *out = [NSMutableData data];
  int high = -1;

  for (i = 0; i < n && b[i] != '>'; i++)
    {
      int v = hexValue(b[i]);
      if (v < 0)
        continue;
      if (high < 0)
        high = v;
      else
        {
          unsigned char c = (unsigned char)(high * 16 + v);
          [out appendBytes: &c length: 1];
          high = -1;
        }
    }
  if (high >= 0)
    {
      unsigned char c = (unsigned char)(high * 16);
      [out appendBytes: &c length: 1];
    }
  return out;
}

static NSData *ascii85Decode(NSData *input)
{
  const unsigned char *b = [input bytes];
  NSUInteger i, n = [input length];
  NSMutableData *out = [NSMutableData data];
  unsigned long tuple = 0;
  int count = 0;

  for (i = 0; i < n; i++)
    {
      unsigned char c = b[i];
      if (isWhite(c))
        continue;
      if (c == '~')
        break;
      if (c == 'z' && count == 0)
        {
          static const unsigned char zero[4] = {0, 0, 0, 0};
          [out appendBytes: zero length: 4];
          continue;
        }
      if (c < '!' || c > 'u')
        continue;
      tuple = tuple * 85 + (c - '!');
      if (++count == 5)
        {
          unsigned char bytes[4] = {
            (unsigned char)(tuple >> 24), (unsigned char)(tuple >> 16),
            (unsigned char)(tuple >> 8), (unsigned char)tuple };
          [out appendBytes: bytes length: 4];
          tuple = 0;
          count = 0;
        }
    }
  if (count > 1)
    {
      int k;
      unsigned char bytes[4];
      for (k = count; k < 5; k++)
        tuple = tuple * 85 + 84;
      bytes[0] = (unsigned char)(tuple >> 24);
      bytes[1] = (unsigned char)(tuple >> 16);
      bytes[2] = (unsigned char)(tuple >> 8);
      bytes[3] = (unsigned char)tuple;
      [out appendBytes: bytes length: count - 1];
    }
  return out;
}

static NSData *runLengthDecode(NSData *input)
{
  const unsigned char *b = [input bytes];
  NSUInteger i = 0, n = [input length];
  NSMutableData *out = [NSMutableData data];

  while (i < n)
    {
      unsigned char length = b[i++];
      if (length == 128)
        break;
      if (length < 128)
        {
          NSUInteger count = MIN((NSUInteger)length + 1, n - i);
          [out appendBytes: b + i length: count];
          i += count;
        }
      else if (i < n)
        {
          NSUInteger k, count = 257 - length;
          for (k = 0; k < count; k++)
            [out appendBytes: b + i length: 1];
          i++;
        }
    }
  return out;
}

static NSData *lzwDecode(NSData *input, int early)
{
  const unsigned char *b = [input bytes];
  NSUInteger n = [input length], bitpos = 0;
  NSMutableData *out = [NSMutableData data];
  /* Each code's string: its prefix code and last byte, and its length. */
  int prefix[4096];
  unsigned char suffix[4096];
  int lengths[4096];
  unsigned char stack[4096];
  int next = 258, width = 9, previous = -1, i;

  for (i = 0; i < 256; i++)
    {
      prefix[i] = -1;
      suffix[i] = (unsigned char)i;
      lengths[i] = 1;
    }
  while (bitpos + width <= n * 8)
    {
      int code = 0, k, first;
      for (k = 0; k < width; k++, bitpos++)
        code = (code << 1) | ((b[bitpos / 8] >> (7 - bitpos % 8)) & 1);
      if (code == 256)
        {
          next = 258;
          width = 9;
          previous = -1;
          continue;
        }
      if (code == 257)
        break;
      if (previous < 0)
        {
          if (code > 255)
            break;
          [out appendBytes: &suffix[code] length: 1];
          previous = code;
          continue;
        }
      if (code < next)
        {
          int c = code, len = lengths[code];
          for (k = len - 1; k >= 0; k--)
            {
              stack[k] = suffix[c];
              c = prefix[c];
            }
          first = stack[0];
          [out appendBytes: stack length: len];
        }
      else if (code == next)
        {
          int c = previous, len = lengths[previous];
          for (k = len - 1; k >= 0; k--)
            {
              stack[k] = suffix[c];
              c = prefix[c];
            }
          first = stack[0];
          stack[len] = (unsigned char)first;
          [out appendBytes: stack length: len + 1];
        }
      else
        break;
      if (next < 4096)
        {
          prefix[next] = previous;
          suffix[next] = (unsigned char)first;
          lengths[next] = lengths[previous] + 1;
          next++;
        }
      if (next + early >= (1 << width) && width < 12)
        width++;
      previous = code;
    }
  return out;
}

static NSData *applyPredictor(NSData *data, NSDictionary *parms, GSPDFDocument *doc)
{
  int predictor = (int)GSPDFNumber([doc get: parms key: @"Predictor"], 1);
  int colors = (int)GSPDFNumber([doc get: parms key: @"Colors"], 1);
  int bpc = (int)GSPDFNumber([doc get: parms key: @"BitsPerComponent"], 8);
  int columns = (int)GSPDFNumber([doc get: parms key: @"Columns"], 1);
  NSUInteger bpp, rowLength, rows, r, i;
  const unsigned char *in = [data bytes];
  NSMutableData *out;
  unsigned char *o, *prev;

  if (predictor <= 1 || colors < 1 || bpc < 1 || columns < 1)
    return data;
  bpp = MAX(1, (NSUInteger)(colors * bpc + 7) / 8);
  rowLength = ((NSUInteger)colors * bpc * columns + 7) / 8;
  if (predictor == 2)
    {
      if (bpc != 8)
        return data;
      out = [[data mutableCopy] autorelease];
      o = [out mutableBytes];
      for (r = 0; r + rowLength <= [out length]; r += rowLength)
        for (i = bpp; i < rowLength; i++)
          o[r + i] = (unsigned char)(o[r + i] + o[r + i - bpp]);
      return out;
    }
  rows = [data length] / (rowLength + 1);
  out = [NSMutableData dataWithLength: rows * rowLength];
  o = [out mutableBytes];
  prev = calloc(rowLength, 1);
  for (r = 0; r < rows; r++)
    {
      const unsigned char *row = in + r * (rowLength + 1);
      int type = row[0];
      unsigned char *dst = o + r * rowLength;
      row++;
      for (i = 0; i < rowLength; i++)
        {
          int left = i >= bpp ? dst[i - bpp] : 0;
          int up = prev[i];
          int upleft = i >= bpp ? prev[i - bpp] : 0;
          int v = row[i];
          switch (type)
            {
              case 1: v += left; break;
              case 2: v += up; break;
              case 3: v += (left + up) / 2; break;
              case 4:
                {
                  int p = left + up - upleft;
                  int pa = abs(p - left), pb = abs(p - up), pc = abs(p - upleft);
                  v += (pa <= pb && pa <= pc) ? left : (pb <= pc ? up : upleft);
                }
                break;
              default: break;
            }
          dst[i] = (unsigned char)v;
        }
      memcpy(prev, dst, rowLength);
    }
  free(prev);
  return out;
}

/* The document. */

@interface GSPDFDocument (Private)
- (BOOL) loadCrossReferences;
- (void) reconstruct;
- (BOOL) loadXrefAt: (NSUInteger)offset visited: (NSMutableSet *)visited;
- (id) parseIndirectAt: (NSUInteger)offset number: (NSUInteger)number;
@end

@implementation GSPDFDocument

- (id) initWithData: (NSData *)data
{
  NSUInteger i, limit;
  BOOL header = NO;
  id root;

  if ((self = [super init]) == nil)
    return nil;
  _data = [data copy];
  _bytes = [_data bytes];
  _length = [_data length];
  _offsets = [NSMutableDictionary new];
  _compressed = [NSMutableDictionary new];
  _objects = [NSMutableDictionary new];
  _resolving = [NSMutableSet new];
  _objectStreams = [NSMutableDictionary new];
  limit = MIN(_length, 1024);
  for (i = 0; i + 5 <= limit; i++)
    if (memcmp(_bytes + i, "%PDF-", 5) == 0)
      {
        header = YES;
        break;
      }
  if (!header)
    {
      [self release];
      return nil;
    }
  if (![self loadCrossReferences]
    || ![[self get: _trailer key: @"Root"] isKindOfClass: [NSDictionary class]])
    {
      [self reconstruct];
    }
  root = [self get: _trailer key: @"Root"];
  if (![root isKindOfClass: [NSDictionary class]]
    || [_trailer objectForKey: @"Encrypt"] != nil
    || [[self pages] count] == 0)
    {
      [self release];
      return nil;
    }
  return self;
}

- (void) dealloc
{
  [_data release];
  [_offsets release];
  [_compressed release];
  [_objects release];
  [_resolving release];
  [_objectStreams release];
  [_trailer release];
  [_pages release];
  [super dealloc];
}

- (NSDictionary *) trailer
{
  return _trailer;
}

- (BOOL) loadCrossReferences
{
  NSUInteger start = _length > 2048 ? _length - 2048 : 0, i, found = NSNotFound;
  Lexer lx;
  Token t;

  for (i = _length >= 9 ? _length - 9 : 0; i + 1 > start; i--)
    {
      if (memcmp(_bytes + i, "startxref", 9) == 0)
        {
          found = i + 9;
          break;
        }
      if (i == 0)
        break;
    }
  if (found == NSNotFound)
    return NO;
  lx.bytes = _bytes;
  lx.length = _length;
  lx.pos = found;
  if (!nextToken(&lx, &t) || t.kind != TokNumber || !t.isInteger
    || t.integer < 0 || (NSUInteger)t.integer >= _length)
    return NO;
  return [self loadXrefAt: (NSUInteger)t.integer visited: [NSMutableSet set]];
}

- (void) addTrailer: (NSDictionary *)trailer
{
  if (_trailer == nil)
    _trailer = [trailer copy];
  else
    {
      /* The newest section's keys win. */
      NSMutableDictionary *merged = [[trailer mutableCopy] autorelease];
      [merged addEntriesFromDictionary: _trailer];
      [_trailer release];
      _trailer = [merged copy];
    }
}

- (BOOL) loadXrefAt: (NSUInteger)offset visited: (NSMutableSet *)visited
{
  NSNumber *key = [NSNumber numberWithUnsignedInteger: offset];
  Lexer lx = { _bytes, _length, offset };
  Token t;
  NSDictionary *trailer = nil;

  if ([visited containsObject: key] || offset >= _length)
    return NO;
  [visited addObject: key];
  if (!nextToken(&lx, &t))
    return NO;
  if (t.kind == TokKeyword && [t.value isEqualToString: @"xref"])
    {
      for (;;)
        {
          Token s, c;
          long long first, count, k;
          NSUInteger save = lx.pos;
          if (!nextToken(&lx, &s))
            return NO;
          if (s.kind == TokKeyword && [s.value isEqualToString: @"trailer"])
            break;
          if (s.kind != TokNumber || !nextToken(&lx, &c) || c.kind != TokNumber)
            {
              lx.pos = save;
              return NO;
            }
          first = s.integer;
          count = c.integer;
          for (k = 0; k < count; k++)
            {
              Token o, g, f;
              if (!nextToken(&lx, &o) || !nextToken(&lx, &g) || !nextToken(&lx, &f))
                return NO;
              if (o.kind != TokNumber || f.kind != TokKeyword)
                return NO;
              if ([f.value isEqualToString: @"n"] && o.integer > 0)
                {
                  NSNumber *number = [NSNumber numberWithLongLong: first + k];
                  if ([_offsets objectForKey: number] == nil
                    && [_compressed objectForKey: number] == nil)
                    [_offsets setObject: [NSNumber numberWithLongLong: o.integer]
                                 forKey: number];
                }
            }
        }
      trailer = parseObject(&lx, 0);
      if (![trailer isKindOfClass: [NSDictionary class]])
        return NO;
      [self addTrailer: trailer];
      if (GSPDFIsNumber([trailer objectForKey: @"XRefStm"]))
        [self loadXrefAt: (NSUInteger)[[trailer objectForKey: @"XRefStm"] unsignedIntegerValue]
                 visited: visited];
    }
  else
    {
      /* A cross-reference stream: number generation obj << ... >> stream. */
      GSPDFStream *stream;
      NSDictionary *dict;
      NSArray *w, *index;
      NSData *data;
      const unsigned char *b;
      NSUInteger widths[3], entry, pos = 0, i, j;

      if (t.kind != TokNumber)
        return NO;
      stream = [self parseIndirectAt: offset number: NSNotFound];
      if (![stream isKindOfClass: [GSPDFStream class]])
        return NO;
      dict = [stream dictionary];
      if (!GSPDFIsName([dict objectForKey: @"Type"], @"XRef"))
        return NO;
      w = [self get: dict key: @"W"];
      if (![w isKindOfClass: [NSArray class]] || [w count] < 3)
        return NO;
      for (i = 0; i < 3; i++)
        widths[i] = (NSUInteger)GSPDFNumber([w objectAtIndex: i], 0);
      entry = widths[0] + widths[1] + widths[2];
      if (entry == 0)
        return NO;
      index = [self get: dict key: @"Index"];
      if (![index isKindOfClass: [NSArray class]])
        index = [NSArray arrayWithObjects: [NSNumber numberWithInt: 0],
          [self get: dict key: @"Size"], nil];
      data = [self dataOfStream: stream];
      b = [data bytes];
      for (i = 0; i + 1 < [index count]; i += 2)
        {
          long long first = (long long)GSPDFNumber([index objectAtIndex: i], 0);
          long long count = (long long)GSPDFNumber([index objectAtIndex: i + 1], 0);
          long long k;
          for (k = 0; k < count && pos + entry <= [data length]; k++, pos += entry)
            {
              unsigned long long fields[3] = {0, 0, 0};
              NSUInteger p = pos;
              NSNumber *number = [NSNumber numberWithLongLong: first + k];
              for (j = 0; j < 3; j++)
                {
                  NSUInteger m;
                  for (m = 0; m < widths[j]; m++)
                    fields[j] = (fields[j] << 8) | b[p++];
                }
              if (widths[0] == 0)
                fields[0] = 1;
              if ([_offsets objectForKey: number] != nil
                || [_compressed objectForKey: number] != nil)
                continue;
              if (fields[0] == 1 && fields[1] > 0)
                [_offsets setObject: [NSNumber numberWithUnsignedLongLong: fields[1]]
                             forKey: number];
              else if (fields[0] == 2)
                [_compressed setObject: [NSArray arrayWithObjects:
                  [NSNumber numberWithUnsignedLongLong: fields[1]],
                  [NSNumber numberWithUnsignedLongLong: fields[2]], nil]
                                forKey: number];
            }
        }
      trailer = dict;
      [self addTrailer: trailer];
    }
  if (GSPDFIsNumber([trailer objectForKey: @"Prev"]))
    [self loadXrefAt: (NSUInteger)[[trailer objectForKey: @"Prev"] unsignedIntegerValue]
             visited: visited];
  return YES;
}

/* Finds every "number generation obj" in the file, for files whose cross
   references are missing or wrong. A later definition wins, as in an
   incremental update. */
- (void) reconstruct
{
  NSUInteger i;
  NSDictionary *trailer = nil;

  [_offsets removeAllObjects];
  [_compressed removeAllObjects];
  [_objects removeAllObjects];
  for (i = 1; i + 3 <= _length; i++)
    {
      NSUInteger j, genEnd, genStart, numEnd, numStart;
      if (memcmp(_bytes + i, "obj", 3) != 0
        || (i + 3 < _length && isRegular(_bytes[i + 3])))
        continue;
      j = i;
      while (j > 0 && isWhite(_bytes[j - 1]))
        j--;
      genEnd = j;
      while (j > 0 && _bytes[j - 1] >= '0' && _bytes[j - 1] <= '9')
        j--;
      genStart = j;
      if (genStart == genEnd || j == 0 || !isWhite(_bytes[j - 1]))
        continue;
      while (j > 0 && isWhite(_bytes[j - 1]))
        j--;
      numEnd = j;
      while (j > 0 && _bytes[j - 1] >= '0' && _bytes[j - 1] <= '9')
        j--;
      numStart = j;
      if (numStart == numEnd || (j > 0 && isRegular(_bytes[j - 1])))
        continue;
      [_offsets setObject: [NSNumber numberWithUnsignedInteger: numStart]
                   forKey: [NSNumber numberWithLongLong:
                     strtoll((const char *)[[[[NSString alloc] initWithBytes: _bytes + numStart
                       length: numEnd - numStart encoding: NSASCIIStringEncoding]
                       autorelease] UTF8String], NULL, 10)]];
    }
  /* The objects in object streams. */
  for (NSNumber *number in [_offsets allKeys])
    {
      id o = [self objectForNumber: [number unsignedIntegerValue]];
      if ([o isKindOfClass: [GSPDFStream class]])
        {
          NSDictionary *d = [o dictionary];
          if (GSPDFIsName([d objectForKey: @"Type"], @"ObjStm"))
            {
              NSData *content = [self dataOfStream: o];
              NSUInteger n = (NSUInteger)GSPDFNumber([self get: d key: @"N"], 0), k;
              Lexer lx = { [content bytes], [content length], 0 };
              for (k = 0; k < n; k++)
                {
                  Token num, off;
                  if (!nextToken(&lx, &num) || !nextToken(&lx, &off))
                    break;
                  NSNumber *key = [NSNumber numberWithLongLong: num.integer];
                  if ([_offsets objectForKey: key] == nil)
                    [_compressed setObject: [NSArray arrayWithObjects: number,
                      [NSNumber numberWithUnsignedInteger: k], nil] forKey: key];
                }
            }
          else if (GSPDFIsName([d objectForKey: @"Type"], @"XRef")
            && [d objectForKey: @"Root"] != nil)
            trailer = d;
        }
    }
  for (i = _length >= 7 ? _length - 7 : 0; i > 0; i--)
    {
      if (memcmp(_bytes + i, "trailer", 7) == 0)
        {
          Lexer lx = { _bytes, _length, i + 7 };
          id d = parseObject(&lx, 0);
          if ([d isKindOfClass: [NSDictionary class]] && [d objectForKey: @"Root"] != nil)
            {
              trailer = d;
              break;
            }
        }
    }
  if (trailer == nil)
    {
      /* No trailer at all: look for the catalog. */
      for (NSNumber *number in [_offsets allKeys])
        {
          id o = [self objectForNumber: [number unsignedIntegerValue]];
          if ([o isKindOfClass: [NSDictionary class]]
            && GSPDFIsName([o objectForKey: @"Type"], @"Catalog"))
            {
              GSPDFRef *ref = [[[GSPDFRef alloc] init] autorelease];
              ref->number = [number unsignedIntegerValue];
              trailer = [NSDictionary dictionaryWithObject: ref forKey: @"Root"];
              break;
            }
        }
    }
  [_trailer release];
  _trailer = [trailer copy];
}

- (id) parseIndirectAt: (NSUInteger)offset number: (NSUInteger)number
{
  Lexer lx = { _bytes, _length, offset };
  Token n, g, o, s;
  id object;
  NSUInteger save;

  if (!nextToken(&lx, &n) || n.kind != TokNumber
    || (number != NSNotFound && (NSUInteger)n.integer != number)
    || !nextToken(&lx, &g) || g.kind != TokNumber
    || !nextToken(&lx, &o) || o.kind != TokKeyword || ![o.value isEqualToString: @"obj"])
    return nil;
  object = parseObject(&lx, 0);
  if ([object isKindOfClass: [GSPDFOperator class]])
    return [NSNull null]; /* "obj endobj" */
  save = lx.pos;
  if ([object isKindOfClass: [NSDictionary class]] && nextToken(&lx, &s)
    && s.kind == TokKeyword && [s.value isEqualToString: @"stream"])
    {
      NSUInteger start = lx.pos, end = NSNotFound, i;
      id length;
      if (start < _length && _bytes[start] == '\r')
        start++;
      if (start < _length && _bytes[start] == '\n')
        start++;
      length = [object objectForKey: @"Length"];
      if ([length isKindOfClass: [GSPDFRef class]])
        length = [self resolve: length];
      if (GSPDFIsNumber(length) && [length longLongValue] >= 0
        && start + [length unsignedIntegerValue] <= _length)
        {
          Lexer check = { _bytes, _length, start + [length unsignedIntegerValue] };
          Token e;
          if (nextToken(&check, &e) && e.kind == TokKeyword
            && [e.value isEqualToString: @"endstream"])
            end = start + [length unsignedIntegerValue];
        }
      if (end == NSNotFound)
        {
          /* A wrong length: the data ends before the next "endstream". */
          for (i = start; i + 9 <= _length; i++)
            if (memcmp(_bytes + i, "endstream", 9) == 0)
              {
                end = i;
                if (end > start && _bytes[end - 1] == '\n')
                  end--;
                if (end > start && _bytes[end - 1] == '\r')
                  end--;
                break;
              }
          if (end == NSNotFound)
            end = _length;
        }
      return [[[GSPDFStream alloc] initWithDictionary: object
        data: [_data subdataWithRange: NSMakeRange(start, end - start)]] autorelease];
    }
  lx.pos = save;
  return object;
}

- (void) loadObjectStream: (NSUInteger)number
{
  NSNumber *key = [NSNumber numberWithUnsignedInteger: number];
  GSPDFStream *stream;
  NSDictionary *d;
  NSData *content;
  NSUInteger n, first, k;
  NSMutableArray *numbers, *offsets;
  Lexer lx;

  if ([_objectStreams objectForKey: key] != nil)
    return;
  [_objectStreams setObject: [NSNull null] forKey: key];
  stream = [self objectForNumber: number];
  if (![stream isKindOfClass: [GSPDFStream class]])
    return;
  d = [stream dictionary];
  content = [self dataOfStream: stream];
  n = (NSUInteger)GSPDFNumber([self get: d key: @"N"], 0);
  first = (NSUInteger)GSPDFNumber([self get: d key: @"First"], 0);
  if (content == nil || first > [content length])
    return;
  lx.bytes = [content bytes];
  lx.length = [content length];
  lx.pos = 0;
  numbers = [NSMutableArray array];
  offsets = [NSMutableArray array];
  for (k = 0; k < n; k++)
    {
      Token num, off;
      if (!nextToken(&lx, &num) || !nextToken(&lx, &off)
        || num.kind != TokNumber || off.kind != TokNumber)
        break;
      [numbers addObject: [NSNumber numberWithLongLong: num.integer]];
      [offsets addObject: [NSNumber numberWithLongLong: off.integer]];
    }
  for (k = 0; k < [numbers count]; k++)
    {
      NSNumber *objectNumber = [numbers objectAtIndex: k];
      NSArray *where = [_compressed objectForKey: objectNumber];
      id object;
      /* Only an object the cross references place in this stream. */
      if (where == nil || [[where objectAtIndex: 0] unsignedIntegerValue] != number)
        continue;
      lx.pos = first + [[offsets objectAtIndex: k] unsignedIntegerValue];
      if (lx.pos >= lx.length)
        continue;
      object = parseObject(&lx, 0);
      if (object != nil && [_objects objectForKey: objectNumber] == nil)
        [_objects setObject: object forKey: objectNumber];
    }
}

- (id) objectForNumber: (NSUInteger)number
{
  NSNumber *key = [NSNumber numberWithUnsignedInteger: number];
  id object = [_objects objectForKey: key];
  NSNumber *offset;
  NSArray *where;

  if (object != nil)
    return object == [NSNull null] ? nil : object;
  if ([_resolving containsObject: key])
    return nil;
  [_resolving addObject: key];
  if ((offset = [_offsets objectForKey: key]) != nil)
    {
      object = [self parseIndirectAt: [offset unsignedIntegerValue] number: number];
      if (object != nil)
        [_objects setObject: object forKey: key];
    }
  else if ((where = [_compressed objectForKey: key]) != nil)
    {
      [self loadObjectStream: [[where objectAtIndex: 0] unsignedIntegerValue]];
      object = [_objects objectForKey: key];
    }
  [_resolving removeObject: key];
  if (object == nil)
    [_objects setObject: [NSNull null] forKey: key];
  return object == [NSNull null] ? nil : object;
}

- (id) resolve: (id)object
{
  int depth = 0;
  while ([object isKindOfClass: [GSPDFRef class]] && depth++ < 32)
    object = [self objectForNumber: ((GSPDFRef *)object)->number];
  if ([object isKindOfClass: [GSPDFRef class]] || object == [NSNull null])
    return nil;
  return object;
}

- (id) get: (NSDictionary *)dictionary key: (NSString *)key
{
  if ([dictionary isKindOfClass: [GSPDFStream class]])
    dictionary = [(GSPDFStream *)dictionary dictionary];
  if (![dictionary isKindOfClass: [NSDictionary class]])
    return nil;
  return [self resolve: [dictionary objectForKey: key]];
}

- (NSData *) dataOfStream: (GSPDFStream *)stream
{
  BOOL jpeg = NO;
  NSData *data = [self dataOfStream: stream isJPEG: &jpeg];
  return jpeg ? nil : data;
}

- (NSData *) dataOfStream: (GSPDFStream *)stream isJPEG: (BOOL *)isJPEG
{
  NSDictionary *d = [stream dictionary];
  id filters = [self get: d key: @"Filter"];
  id parms = [self get: d key: @"DecodeParms"];
  NSData *data = [stream rawData];
  NSUInteger i, count;

  if (isJPEG)
    *isJPEG = NO;
  if (filters == nil)
    return data;
  if (![filters isKindOfClass: [NSArray class]])
    filters = [NSArray arrayWithObject: filters];
  if (parms != nil && ![parms isKindOfClass: [NSArray class]])
    parms = [NSArray arrayWithObject: parms];
  count = [filters count];
  for (i = 0; i < count && data != nil; i++)
    {
      NSString *filter = GSPDFNameString([self resolve: [filters objectAtIndex: i]]);
      NSDictionary *p = i < [parms count] ? [self resolve: [parms objectAtIndex: i]] : nil;
      if (![p isKindOfClass: [NSDictionary class]])
        p = nil;
      if ([filter isEqualToString: @"FlateDecode"] || [filter isEqualToString: @"Fl"])
        data = applyPredictor(inflateData(data), p, self);
      else if ([filter isEqualToString: @"LZWDecode"] || [filter isEqualToString: @"LZW"])
        data = applyPredictor(lzwDecode(data,
          (int)GSPDFNumber([self get: p key: @"EarlyChange"], 1)), p, self);
      else if ([filter isEqualToString: @"ASCIIHexDecode"] || [filter isEqualToString: @"AHx"])
        data = asciiHexDecode(data);
      else if ([filter isEqualToString: @"ASCII85Decode"] || [filter isEqualToString: @"A85"])
        data = ascii85Decode(data);
      else if ([filter isEqualToString: @"RunLengthDecode"] || [filter isEqualToString: @"RL"])
        data = runLengthDecode(data);
      else if (([filter isEqualToString: @"DCTDecode"] || [filter isEqualToString: @"DCT"])
        && i == count - 1 && isJPEG)
        *isJPEG = YES;
      else
        return nil;
    }
  return data;
}

- (void) collectPages: (id)node
            inherited: (NSDictionary *)inherited
                 into: (NSMutableArray *)pages
              visited: (NSMutableSet *)visited
                depth: (int)depth
{
  NSDictionary *dict = [self resolve: node];
  NSMutableDictionary *inherit;
  NSArray *kids;
  NSValue *identity = [NSValue valueWithNonretainedObject: dict];
  static NSString *keys[] = { @"Resources", @"MediaBox", @"CropBox", @"Rotate" };
  int i;

  if (![dict isKindOfClass: [NSDictionary class]] || depth > 64
    || [visited containsObject: identity])
    return;
  [visited addObject: identity];
  inherit = [[inherited mutableCopy] autorelease];
  for (i = 0; i < 4; i++)
    {
      id value = [self get: dict key: keys[i]];
      if (value != nil)
        [inherit setObject: value forKey: keys[i]];
    }
  kids = [self get: dict key: @"Kids"];
  if ([kids isKindOfClass: [NSArray class]])
    {
      for (id kid in kids)
        [self collectPages: kid inherited: inherit into: pages
                   visited: visited depth: depth + 1];
    }
  else if (!GSPDFIsName([dict objectForKey: @"Type"], @"Pages"))
    {
      NSMutableDictionary *page = [[dict mutableCopy] autorelease];
      [page addEntriesFromDictionary: inherit];
      [pages addObject: page];
    }
}

- (NSArray *) pages
{
  if (_pages == nil)
    {
      NSMutableArray *pages = [NSMutableArray array];
      NSDictionary *root = [self get: _trailer key: @"Root"];
      [self collectPages: [self get: root key: @"Pages"]
               inherited: [NSDictionary dictionary]
                    into: pages
                 visited: [NSMutableSet set]
                   depth: 0];
      _pages = [pages copy];
    }
  return _pages;
}

- (NSArray *) contentOfPage: (NSDictionary *)page
{
  id contents = [self get: page key: @"Contents"];
  NSMutableData *all = [NSMutableData data];

  if (contents == nil)
    return [NSArray array];
  if (![contents isKindOfClass: [NSArray class]])
    contents = [NSArray arrayWithObject: contents];
  for (id part in contents)
    {
      GSPDFStream *stream = [self resolve: part];
      NSData *data;
      if (![stream isKindOfClass: [GSPDFStream class]])
        continue;
      if ((data = [self dataOfStream: stream]) == nil)
        return nil;
      [all appendData: data];
      [all appendBytes: "\n" length: 1];
    }
  return [GSPDFDocument operationsOfContent: all];
}

static NSString *expandInlineKey(NSString *key)
{
  static NSDictionary *keys = nil;
  if (keys == nil)
    keys = [[NSDictionary alloc] initWithObjectsAndKeys:
      @"BitsPerComponent", @"BPC", @"ColorSpace", @"CS", @"Decode", @"D",
      @"DecodeParms", @"DP", @"Filter", @"F", @"Height", @"H",
      @"ImageMask", @"IM", @"Interpolate", @"I", @"Width", @"W", nil];
  return [keys objectForKey: key] ? [keys objectForKey: key] : key;
}

static id expandInlineValue(id value)
{
  static NSDictionary *names = nil;
  NSString *name;
  if (names == nil)
    names = [[NSDictionary alloc] initWithObjectsAndKeys:
      @"DeviceGray", @"G", @"DeviceRGB", @"RGB", @"DeviceCMYK", @"CMYK",
      @"Indexed", @"I", @"ASCIIHexDecode", @"AHx", @"ASCII85Decode", @"A85",
      @"LZWDecode", @"LZW", @"FlateDecode", @"Fl", @"RunLengthDecode", @"RL",
      @"CCITTFaxDecode", @"CCF", @"DCTDecode", @"DCT", nil];
  if ([value isKindOfClass: [NSArray class]])
    {
      NSMutableArray *array = [NSMutableArray array];
      for (id v in value)
        [array addObject: expandInlineValue(v)];
      return array;
    }
  if ((name = GSPDFNameString(value)) != nil && [names objectForKey: name] != nil)
    return [GSPDFName nameWithString: [names objectForKey: name]];
  return value;
}

+ (NSArray *) operationsOfContent: (NSData *)content
{
  NSMutableArray *operations = [NSMutableArray array];
  NSMutableArray *operands = [NSMutableArray array];
  Lexer lx = { [content bytes], [content length], 0 };
  Token t;

  while (nextToken(&lx, &t))
    {
      id object;
      if (t.kind == TokKeyword && [t.value isEqualToString: @"BI"])
        {
          NSMutableDictionary *dict = [NSMutableDictionary dictionary];
          Token k;
          NSUInteger start, i;
          GSPDFOperation *operation;
          while (nextToken(&lx, &k)
            && !(k.kind == TokKeyword && [k.value isEqualToString: @"ID"]))
            {
              id value;
              if (k.kind != TokName)
                continue;
              value = parseObject(&lx, 0);
              if (value != nil)
                [dict setObject: expandInlineValue(value)
                         forKey: expandInlineKey([k.value string])];
            }
          start = lx.pos;
          if (start < lx.length && isWhite(lx.bytes[start]))
            start++;
          /* The data ends at "EI" between white space. */
          for (i = start; i + 2 <= lx.length; i++)
            if (lx.bytes[i] == 'E' && lx.bytes[i + 1] == 'I'
              && (i == start || isWhite(lx.bytes[i - 1]))
              && (i + 2 == lx.length || isWhite(lx.bytes[i + 2]) || isDelimiter(lx.bytes[i + 2])))
              break;
          operation = [[GSPDFOperation alloc] init];
          operation->op = @"BI";
          operation->operands = [[NSArray alloc] initWithObjects: dict,
            [content subdataWithRange: NSMakeRange(start,
              (i > start && isWhite(lx.bytes[i - 1]) ? i - 1 : i) - start)], nil];
          [operations addObject: operation];
          [operation release];
          lx.pos = MIN(i + 2, lx.length);
          [operands removeAllObjects];
          continue;
        }
      object = parseFrom(&lx, &t, 0);
      if ([object isKindOfClass: [GSPDFOperator class]])
        {
          GSPDFOperation *operation = [[GSPDFOperation alloc] init];
          operation->op = [[object name] retain];
          operation->operands = [operands copy];
          [operations addObject: operation];
          [operation release];
          [operands removeAllObjects];
        }
      else if (object != nil)
        [operands addObject: object];
    }
  return operations;
}

@end
