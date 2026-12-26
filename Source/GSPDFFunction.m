#import "GSPDFFunction.h"
#import "GSPDFParser.h"
#include <math.h>

static BOOL readNumbers(id array, double *out, NSUInteger max, NSUInteger *count,
  GSPDFDocument *doc)
{
  NSUInteger i, n;
  array = [doc resolve: array];
  if (![array isKindOfClass: [NSArray class]])
    return NO;
  n = MIN([array count], max);
  for (i = 0; i < n; i++)
    {
      id v = [doc resolve: [array objectAtIndex: i]];
      if (!GSPDFIsNumber(v))
        return NO;
      out[i] = [v doubleValue];
    }
  if (count)
    *count = n;
  return YES;
}

static inline double clampTo(double v, double lo, double hi)
{
  if (lo > hi)
    {
      double t = lo;
      lo = hi;
      hi = t;
    }
  return v < lo ? lo : (v > hi ? hi : v);
}

@interface GSPDFSampledFunction : GSPDFFunction
{
@public
  NSUInteger size[GSPDF_MAX_COMPONENTS];
  double encode[2 * GSPDF_MAX_COMPONENTS];
  double decode[2 * GSPDF_MAX_COMPONENTS];
  double *samples;
}
@end

@interface GSPDFExponentialFunction : GSPDFFunction
{
@public
  double c0[GSPDF_MAX_COMPONENTS];
  double c1[GSPDF_MAX_COMPONENTS];
  double n;
}
@end

@interface GSPDFStitchingFunction : GSPDFFunction
{
@public
  NSArray *functions;
  double bounds[64];
  double encode[130];
}
@end

@interface GSPDFArrayFunction : GSPDFFunction
{
@public
  NSArray *functions;
}
@end

/* PostScript calculator programs compile to a list of instructions;
   if and ifelse jump. */
typedef enum {
  PSNumber, PSBool, PSOp, PSJumpIfFalse, PSJump
} PSKind;

typedef struct {
  PSKind kind;
  int op;
  double value;
  NSInteger target;
} PSInstruction;

@interface GSPDFCalculatorFunction : GSPDFFunction
{
@public
  PSInstruction *code;
  NSUInteger count;
}
@end

@interface GSPDFFunction (Subclasses)
- (BOOL) setUpWith: (NSDictionary *)d object: (id)object document: (GSPDFDocument *)doc;
- (void) compute: (const double *)input output: (double *)output;
@end

@interface GSPDFCalculatorFunction (Program)
+ (NSMutableArray *) programFromBytes: (const unsigned char *)b length: (NSUInteger)n;
@end

@implementation GSPDFFunction

+ (GSPDFFunction *) functionWithObject: (id)object document: (GSPDFDocument *)doc
{
  NSDictionary *d;
  GSPDFFunction *f = nil;
  int type;
  NSUInteger count = 0, i;

  object = [doc resolve: object];
  if ([object isKindOfClass: [NSArray class]])
    {
      GSPDFArrayFunction *a = [[[GSPDFArrayFunction alloc] init] autorelease];
      NSMutableArray *list = [NSMutableArray array];
      for (id part in object)
        {
          GSPDFFunction *g = [self functionWithObject: part document: doc];
          if (g == nil || [g outputs] != 1)
            return nil;
          [list addObject: g];
        }
      if ([list count] == 0 || [list count] > GSPDF_MAX_COMPONENTS)
        return nil;
      a->functions = [list copy];
      a->inputs = ((GSPDFFunction *)[list objectAtIndex: 0])->inputs;
      a->outputs = [list count];
      for (i = 0; i < 2 * a->inputs; i++)
        a->domain[i] = ((GSPDFFunction *)[list objectAtIndex: 0])->domain[i];
      return a;
    }
  d = [object isKindOfClass: [GSPDFStream class]] ? [object dictionary] : object;
  if (![d isKindOfClass: [NSDictionary class]])
    return nil;
  type = (int)GSPDFNumber([doc get: d key: @"FunctionType"], -1);
  switch (type)
    {
      case 0: f = [[[GSPDFSampledFunction alloc] init] autorelease]; break;
      case 2: f = [[[GSPDFExponentialFunction alloc] init] autorelease]; break;
      case 3: f = [[[GSPDFStitchingFunction alloc] init] autorelease]; break;
      case 4: f = [[[GSPDFCalculatorFunction alloc] init] autorelease]; break;
      default: return nil;
    }
  if (!readNumbers([d objectForKey: @"Domain"], f->domain, 2 * GSPDF_MAX_COMPONENTS, &count, doc)
    || count < 2 || count % 2)
    return nil;
  f->inputs = count / 2;
  if ([d objectForKey: @"Range"] != nil)
    {
      if (!readNumbers([d objectForKey: @"Range"], f->range, 2 * GSPDF_MAX_COMPONENTS, &count, doc)
        || count < 2 || count % 2)
        return nil;
      f->hasRange = YES;
      f->outputs = count / 2;
    }
  if (![f setUpWith: d object: object document: doc])
    return nil;
  return f;
}

