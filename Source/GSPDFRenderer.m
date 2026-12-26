#import "GSPDFRenderer.h"
#import "GSPDFParser.h"
#import "GSPDFFunction.h"
#include <math.h>

/* Colour spaces. */

typedef enum {
  CSGray, CSRGB, CSCMYK, CSLab, CSIndexed, CSSeparation, CSPattern
} CSKind;

/* A matrix/TRC ICC profile (the kind Gray and RGB profiles from Apple and
   the sRGB profile are): curves to linear light, then a matrix from the
   profile's D50 XYZ to linear sRGB. Profiles that need lookup tables are
   not read, and their colours are taken as device colours. */
typedef struct {
  int type;        /* 0 identity, 1 gamma, 2 table, 3 parametric */
  int count;
  double params[7];
  int function;
  double *table;
} GSPDFCurve;

typedef struct {
  BOOL gray;
  GSPDFCurve curves[3];
  double matrix[9];
} GSPDFProfile;

static uint32_t be32(const unsigned char *p)
{
  return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) | ((uint32_t)p[2] << 8) | p[3];
}

static double s15Fixed16(const unsigned char *p)
{
  return (int32_t)be32(p) / 65536.0;
}

static const unsigned char *iccTag(const unsigned char *b, NSUInteger len,
                                   const char *sig, uint32_t *size)
{
  uint32_t count, i;
  if (len < 132)
    return NULL;
  count = be32(b + 128);
  for (i = 0; i < count && 144 + 12 * i <= len; i++)
    {
      const unsigned char *e = b + 132 + 12 * i;
      uint32_t off = be32(e + 4), sz = be32(e + 8);
      if (memcmp(e, sig, 4) == 0 && off < len && sz <= len - off && sz >= 8)
        {
          *size = sz;
          return b + off;
        }
    }
  return NULL;
}

static BOOL readCurve(const unsigned char *b, NSUInteger len, const char *sig, GSPDFCurve *c)
{
  uint32_t size;
  const unsigned char *t = iccTag(b, len, sig, &size);
  static const int paramCount[5] = {1, 3, 4, 5, 7};
  int i;

  memset(c, 0, sizeof(*c));
  if (t == NULL || size < 12)
    return NO;
  if (memcmp(t, "curv", 4) == 0)
    {
      uint32_t n = be32(t + 8);
      if (n == 0)
        return YES;
      if (size < 12 + 2 * n)
        return NO;
      if (n == 1)
        {
          c->type = 1;
          c->params[0] = ((t[12] << 8) | t[13]) / 256.0;
          return YES;
        }
      c->type = 2;
      c->count = (int)n;
      c->table = malloc(n * sizeof(double));
      for (i = 0; i < (int)n; i++)
        c->table[i] = ((t[12 + 2 * i] << 8) | t[13 + 2 * i]) / 65535.0;
      return YES;
    }
  if (memcmp(t, "para", 4) == 0)
    {
      int f = (t[8] << 8) | t[9];
      if (f > 4 || size < 12 + 4 * (uint32_t)paramCount[f])
        return NO;
      c->type = 3;
      c->function = f;
      for (i = 0; i < paramCount[f]; i++)
        c->params[i] = s15Fixed16(t + 12 + 4 * i);
      return YES;
    }
  return NO;
}

static double applyCurve(const GSPDFCurve *c, double x)
{
  const double *p = c->params;
  x = x < 0 ? 0 : (x > 1 ? 1 : x);
  switch (c->type)
    {
      case 1:
        return pow(x, p[0]);
      case 2:
        {
          double pos = x * (c->count - 1);
          int i = (int)pos;
          if (i >= c->count - 1)
            return c->table[c->count - 1];
          return c->table[i] + (pos - i) * (c->table[i + 1] - c->table[i]);
        }
      case 3:
        switch (c->function)
          {
            case 0: return pow(x, p[0]);
            case 1: return x >= -p[2] / p[1] ? pow(p[1] * x + p[2], p[0]) : 0;
            case 2: return x >= -p[2] / p[1] ? pow(p[1] * x + p[2], p[0]) + p[3] : p[3];
            case 3: return x >= p[4] ? pow(p[1] * x + p[2], p[0]) : p[3] * x;
            case 4: return x >= p[4] ? pow(p[1] * x + p[2], p[0]) + p[5] : p[3] * x + p[6];
          }
    }
  return x;
}

static void freeProfile(GSPDFProfile *profile)
{
  int i;
  if (profile == NULL)
    return;
  for (i = 0; i < 3; i++)
    free(profile->curves[i].table);
  free(profile);
}

/* NULL if the profile isn't a Gray or RGB matrix/TRC profile. */
static GSPDFProfile *readProfile(NSData *data, int n)
{
  const unsigned char *b = [data bytes];
  NSUInteger len = [data length];
  GSPDFProfile *profile;
  /* Linear sRGB from D50 XYZ, Bradford adapted, as in the ICC sRGB profile. */
  static const double toSRGB[9] = {
    3.1338561, -1.6168667, -0.4906146,
    -0.9787684, 1.9161415, 0.0334540,
    0.0719453, -0.2289914, 1.4052427
  };

  if (len < 132 || memcmp(b + 36, "acsp", 4) != 0 || memcmp(b + 20, "XYZ ", 4) != 0)
    return NULL;
  profile = calloc(1, sizeof(GSPDFProfile));
  if (n == 1 && memcmp(b + 16, "GRAY", 4) == 0)
    {
      profile->gray = YES;
      if (readCurve(b, len, "kTRC", &profile->curves[0]))
        return profile;
    }
  else if (n == 3 && memcmp(b + 16, "RGB ", 4) == 0)
    {
      static const char *xyz[3] = {"rXYZ", "gXYZ", "bXYZ"};
      static const char *trc[3] = {"rTRC", "gTRC", "bTRC"};
      double colorants[9];
      int i, j, k;
      BOOL ok = YES;
      for (i = 0; i < 3 && ok; i++)
        {
          uint32_t size;
          const unsigned char *t = iccTag(b, len, xyz[i], &size);
          ok = t != NULL && size >= 20 && memcmp(t, "XYZ ", 4) == 0
            && readCurve(b, len, trc[i], &profile->curves[i]);
          /* Column i is the colorant's XYZ. */
          for (j = 0; ok && j < 3; j++)
            colorants[3 * j + i] = s15Fixed16(t + 8 + 4 * j);
        }
      if (ok)
        {
          for (i = 0; i < 3; i++)
            for (j = 0; j < 3; j++)
              {
                double v = 0;
                for (k = 0; k < 3; k++)
                  v += toSRGB[3 * i + k] * colorants[3 * k + j];
                profile->matrix[3 * i + j] = v;
              }
          return profile;
        }
    }
  freeProfile(profile);
  return NULL;
}

@interface GSPDFColorSpace : NSObject
{
@public
  CSKind kind;
  NSUInteger components;
  /* Lab */
  double whitePoint[3];
  double labRange[4];
  /* Indexed: base, hival, lookup. Separation and DeviceN: alternate and
     tint transform; none means the colourant /None, which paints
     nothing. */
  GSPDFColorSpace *base;
  NSUInteger hival;
  NSData *lookup;
  GSPDFFunction *tint;
  BOOL none;
  /* Gray and RGB from an ICC profile. */
  GSPDFProfile *profile;
}
+ (GSPDFColorSpace *) gray;
+ (GSPDFColorSpace *) rgb;
+ (GSPDFColorSpace *) cmyk;
/* Nil if the colour space can't be read. */
+ (GSPDFColorSpace *) spaceWithObject: (id)object
                            resources: (NSDictionary *)resources
                             document: (GSPDFDocument *)doc
                                depth: (int)depth;
- (void) initialComponents: (double *)c;
/* Converts components to RGB in [0, 1]; returns NO for a colour that
   paints nothing. */
- (BOOL) rgb: (double *)rgb from: (const double *)c;
@end

static inline double clamp01(double v)
{
  return v < 0 ? 0 : (v > 1 ? 1 : v);
}

@implementation GSPDFColorSpace

- (void) dealloc
{
  [base release];
  [lookup release];
  [tint release];
  freeProfile(profile);
  [super dealloc];
}

+ (GSPDFColorSpace *) device: (CSKind)kind components: (NSUInteger)n
{
  GSPDFColorSpace *cs = [[[self alloc] init] autorelease];
  cs->kind = kind;
  cs->components = n;
  return cs;
}

+ (GSPDFColorSpace *) gray
{
  static GSPDFColorSpace *cs = nil;
  if (cs == nil)
    cs = [[self device: CSGray components: 1] retain];
  return cs;
}

+ (GSPDFColorSpace *) rgb
{
  static GSPDFColorSpace *cs = nil;
  if (cs == nil)
    cs = [[self device: CSRGB components: 3] retain];
  return cs;
}

+ (GSPDFColorSpace *) cmyk
{
  static GSPDFColorSpace *cs = nil;
  if (cs == nil)
    cs = [[self device: CSCMYK components: 4] retain];
  return cs;
}

+ (GSPDFColorSpace *) spaceWithObject: (id)object
                            resources: (NSDictionary *)resources
                             document: (GSPDFDocument *)doc
                                depth: (int)depth
{
  NSString *name;
  NSArray *array;
  NSString *family;

  if (depth > 8)
    return nil;
  object = [doc resolve: object];
  if ((name = GSPDFNameString(object)) != nil)
    {
      if ([name isEqualToString: @"DeviceGray"] || [name isEqualToString: @"G"]
        || [name isEqualToString: @"CalGray"])
        return [self gray];
      if ([name isEqualToString: @"DeviceRGB"] || [name isEqualToString: @"RGB"]
        || [name isEqualToString: @"CalRGB"])
        return [self rgb];
      if ([name isEqualToString: @"DeviceCMYK"] || [name isEqualToString: @"CMYK"])
        return [self cmyk];
      if ([name isEqualToString: @"Pattern"])
        return [self device: CSPattern components: 1];
      /* A named colour space from the resources. */
      object = [doc get: [doc get: resources key: @"ColorSpace"] key: name];
      if (object == nil)
        return nil;
      return [self spaceWithObject: object resources: nil document: doc depth: depth + 1];
    }
  if (![object isKindOfClass: [NSArray class]] || [object count] == 0)
    return nil;
  array = object;
  family = GSPDFNameString([doc resolve: [array objectAtIndex: 0]]);
  if ([array count] == 1)
    return [self spaceWithObject: [array objectAtIndex: 0] resources: resources
                        document: doc depth: depth + 1];
  if ([family isEqualToString: @"CalGray"])
    return [self gray];
  if ([family isEqualToString: @"CalRGB"])
    return [self rgb];
  if ([family isEqualToString: @"ICCBased"])
    {
      GSPDFStream *profile = [doc resolve: [array objectAtIndex: 1]];
      int n;
      id alternate;
      if (![profile isKindOfClass: [GSPDFStream class]])
        return nil;
      n = (int)GSPDFNumber([doc get: [profile dictionary] key: @"N"], 0);
      alternate = [[profile dictionary] objectForKey: @"Alternate"];
      if (n == 1 || n == 3)
        {
          NSData *data = [doc dataOfStream: profile];
          GSPDFProfile *p = data != nil ? readProfile(data, n) : NULL;
          if (p != NULL)
            {
              GSPDFColorSpace *cs = [self device: n == 1 ? CSGray : CSRGB components: n];
              cs->profile = p;
              return cs;
            }
        }
      if (n == 1) return [self gray];
      if (n == 3) return [self rgb];
      if (n == 4) return [self cmyk];
      if (alternate != nil)
        return [self spaceWithObject: alternate resources: resources
                            document: doc depth: depth + 1];
      return nil;
    }
  if ([family isEqualToString: @"Lab"])
    {
      NSDictionary *d = [doc resolve: [array objectAtIndex: 1]];
      NSArray *wp = [doc get: d key: @"WhitePoint"];
      NSArray *range = [doc get: d key: @"Range"];
      GSPDFColorSpace *cs = [self device: CSLab components: 3];
      int i;
      cs->whitePoint[0] = 0.9505;
      cs->whitePoint[1] = 1;
      cs->whitePoint[2] = 1.089;
      for (i = 0; i < 3 && i < (int)[wp count]; i++)
        cs->whitePoint[i] = GSPDFNumber([doc resolve: [wp objectAtIndex: i]], cs->whitePoint[i]);
      cs->labRange[0] = -100;
      cs->labRange[1] = 100;
      cs->labRange[2] = -100;
      cs->labRange[3] = 100;
      for (i = 0; i < 4 && i < (int)[range count]; i++)
        cs->labRange[i] = GSPDFNumber([doc resolve: [range objectAtIndex: i]], cs->labRange[i]);
      return cs;
    }
  if (([family isEqualToString: @"Indexed"] || [family isEqualToString: @"I"])
    && [array count] >= 4)
    {
      GSPDFColorSpace *cs = [self device: CSIndexed components: 1];
      id table = [doc resolve: [array objectAtIndex: 3]];
      cs->base = [[self spaceWithObject: [array objectAtIndex: 1] resources: resources
                               document: doc depth: depth + 1] retain];
      cs->hival = (NSUInteger)GSPDFNumber([doc resolve: [array objectAtIndex: 2]], 0);
      if ([table isKindOfClass: [GSPDFStream class]])
        table = [doc dataOfStream: table];
      if (cs->base == nil || cs->base->kind == CSPattern || cs->base->kind == CSIndexed
        || ![table isKindOfClass: [NSData class]] || cs->hival > 255
        || [table length] < (cs->hival + 1) * cs->base->components)
        return nil;
      cs->lookup = [table retain];
      return cs;
    }
  if (([family isEqualToString: @"Separation"] || [family isEqualToString: @"DeviceN"])
    && [array count] >= 4)
    {
      BOOL separation = [family isEqualToString: @"Separation"];
      id names = [doc resolve: [array objectAtIndex: 1]];
      GSPDFColorSpace *cs = [self device: CSSeparation
        components: separation ? 1 : ([names isKindOfClass: [NSArray class]] ? [names count] : 0)];
      if (cs->components == 0 || cs->components > GSPDF_MAX_COMPONENTS)
        return nil;
      if (separation && GSPDFIsName(names, @"None"))
        cs->none = YES;
      if ([names isKindOfClass: [NSArray class]])
        {
          BOOL allNone = [names count] > 0;
          for (id n in names)
            if (!GSPDFIsName([doc resolve: n], @"None"))
              allNone = NO;
          cs->none = allNone;
        }
      cs->base = [[self spaceWithObject: [array objectAtIndex: 2] resources: resources
                               document: doc depth: depth + 1] retain];
      cs->tint = [[GSPDFFunction functionWithObject: [array objectAtIndex: 3]
                                          document: doc] retain];
      if (cs->base == nil || cs->base->kind == CSPattern || cs->tint == nil
        || [cs->tint outputs] < cs->base->components)
        return nil;
      return cs;
    }
  if ([family isEqualToString: @"Pattern"])
    return [self device: CSPattern components: 1];
  return nil;
}

- (void) initialComponents: (double *)c
{
  NSUInteger i;
  for (i = 0; i < components; i++)
    c[i] = 0;
  if (kind == CSCMYK)
    c[3] = 1;
  else if (kind == CSSeparation)
    for (i = 0; i < components; i++)
      c[i] = 1;
  else if (kind == CSLab)
    {
      c[1] = MAX(labRange[0], MIN(0, labRange[1]));
      c[2] = MAX(labRange[2], MIN(0, labRange[3]));
    }
}

static double labInverse(double t)
{
  return t > 6.0 / 29 ? t * t * t : 3 * (6.0 / 29) * (6.0 / 29) * (t - 4.0 / 29);
}

static double srgbGamma(double v)
{
  v = clamp01(v);
  return v <= 0.0031308 ? 12.92 * v : 1.055 * pow(v, 1 / 2.4) - 0.055;
}

- (BOOL) rgb: (double *)rgb from: (const double *)c
{
  switch (kind)
    {
      case CSGray:
        if (profile != NULL)
          /* The profile's white maps to sRGB's: grays stay neutral. */
          rgb[0] = rgb[1] = rgb[2] = srgbGamma(applyCurve(&profile->curves[0], c[0]));
        else
          rgb[0] = rgb[1] = rgb[2] = clamp01(c[0]);
        return YES;
      case CSRGB:
        if (profile != NULL)
          {
            double l[3];
            const double *m = profile->matrix;
            int i;
            for (i = 0; i < 3; i++)
              l[i] = applyCurve(&profile->curves[i], c[i]);
            for (i = 0; i < 3; i++)
              rgb[i] = srgbGamma(m[3 * i] * l[0] + m[3 * i + 1] * l[1] + m[3 * i + 2] * l[2]);
            return YES;
          }
        rgb[0] = clamp01(c[0]);
        rgb[1] = clamp01(c[1]);
        rgb[2] = clamp01(c[2]);
        return YES;
      case CSCMYK:
        {
          /* Without a profile: the published sRGB values of the process
             inks and their overprints, mixed by trilinear interpolation,
             and darkened by black, whose solid is #231F20. */
          static const double corners[8][3] = {
            {255, 255, 255}, {0, 174, 239}, {236, 0, 140}, {46, 49, 146},
            {255, 242, 0}, {0, 166, 81}, {237, 28, 36}, {54, 50, 51}
          };
          static const double black[3] = {35, 31, 32};
          double cc = clamp01(c[0]), m = clamp01(c[1]), yy = clamp01(c[2]), k = clamp01(c[3]);
          int ch, corner;
          for (ch = 0; ch < 3; ch++)
            {
              double v = 0;
              for (corner = 0; corner < 8; corner++)
                {
                  double w = ((corner & 1) ? cc : 1 - cc) * ((corner & 2) ? m : 1 - m)
                    * ((corner & 4) ? yy : 1 - yy);
                  v += w * corners[corner][ch];
                }
              rgb[ch] = clamp01(v / 255 * (1 - k + k * black[ch] / 255));
            }
          return YES;
        }
      case CSLab:
        {
          double l = (c[0] + 16) / 116;
          double x = whitePoint[0] * labInverse(l + c[1] / 500);
          double y = whitePoint[1] * labInverse(l);
          double z = whitePoint[2] * labInverse(l - c[2] / 200);
          rgb[0] = srgbGamma(3.2406 * x - 1.5372 * y - 0.4986 * z);
          rgb[1] = srgbGamma(-0.9689 * x + 1.8758 * y + 0.0415 * z);
          rgb[2] = srgbGamma(0.0557 * x - 0.2040 * y + 1.0570 * z);
          return YES;
        }
      case CSIndexed:
        {
          double b[GSPDF_MAX_COMPONENTS];
          NSInteger index = (NSInteger)floor(c[0] + 0.5);
          const unsigned char *table = [lookup bytes];
          NSUInteger i;
          if (index < 0) index = 0;
          if ((NSUInteger)index > hival) index = hival;
          for (i = 0; i < base->components; i++)
            b[i] = table[index * base->components + i] / 255.0;
          if (base->kind == CSLab)
            for (i = 0; i < 3; i++)
              b[i] = i == 0 ? b[i] * 100
                : base->labRange[2 * (i - 1)] + b[i]
                  * (base->labRange[2 * (i - 1) + 1] - base->labRange[2 * (i - 1)]);
          return [base rgb: rgb from: b];
        }
      case CSSeparation:
        {
          double out[GSPDF_MAX_COMPONENTS];
          if (none)
            return NO;
          [tint evaluate: c output: out];
          return [base rgb: rgb from: out];
        }
      case CSPattern:
        return NO;
    }
  return NO;
}
@end

/* The graphics state. */

@interface GSPDFSoftMask : NSObject
{
@public
  GSPDFStream *group;
  NSAffineTransform *ctm;     /* the CTM when the mask was set */
  BOOL luminosity;
  double backdrop[3];         /* RGB */
  GSPDFFunction *transfer;
  NSDictionary *resources;
  NSBitmapImageRep *mask;     /* the rendered mask, made when first used */
}
@end

@implementation GSPDFSoftMask
- (void) dealloc
{
  [group release];
  [ctm release];
  [transfer release];
  [resources release];
  [mask release];
  [super dealloc];
}
@end