- (BOOL) setUpWith: (NSDictionary *)d object: (id)object document: (GSPDFDocument *)doc
{
  return NO;
}

- (NSUInteger) outputs
{
  return outputs;
}

- (void) compute: (const double *)input output: (double *)output
{
}

- (void) evaluate: (const double *)input output: (double *)output
{
  double in[GSPDF_MAX_COMPONENTS];
  NSUInteger i;

  for (i = 0; i < inputs; i++)
    in[i] = clampTo(input[i], domain[2 * i], domain[2 * i + 1]);
  [self compute: in output: output];
  if (hasRange)
    for (i = 0; i < outputs; i++)
      output[i] = clampTo(output[i], range[2 * i], range[2 * i + 1]);
}
@end

@implementation GSPDFSampledFunction

- (void) dealloc
{
  free(samples);
  [super dealloc];
}

- (BOOL) setUpWith: (NSDictionary *)d object: (id)object document: (GSPDFDocument *)doc
{
  NSUInteger count = 0, i, total = 1, bits;
  double sizes[GSPDF_MAX_COMPONENTS];
  NSData *data;
  const unsigned char *b;
  unsigned long long bitpos = 0, maxValue;

  if (![object isKindOfClass: [GSPDFStream class]] || !hasRange)
    return NO;
  if (!readNumbers([d objectForKey: @"Size"], sizes, GSPDF_MAX_COMPONENTS, &count, doc)
    || count != inputs)
    return NO;
  for (i = 0; i < inputs; i++)
    {
      if (sizes[i] < 1 || sizes[i] > 1 << 20)
        return NO;
      size[i] = (NSUInteger)sizes[i];
      total *= size[i];
      if (total > 1 << 24)
        return NO;
      encode[2 * i] = 0;
      encode[2 * i + 1] = size[i] - 1;
    }
  if ([d objectForKey: @"Encode"] != nil)
    readNumbers([d objectForKey: @"Encode"], encode, 2 * inputs, NULL, doc);
  for (i = 0; i < 2 * outputs; i++)
    decode[i] = range[i];
  if ([d objectForKey: @"Decode"] != nil)
    readNumbers([d objectForKey: @"Decode"], decode, 2 * outputs, NULL, doc);
  bits = (NSUInteger)GSPDFNumber([doc get: d key: @"BitsPerSample"], 0);
  if (bits != 1 && bits != 2 && bits != 4 && bits != 8 && bits != 12
    && bits != 16 && bits != 24 && bits != 32)
    return NO;
  data = [doc dataOfStream: object];
  if (data == nil || [data length] * 8 < (unsigned long long)total * outputs * bits)
    return NO;
  b = [data bytes];
  maxValue = (1ULL << bits) - 1;
  samples = malloc(sizeof(double) * total * outputs);
  for (i = 0; i < total * outputs; i++)
    {
      unsigned long long v = 0;
      NSUInteger k;
      for (k = 0; k < bits; k++, bitpos++)
        v = (v << 1) | ((b[bitpos / 8] >> (7 - bitpos % 8)) & 1);
      samples[i] = decode[2 * (i % outputs)]
        + (double)v * (decode[2 * (i % outputs) + 1] - decode[2 * (i % outputs)]) / maxValue;
    }
  return YES;
}

- (void) compute: (const double *)input output: (double *)output
{
  double e[GSPDF_MAX_COMPONENTS];
  NSUInteger low[GSPDF_MAX_COMPONENTS];
  double frac[GSPDF_MAX_COMPONENTS];
  NSUInteger i, o, corner, corners;

  for (i = 0; i < inputs; i++)
    {
      double span = domain[2 * i + 1] - domain[2 * i];
      double v = encode[2 * i] + (span != 0 ? (input[i] - domain[2 * i]) / span : 0)
        * (encode[2 * i + 1] - encode[2 * i]);
      v = clampTo(v, 0, size[i] - 1);
      low[i] = (NSUInteger)floor(v);
      if (low[i] >= size[i] - 1)
        low[i] = size[i] > 1 ? size[i] - 2 : 0;
      frac[i] = size[i] > 1 ? v - low[i] : 0;
      e[i] = v;
    }
  for (o = 0; o < outputs; o++)
    output[o] = 0;
  /* Multilinear interpolation over the 2^inputs corners. */
  corners = inputs < 16 ? (NSUInteger)1 << inputs : 1;
  for (corner = 0; corner < corners; corner++)
    {
      double weight = 1;
      NSUInteger index = 0, stride = 1;
      for (i = 0; i < inputs; i++)
        {
          NSUInteger bit = (corner >> i) & 1;
          NSUInteger at = MIN(low[i] + bit, size[i] - 1);
          weight *= bit ? frac[i] : 1 - frac[i];
          index += at * stride;
          stride *= size[i];
        }
      if (weight == 0)
        continue;
      for (o = 0; o < outputs; o++)
        output[o] += weight * samples[index * outputs + o];
    }
}
@end

@implementation GSPDFExponentialFunction

- (BOOL) setUpWith: (NSDictionary *)d object: (id)object document: (GSPDFDocument *)doc
{
  NSUInteger count0 = 1, count1 = 1, i;

  c0[0] = 0;
  c1[0] = 1;
  if ([d objectForKey: @"C0"] != nil
    && !readNumbers([d objectForKey: @"C0"], c0, GSPDF_MAX_COMPONENTS, &count0, doc))
    return NO;
  if ([d objectForKey: @"C1"] != nil
    && !readNumbers([d objectForKey: @"C1"], c1, GSPDF_MAX_COMPONENTS, &count1, doc))
    return NO;
  if (count0 != count1 || inputs != 1)
    return NO;
  if (!hasRange)
    outputs = count0;
  if (outputs != count0)
    return NO;
  n = GSPDFNumber([doc get: d key: @"N"], NAN);
  if (isnan(n))
    return NO;
  for (i = 0; i < outputs; i++)
    if (!isfinite(c0[i]) || !isfinite(c1[i]))
      return NO;
  return YES;
}

- (void) compute: (const double *)input output: (double *)output
{
  double x = input[0], p = n == 1 ? x : pow(x, n);
  NSUInteger i;
  if (!isfinite(p))
    p = 0;
  for (i = 0; i < outputs; i++)
    output[i] = c0[i] + p * (c1[i] - c0[i]);
}
@end

@implementation GSPDFStitchingFunction

- (void) dealloc
{
  [functions release];
  [super dealloc];
}