@interface GSPDFState : NSObject <NSCopying>
{
@public
  GSPDFColorSpace *fillSpace;
  GSPDFColorSpace *strokeSpace;
  double fill[GSPDF_MAX_COMPONENTS];
  double stroke[GSPDF_MAX_COMPONENTS];
  id fillPattern;
  id strokePattern;
  double lineWidth;
  int cap;
  int join;
  double miter;
  NSArray *dash;
  double dashPhase;
  double fillAlpha;
  double strokeAlpha;
  GSPDFSoftMask *softMask;
  NSAffineTransform *ctm;     /* user space to the page's default space */
}
@end

@implementation GSPDFState

- (id) init
{
  if ((self = [super init]) != nil)
    {
      fillSpace = [[GSPDFColorSpace gray] retain];
      strokeSpace = [[GSPDFColorSpace gray] retain];
      lineWidth = 1;
      miter = 10;
      fillAlpha = 1;
      strokeAlpha = 1;
      ctm = [[NSAffineTransform alloc] init];
    }
  return self;
}

- (void) dealloc
{
  [fillSpace release];
  [strokeSpace release];
  [fillPattern release];
  [strokePattern release];
  [dash release];
  [softMask release];
  [ctm release];
  [super dealloc];
}

- (id) copyWithZone: (NSZone *)zone
{
  GSPDFState *s = [[GSPDFState allocWithZone: zone] init];
  [s->fillSpace release];
  [s->strokeSpace release];
  [s->ctm release];
  s->fillSpace = [fillSpace retain];
  s->strokeSpace = [strokeSpace retain];
  memcpy(s->fill, fill, sizeof(fill));
  memcpy(s->stroke, stroke, sizeof(stroke));
  s->fillPattern = [fillPattern retain];
  s->strokePattern = [strokePattern retain];
  s->lineWidth = lineWidth;
  s->cap = cap;
  s->join = join;
  s->miter = miter;
  s->dash = [dash retain];
  s->dashPhase = dashPhase;
  s->fillAlpha = fillAlpha;
  s->strokeAlpha = strokeAlpha;
  s->softMask = [softMask retain];
  s->ctm = [ctm copy];
  return s;
}
@end

#define STATE ((GSPDFState *)_state)

static NSAffineTransform *matrixOf(NSArray *array, GSPDFDocument *doc)
{
  NSAffineTransformStruct m = {1, 0, 0, 1, 0, 0};
  NSAffineTransform *t = [NSAffineTransform transform];
  if ([array isKindOfClass: [NSArray class]] && [array count] >= 6)
    {
      m.m11 = GSPDFNumber([doc resolve: [array objectAtIndex: 0]], 1);
      m.m12 = GSPDFNumber([doc resolve: [array objectAtIndex: 1]], 0);
      m.m21 = GSPDFNumber([doc resolve: [array objectAtIndex: 2]], 0);
      m.m22 = GSPDFNumber([doc resolve: [array objectAtIndex: 3]], 1);
      m.tX = GSPDFNumber([doc resolve: [array objectAtIndex: 4]], 0);
      m.tY = GSPDFNumber([doc resolve: [array objectAtIndex: 5]], 0);
    }
  [t setTransformStruct: m];
  return t;
}

static NSRect rectOf(NSArray *array, GSPDFDocument *doc)
{
  double v[4];
  int i;
  if (![array isKindOfClass: [NSArray class]] || [array count] < 4)
    return NSZeroRect;
  for (i = 0; i < 4; i++)
    v[i] = GSPDFNumber([doc resolve: [array objectAtIndex: i]], 0);
  return NSMakeRect(MIN(v[0], v[2]), MIN(v[1], v[3]), fabs(v[2] - v[0]), fabs(v[3] - v[1]));
}

static BOOL invertible(NSAffineTransform *t)
{
  NSAffineTransformStruct m = [t transformStruct];
  double det = m.m11 * m.m22 - m.m12 * m.m21;
  return det != 0 && isfinite(det);
}

/* A premultiplied bitmap that composites with source over. NSBitmapImageRep
   draws with the backend's image operator, which replaces what is below
   (copy) even where the bitmap is clear; a graphics state of the bitmap's
   own context composites instead, as NSImage does. */
@interface GSPDFBitmap : NSObject
{
@public
  NSBitmapImageRep *rep;
  NSGraphicsContext *context;
  NSInteger gstate;
}
- (id) initWithRep: (NSBitmapImageRep *)aRep;
- (void) drawInRect: (NSRect)rect fraction: (double)fraction;
@end

@implementation GSPDFBitmap

- (id) initWithRep: (NSBitmapImageRep *)aRep
{
  if ((self = [super init]) != nil)
    rep = [aRep retain];
  return self;
}

- (void) dealloc
{
  if (gstate != 0)
    [context GSUndefineGState: gstate];
  [context release];
  [rep release];
  [super dealloc];
}

- (void) drawInRect: (NSRect)rect fraction: (double)fraction
{
  NSGraphicsContext *ctxt = [NSGraphicsContext currentContext];
  NSInteger w = [rep pixelsWide], h = [rep pixelsHigh];
  NSAffineTransform *t;

  if (fraction <= 0 || w <= 0 || h <= 0 || NSIsEmptyRect(rect))
    return;
  if (![ctxt supportsDrawGState])
    {
      /* Backends without it draw the bitmap as it is. */
      [rep drawInRect: rect];
      return;
    }
  if (context == nil)
    {
      context = [[NSGraphicsContext graphicsContextWithBitmapImageRep: rep] retain];
      gstate = [context GSDefineGState];
    }
  t = [NSAffineTransform transform];
  [t translateXBy: NSMinX(rect) yBy: NSMinY(rect)];
  [t scaleXBy: NSWidth(rect) / w yBy: NSHeight(rect) / h];
  [ctxt saveGraphicsState];
  [t concat];
  [ctxt GSdraw: gstate toPoint: NSZeroPoint fromRect: NSMakeRect(0, 0, w, h)
     operation: NSCompositeSourceOver fraction: fraction > 1 ? 1 : fraction];
  [ctxt restoreGraphicsState];
}
@end

static void drawBitmap(NSBitmapImageRep *rep, NSRect rect, double fraction)
{
  GSPDFBitmap *bitmap = [[GSPDFBitmap alloc] initWithRep: rep];
  [bitmap drawInRect: rect fraction: fraction];
  [bitmap release];
}

@interface GSPDFRenderer (Private)
- (void) run: (NSArray *)operations resources: (NSDictionary *)resources;
- (void) fail: (NSString *)reason;
@end

@implementation GSPDFRenderer

- (id) initWithDocument: (GSPDFDocument *)document
{
  if ((self = [super init]) != nil)
    {
      _document = [document retain];
      _stack = [NSMutableArray new];
      _images = [NSMutableDictionary new];
    }
  return self;
}

- (void) dealloc
{
  [_document release];
  [_failure release];
  [_stack release];
  [_state release];
  [_path release];
  [_images release];
  [super dealloc];
}

+ (NSRect) boxOfPage: (NSDictionary *)page document: (GSPDFDocument *)document
{
  NSRect media = rectOf([document get: page key: @"MediaBox"], document);
  NSRect crop = rectOf([document get: page key: @"CropBox"], document);
  if (NSIsEmptyRect(media))
    media = NSMakeRect(0, 0, 612, 792);
  if (!NSIsEmptyRect(crop))
    {
      crop = NSIntersectionRect(crop, media);
      if (!NSIsEmptyRect(crop))
        return crop;
    }
  return media;
}

+ (int) rotationOfPage: (NSDictionary *)page document: (GSPDFDocument *)document
{
  int rotate = (int)GSPDFNumber([document get: page key: @"Rotate"], 0);
  rotate %= 360;
  if (rotate < 0)
    rotate += 360;
  return (rotate / 90) * 90;
}

- (void) fail: (NSString *)reason
{
  NSDebugLLog(@"GSPDFIcons", @"%@: %@", _drawing ? @"draw" : @"check", reason);
  if (_failure == nil)
    _failure = [reason copy];
}

- (void) reset
{
  [_failure release];
  _failure = nil;
  [_stack removeAllObjects];
  [_state release];
  _state = [[GSPDFState alloc] init];
  [_path release];
  _path = nil;
  _pendingClip = 0;
  _formDepth = 0;
  _compatibility = 0;
}

- (BOOL) checkContent: (NSArray *)operations
            resources: (NSDictionary *)resources
               reason: (NSString **)reason
{
  [self reset];
  _drawing = NO;
  _pageRect = NSMakeRect(0, 0, 1, 1);
  _scale = 1;
  [self run: operations resources: resources];
  if (reason)
    *reason = [[_failure retain] autorelease];
  return _failure == nil;
}

- (void) drawContent: (NSArray *)operations
           resources: (NSDictionary *)resources
              inRect: (NSRect)box
{
  NSGraphicsContext *ctxt = [NSGraphicsContext currentContext];
  NSAffineTransformStruct m;

  [self reset];
  _drawing = YES;
  _pageRect = box;
  /* Offscreen drawing, for soft masks and groups, happens at the device's
     resolution, and at least 288 dpi for print. */
  m = [[ctxt GSCurrentCTM] transformStruct];
  _scale = sqrt(fabs(m.m11 * m.m22 - m.m12 * m.m21));
  if (!isfinite(_scale) || _scale <= 0)
    _scale = 1;
  if (![ctxt isDrawingToScreen])
    _scale = MAX(_scale, 4);
  [ctxt saveGraphicsState];
  NSRectClip(box);
  [self run: operations resources: resources];
  [ctxt restoreGraphicsState];
}

/* Colours. */

- (NSColor *) colorIn: (GSPDFColorSpace *)space
           components: (const double *)c
                alpha: (double)alpha
{
  double rgb[3];
  if (![space rgb: rgb from: c])
    return nil;
  return [NSColor colorWithDeviceRed: rgb[0] green: rgb[1] blue: rgb[2]
                               alpha: clamp01(alpha)];
}

- (NSColor *) fillColor
{
  return [self colorIn: STATE->fillSpace components: STATE->fill alpha: STATE->fillAlpha];
}

- (NSColor *) strokeColor
{
  return [self colorIn: STATE->strokeSpace components: STATE->stroke alpha: STATE->strokeAlpha];
}

/* Offscreen drawing: a bitmap of the page box at _scale. */