- (BOOL) setUpWith: (NSDictionary *)d object: (id)object document: (GSPDFDocument *)doc
{
  NSArray *list = [doc get: d key: @"Functions"];
  NSMutableArray *parsed = [NSMutableArray array];
  NSUInteger k = [list isKindOfClass: [NSArray class]] ? [list count] : 0, count = 0, i;

  if (k == 0 || k > 64 || inputs != 1)
    return NO;
  for (id part in list)
    {
      GSPDFFunction *f = [GSPDFFunction functionWithObject: part document: doc];
      if (f == nil)
        return NO;
      if ([parsed count] > 0 && [f outputs] != [[parsed objectAtIndex: 0] outputs])
        return NO;
      [parsed addObject: f];
    }
  if (k > 1 && (!readNumbers([d objectForKey: @"Bounds"], bounds, 64, &count, doc)
    || count != k - 1))
    return NO;
  if (!readNumbers([d objectForKey: @"Encode"], encode, 130, &count, doc) || count != 2 * k)
    return NO;
  for (i = 1; i + 1 < k; i++)
    if (bounds[i] < bounds[i - 1])
      return NO;
  functions = [parsed copy];
  if (!hasRange)
    outputs = [[parsed objectAtIndex: 0] outputs];
  return outputs == [[parsed objectAtIndex: 0] outputs];
}

- (void) compute: (const double *)input output: (double *)output
{
  NSUInteger k = [functions count], i = 0;
  double x = input[0], low, high, e;

  while (i + 1 < k && x >= bounds[i])
    i++;
  low = i == 0 ? domain[0] : bounds[i - 1];
  high = i + 1 == k ? domain[1] : bounds[i];
  e = high != low
    ? encode[2 * i] + (x - low) * (encode[2 * i + 1] - encode[2 * i]) / (high - low)
    : encode[2 * i];
  [[functions objectAtIndex: i] evaluate: &e output: output];
}
@end

@implementation GSPDFArrayFunction

- (void) dealloc
{
  [functions release];
  [super dealloc];
}

- (void) compute: (const double *)input output: (double *)output
{
  NSUInteger i;
  for (i = 0; i < [functions count]; i++)
    [[functions objectAtIndex: i] evaluate: input output: output + i];
}

- (void) evaluate: (const double *)input output: (double *)output
{
  [self compute: input output: output];
}
@end

/* The PostScript calculator. */

enum {
  OpAbs, OpAdd, OpAtan, OpCeiling, OpCos, OpCvi, OpCvr, OpDiv, OpExp,
  OpFloor, OpIdiv, OpLn, OpLog, OpMod, OpMul, OpNeg, OpRound, OpSin,
  OpSqrt, OpSub, OpTruncate, OpAnd, OpBitshift, OpEq, OpFalse, OpGe, OpGt,
  OpLe, OpLt, OpNe, OpNot, OpOr, OpTrue, OpXor, OpCopy, OpDup, OpExch,
  OpIndex, OpPop, OpRoll, OpCount
};

static const char *psNames[OpCount] = {
  "abs", "add", "atan", "ceiling", "cos", "cvi", "cvr", "div", "exp",
  "floor", "idiv", "ln", "log", "mod", "mul", "neg", "round", "sin",
  "sqrt", "sub", "truncate", "and", "bitshift", "eq", "false", "ge", "gt",
  "le", "lt", "ne", "not", "or", "true", "xor", "copy", "dup", "exch",
  "index", "pop", "roll"
};

@implementation GSPDFCalculatorFunction

- (void) dealloc
{
  free(code);
  [super dealloc];
}