- (NSBitmapImageRep *) offscreenWithTransform: (NSAffineTransform *)transform
                                     backdrop: (const double *)rgb
                                         draw: (void (^)(void))draw
{
  NSInteger width = (NSInteger)ceil(NSWidth(_pageRect) * _scale);
  NSInteger height = (NSInteger)ceil(NSHeight(_pageRect) * _scale);
  CGFloat scale = _scale;
  NSBitmapImageRep *rep;
  NSGraphicsContext *previous = [NSGraphicsContext currentContext];
  NSGraphicsContext *ctxt;
  NSAffineTransform *base = [NSAffineTransform transform];

  /* Keep bitmaps to 16 million pixels. */
  if (width * height > 16 * 1024 * 1024)
    {
      CGFloat f = sqrt(16.0 * 1024 * 1024 / ((double)width * height));
      scale *= f;
      width = (NSInteger)ceil(NSWidth(_pageRect) * scale);
      height = (NSInteger)ceil(NSHeight(_pageRect) * scale);
    }
  if (width <= 0 || height <= 0)
    return nil;
  rep = [[[NSBitmapImageRep alloc] initWithBitmapDataPlanes: NULL
    pixelsWide: width pixelsHigh: height bitsPerSample: 8 samplesPerPixel: 4
    hasAlpha: YES isPlanar: NO colorSpaceName: NSDeviceRGBColorSpace
    bytesPerRow: 0 bitsPerPixel: 32] autorelease];
  if (rep == nil)
    return nil;
  memset([rep bitmapData], 0, [rep bytesPerRow] * height);
  ctxt = [NSGraphicsContext graphicsContextWithBitmapImageRep: rep];
  if (ctxt == nil)
    return nil;
  [NSGraphicsContext setCurrentContext: ctxt];
  [ctxt saveGraphicsState];
  if (rgb != NULL)
    {
      [[NSColor colorWithDeviceRed: rgb[0] green: rgb[1] blue: rgb[2] alpha: 1] set];
      NSRectFill(NSMakeRect(0, 0, width, height));
    }
  [base scaleXBy: width / NSWidth(_pageRect) yBy: height / NSHeight(_pageRect)];
  [base translateXBy: -NSMinX(_pageRect) yBy: -NSMinY(_pageRect)];
  [base concat];
  [transform concat];
  draw();
  [ctxt restoreGraphicsState];
  [ctxt flushGraphics];
  [NSGraphicsContext setCurrentContext: previous];
  [rep setSize: _pageRect.size];
  return rep;
}

/* Draws a bitmap of the page box back into the current context. */
- (void) composite: (NSBitmapImageRep *)rep fraction: (double)fraction
{
  NSGraphicsContext *ctxt = [NSGraphicsContext currentContext];
  NSAffineTransform *inverse;

  if (rep == nil || !invertible(STATE->ctm))
    return;
  inverse = [[STATE->ctm copy] autorelease];
  [inverse invert];
  [ctxt saveGraphicsState];
  [inverse concat];
  drawBitmap(rep, _pageRect, clamp01(fraction));
  [ctxt restoreGraphicsState];
}

- (NSBitmapImageRep *) maskOf: (GSPDFSoftMask *)softMask
{
  if (softMask->mask == nil)
    {
      GSPDFStream *group = softMask->group;
      NSDictionary *d = [group dictionary];
      NSAffineTransform *t = [[softMask->ctm copy] autorelease];
      NSArray *operations = [GSPDFDocument operationsOfContent:
        [_document dataOfStream: group]];
      NSDictionary *resources = [_document get: d key: @"Resources"];
      NSRect bbox = rectOf([_document get: d key: @"BBox"], _document);
      id savedState = _state;
      NSMutableArray *savedStack = _stack;
      NSBezierPath *savedPath = _path;
      NSBitmapImageRep *rep;
      unsigned char *p;
      NSInteger x, y, w, h, row;
      double lut[256];
      int i;

      if (resources == nil)
        resources = softMask->resources;
      [t prependTransform: matrixOf([_document get: d key: @"Matrix"], _document)];
      /* The group draws in a fresh graphics state. */
      _state = [[GSPDFState alloc] init];
      [STATE->ctm release];
      STATE->ctm = [t copy];
      _stack = [NSMutableArray array];
      _path = nil;
      _formDepth++;
      rep = [self offscreenWithTransform: t
                                backdrop: softMask->luminosity ? softMask->backdrop : NULL
                                    draw: ^{
        if (!NSIsEmptyRect(bbox))
          NSRectClip(bbox);
        [self run: operations resources: resources];
      }];
      _formDepth--;
      [_state release];
      _state = savedState;
      _stack = savedStack;
      _path = savedPath;
      if (rep == nil)
        return nil;
      for (i = 0; i < 256; i++)
        {
          double v = i / 255.0, out = v;
          if (softMask->transfer != nil)
            [softMask->transfer evaluate: &v output: &out];
          lut[i] = clamp01(out);
        }
      /* The mask's value goes to alpha. */
      p = [rep bitmapData];
      w = [rep pixelsWide];
      h = [rep pixelsHigh];
      row = [rep bytesPerRow];
      for (y = 0; y < h; y++)
        for (x = 0; x < w; x++)
          {
            unsigned char *q = p + y * row + 4 * x;
            int v = softMask->luminosity
              ? (int)floor(0.30 * q[0] + 0.59 * q[1] + 0.11 * q[2] + 0.5)
              : q[3];
            q[0] = q[1] = q[2] = 0;
            q[3] = (unsigned char)floor(lut[MIN(255, MAX(0, v))] * 255 + 0.5);
          }
      softMask->mask = [rep retain];
    }
  return softMask->mask;
}

/* Paints with the soft mask and an extra alpha when there is one: the
   drawing goes to a bitmap first, which is masked and drawn back. */
- (void) paint: (void (^)(void))draw alpha: (double)alpha group: (BOOL)group
{
  GSPDFSoftMask *softMask = STATE->softMask;
  NSBitmapImageRep *content, *mask;
  unsigned char *c, *m;
  NSInteger x, y, w, h, crow, mrow;

  if (!_drawing)
    {
      draw();
      return;
    }
  if (softMask == nil && (!group || alpha >= 1))
    {
      draw();
      return;
    }
  content = [self offscreenWithTransform: STATE->ctm backdrop: NULL draw: draw];
  if (content == nil)
    return;
  if (softMask != nil && (mask = [self maskOf: softMask]) != nil
    && [mask pixelsWide] == [content pixelsWide] && [mask pixelsHigh] == [content pixelsHigh])
    {
      c = [content bitmapData];
      m = [mask bitmapData];
      w = [content pixelsWide];
      h = [content pixelsHigh];
      crow = [content bytesPerRow];
      mrow = [mask bytesPerRow];
      for (y = 0; y < h; y++)
        for (x = 0; x < w; x++)
          {
            unsigned char *q = c + y * crow + 4 * x;
            unsigned a = m[y * mrow + 4 * x + 3];
            q[0] = (unsigned char)((q[0] * a + 127) / 255);
            q[1] = (unsigned char)((q[1] * a + 127) / 255);
            q[2] = (unsigned char)((q[2] * a + 127) / 255);
            q[3] = (unsigned char)((q[3] * a + 127) / 255);
          }
    }
  [self composite: content fraction: group ? alpha : 1];
}

- (void) paint: (void (^)(void))draw
{
  [self paint: draw alpha: 1 group: NO];
}

/* Paths. */

- (NSBezierPath *) path
{
  if (_path == nil)
    _path = [[NSBezierPath alloc] init];
  return _path;
}

- (void) applyLineStyle: (NSBezierPath *)path
{
  [path setLineWidth: STATE->lineWidth];
  [path setLineCapStyle: STATE->cap == 1 ? NSRoundLineCapStyle
    : STATE->cap == 2 ? NSSquareLineCapStyle : NSButtLineCapStyle];
  [path setLineJoinStyle: STATE->join == 1 ? NSRoundLineJoinStyle
    : STATE->join == 2 ? NSBevelLineJoinStyle : NSMiterLineJoinStyle];
  [path setMiterLimit: MAX(1, STATE->miter)];
  if ([STATE->dash count] > 0)
    {
      NSUInteger i, n = MIN([STATE->dash count], 64);
      CGFloat pattern[64];
      BOOL allZero = YES;
      for (i = 0; i < n; i++)
        {
          pattern[i] = GSPDFNumber([_document resolve: [STATE->dash objectAtIndex: i]], 0);
          if (pattern[i] < 0)
            pattern[i] = 0;
          if (pattern[i] > 0)
            allZero = NO;
        }
      if (!allZero)
        [path setLineDash: pattern count: n phase: STATE->dashPhase];
    }
}

- (void) fillPath: (NSBezierPath *)path evenOdd: (BOOL)evenOdd
{
  NSBezierPath *p;
  NSColor *color;

  if (STATE->fillPattern != nil)
    {
      [self fillPath: path withPattern: STATE->fillPattern evenOdd: evenOdd];
      return;
    }
  if (!_drawing || (color = [self fillColor]) == nil || [path isEmpty])
    return;
  p = [[path copy] autorelease];
  [p setWindingRule: evenOdd ? NSEvenOddWindingRule : NSNonZeroWindingRule];
  [self paint: ^{
    [color set];
    [p fill];
  }];
}

- (void) strokePath: (NSBezierPath *)path
{
  NSBezierPath *p;
  NSColor *color;

  if (STATE->strokePattern != nil)
    {
      [self fail: @"stroke with a pattern"];
      return;
    }
  if (!_drawing || (color = [self strokeColor]) == nil || [path isEmpty])
    return;
  p = [[path copy] autorelease];
  [self applyLineStyle: p];
  [self paint: ^{
    [color set];
    [p stroke];
  }];
}

- (void) endPath
{
  if (_pendingClip && _drawing && _path != nil)
    {
      NSBezierPath *clip = [[_path copy] autorelease];
      [clip setWindingRule: _pendingClip == 2 ? NSEvenOddWindingRule : NSNonZeroWindingRule];
      if ([clip isEmpty])
        NSRectClip(NSZeroRect);
      else
        [clip addClip];
    }
  _pendingClip = 0;
  [_path release];
  _path = nil;
}

/* Shadings. */