static BOOL compileProc(NSArray *proc, NSMutableData *out, int depth)
{
  NSUInteger i, n = [proc count];

  if (depth > 32)
    return NO;
  for (i = 0; i < n; i++)
    {
      id item = [proc objectAtIndex: i];
      PSInstruction ins;
      memset(&ins, 0, sizeof(ins));
      if (GSPDFIsNumber(item))
        {
          ins.kind = PSNumber;
          ins.value = [item doubleValue];
          [out appendBytes: &ins length: sizeof(ins)];
        }
      else if ([item isKindOfClass: [NSArray class]])
        {
          /* { proc } if, or { proc1 } { proc2 } ifelse */
          id next = i + 1 < n ? [proc objectAtIndex: i + 1] : nil;
          id third = i + 2 < n ? [proc objectAtIndex: i + 2] : nil;
          NSUInteger jump, skip;
          if ([next isKindOfClass: [GSPDFOperator class]]
            && [[next name] isEqualToString: @"if"])
            {
              ins.kind = PSJumpIfFalse;
              jump = [out length] / sizeof(ins);
              [out appendBytes: &ins length: sizeof(ins)];
              if (!compileProc(item, out, depth + 1))
                return NO;
              ((PSInstruction *)[out mutableBytes])[jump].target = [out length] / sizeof(ins);
              i += 1;
            }
          else if ([next isKindOfClass: [NSArray class]]
            && [third isKindOfClass: [GSPDFOperator class]]
            && [[third name] isEqualToString: @"ifelse"])
            {
              ins.kind = PSJumpIfFalse;
              jump = [out length] / sizeof(ins);
              [out appendBytes: &ins length: sizeof(ins)];
              if (!compileProc(item, out, depth + 1))
                return NO;
              ins.kind = PSJump;
              skip = [out length] / sizeof(ins);
              [out appendBytes: &ins length: sizeof(ins)];
              ((PSInstruction *)[out mutableBytes])[jump].target = [out length] / sizeof(ins);
              if (!compileProc(next, out, depth + 1))
                return NO;
              ((PSInstruction *)[out mutableBytes])[skip].target = [out length] / sizeof(ins);
              i += 2;
            }
          else
            return NO;
        }
      else if ([item isKindOfClass: [GSPDFOperator class]])
        {
          const char *name = [[item name] UTF8String];
          int k;
          for (k = 0; k < OpCount; k++)
            if (strcmp(name, psNames[k]) == 0)
              break;
          if (k == OpCount)
            return NO;
          ins.kind = PSOp;
          ins.op = k;
          [out appendBytes: &ins length: sizeof(ins)];
        }
      else
        return NO;
    }
  return YES;
}

- (BOOL) setUpWith: (NSDictionary *)d object: (id)object document: (GSPDFDocument *)doc
{
  NSData *data;
  NSMutableArray *program;
  NSMutableData *compiled = [NSMutableData data];

  if (![object isKindOfClass: [GSPDFStream class]] || !hasRange)
    return NO;
  data = [doc dataOfStream: object];
  if (data == nil)
    return NO;
  program = [GSPDFCalculatorFunction programFromBytes: [data bytes]
                                              length: [data length]];
  if (program == nil || !compileProc(program, compiled, 0))
    return NO;
  count = [compiled length] / sizeof(PSInstruction);
  code = malloc(MAX(1, [compiled length]));
  memcpy(code, [compiled bytes], [compiled length]);
  return YES;
}

/* Reads the program's numbers, operators and { } procedures. */
+ (NSMutableArray *) programFromBytes: (const unsigned char *)b length: (NSUInteger)n
{
  /* A small recursive reader for numbers, operators and braces. */
  NSMutableArray *stack = [NSMutableArray array];
  NSMutableArray *current = nil;
  NSUInteger i = 0;

  while (i < n)
    {
      unsigned char c = b[i];
      if (c == '{')
        {
          NSMutableArray *proc = [NSMutableArray array];
          if (current != nil)
            {
              [current addObject: proc];
              [stack addObject: current];
            }
          current = proc;
          i++;
        }
      else if (c == '}')
        {
          if ([stack count] == 0)
            return current;
          current = [stack lastObject];
          [stack removeLastObject];
          i++;
        }
      else if (c == ' ' || c == '\t' || c == '\r' || c == '\n' || c == '\f' || c == 0)
        i++;
      else if (c == '%')
        {
          while (i < n && b[i] != '\r' && b[i] != '\n')
            i++;
        }
      else
        {
          NSUInteger start = i;
          char buffer[64];
          NSUInteger len;
          char *end;
          double v;
          while (i < n && b[i] != '{' && b[i] != '}' && b[i] != ' ' && b[i] != '\t'
            && b[i] != '\r' && b[i] != '\n' && b[i] != '\f' && b[i] != '%' && b[i] != 0)
            i++;
          len = MIN(i - start, sizeof(buffer) - 1);
          memcpy(buffer, b + start, len);
          buffer[len] = 0;
          if (current == nil)
            return nil;
          v = strtod(buffer, &end);
          if (end != buffer && *end == 0)
            [current addObject: [NSNumber numberWithDouble: v]];
          else
            [current addObject: [GSPDFOperator operatorWithName:
              [NSString stringWithUTF8String: buffer]]];
        }
    }
  return nil;
}

- (void) compute: (const double *)input output: (double *)output
{
  double stack[100];
  int sp = 0;
  NSUInteger pc = 0, i;

#define NEED(k) if (sp < (k)) goto fail
#define PUSH(v) do { if (sp >= 100) goto fail; stack[sp++] = (v); } while (0)
  for (i = 0; i < inputs; i++)
    PUSH(input[i]);
  while (pc < count)
    {
      PSInstruction *ins = &code[pc++];
      double a, b;
      switch (ins->kind)
        {
          case PSNumber:
          case PSBool:
            PUSH(ins->value);
            continue;
          case PSJumpIfFalse:
            NEED(1);
            if (stack[--sp] == 0)
              pc = ins->target;
            continue;
          case PSJump:
            pc = ins->target;
            continue;
          case PSOp:
            break;
        }
      switch (ins->op)
        {
          case OpAbs: NEED(1); stack[sp - 1] = fabs(stack[sp - 1]); break;
          case OpAdd: NEED(2); sp--; stack[sp - 1] += stack[sp]; break;
          case OpAtan:
            NEED(2); sp--;
            a = atan2(stack[sp - 1], stack[sp]) * 180 / M_PI;
            stack[sp - 1] = a < 0 ? a + 360 : a;
            break;
          case OpCeiling: NEED(1); stack[sp - 1] = ceil(stack[sp - 1]); break;
          case OpCos: NEED(1); stack[sp - 1] = cos(stack[sp - 1] * M_PI / 180); break;
          case OpCvi: NEED(1); stack[sp - 1] = trunc(stack[sp - 1]); break;
          case OpCvr: NEED(1); break;
          case OpDiv:
            NEED(2); sp--;
            stack[sp - 1] = stack[sp] != 0 ? stack[sp - 1] / stack[sp] : 0;
            break;
          case OpExp: NEED(2); sp--; stack[sp - 1] = pow(stack[sp - 1], stack[sp]); break;
          case OpFloor: NEED(1); stack[sp - 1] = floor(stack[sp - 1]); break;
          case OpIdiv:
            NEED(2); sp--;
            stack[sp - 1] = (long long)stack[sp] != 0
              ? (double)((long long)stack[sp - 1] / (long long)stack[sp]) : 0;
            break;
          case OpLn: NEED(1); stack[sp - 1] = log(stack[sp - 1]); break;
          case OpLog: NEED(1); stack[sp - 1] = log10(stack[sp - 1]); break;
          case OpMod:
            NEED(2); sp--;
            stack[sp - 1] = (long long)stack[sp] != 0
              ? (double)((long long)stack[sp - 1] % (long long)stack[sp]) : 0;
            break;
          case OpMul: NEED(2); sp--; stack[sp - 1] *= stack[sp]; break;
          case OpNeg: NEED(1); stack[sp - 1] = -stack[sp - 1]; break;
          case OpRound: NEED(1); stack[sp - 1] = floor(stack[sp - 1] + 0.5); break;
          case OpSin: NEED(1); stack[sp - 1] = sin(stack[sp - 1] * M_PI / 180); break;
          case OpSqrt: NEED(1); stack[sp - 1] = sqrt(stack[sp - 1]); break;
          case OpSub: NEED(2); sp--; stack[sp - 1] -= stack[sp]; break;
          case OpTruncate: NEED(1); stack[sp - 1] = trunc(stack[sp - 1]); break;
          case OpAnd:
            NEED(2); sp--;
            stack[sp - 1] = (double)((long long)stack[sp - 1] & (long long)stack[sp]);
            break;
          case OpOr:
            NEED(2); sp--;
            stack[sp - 1] = (double)((long long)stack[sp - 1] | (long long)stack[sp]);
            break;
          case OpXor:
            NEED(2); sp--;
            stack[sp - 1] = (double)((long long)stack[sp - 1] ^ (long long)stack[sp]);
            break;
          case OpBitshift:
            NEED(2); sp--;
            b = stack[sp];
            stack[sp - 1] = b >= 0
              ? (double)((long long)stack[sp - 1] << (long long)b)
              : (double)((long long)stack[sp - 1] >> (long long)-b);
            break;
          case OpNot:
            /* Booleans are 0 and 1; integers get their bits flipped. */
            NEED(1);
            stack[sp - 1] = stack[sp - 1] == 0 ? 1
              : (stack[sp - 1] == 1 ? 0 : (double)~(long long)stack[sp - 1]);
            break;
          case OpEq: NEED(2); sp--; stack[sp - 1] = stack[sp - 1] == stack[sp]; break;
          case OpNe: NEED(2); sp--; stack[sp - 1] = stack[sp - 1] != stack[sp]; break;
          case OpGe: NEED(2); sp--; stack[sp - 1] = stack[sp - 1] >= stack[sp]; break;
          case OpGt: NEED(2); sp--; stack[sp - 1] = stack[sp - 1] > stack[sp]; break;
          case OpLe: NEED(2); sp--; stack[sp - 1] = stack[sp - 1] <= stack[sp]; break;
          case OpLt: NEED(2); sp--; stack[sp - 1] = stack[sp - 1] < stack[sp]; break;
          case OpTrue: PUSH(1); break;
          case OpFalse: PUSH(0); break;
          case OpCopy:
            {
              int k, m;
              NEED(1);
              k = (int)stack[--sp];
              if (k < 0 || k > sp || sp + k > 100)
                goto fail;
              for (m = 0; m < k; m++)
                stack[sp + m] = stack[sp - k + m];
              sp += k;
            }
            break;
          case OpDup: NEED(1); a = stack[sp - 1]; PUSH(a); break;
          case OpExch:
            NEED(2);
            a = stack[sp - 1];
            stack[sp - 1] = stack[sp - 2];
            stack[sp - 2] = a;
            break;
          case OpIndex:
            {
              int k;
              NEED(1);
              k = (int)stack[sp - 1];
              if (k < 0 || k >= sp - 1)
                goto fail;
              stack[sp - 1] = stack[sp - 2 - k];
            }
            break;
          case OpPop: NEED(1); sp--; break;
          case OpRoll:
            {
              int k, j, m;
              double tmp[100];
              NEED(2);
              j = (int)stack[--sp];
              k = (int)stack[--sp];
              if (k < 0 || k > sp)
                goto fail;
              if (k == 0)
                break;
              j = ((j % k) + k) % k;
              for (m = 0; m < k; m++)
                tmp[(m + j) % k] = stack[sp - k + m];
              memcpy(stack + sp - k, tmp, sizeof(double) * k);
            }
            break;
        }
    }
  if ((NSUInteger)sp < outputs)
    goto fail;
  for (i = 0; i < outputs; i++)
    output[i] = stack[sp - outputs + i];
  return;
fail:
  for (i = 0; i < outputs; i++)
    output[i] = range[2 * i];
#undef NEED
#undef PUSH
}
@end