- (GSPDFFunction *) functionOf: (NSDictionary *)shading
{
  id f = [_document get: shading key: @"Function"];
  return f == nil ? nil : [GSPDFFunction functionWithObject: f document: _document];
}

/* An NSGradient for a shading's function over its domain, or nil. */
- (NSGradient *) gradientOf: (NSDictionary *)shading
                      space: (GSPDFColorSpace *)space
                      alpha: (double)alpha
{
  GSPDFFunction *function = [self functionOf: shading];
  NSArray *domainArray = [_document get: shading key: @"Domain"];
  double t0 = 0, t1 = 1;
  NSMutableArray *colors = [NSMutableArray array];
  CGFloat locations[258];
  NSUInteger count = 0, i, steps = 256;

  if (function == nil || [function outputs] < space->components || function->inputs != 1)
    return nil;
  if ([domainArray isKindOfClass: [NSArray class]] && [domainArray count] >= 2)
    {
      t0 = GSPDFNumber([_document resolve: [domainArray objectAtIndex: 0]], 0);
      t1 = GSPDFNumber([_document resolve: [domainArray objectAtIndex: 1]], 1);
    }
  /* An exponential function with N = 1 is linear: its two ends say all. */
  if ([function isKindOfClass: NSClassFromString(@"GSPDFExponentialFunction")]
    && GSPDFNumber([_document get: [_document get: shading key: @"Function"] key: @"N"], 0) == 1)
    steps = 1;
  for (i = 0; i <= steps; i++)
    {
      double t = t0 + (t1 - t0) * i / steps, out[GSPDF_MAX_COMPONENTS];
      NSColor *color;
      [function evaluate: &t output: out];
      color = [self colorIn: space components: out alpha: alpha];
      if (color == nil)
        color = [NSColor colorWithDeviceRed: 0 green: 0 blue: 0 alpha: 0];
      [colors addObject: color];
      locations[count++] = (CGFloat)i / steps;
    }
  return [[[NSGradient alloc] initWithColors: colors atLocations: locations
    colorSpace: [NSColorSpace deviceRGBColorSpace]] autorelease];
}

static void convexHull(NSPoint *points, NSUInteger n, NSBezierPath *path)
{
  /* Monotone chain. */
  NSPoint hull[600];
  NSUInteger i, k = 0, t;

  for (i = 1; i < n; i++)
    {
      NSPoint p = points[i];
      NSInteger j = (NSInteger)i - 1;
      while (j >= 0 && (points[j].x > p.x || (points[j].x == p.x && points[j].y > p.y)))
        {
          points[j + 1] = points[j];
          j--;
        }
      points[j + 1] = p;
    }
#define CROSS(o, a, b) (((a).x - (o).x) * ((b).y - (o).y) - ((a).y - (o).y) * ((b).x - (o).x))
  for (i = 0; i < n; i++)
    {
      while (k >= 2 && CROSS(hull[k - 2], hull[k - 1], points[i]) <= 0)
        k--;
      hull[k++] = points[i];
    }
  for (i = n - 1, t = k + 1; i-- > 0;)
    {
      while (k >= t && CROSS(hull[k - 2], hull[k - 1], points[i]) <= 0)
        k--;
      hull[k++] = points[i];
    }
#undef CROSS
  if (k < 3)
    return;
  [path moveToPoint: hull[0]];
  for (i = 1; i + 1 < k; i++)
    [path lineToPoint: hull[i]];
  [path closePath];
}

/* Paints a shading in the current clip, in the current user space. */
- (void) paintShading: (id)object alpha: (double)alpha
{
  NSDictionary *shading = [_document resolve: object];
  NSDictionary *d;
  GSPDFColorSpace *space;
  int type;
  NSArray *coords, *extend;
  double c[6] = {0, 0, 0, 0, 0, 0}, c0x, c0y, c2, c3, c4, c5;
  BOOL extendStart = NO, extendEnd = NO;
  NSGradient *gradient;
  NSRect bbox;
  NSUInteger i, need;

  if ([shading isKindOfClass: [GSPDFStream class]])
    shading = [(GSPDFStream *)shading dictionary];
  d = shading;
  if (![d isKindOfClass: [NSDictionary class]])
    {
      [self fail: @"missing shading"];
      return;
    }
  type = (int)GSPDFNumber([_document get: d key: @"ShadingType"], 0);
  if (type != 2 && type != 3)
    {
      [self fail: [NSString stringWithFormat: @"shading type %d", type]];
      return;
    }
  space = [GSPDFColorSpace spaceWithObject: [d objectForKey: @"ColorSpace"]
                                 resources: nil document: _document depth: 0];
  if (space == nil || space->kind == CSPattern)
    {
      [self fail: @"shading colour space"];
      return;
    }
  coords = [_document get: d key: @"Coords"];
  need = type == 2 ? 4 : 6;
  if (![coords isKindOfClass: [NSArray class]] || [coords count] < need)
    {
      [self fail: @"shading coordinates"];
      return;
    }
  for (i = 0; i < need; i++)
    c[i] = GSPDFNumber([_document resolve: [coords objectAtIndex: i]], 0);
  extend = [_document get: d key: @"Extend"];
  if ([extend isKindOfClass: [NSArray class]] && [extend count] >= 2)
    {
      extendStart = [[_document resolve: [extend objectAtIndex: 0]] boolValue];
      extendEnd = [[_document resolve: [extend objectAtIndex: 1]] boolValue];
    }
  gradient = [self gradientOf: d space: space alpha: alpha];
  if (gradient == nil)
    {
      [self fail: @"shading function"];
      return;
    }
  if (!_drawing)
    return;
  bbox = rectOf([_document get: d key: @"BBox"], _document);
  c0x = c[0]; c0y = c[1]; c2 = c[2]; c3 = c[3]; c4 = c[4]; c5 = c[5];
  [self paint: ^{
    NSGraphicsContext *ctxt = [NSGraphicsContext currentContext];
    NSGradientDrawingOptions options = (extendStart ? NSGradientDrawsBeforeStartingLocation : 0)
      | (extendEnd ? NSGradientDrawsAfterEndingLocation : 0);
    [ctxt saveGraphicsState];
    if (!NSIsEmptyRect(bbox))
      NSRectClip(bbox);
    if (type == 2)
      {
        NSPoint p0 = NSMakePoint(c0x, c0y), p1 = NSMakePoint(c2, c3);
        if (!extendStart || !extendEnd)
          {
            /* Backends may extend anyway: clip to where the axis runs. */
            double dx = p1.x - p0.x, dy = p1.y - p0.y, len = hypot(dx, dy), big = 1e5;
            NSBezierPath *strip = [NSBezierPath bezierPath];
            if (len > 0)
              {
                double ux = dx / len, uy = dy / len;
                NSPoint a = extendStart ? NSMakePoint(p0.x - ux * big, p0.y - uy * big) : p0;
                NSPoint b = extendEnd ? NSMakePoint(p1.x + ux * big, p1.y + uy * big) : p1;
                [strip moveToPoint: NSMakePoint(a.x - uy * big, a.y + ux * big)];
                [strip lineToPoint: NSMakePoint(b.x - uy * big, b.y + ux * big)];
                [strip lineToPoint: NSMakePoint(b.x + uy * big, b.y - ux * big)];
                [strip lineToPoint: NSMakePoint(a.x + uy * big, a.y - ux * big)];
                [strip closePath];
                [strip addClip];
              }
          }
        [gradient drawFromPoint: p0 toPoint: p1 options: options];
      }
    else
      {
        NSPoint c0 = NSMakePoint(c0x, c0y), c1 = NSMakePoint(c3, c4);
        double r0 = MAX(0, c2), r1 = MAX(0, c5);
        double distance = hypot(c1.x - c0.x, c1.y - c0.y);
        BOOL inside = distance + r0 <= r1;
        if (!extendEnd)
          {
            /* The circles between the two cover their convex hull. */
            NSPoint points[256];
            NSBezierPath *hull = [NSBezierPath bezierPath];
            int k;
            for (k = 0; k < 128; k++)
              {
                double a = 2 * M_PI * k / 128;
                points[k] = NSMakePoint(c0.x + r0 * cos(a), c0.y + r0 * sin(a));
                points[128 + k] = NSMakePoint(c1.x + r1 * cos(a), c1.y + r1 * sin(a));
              }
            convexHull(points, 256, hull);
            if (!extendStart && inside && r0 > 0)
              {
                [hull appendBezierPathWithOvalInRect:
                  NSMakeRect(c0.x - r0, c0.y - r0, 2 * r0, 2 * r0)];
                [hull setWindingRule: NSEvenOddWindingRule];
              }
            if (![hull isEmpty])
              [hull addClip];
          }
        else if (!extendStart && inside && r0 > 0)
          {
            NSBezierPath *outside = [NSBezierPath bezierPathWithRect:
              NSMakeRect(-1e5, -1e5, 2e5, 2e5)];
            [outside appendBezierPathWithOvalInRect:
              NSMakeRect(c0.x - r0, c0.y - r0, 2 * r0, 2 * r0)];
            [outside setWindingRule: NSEvenOddWindingRule];
            [outside addClip];
          }
        [gradient drawFromCenter: c0 radius: r0 toCenter: c1 radius: r1 options: options];
      }
    [ctxt restoreGraphicsState];
  }];
}

- (void) fillPath: (NSBezierPath *)path withPattern: (id)pattern evenOdd: (BOOL)evenOdd
{
  NSDictionary *d = [pattern isKindOfClass: [GSPDFStream class]]
    ? [(GSPDFStream *)pattern dictionary] : pattern;
  NSAffineTransform *matrix, *inverse, *savedCTM;
  NSBezierPath *p;

  if ((int)GSPDFNumber([_document get: d key: @"PatternType"], 0) != 2)
    {
      [self fail: @"tiling pattern"];
      return;
    }
  if (!_drawing)
    {
      [self paintShading: [d objectForKey: @"Shading"] alpha: 1];
      return;
    }
  if ([path isEmpty] || !invertible(STATE->ctm))
    return;
  /* The pattern's matrix maps pattern space to the page's default space;
     the shading draws in pattern space. */
  matrix = matrixOf([_document get: d key: @"Matrix"], _document);
  inverse = [[STATE->ctm copy] autorelease];
  [inverse invert];
  p = [[path copy] autorelease];
  [p setWindingRule: evenOdd ? NSEvenOddWindingRule : NSNonZeroWindingRule];
  savedCTM = [STATE->ctm retain];
  [[NSGraphicsContext currentContext] saveGraphicsState];
  [p addClip];
  [inverse concat];
  [matrix concat];
  STATE->ctm = [matrix copy];
  [self paintShading: [d objectForKey: @"Shading"] alpha: STATE->fillAlpha];
  [STATE->ctm release];
  STATE->ctm = savedCTM;
  [[NSGraphicsContext currentContext] restoreGraphicsState];
}

/* Images. */

static double sampleAt(const unsigned char *b, NSUInteger length, NSUInteger index, int bpc)
{
  unsigned long long bit = (unsigned long long)index * bpc;
  NSUInteger byte = (NSUInteger)(bit / 8);
  if (bpc == 8)
    return byte < length ? b[byte] : 0;
  if (bpc == 16)
    return byte + 1 < length ? (b[byte] << 8 | b[byte + 1]) : 0;
  if (byte >= length)
    return 0;
  return (b[byte] >> (8 - bpc - (int)(bit % 8))) & ((1 << bpc) - 1);
}

/* An image's pixels as premultiplied RGBA, row 0 at the top. With mask,
   samples are a stencil painted in color. */
- (NSBitmapImageRep *) imageOf: (GSPDFStream *)stream
                    dictionary: (NSDictionary *)d
                          data: (NSData *)inlineData
                     resources: (NSDictionary *)resources
{
  NSInteger width = (NSInteger)GSPDFNumber([_document get: d key: @"Width"], 0);
  NSInteger height = (NSInteger)GSPDFNumber([_document get: d key: @"Height"], 0);
  BOOL stencil = [[_document get: d key: @"ImageMask"] boolValue];
  int bpc = stencil ? 1 : (int)GSPDFNumber([_document get: d key: @"BitsPerComponent"], 8);
  GSPDFColorSpace *space = nil;
  NSArray *decodeArray = [_document get: d key: @"Decode"];
  double decode[2 * GSPDF_MAX_COMPONENTS];
  NSData *data;
  BOOL jpeg = NO;
  NSBitmapImageRep *rep, *jpegRep = nil;
  NSBitmapImageRep *alphaRep = nil;
  unsigned char *out;
  const unsigned char *in;
  NSUInteger n, i, length, maxValue;
  NSInteger x, y, row;
  id maskObject, smaskObject;
  NSArray *colorKey = nil;
  NSColor *color = [self fillColor];
  double fillRGB[3] = {0, 0, 0};

  if (width <= 0 || height <= 0 || width * height > 16 * 1024 * 1024)
    {
      [self fail: @"image size"];
      return nil;
    }
  if (stream != nil)
    data = [_document dataOfStream: stream isJPEG: &jpeg];
  else
    {
      /* An inline image: decode its filters through a stream object. */
      GSPDFStream *s = [[[GSPDFStream alloc] initWithDictionary: d data: inlineData] autorelease];
      data = [_document dataOfStream: s isJPEG: &jpeg];
    }
  if (data == nil)
    {
      [self fail: @"image filter"];
      return nil;
    }
  if (!stencil)
    {
      id csObject = [d objectForKey: @"ColorSpace"];
      if (csObject == nil && !jpeg)
        {
          [self fail: @"image without colour space"];
          return nil;
        }
      if (csObject != nil)
        {
          space = [GSPDFColorSpace spaceWithObject: csObject resources: resources
                                          document: _document depth: 0];
          if (space == nil || space->kind == CSPattern)
            {
              [self fail: @"image colour space"];
              return nil;
            }
        }
    }
  if (jpeg)
    {
      jpegRep = [NSBitmapImageRep imageRepWithData: data];
      if (jpegRep == nil)
        {
          [self fail: @"JPEG image"];
          return nil;
        }
      width = [jpegRep pixelsWide];
      height = [jpegRep pixelsHigh];
    }
  else if (bpc != 1 && bpc != 2 && bpc != 4 && bpc != 8 && bpc != 16)
    {
      [self fail: @"image bits per component"];
      return nil;
    }
  n = stencil ? 1 : (space != nil ? space->components : 3);
  maxValue = (1u << bpc) - 1;
  for (i = 0; i < n; i++)
    {
      if (space != nil && space->kind == CSIndexed)
        {
          decode[2 * i] = 0;
          decode[2 * i + 1] = maxValue;
        }
      else if (space != nil && space->kind == CSLab)
        {
          decode[2 * i] = i == 0 ? 0 : space->labRange[2 * (i - 1)];
          decode[2 * i + 1] = i == 0 ? 100 : space->labRange[2 * (i - 1) + 1];
        }
      else
        {
          decode[2 * i] = 0;
          decode[2 * i + 1] = 1;
        }
    }
  if ([decodeArray isKindOfClass: [NSArray class]] && [decodeArray count] >= 2 * n)
    for (i = 0; i < 2 * n; i++)
      decode[i] = GSPDFNumber([_document resolve: [decodeArray objectAtIndex: i]], decode[i]);
  length = [data length];
  /* Rows are padded to whole bytes. */
  if (!jpeg && length < (((NSUInteger)width * n * bpc + 7) / 8) * height)
    {
      [self fail: @"image data too short"];
      return nil;
    }
  smaskObject = [_document get: d key: @"SMask"];
  maskObject = [_document get: d key: @"Mask"];
  if ([maskObject isKindOfClass: [NSArray class]])
    colorKey = maskObject;
  if ([smaskObject isKindOfClass: [GSPDFStream class]])
    {
      NSDictionary *md = [(GSPDFStream *)smaskObject dictionary];
      NSMutableDictionary *gray = [[md mutableCopy] autorelease];
      [gray setObject: [GSPDFName nameWithString: @"DeviceGray"] forKey: @"ColorSpace"];
      [gray removeObjectForKey: @"SMask"];
      [gray removeObjectForKey: @"Mask"];
      alphaRep = [self imageOf: [[[GSPDFStream alloc] initWithDictionary: gray
        data: [(GSPDFStream *)smaskObject rawData]] autorelease]
                    dictionary: gray data: nil resources: resources];
      if (alphaRep == nil)
        return nil;
    }
  else if ([maskObject isKindOfClass: [GSPDFStream class]])
    {
      NSDictionary *md = [(GSPDFStream *)maskObject dictionary];
      NSMutableDictionary *gray = [[md mutableCopy] autorelease];
      NSArray *maskDecode = [_document get: md key: @"Decode"];
      BOOL inverted = [maskDecode isKindOfClass: [NSArray class]] && [maskDecode count] >= 1
        && GSPDFNumber([maskDecode objectAtIndex: 0], 0) == 1;
      /* Explicit masking: mask samples of 1 mask the image out. */
      [gray removeObjectForKey: @"ImageMask"];
      [gray setObject: [GSPDFName nameWithString: @"DeviceGray"] forKey: @"ColorSpace"];
      [gray setObject: [NSNumber numberWithInt: 1] forKey: @"BitsPerComponent"];
      [gray setObject: inverted
        ? [NSArray arrayWithObjects: [NSNumber numberWithInt: 0], [NSNumber numberWithInt: 1], nil]
        : [NSArray arrayWithObjects: [NSNumber numberWithInt: 1], [NSNumber numberWithInt: 0], nil]
               forKey: @"Decode"];
      alphaRep = [self imageOf: [[[GSPDFStream alloc] initWithDictionary: gray
        data: [(GSPDFStream *)maskObject rawData]] autorelease]
                    dictionary: gray data: nil resources: resources];
      if (alphaRep == nil)
        return nil;
    }
  if (!_drawing)
    return nil;
  if (stencil && color == nil)
    return nil;
  if (stencil)
    {
      color = [color colorUsingColorSpaceName: NSDeviceRGBColorSpace];
      fillRGB[0] = [color redComponent];
      fillRGB[1] = [color greenComponent];
      fillRGB[2] = [color blueComponent];
    }
  rep = [[[NSBitmapImageRep alloc] initWithBitmapDataPlanes: NULL
    pixelsWide: width pixelsHigh: height bitsPerSample: 8 samplesPerPixel: 4
    hasAlpha: YES isPlanar: NO colorSpaceName: NSDeviceRGBColorSpace
    bytesPerRow: 0 bitsPerPixel: 32] autorelease];
  out = [rep bitmapData];
  row = [rep bytesPerRow];
  in = [data bytes];
  if (jpeg)
    {
      for (y = 0; y < height; y++)
        for (x = 0; x < width; x++)
          {
            NSColor *pixel = [[jpegRep colorAtX: x y: y]
              colorUsingColorSpaceName: NSDeviceRGBColorSpace];
            unsigned char *q = out + y * row + 4 * x;
            q[0] = (unsigned char)floor(clamp01([pixel redComponent]) * 255 + 0.5);
            q[1] = (unsigned char)floor(clamp01([pixel greenComponent]) * 255 + 0.5);
            q[2] = (unsigned char)floor(clamp01([pixel blueComponent]) * 255 + 0.5);
            q[3] = 255;
          }
    }
  else
    {
      NSUInteger rowBytes = ((NSUInteger)width * n * bpc + 7) / 8;
      for (y = 0; y < height; y++)
        {
          const unsigned char *line = in + y * rowBytes;
          for (x = 0; x < width; x++)
            {
              double c[GSPDF_MAX_COMPONENTS], rgb[3];
              unsigned char *q = out + y * row + 4 * x;
              double alpha = 1;
              BOOL keyed = colorKey != nil;
              for (i = 0; i < n; i++)
                {
                  double raw = sampleAt(line, length - MIN(length, y * rowBytes),
                    x * n + i, bpc);
                  if (keyed && 2 * i + 1 < [colorKey count])
                    {
                      double lo = GSPDFNumber([colorKey objectAtIndex: 2 * i], 0);
                      double hi = GSPDFNumber([colorKey objectAtIndex: 2 * i + 1], 0);
                      if (raw < lo || raw > hi)
                        keyed = NO;
                    }
                  c[i] = decode[2 * i] + raw * (decode[2 * i + 1] - decode[2 * i]) / maxValue;
                }
              if (keyed)
                alpha = 0;
              if (stencil)
                {
                  /* Decoded 0 paints, 1 leaves the page alone. */
                  alpha = c[0] < 0.5 ? 1 : 0;
                  rgb[0] = fillRGB[0];
                  rgb[1] = fillRGB[1];
                  rgb[2] = fillRGB[2];
                }
              else if (![space rgb: rgb from: c])
                alpha = 0;
              q[0] = (unsigned char)floor(clamp01(rgb[0]) * 255 + 0.5);
              q[1] = (unsigned char)floor(clamp01(rgb[1]) * 255 + 0.5);
              q[2] = (unsigned char)floor(clamp01(rgb[2]) * 255 + 0.5);
              q[3] = (unsigned char)floor(alpha * 255 + 0.5);
            }
        }
    }
  if (alphaRep != nil)
    {
      /* The mask's gray is the alpha; it may have another size. */
      unsigned char *a = [alphaRep bitmapData];
      NSInteger aw = [alphaRep pixelsWide], ah = [alphaRep pixelsHigh];
      NSInteger arow = [alphaRep bytesPerRow];
      for (y = 0; y < height; y++)
        for (x = 0; x < width; x++)
          {
            NSInteger ax = MIN(aw - 1, x * aw / width), ay = MIN(ah - 1, y * ah / height);
            unsigned char *q = out + y * row + 4 * x;
            q[3] = (unsigned char)((q[3] * a[ay * arow + 4 * ax] + 127) / 255);
          }
    }
  for (y = 0; y < height; y++)
    for (x = 0; x < width; x++)
      {
        unsigned char *q = out + y * row + 4 * x;
        unsigned alpha = q[3];
        q[0] = (unsigned char)((q[0] * alpha + 127) / 255);
        q[1] = (unsigned char)((q[1] * alpha + 127) / 255);
        q[2] = (unsigned char)((q[2] * alpha + 127) / 255);
      }
  return rep;
}

- (void) drawImage: (GSPDFStream *)stream
        dictionary: (NSDictionary *)d
              data: (NSData *)inlineData
         resources: (NSDictionary *)resources
{
  GSPDFBitmap *bitmap;
  BOOL stencil = [[_document get: d key: @"ImageMask"] boolValue];
  NSValue *key = stream != nil && !stencil ? [NSValue valueWithNonretainedObject: stream] : nil;
  double alpha = STATE->fillAlpha;

  bitmap = key != nil ? [_images objectForKey: key] : nil;
  if (bitmap == nil)
    {
      NSBitmapImageRep *rep = [self imageOf: stream dictionary: d data: inlineData
                                  resources: resources];
      if (rep == nil)
        return;
      bitmap = [[[GSPDFBitmap alloc] initWithRep: rep] autorelease];
      if (key != nil)
        [_images setObject: bitmap forKey: key];
    }
  if (!_drawing)
    return;
  [self paint: ^{
    [bitmap drawInRect: NSMakeRect(0, 0, 1, 1) fraction: alpha];
  }];
}

/* Form XObjects. */

- (void) drawForm: (GSPDFStream *)form resources: (NSDictionary *)parentResources
{
  NSDictionary *d = [form dictionary];
  NSData *data = [_document dataOfStream: form];
  NSArray *operations;
  NSDictionary *resources = [_document get: d key: @"Resources"];
  NSAffineTransform *matrix = matrixOf([_document get: d key: @"Matrix"], _document);
  NSRect bbox = rectOf([_document get: d key: @"BBox"], _document);
  BOOL group = [[_document get: d key: @"Group"] isKindOfClass: [NSDictionary class]];
  double alpha = STATE->fillAlpha;
  void (^run)(void);

  if (data == nil)
    {
      [self fail: @"form filter"];
      return;
    }
  if (_formDepth > 16)
    {
      [self fail: @"forms nested too deep"];
      return;
    }
  if (resources == nil)
    resources = parentResources;
  operations = [GSPDFDocument operationsOfContent: data];
  run = ^{
    NSGraphicsContext *ctxt = [NSGraphicsContext currentContext];
    GSPDFState *saved = [_state retain];
    GSPDFState *inner = [STATE copy];
    NSMutableArray *savedStack = _stack;
    NSBezierPath *savedPath = _path;
    [_state release];
    _state = inner;
    if (group)
      {
        /* A transparency group starts with alpha 1 and no soft mask; the
           group as a whole gets them. */
        inner->fillAlpha = inner->strokeAlpha = 1;
        [inner->softMask release];
        inner->softMask = nil;
      }
    [inner->ctm prependTransform: matrix];
    _stack = [NSMutableArray array];
    _path = nil;
    _formDepth++;
    if (_drawing)
      {
        [ctxt saveGraphicsState];
        [matrix concat];
        if (!NSIsEmptyRect(bbox))
          NSRectClip(bbox);
      }
    [self run: operations resources: resources];
    if (_drawing)
      [ctxt restoreGraphicsState];
    _formDepth--;
    [_path release];
    _path = savedPath;
    _stack = savedStack;
    [_state release];
    _state = saved;
  };
  if (group && _drawing)
    [self paint: run alpha: alpha group: YES];
  else if (_drawing)
    [self paint: run];
  else
    run();
}

/* The interpreter. */

static double num(NSArray *operands, NSUInteger i)
{
  return i < [operands count] ? GSPDFNumber([operands objectAtIndex: i], 0) : 0;
}

- (void) setColor: (NSArray *)operands stroke: (BOOL)stroke resources: (NSDictionary *)resources
{
  GSPDFColorSpace *space = stroke ? STATE->strokeSpace : STATE->fillSpace;
  double *c = stroke ? STATE->stroke : STATE->fill;
  NSUInteger i, count = [operands count];
  NSString *patternName = count > 0 ? GSPDFNameString([operands lastObject]) : nil;

  if (patternName != nil)
    {
      id pattern = [_document get: [_document get: resources key: @"Pattern"] key: patternName];
      if (pattern == nil)
        {
          [self fail: @"missing pattern"];
          return;
        }
      if (stroke)
        ASSIGN(STATE->strokePattern, pattern);
      else
        ASSIGN(STATE->fillPattern, pattern);
      if ((int)GSPDFNumber([_document get: pattern key: @"PatternType"], 0) != 2)
        [self fail: @"tiling pattern"];
      return;
    }
  for (i = 0; i < count && i < space->components; i++)
    c[i] = GSPDFNumber([operands objectAtIndex: i], 0);
}

- (void) setSpace: (id)name stroke: (BOOL)stroke resources: (NSDictionary *)resources
{
  GSPDFColorSpace *space = [GSPDFColorSpace spaceWithObject: name resources: resources
                                                    document: _document depth: 0];
  if (space == nil)
    {
      [self fail: [NSString stringWithFormat: @"colour space %@", name]];
      space = [GSPDFColorSpace gray];
    }
  if (stroke)
    {
      ASSIGN(STATE->strokeSpace, space);
      [space initialComponents: STATE->stroke];
      DESTROY(STATE->strokePattern);
    }
  else
    {
      ASSIGN(STATE->fillSpace, space);
      [space initialComponents: STATE->fill];
      DESTROY(STATE->fillPattern);
    }
}

- (void) setDevice: (GSPDFColorSpace *)space
          operands: (NSArray *)operands
            stroke: (BOOL)stroke
{
  NSUInteger i;
  if (stroke)
    {
      ASSIGN(STATE->strokeSpace, space);
      DESTROY(STATE->strokePattern);
    }
  else
    {
      ASSIGN(STATE->fillSpace, space);
      DESTROY(STATE->fillPattern);
    }
  for (i = 0; i < space->components; i++)
    (stroke ? STATE->stroke : STATE->fill)[i] = num(operands, i);
}

- (void) setExtGState: (NSString *)name resources: (NSDictionary *)resources
{
  NSDictionary *gs = [_document get: [_document get: resources key: @"ExtGState"] key: name];
  id value;

  if (![gs isKindOfClass: [NSDictionary class]])
    {
      [self fail: [NSString stringWithFormat: @"missing graphics state %@", name]];
      return;
    }
  if ((value = [_document get: gs key: @"LW"]) != nil)
    STATE->lineWidth = GSPDFNumber(value, 1);
  if ((value = [_document get: gs key: @"LC"]) != nil)
    STATE->cap = (int)GSPDFNumber(value, 0);
  if ((value = [_document get: gs key: @"LJ"]) != nil)
    STATE->join = (int)GSPDFNumber(value, 0);
  if ((value = [_document get: gs key: @"ML"]) != nil)
    STATE->miter = GSPDFNumber(value, 10);
  if ((value = [_document get: gs key: @"D"]) != nil
    && [value isKindOfClass: [NSArray class]] && [value count] >= 2)
    {
      ASSIGN(STATE->dash, [_document resolve: [value objectAtIndex: 0]]);
      STATE->dashPhase = GSPDFNumber([_document resolve: [value objectAtIndex: 1]], 0);
    }
  if ((value = [_document get: gs key: @"ca"]) != nil)
    STATE->fillAlpha = clamp01(GSPDFNumber(value, 1));
  if ((value = [_document get: gs key: @"CA"]) != nil)
    STATE->strokeAlpha = clamp01(GSPDFNumber(value, 1));
  if ((value = [_document get: gs key: @"SMask"]) != nil)
    {
      if (GSPDFIsName(value, @"None") || ![value isKindOfClass: [NSDictionary class]])
        DESTROY(STATE->softMask);
      else
        {
          GSPDFSoftMask *mask = [[[GSPDFSoftMask alloc] init] autorelease];
          GSPDFStream *group = [_document get: value key: @"G"];
          NSString *subtype = GSPDFNameString([_document get: value key: @"S"]);
          NSArray *bc = [_document get: value key: @"BC"];
          id tr = [_document get: value key: @"TR"];
          if (![group isKindOfClass: [GSPDFStream class]])
            {
              [self fail: @"soft mask without group"];
              return;
            }
          mask->group = [group retain];
          mask->ctm = [STATE->ctm copy];
          mask->luminosity = ![subtype isEqualToString: @"Alpha"];
          mask->resources = [resources retain];
          if (tr != nil && !GSPDFIsName(tr, @"Identity"))
            {
              mask->transfer = [[GSPDFFunction functionWithObject: tr document: _document] retain];
              if (mask->transfer == nil)
                {
                  [self fail: @"soft mask transfer function"];
                  return;
                }
            }
          if ([bc isKindOfClass: [NSArray class]] && [bc count] > 0)
            {
              NSDictionary *groupDict = [_document get: [group dictionary] key: @"Group"];
              GSPDFColorSpace *cs = [GSPDFColorSpace spaceWithObject:
                [groupDict objectForKey: @"CS"] resources: resources document: _document depth: 0];
              double c[GSPDF_MAX_COMPONENTS];
              NSUInteger i;
              if (cs == nil)
                cs = [bc count] >= 4 ? [GSPDFColorSpace cmyk]
                  : [bc count] >= 3 ? [GSPDFColorSpace rgb] : [GSPDFColorSpace gray];
              for (i = 0; i < cs->components; i++)
                c[i] = i < [bc count] ? GSPDFNumber([_document resolve: [bc objectAtIndex: i]], 0) : 0;
              [cs rgb: mask->backdrop from: c];
            }
          ASSIGN(STATE->softMask, mask);
        }
    }
  if ((value = [_document get: gs key: @"Font"]) != nil)
    [self fail: @"text"];
}

- (void) run: (NSArray *)operations resources: (NSDictionary *)resources
{
  NSGraphicsContext *ctxt = [NSGraphicsContext currentContext];
  NSUInteger stackBase = [_stack count];

  for (GSPDFOperation *operation in operations)
    {
      NSString *op = operation->op;
      NSArray *a = operation->operands;
      unichar c0;
      NSUInteger len = [op length];

      if (_failure != nil)
        break;
      if (len == 0)
        continue;
      NSDebugLLog(@"GSPDFIcons", @"%@ %@", a, op);
      c0 = [op characterAtIndex: 0];
      /* Path construction. */
      if (len == 1 && c0 == 'm')
        [[self path] moveToPoint: NSMakePoint(num(a, 0), num(a, 1))];
      else if (len == 1 && c0 == 'l')
        {
          if ([[self path] isEmpty])
            [[self path] moveToPoint: NSMakePoint(num(a, 0), num(a, 1))];
          else
            [[self path] lineToPoint: NSMakePoint(num(a, 0), num(a, 1))];
        }
      else if (len == 1 && (c0 == 'c' || c0 == 'v' || c0 == 'y'))
        {
          NSBezierPath *p = [self path];
          NSPoint current, c1, c2, end;
          if ([p isEmpty])
            continue;
          current = [p currentPoint];
          if (c0 == 'c')
            {
              c1 = NSMakePoint(num(a, 0), num(a, 1));
              c2 = NSMakePoint(num(a, 2), num(a, 3));
              end = NSMakePoint(num(a, 4), num(a, 5));
            }
          else if (c0 == 'v')
            {
              c1 = current;
              c2 = NSMakePoint(num(a, 0), num(a, 1));
              end = NSMakePoint(num(a, 2), num(a, 3));
            }
          else
            {
              c1 = NSMakePoint(num(a, 0), num(a, 1));
              c2 = end = NSMakePoint(num(a, 2), num(a, 3));
            }
          [p curveToPoint: end controlPoint1: c1 controlPoint2: c2];
        }
      else if (len == 1 && c0 == 'h')
        {
          if (![[self path] isEmpty])
            [[self path] closePath];
        }
      else if ([op isEqualToString: @"re"])
        {
          double x = num(a, 0), y = num(a, 1), w = num(a, 2), h = num(a, 3);
          NSBezierPath *p = [self path];
          [p moveToPoint: NSMakePoint(x, y)];
          [p lineToPoint: NSMakePoint(x + w, y)];
          [p lineToPoint: NSMakePoint(x + w, y + h)];
          [p lineToPoint: NSMakePoint(x, y + h)];
          [p closePath];
        }
      /* Painting. */
      else if ((len == 1 && (c0 == 'f' || c0 == 'F')) || [op isEqualToString: @"f*"])
        {
          [self fillPath: [self path] evenOdd: len == 2];
          [self endPath];
        }
      else if (len == 1 && (c0 == 'S' || c0 == 's'))
        {
          if (c0 == 's' && ![[self path] isEmpty])
            [[self path] closePath];
          [self strokePath: [self path]];
          [self endPath];
        }
      else if ((len == 1 || (len == 2 && [op characterAtIndex: 1] == '*'))
        && (c0 == 'B' || c0 == 'b'))
        {
          if (c0 == 'b' && ![[self path] isEmpty])
            [[self path] closePath];
          [self fillPath: [self path] evenOdd: len == 2];
          [self strokePath: [self path]];
          [self endPath];
        }
      else if (len == 1 && c0 == 'n')
        [self endPath];
      else if (len == 1 && c0 == 'W')
        _pendingClip = 1;
      else if ([op isEqualToString: @"W*"])
        _pendingClip = 2;
      /* Graphics state. */
      else if (len == 1 && c0 == 'q')
        {
          GSPDFState *copy = [STATE copy];
          [_stack addObject: _state];
          [_state release];
          _state = copy;
          if (_drawing)
            [ctxt saveGraphicsState];
        }
      else if (len == 1 && c0 == 'Q')
        {
          if ([_stack count] > stackBase)
            {
              [_state release];
              _state = [[_stack lastObject] retain];
              [_stack removeLastObject];
              if (_drawing)
                [ctxt restoreGraphicsState];
            }
        }
      else if ([op isEqualToString: @"cm"])
        {
          NSAffineTransform *t = matrixOf(a, _document);
          [STATE->ctm prependTransform: t];
          if (_drawing)
            [t concat];
        }
      else if (len == 1 && c0 == 'w')
        STATE->lineWidth = num(a, 0);
      else if (len == 1 && c0 == 'J')
        STATE->cap = (int)num(a, 0);
      else if (len == 1 && c0 == 'j')
        STATE->join = (int)num(a, 0);
      else if (len == 1 && c0 == 'M')
        STATE->miter = num(a, 0);
      else if (len == 1 && c0 == 'd')
        {
          id pattern = [a count] > 0 ? [a objectAtIndex: 0] : nil;
          ASSIGN(STATE->dash, [pattern isKindOfClass: [NSArray class]] ? pattern : nil);
          STATE->dashPhase = num(a, 1);
        }
      else if ([op isEqualToString: @"gs"])
        {
          NSString *name = [a count] > 0 ? GSPDFNameString([a objectAtIndex: 0]) : nil;
          if (name != nil)
            [self setExtGState: name resources: resources];
        }
      else if ([op isEqualToString: @"ri"] || (len == 1 && c0 == 'i'))
        ;
      /* Colour. */
      else if (len == 1 && (c0 == 'g' || c0 == 'G'))
        [self setDevice: [GSPDFColorSpace gray] operands: a stroke: c0 == 'G'];
      else if ([op isEqualToString: @"rg"] || [op isEqualToString: @"RG"])
        [self setDevice: [GSPDFColorSpace rgb] operands: a stroke: c0 == 'R'];
      else if (len == 1 && (c0 == 'k' || c0 == 'K'))
        [self setDevice: [GSPDFColorSpace cmyk] operands: a stroke: c0 == 'K'];
      else if ([op isEqualToString: @"cs"] || [op isEqualToString: @"CS"])
        {
          if ([a count] > 0)
            [self setSpace: [a objectAtIndex: 0] stroke: c0 == 'C' resources: resources];
        }
      else if ([op isEqualToString: @"sc"] || [op isEqualToString: @"SC"]
        || [op isEqualToString: @"scn"] || [op isEqualToString: @"SCN"])
        [self setColor: a stroke: c0 == 'S' resources: resources];
      /* Shadings, images and forms. */
      else if ([op isEqualToString: @"sh"])
        {
          NSString *name = [a count] > 0 ? GSPDFNameString([a objectAtIndex: 0]) : nil;
          id shading = [_document get: [_document get: resources key: @"Shading"] key: name];
          if (shading == nil)
            [self fail: @"missing shading"];
          else
            [self paintShading: shading alpha: STATE->fillAlpha];
        }
      else if ([op isEqualToString: @"Do"])
        {
          NSString *name = [a count] > 0 ? GSPDFNameString([a objectAtIndex: 0]) : nil;
          GSPDFStream *xobject = [_document get: [_document get: resources key: @"XObject"]
                                            key: name];
          NSString *subtype;
          if (![xobject isKindOfClass: [GSPDFStream class]])
            {
              [self fail: [NSString stringWithFormat: @"missing XObject %@", name]];
              continue;
            }
          subtype = GSPDFNameString([_document get: [xobject dictionary] key: @"Subtype"]);
          if ([subtype isEqualToString: @"Image"])
            [self drawImage: xobject dictionary: [xobject dictionary] data: nil
                  resources: resources];
          else if ([subtype isEqualToString: @"Form"])
            [self drawForm: xobject resources: resources];
          else if (![subtype isEqualToString: @"PS"])
            [self fail: [NSString stringWithFormat: @"XObject %@", subtype]];
        }
      else if ([op isEqualToString: @"BI"])
        {
          if ([a count] == 2)
            [self drawImage: nil dictionary: [a objectAtIndex: 0] data: [a objectAtIndex: 1]
                  resources: resources];
        }
      /* Marked content and compatibility sections. */
      else if ([op isEqualToString: @"BMC"] || [op isEqualToString: @"BDC"]
        || [op isEqualToString: @"EMC"] || [op isEqualToString: @"MP"]
        || [op isEqualToString: @"DP"])
        ;
      else if ([op isEqualToString: @"BX"])
        _compatibility++;
      else if ([op isEqualToString: @"EX"])
        {
          if (_compatibility > 0)
            _compatibility--;
        }
      /* Text and Type 3 glyphs. */
      else if ([op isEqualToString: @"BT"] || [op isEqualToString: @"d0"]
        || [op isEqualToString: @"d1"])
        [self fail: @"text"];
      else if (_compatibility == 0)
        [self fail: [NSString stringWithFormat: @"operator %@", op]];
    }
  /* Content that saves more than it restores. */
  while ([_stack count] > stackBase)
    {
      [_state release];
      _state = [[_stack lastObject] retain];
      [_stack removeLastObject];
      if (_drawing)
        [ctxt restoreGraphicsState];
    }
}

@end
