#import "FNVPluginSorter.h"

// ---------------------------------------------------------------------------------------------
// Phase 2B: automatic load-order sorting.
//
// The sorter is intentionally Foundation-only and dependency-free:
//   * a line-oriented LOOT v0.26 masterlist YAML reader (groups, after/req/inc, message
//     anchors and plugin-name regex rules) that only materialises metadata for plugins that are
//     actually installed, so multi-megabyte masterlists stay cheap to parse,
//   * a stable priority-queue Kahn topological sort over the strict
//     pinned -> masters -> regular tier partition, TES4 MAST dependencies, the canonical
//     official DLC order and the (cycle-checked) LOOT "after" rules,
//   * an HTTPS masterlist cache updater.
// ---------------------------------------------------------------------------------------------

#include <string.h>

static NSString *const kFNVSortErrorDomain = @"MacBeth.FNVPluginSorter";
static NSString *const kFNVSortCacheLeaf = @"masterlist.yaml";
static NSString *const kFNVSortUserlistLeaf = @"userlist.json";

#pragma mark - Small helpers

static NSError *FNVSortError(NSString *message) {
    return [NSError errorWithDomain:kFNVSortErrorDomain
                               code:1
                           userInfo:@{NSLocalizedDescriptionKey: message ?: @"unknown error"}];
}

static NSString *FNVSortGameKey(NSString *gameDir) {
    NSString *dir = gameDir.length ? gameDir : @"FalloutNV";
    if ([dir caseInsensitiveCompare:@"Oblivion"] == NSOrderedSame) return @"Oblivion";
    if ([dir caseInsensitiveCompare:@"Skyrim"] == NSOrderedSame) return @"Skyrim";
    if ([dir caseInsensitiveCompare:@"Fallout3"] == NSOrderedSame) return @"Fallout3";
    return @"FalloutNV";
}

// The standard LOOT groups, in load-order rank order: the fallback group list when no masterlist
// is cached yet (see +knownGroupNamesForGameDir:masterlistPath:).
static NSArray<NSString *> *FNVSortStandardGroups(void) {
    static NSArray<NSString *> *groups;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        groups = @[@"Very Early Loaders", @"DLC", @"Fixes & Resources", @"Early Loaders",
                   @"default", @"Overrides", @"Dynamic Patches"];
    });
    return groups;
}

static NSArray<NSString *> *FNVSortOfficialOrder(NSString *gameKey) {
    if ([gameKey isEqualToString:@"Fallout3"]) {
        return @[@"Fallout3.esm", @"Anchorage.esm", @"ThePitt.esm", @"BrokenSteel.esm",
                 @"PointLookout.esm", @"Zeta.esm"];
    }
    if ([gameKey isEqualToString:@"Oblivion"]) {
        return @[@"Oblivion.esm", @"DLCShiveringIsles.esp", @"Knights.esp", @"DLCOrrery.esp",
                 @"DLCFrostcrag.esp", @"DLCMehrunesRazor.esp", @"DLCThievesDen.esp",
                 @"DLCVileLair.esp", @"DLCSpellTomes.esp", @"DLCHorseArmor.esp"];
    }
    if ([gameKey isEqualToString:@"Skyrim"]) {
        return @[@"Skyrim.esm", @"Update.esm", @"Dawnguard.esm", @"HearthFires.esm",
                 @"Dragonborn.esm", @"HighResTexturePack01.esp", @"HighResTexturePack02.esp",
                 @"HighResTexturePack03.esp"];
    }
    return @[@"FalloutNV.esm", @"DeadMoney.esm", @"HonestHearts.esm", @"OldWorldBlues.esm",
             @"LonesomeRoad.esm", @"GunRunnersArsenal.esm", @"ClassicPack.esm",
             @"MercenaryPack.esm", @"TribalPack.esm", @"CaravanPack.esm"];
}

static NSString *FNVSortTrim(NSString *text) {
    static NSCharacterSet *set;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ set = NSCharacterSet.whitespaceAndNewlineCharacterSet; });
    NSUInteger begin = 0;
    NSUInteger end = text.length;
    while (begin < end && [set characterIsMember:[text characterAtIndex:begin]]) begin++;
    while (end > begin && [set characterIsMember:[text characterAtIndex:end - 1]]) end--;
    if (begin == 0 && end == text.length) return text;
    return [text substringWithRange:NSMakeRange(begin, end - begin)];
}

// Drops a trailing YAML comment while keeping '#' inside quoted scalars.
static NSString *FNVSortDecodeBytes(const char *rawBytes, NSUInteger length) {
    if (length == 0) return @"";
    NSString *text = [[NSString alloc] initWithBytes:rawBytes
                                             length:length
                                           encoding:NSUTF8StringEncoding];
    if (!text) {
        text = [[NSString alloc] initWithBytes:rawBytes
                                        length:length
                                      encoding:NSISOLatin1StringEncoding];
    }
    return text ?: @"";
}

// Drops a trailing YAML comment while keeping '#' inside quoted scalars.
static NSString *FNVSortStripComment(NSString *line) {
    NSUInteger length = line.length;
    unichar quote = 0;
    for (NSUInteger i = 0; i < length; i++) {
        unichar c = [line characterAtIndex:i];
        if (quote) {
            if (c == quote) quote = 0;
            continue;
        }
        if (c == '\'' || c == '"') {
            quote = c;
            continue;
        }
        if (c == '#') {
            if (i == 0) return @"";
            unichar prev = [line characterAtIndex:i - 1];
            if (prev == ' ' || prev == '\t') return [line substringToIndex:i];
        }
    }
    return line;
}

// Removes one layer of single/double quoting and unescapes YAML doubled single quotes.
static NSString *FNVSortUnquote(NSString *raw) {
    NSString *text = FNVSortTrim(raw ?: @"");
    if (text.length >= 2) {
        unichar first = [text characterAtIndex:0];
        unichar last = [text characterAtIndex:text.length - 1];
        if (first == '\'' && last == '\'') {
            NSString *inner = [text substringWithRange:NSMakeRange(1, text.length - 2)];
            return [inner stringByReplacingOccurrencesOfString:@"''" withString:@"'"];
        }
        if (first == '"' && last == '"') {
            NSString *inner = [text substringWithRange:NSMakeRange(1, text.length - 2)];
            return [inner stringByReplacingOccurrencesOfString:@"\\\"" withString:@"\""];
        }
    }
    return text;
}

// lowercaseString only when needed: masterlist keys and plugin names are usually already lower
// case, and this sits on the per-line hot path.
static NSString *FNVSortLowercaseIfNeeded(NSString *text) {
    NSUInteger length = text.length;
    for (NSUInteger i = 0; i < length; i++) {
        unichar c = [text characterAtIndex:i];
        if (c >= 'A' && c <= 'Z') return text.lowercaseString;
    }
    return text;
}

// Splits "key: value" returning YES and the trimmed key/value on success.
static BOOL FNVSortSplitKeyValue(NSString *trimmed, NSString **outKey, NSString **outValue) {
    NSRange colon = [trimmed rangeOfString:@":"];
    if (colon.location == NSNotFound || colon.location == 0) return NO;
    NSString *key = FNVSortTrim([trimmed substringToIndex:colon.location]);
    if (key.length == 0) return NO;
    for (NSUInteger i = 0; i < key.length; i++) {
        unichar c = [key characterAtIndex:i];
        if (c == ' ' || c == '\t' || c == '@' || c == '-') return NO;
    }
    if (outKey) *outKey = FNVSortLowercaseIfNeeded(key);
    if (outValue) *outValue = FNVSortTrim([trimmed substringFromIndex:colon.location + 1]);
    return YES;
}

// Consumes a leading "&anchor" token, returning the remainder (and the anchor name).
static NSString *FNVSortConsumeAnchor(NSString *value, NSString **outAnchor) {
    NSString *text = FNVSortTrim(value);
    if (outAnchor) *outAnchor = nil;
    if (![text hasPrefix:@"&"]) return text;
    NSUInteger end = 1;
    while (end < text.length) {
        unichar c = [text characterAtIndex:end];
        if (c == ' ' || c == '\t') break;
        end++;
    }
    if (outAnchor) *outAnchor = [text substringWithRange:NSMakeRange(1, end - 1)];
    return FNVSortTrim([text substringFromIndex:end]);
}

// Resolves "*alias" (or a plain scalar) to a string using the parsed anchor table.
static NSString *FNVSortResolveScalar(NSString *value, NSDictionary<NSString *, id> *anchors) {
    NSString *text = FNVSortTrim(value ?: @"");
    if ([text hasPrefix:@"*"]) {
        id resolved = anchors[[text substringFromIndex:1]];
        if ([resolved isKindOfClass:NSString.class]) return resolved;
        return FNVSortUnquote([text substringFromIndex:1]);
    }
    NSString *anchor = nil;
    return FNVSortUnquote(FNVSortConsumeAnchor(text, &anchor));
}

// Parses an inline YAML flow list "[ a, 'b', *c ]" into raw (still quoted/aliased) tokens.
static NSArray<NSString *> *FNVSortParseFlowList(NSString *value) {
    NSString *text = FNVSortTrim(value ?: @"");
    if (![text hasPrefix:@"["]) return text.length ? @[text] : @[];
    if ([text hasSuffix:@"]"]) text = [text substringWithRange:NSMakeRange(1, text.length - 2)];
    else text = [text substringFromIndex:1];
    NSMutableArray<NSString *> *tokens = [NSMutableArray array];
    NSMutableString *current = [NSMutableString string];
    unichar quote = 0;
    for (NSUInteger i = 0; i < text.length; i++) {
        unichar c = [text characterAtIndex:i];
        if (quote) {
            if (c == quote) quote = 0;
            [current appendFormat:@"%C", c];
            continue;
        }
        if (c == '\'' || c == '"') {
            quote = c;
            [current appendFormat:@"%C", c];
            continue;
        }
        if (c == ',') {
            NSString *token = FNVSortTrim(current);
            if (token.length) [tokens addObject:token];
            [current setString:@""];
            continue;
        }
        [current appendFormat:@"%C", c];
    }
    NSString *token = FNVSortTrim(current);
    if (token.length) [tokens addObject:token];
    return tokens;
}

// True for .esm/.esp/.esl targets: only those participate in load-order rules.
static BOOL FNVSortIsPluginFilename(NSString *name) {
    NSString *ext = name.lastPathComponent.pathExtension.lowercaseString;
    return [ext isEqualToString:@"esm"] || [ext isEqualToString:@"esp"] || [ext isEqualToString:@"esl"];
}

static BOOL FNVSortPatternIsRegex(NSString *name) {
    static const char *metacharacters = "\\*?^$[(|+{";
    NSUInteger length = name.length;
    unichar *buffer = malloc(length * sizeof(unichar));
    if (!buffer) return NO;
    [name getCharacters:buffer range:NSMakeRange(0, length)];
    BOOL found = NO;
    for (NSUInteger i = 0; i < length && !found; i++) {
        unichar c = buffer[i];
        if (c > 0x7F) continue;
        found = strchr(metacharacters, (int)c) != NULL;
    }
    free(buffer);
    return found;
}

static BOOL FNVSortIsBlockScalarHeader(NSString *value) {
    return [value isEqualToString:@">"] || [value isEqualToString:@">-"] || [value isEqualToString:@">+"] ||
           [value isEqualToString:@"|"] || [value isEqualToString:@"|-"] || [value isEqualToString:@"|+"];
}

#pragma mark - LOOT condition expressions

// Three-valued logic: LOOT conditions we cannot evaluate must stay Unknown, never become True, so
// that e.g. `not checksum("Foo.esp", 1234)` never fires as if the plugin had a mismatched checksum.
typedef NS_ENUM(NSInteger, FNVCondTriState) {
    FNVCondFalse = 0,
    FNVCondTrue = 1,
    FNVCondUnknown = 2,
};

typedef struct {
    const char *chars;
    NSUInteger length;
    NSUInteger position;
    __unsafe_unretained NSSet<NSString *> *activeLower;
} FNVCondParser;

static void FNVCondSkipSpace(FNVCondParser *parser) {
    while (parser->position < parser->length) {
        char c = parser->chars[parser->position];
        if (c != ' ' && c != '\t' && c != '\n' && c != '\r') break;
        parser->position++;
    }
}

static BOOL FNVCondPeekWord(FNVCondParser *parser, const char *word) {
    NSUInteger size = strlen(word);
    if (parser->position + size > parser->length) return NO;
    if (strncmp(parser->chars + parser->position, word, size) != 0) return NO;
    NSUInteger after = parser->position + size;
    if (after == parser->length) return YES;
    char next = parser->chars[after];
    return !((next >= 'a' && next <= 'z') || (next >= 'A' && next <= 'Z') ||
             (next >= '0' && next <= '9') || next == '_');
}

static FNVCondTriState FNVCondParseExpr(FNVCondParser *parser);

// func "argument"  ->  active/file evaluate, everything else is Unknown.
static FNVCondTriState FNVCondEvaluateCall(NSString *function, NSString *argument, NSSet<NSString *> *active) {
    if ([function caseInsensitiveCompare:@"active"] == NSOrderedSame) {
        NSString *lower = FNVSortLowercaseIfNeeded(argument);
        return [active containsObject:lower] ? FNVCondTrue : FNVCondFalse;
    }
    if ([function caseInsensitiveCompare:@"file"] == NSOrderedSame) {
        if (!FNVSortIsPluginFilename(argument)) return FNVCondUnknown;
        NSString *lower = FNVSortLowercaseIfNeeded(argument.lastPathComponent);
        return [active containsObject:lower] ? FNVCondTrue : FNVCondFalse;
    }
    return FNVCondUnknown;
}

static FNVCondTriState FNVCondParsePrimary(FNVCondParser *parser) {
    FNVCondSkipSpace(parser);
    if (parser->position >= parser->length) return FNVCondUnknown;
    char c = parser->chars[parser->position];
    if (c == '(') {
        parser->position++;
        FNVCondTriState value = FNVCondParseExpr(parser);
        FNVCondSkipSpace(parser);
        if (parser->position < parser->length && parser->chars[parser->position] == ')') {
            parser->position++;
        }
        return value;
    }
    NSUInteger start = parser->position;
    while (parser->position < parser->length) {
        char letter = parser->chars[parser->position];
        if (!((letter >= 'a' && letter <= 'z') || (letter >= 'A' && letter <= 'Z') ||
              (letter >= '0' && letter <= '9') || letter == '_')) {
            break;
        }
        parser->position++;
    }
    if (parser->position == start) {
        parser->position++;   // unrecognised character: skip it and stay Unknown
        return FNVCondUnknown;
    }
    NSString *function = FNVSortDecodeBytes(parser->chars + start, parser->position - start);
    FNVCondSkipSpace(parser);
    if (parser->position >= parser->length || parser->chars[parser->position] != '(') {
        return FNVCondUnknown;
    }
    NSUInteger depth = 1;
    parser->position++;
    NSMutableString *argument = [NSMutableString string];
    unichar quote = 0;
    while (parser->position < parser->length) {
        char letter = parser->chars[parser->position++];
        if (quote) {
            if (letter == (char)quote) quote = 0;
            else if (letter != '\\') [argument appendFormat:@"%c", letter];
            continue;
        }
        if (letter == '\'' || letter == '"') {
            quote = (unichar)letter;
            continue;
        }
        if (letter == '(') depth++;
        if (letter == ')' && --depth == 0) break;
        [argument appendFormat:@"%c", letter];
    }
    return FNVCondEvaluateCall(function, FNVSortTrim(argument), parser->activeLower);
}

static FNVCondTriState FNVCondParseNot(FNVCondParser *parser) {
    FNVCondSkipSpace(parser);
    if (FNVCondPeekWord(parser, "not")) {
        parser->position += 3;
        switch (FNVCondParseNot(parser)) {
            case FNVCondTrue: return FNVCondFalse;
            case FNVCondFalse: return FNVCondTrue;
            default: return FNVCondUnknown;
        }
    }
    return FNVCondParsePrimary(parser);
}

static FNVCondTriState FNVCondParseAnd(FNVCondParser *parser) {
    FNVCondTriState value = FNVCondParseNot(parser);
    for (;;) {
        FNVCondSkipSpace(parser);
        if (!FNVCondPeekWord(parser, "and")) break;
        parser->position += 3;
        FNVCondTriState rhs = FNVCondParseNot(parser);
        if (value == FNVCondFalse || rhs == FNVCondFalse) value = FNVCondFalse;
        else if (value == FNVCondTrue && rhs == FNVCondTrue) value = FNVCondTrue;
        else value = FNVCondUnknown;
    }
    return value;
}

static FNVCondTriState FNVCondParseExpr(FNVCondParser *parser) {
    FNVCondTriState value = FNVCondParseAnd(parser);
    for (;;) {
        FNVCondSkipSpace(parser);
        if (!FNVCondPeekWord(parser, "or")) break;
        parser->position += 2;
        FNVCondTriState rhs = FNVCondParseAnd(parser);
        if (value == FNVCondTrue || rhs == FNVCondTrue) value = FNVCondTrue;
        else if (value == FNVCondFalse && rhs == FNVCondFalse) value = FNVCondFalse;
        else value = FNVCondUnknown;
    }
    return value;
}

static FNVCondTriState FNVEvaluateCondition(NSString *condition, NSSet<NSString *> *activeLower) {
    NSString *text = FNVSortTrim(condition ?: @"");
    if (text.length == 0) return FNVCondTrue;
    NSData *data = [text dataUsingEncoding:NSUTF8StringEncoding];
    if (!data.length) return FNVCondUnknown;
    FNVCondParser parser = {(const char *)data.bytes, data.length, 0, activeLower ?: [NSSet set]};
    return FNVCondParseExpr(&parser);
}

#pragma mark - Masterlist YAML parser

// Rule dictionaries stored per lowercase plugin name:
//   @"group" -> NSString, @"after"/@"req"/@"inc" -> NSMutableArray<NSString *>,
//   @"msgs" -> NSMutableArray<NSDictionary<NSString *, NSString *> *> (@"type"/@"content").
//
// Only plugins present in `activeLower` (plus regex rules matching one of them) get metadata,
// which keeps parsing a large masterlist proportional to the installed load order.
static NSDictionary<NSString *, NSMutableDictionary *> *
FNVSortParseMasterlist(NSString *text,
                       NSSet<NSString *> *activeLower,
                       NSArray<NSString *> *activeLowerList,
                       NSDictionary<NSString *, NSNumber *> **outGroupRanks,
                       NSUInteger *outPluginCount) {
    NSMutableDictionary<NSString *, NSMutableDictionary *> *rules = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, id> *anchors = [NSMutableDictionary dictionary];
    NSMutableArray<NSMutableDictionary *> *groups = [NSMutableArray array];
    if (outPluginCount) *outPluginCount = 0;

    // Scan the UTF-8 bytes instead of splitting into NSStrings: a real masterlist is several
    // megabytes and we only need to decode the few lines that actually carry data.
    NSData *data = [text dataUsingEncoding:NSUTF8StringEncoding];
    if (!data.length) data = [text dataUsingEncoding:NSISOLatin1StringEncoding];
    const char *bytes = data.bytes;
    NSUInteger byteCount = data.length;
    NSInteger section = 0;   // 0 = prelude/other, 1 = groups, 2 = plugins
    NSUInteger pluginEntries = 0;

    // groups state
    NSInteger groupIndent = -1;
    __block NSMutableDictionary *group = nil;
    __block BOOL groupAfterBlock = NO;

    // plugin entry state
    NSInteger entryIndent = -1;
    __block NSMutableDictionary *entry = nil;
    __block BOOL entryTracked = NO;
    __block NSArray<NSString *> *entryMatches = nil;
    __block NSString *curKey = nil;
    __block NSInteger curKeyIndent = -1;
    __block NSInteger msgItemIndent = -1;
    __block BOOL inMsg = NO;
    __block NSString *msgAnchor = nil;

    // after:/req:/inc: items and msg: items may be mappings ("- name: 'X.esp'" followed by
    // display:/condition:), so the current item is buffered and only committed when the next item,
    // key, plugin or EOF is reached.
    __block NSMutableDictionary *pendingListItem = nil;   // key/name/condition of a list item
    __block NSMutableDictionary *pendingMsg = nil;        // type/content/condition of a msg item
    __block NSInteger pendingIndent = -1;                 // indent of that item; -1 = none

    // anchors for messages of untracked entries (aliases must still resolve)
    __block NSString *captureAnchor = nil;
    __block NSInteger captureIndent = -1;
    __block NSMutableDictionary *captureMessage = nil;

    // Appends a list item only when its condition holds (and, for req:, when it is a plugin file).
    void (^appendTarget)(NSMutableArray *, NSString *, NSString *, BOOL) =
        ^(NSMutableArray *bucket, NSString *target, NSString *condition, BOOL pluginOnly) {
        if (target.length == 0) return;
        if (pluginOnly && !FNVSortIsPluginFilename(target)) return;
        if (FNVEvaluateCondition(condition, activeLower) != FNVCondTrue) return;
        [bucket addObject:target];
    };

    // Publishes the buffered after:/req:/inc: item of the current plugin entry.
    void (^flushListItem)(void) = ^{
        if (!pendingListItem) return;
        NSMutableDictionary *pending = pendingListItem;
        pendingListItem = nil;
        NSString *key = pending[@"key"];
        if (![key isKindOfClass:NSString.class] || !entry || !entryTracked) return;
        if (![key isEqualToString:@"after"] && ![key isEqualToString:@"req"] &&
            ![key isEqualToString:@"inc"]) {
            return;
        }
        appendTarget(entry[key], pending[@"name"], pending[@"condition"], [key isEqualToString:@"req"]);
    };

    // Publishes the buffered msg: item, honouring its condition (and its anchor).
    void (^flushMessage)(void) = ^{
        if (!pendingMsg) return;
        NSMutableDictionary *pending = pendingMsg;
        pendingMsg = nil;
        // Publish the item's anchor before the next item/entry can reference it.
        if (msgAnchor.length && pending.count) anchors[msgAnchor] = [pending copy];
        if (!pending.count || !entryTracked || !entry) return;
        if (![pending[@"type"] isKindOfClass:NSString.class] &&
            ![pending[@"content"] isKindOfClass:NSString.class]) {
            return;
        }
        if (FNVEvaluateCondition(pending[@"condition"], activeLower) != FNVCondTrue) return;
        NSMutableDictionary *stored = [pending mutableCopy];
        [stored removeObjectForKey:@"condition"];
        [entry[@"msgs"] addObject:stored];
    };

    // Abandons any buffered item (used once the owning entry is gone).
    void (^discardPending)(void) = ^{
        pendingMsg = nil;
        pendingListItem = nil;
    };

    void (^finishMessage)(void) = ^{
        flushMessage();
        msgAnchor = nil;
    };

    void (^finishEntry)(void) = ^{
        finishMessage();
        flushListItem();
        if (entryTracked && entry) {
            for (NSString *key in entryMatches ?: @[]) {
                NSMutableDictionary *target = rules[key];
                if (!target) {
                    target = [NSMutableDictionary dictionary];
                    rules[key] = target;
                }
                if (entry[@"group"]) target[@"group"] = entry[@"group"];
                for (NSString *listKey in @[ @"after", @"req", @"inc" ]) {
                    NSArray *items = entry[listKey];
                    if (!items.count) continue;
                    NSMutableArray *bucket = target[listKey];
                    if (!bucket) {
                        bucket = [NSMutableArray array];
                        target[listKey] = bucket;
                    }
                    [bucket addObjectsFromArray:items];
                }
                NSArray *msgs = entry[@"msgs"];
                if (msgs.count) {
                    NSMutableArray *bucket = target[@"msgs"];
                    if (!bucket) {
                        bucket = [NSMutableArray array];
                        target[@"msgs"] = bucket;
                    }
                    [bucket addObjectsFromArray:msgs];
                }
            }
        }
        entry = nil;
        entryTracked = NO;
        entryMatches = nil;
        curKey = nil;
        curKeyIndent = -1;
        msgItemIndent = -1;
        inMsg = NO;
        pendingIndent = -1;
    };

    // Folds the lines indented deeper than `baseIndent` that follow `*cursor` into one string and
    // advances the cursor to the first line after the block, so the main loop never desyncs.
    NSString *(^foldedBlock)(NSUInteger, NSUInteger *) = ^NSString *(NSUInteger baseIndent, NSUInteger *cursor) {
        NSMutableArray<NSString *> *paragraphs = [NSMutableArray array];
        NSMutableString *current = [NSMutableString string];
        NSUInteger position = *cursor;
        while (position < byteCount) {
            NSUInteger start = position;
            if (bytes[start] == '\n') start++;   // position -> first byte of the next line
            NSUInteger scan = start;
            while (scan < byteCount && bytes[scan] != '\n') scan++;
            NSUInteger end = scan;
            if (end > start && bytes[end - 1] == '\r') end--;
            NSUInteger lineIndent = 0;
            while (start + lineIndent < end && bytes[start + lineIndent] == ' ') lineIndent++;
            BOOL blank = (start + lineIndent == end);
            if (!blank && lineIndent <= baseIndent) break;
            if (blank) {
                if (current.length) {
                    [paragraphs addObject:[current copy]];
                    [current setString:@""];
                }
            } else {
                NSString *line = FNVSortTrim(FNVSortDecodeBytes(bytes + start, end - start));
                if (line.length == 0) continue;
                if (current.length) [current appendString:@" "];
                [current appendString:line];
            }
            position = scan;
            if (position < byteCount && bytes[position] == '\n') position++;
        }
        if (current.length) [paragraphs addObject:[current copy]];
        *cursor = position;
        return [paragraphs componentsJoinedByString:@" "];
    };

    // Prelude entries may be message mappings (type/content) or file/condition mappings
    // (name/display/condition) referenced from req/inc/after lists as "*anchor".
    void (^finishCapture)(void) = ^{
        if (captureAnchor.length && captureMessage.count) {
            anchors[captureAnchor] = [captureMessage copy];
        } else if (captureAnchor.length) {
            anchors[captureAnchor] = captureAnchor;
        }
        captureAnchor = nil;
        captureMessage = nil;
        captureIndent = -1;
    };

    void (^captureKey)(NSString *, NSString *, NSUInteger *) =
        ^(NSString *key, NSString *value, NSUInteger *cursor) {
        if (!key.length) return;
        if (!captureMessage) captureMessage = [NSMutableDictionary dictionary];
        BOOL blockScalar = FNVSortIsBlockScalarHeader(value) || value.length == 0;
        NSString *resolved = blockScalar ? foldedBlock((NSUInteger)captureIndent, cursor)
                                         : FNVSortUnquote(value);
        if ([key isEqualToString:@"type"]) captureMessage[@"type"] = resolved;
        else if ([key isEqualToString:@"content"]) captureMessage[@"content"] = resolved;
        else if ([key isEqualToString:@"name"] || [key isEqualToString:@"display"] ||
                 [key isEqualToString:@"condition"]) {
            captureMessage[key] = resolved;
        }
    };

    // Handles "type:"/"content:" (including block scalars) inside a message mapping.
    void (^consumeMessageKey)(NSString *, NSUInteger *, NSUInteger, NSMutableDictionary *) =
        ^(NSString *value, NSUInteger *cursor, NSUInteger indent, NSMutableDictionary *target) {
        NSString *key = nil;
        NSString *raw = nil;
        if (!FNVSortSplitKeyValue(value, &key, &raw)) return;
        if (!target) return;
        if ([key isEqualToString:@"type"]) {
            target[@"type"] = FNVSortUnquote(raw);
            return;
        }
        // Substitution values belong to the executable LOOT, not to the note we report.
        if ([key isEqualToString:@"subs"]) return;
        if ([key isEqualToString:@"condition"]) {
            target[@"condition"] = FNVSortIsBlockScalarHeader(raw) || raw.length == 0
                                       ? foldedBlock(indent, cursor)
                                       : FNVSortUnquote(raw);
            return;
        }
        if (![key isEqualToString:@"content"]) return;
        if (FNVSortIsBlockScalarHeader(raw) || raw.length == 0) {
            // Fold a "content: >" block scalar: the following, more-indented lines.
            target[@"content"] = foldedBlock(indent, cursor);
            return;
        }
        target[@"content"] = FNVSortUnquote(raw);
    };

    NSUInteger cursor = 0;
    while (cursor <= byteCount) {
        NSUInteger lineStart = cursor;
        while (cursor < byteCount && bytes[cursor] != '\n') cursor++;
        NSUInteger lineEnd = cursor;
        cursor++;   // skip the newline (also terminates the loop at the final line)
        if (lineEnd > lineStart && bytes[lineEnd - 1] == '\r') lineEnd--;
        if (lineEnd == lineStart) continue;   // blank line

        NSUInteger indent = 0;
        while (lineStart + indent < lineEnd && bytes[lineStart + indent] == ' ') indent++;
        // Fast path: nested keys/messages of an entry we skipped cannot affect anything (only
        // "- &anchor" still defines a message anchor), so avoid decoding those lines at all.
        if (section == 2 && !entry && !captureAnchor && bytes[lineStart + indent] != '-') continue;

        NSString *rawLine = FNVSortDecodeBytes(bytes + lineStart, lineEnd - lineStart);
        if ([rawLine rangeOfString:@"#"].location != NSNotFound) rawLine = FNVSortStripComment(rawLine);
        NSString *trimmed = FNVSortTrim(rawLine ?: @"");
        if (trimmed.length == 0) continue;
        if ([trimmed isEqualToString:@"---"] || [trimmed isEqualToString:@"..."]) continue;

        // Section header: zero-indent "key:" at the document root.
        if (indent == 0 && ![trimmed hasPrefix:@"-"] && [trimmed hasSuffix:@":"]) {
            finishEntry();
            finishCapture();
            discardPending();
            if (group) {
                [groups addObject:group];
                group = nil;
                groupIndent = -1;
            }
            NSString *name = FNVSortTrim([trimmed substringToIndex:trimmed.length - 1]).lowercaseString;
            if ([name isEqualToString:@"groups"]) section = 1;
            else if ([name isEqualToString:@"plugins"]) section = 2;
            else section = 0;
            continue;
        }

        if (section == 1) {
            if ([trimmed hasPrefix:@"- "] && (groupIndent < 0 || (NSInteger)indent == groupIndent)) {
                if (group) [groups addObject:group];
                groupIndent = (NSInteger)indent;
                group = [NSMutableDictionary dictionary];
                group[@"after"] = [NSMutableArray array];
                groupAfterBlock = NO;
                NSString *key = nil;
                NSString *value = nil;
                if (FNVSortSplitKeyValue(FNVSortTrim([trimmed substringFromIndex:2]), &key, &value) &&
                    [key isEqualToString:@"name"]) {
                    NSString *anchor = nil;
                    NSString *groupName = FNVSortUnquote(FNVSortConsumeAnchor(value, &anchor));
                    group[@"name"] = groupName;
                    if (anchor.length && groupName.length) {
                        anchors[anchor] = groupName;
                        group[@"anchor"] = anchor;
                    }
                }
                continue;
            }
            if (!group || (NSInteger)indent <= groupIndent) continue;
            if ([trimmed hasPrefix:@"- "]) {
                if (groupAfterBlock) {
                    NSString *token = FNVSortTrim([trimmed substringFromIndex:2]);
                    if (token.length) [group[@"after"] addObject:token];
                }
                continue;
            }
            NSString *key = nil;
            NSString *value = nil;
            if (!FNVSortSplitKeyValue(trimmed, &key, &value)) continue;
            if ([key isEqualToString:@"after"]) {
                if ([value hasPrefix:@"["]) {
                    [group[@"after"] addObjectsFromArray:FNVSortParseFlowList(value)];
                    groupAfterBlock = NO;
                } else if (value.length) {
                    [group[@"after"] addObject:value];
                    groupAfterBlock = NO;
                } else {
                    groupAfterBlock = YES;
                }
            } else {
                groupAfterBlock = NO;
            }
            continue;
        }

        if (section != 2) {
            // Prelude / unknown sections: only anchors matter ("- &corrupt" + its keys).
            if ([trimmed hasPrefix:@"- &"]) {
                finishCapture();
                NSString *anchor = nil;
                FNVSortConsumeAnchor([trimmed substringFromIndex:2], &anchor);
                captureAnchor = anchor;
                captureIndent = (NSInteger)indent;
                captureMessage = nil;   // allocated lazily so scalars stay cheap
                continue;
            }
            if (captureAnchor.length && (NSInteger)indent > captureIndent) {
                NSString *key = nil;
                NSString *value = nil;
                if (FNVSortSplitKeyValue(trimmed, &key, &value)) captureKey(key, value, &cursor);
                continue;
            }
            finishCapture();
            continue;
        }

        // ---- plugins section -----------------------------------------------------------------
        if ([trimmed hasPrefix:@"- "] && (entryIndent < 0 || (NSInteger)indent == entryIndent)) {
            finishEntry();
            finishCapture();
            discardPending();
            entryIndent = (NSInteger)indent;
            pluginEntries++;
            NSString *itemText = FNVSortTrim([trimmed substringFromIndex:2]);
            NSString *anchor = nil;
            itemText = FNVSortTrim(FNVSortConsumeAnchor(itemText, &anchor));
            if (anchor.length) {
                // A plugin-level "- &name" (no name: key) is a message/file anchor capture.
                captureAnchor = anchor;
                captureIndent = (NSInteger)indent;
                captureMessage = nil;
                continue;
            }
            NSString *key = nil;
            NSString *value = nil;
            if (!FNVSortSplitKeyValue(itemText, &key, &value) || ![key isEqualToString:@"name"]) {
                continue;
            }
            NSString *pluginName = FNVSortUnquote(value);
            if (pluginName.length == 0) continue;

            NSArray<NSString *> *matches = nil;
            if (FNVSortPatternIsRegex(pluginName)) {
                NSRegularExpression *regex =
                    [NSRegularExpression regularExpressionWithPattern:pluginName
                                                              options:NSRegularExpressionCaseInsensitive
                                                                error:NULL];
                if (regex) {
                    NSMutableArray<NSString *> *hits = [NSMutableArray array];
                    for (NSString *candidate in activeLowerList) {
                        NSRange range = NSMakeRange(0, candidate.length);
                        if ([regex firstMatchInString:candidate options:0 range:range]) {
                            [hits addObject:candidate];
                            if (hits.count >= 32) break;
                        }
                    }
                    if (hits.count) matches = hits;
                }
            } else {
                NSString *lowerName = FNVSortLowercaseIfNeeded(pluginName);
                if ([activeLower containsObject:lowerName]) matches = @[lowerName];
            }
            if (!matches.count) continue;   // skip metadata for plugins that are not installed

            entry = [NSMutableDictionary dictionary];
            entry[@"after"] = [NSMutableArray array];
            entry[@"req"] = [NSMutableArray array];
            entry[@"inc"] = [NSMutableArray array];
            entry[@"msgs"] = [NSMutableArray array];
            entryTracked = YES;
            entryMatches = matches;
            continue;
        }

        if (!entry) {
            // Untracked entry: still collect its anchors so "*alias"/"<<: *alias" can resolve.
            if ([trimmed hasPrefix:@"- &"]) {
                finishCapture();
                discardPending();
                NSString *anchor = nil;
                FNVSortConsumeAnchor([trimmed substringFromIndex:2], &anchor);
                captureAnchor = anchor;
                captureIndent = (NSInteger)indent;
                captureMessage = nil;
                continue;
            }
            if (captureAnchor.length && (NSInteger)indent > captureIndent) {
                if ([trimmed hasPrefix:@"- "]) {
                    NSString *key = nil;
                    NSString *value = nil;
                    if (FNVSortSplitKeyValue(FNVSortTrim([trimmed substringFromIndex:2]), &key, &value)) {
                        captureKey(key, value, &cursor);
                    }
                    continue;
                }
                NSString *key = nil;
                NSString *value = nil;
                if (FNVSortSplitKeyValue(trimmed, &key, &value)) captureKey(key, value, &cursor);
                continue;
            }
            finishCapture();
            continue;
        }

        if ((NSInteger)indent <= entryIndent) {
            finishEntry();
            continue;
        }

        if (![trimmed hasPrefix:@"- "]) {
            NSString *key = nil;
            NSString *value = nil;
            BOOL hasKey = FNVSortSplitKeyValue(trimmed, &key, &value);

            // A more-indented subkey of the buffered msg:/after:/req:/inc: item: "condition:" is
            // honoured, other metadata subkeys (display:, url:, ...) must not clobber the item.
            if (pendingIndent >= 0 && (NSInteger)indent > pendingIndent) {
                if (!hasKey) continue;
                if ([key isEqualToString:@"condition"]) {
                    NSMutableDictionary *target = pendingMsg ?: pendingListItem;
                    if (target) {
                        target[@"condition"] = FNVSortIsBlockScalarHeader(value) || value.length == 0
                                                   ? foldedBlock(indent, &cursor)
                                                   : FNVSortUnquote(value);
                    }
                    continue;
                }
                if (inMsg && pendingMsg && [key isEqualToString:@"content"]) {
                    consumeMessageKey(trimmed, &cursor, indent, pendingMsg);
                    continue;
                }
                if (inMsg && pendingMsg && [key isEqualToString:@"type"]) {
                    consumeMessageKey(trimmed, &cursor, indent, pendingMsg);
                    continue;
                }
                continue;
            }

            // A stray subkey of the msg: list itself (e.g. "subs:") carries no note for us.
            if (inMsg && (NSInteger)indent > curKeyIndent) continue;

            if (!hasKey) continue;

            // A plugin-level key: only at/before the current key indent, never a nested subkey.
            if (curKeyIndent >= 0 && (NSInteger)indent > curKeyIndent) {
                continue;
            }

            finishMessage();
            flushListItem();
            inMsg = NO;
            msgItemIndent = -1;
            pendingIndent = -1;
            curKey = key;
            curKeyIndent = (NSInteger)indent;

            if ([key isEqualToString:@"group"]) {
                NSString *groupName = FNVSortResolveScalar(value, anchors);
                if (groupName.length) entry[@"group"] = groupName;
            } else if ([key isEqualToString:@"after"] || [key isEqualToString:@"req"] ||
                       [key isEqualToString:@"inc"]) {
                NSMutableArray *bucket = entry[key];
                if ([value hasPrefix:@"["]) {
                    for (NSString *rawToken in FNVSortParseFlowList(value)) {
                        NSString *token = FNVSortTrim(rawToken);
                        // Anchors may point at a message mapping or a "name:" file anchor.
                        if ([token hasPrefix:@"*"]) {
                            id resolved = anchors[[token substringFromIndex:1]];
                            if ([resolved isKindOfClass:NSString.class]) {
                                token = resolved;
                            } else if ([resolved isKindOfClass:NSDictionary.class] &&
                                       [resolved[@"name"] isKindOfClass:NSString.class]) {
                                token = resolved[@"name"];
                            } else {
                                continue;
                            }
                        }
                        token = FNVSortUnquote(token);
                        appendTarget(bucket, token, nil, [key isEqualToString:@"req"]);
                    }
                } else if (value.length && ![value isEqualToString:@">"] && ![value isEqualToString:@"|"]) {
                    appendTarget(bucket, FNVSortUnquote(value), nil, [key isEqualToString:@"req"]);
                }
            } else if ([key isEqualToString:@"msg"]) {
                inMsg = YES;
                if ([value hasPrefix:@"["]) {
                    // "msg: [ *alias, *other ]" — resolve anchored message mappings.
                    for (NSString *rawToken in FNVSortParseFlowList(value)) {
                        NSString *token = FNVSortTrim(rawToken);
                        if (![token hasPrefix:@"*"]) continue;
                        id resolved = anchors[[token substringFromIndex:1]];
                        NSMutableArray *msgs = entry[@"msgs"];
                        if ([resolved isKindOfClass:NSDictionary.class]) {
                            if (FNVEvaluateCondition(resolved[@"condition"], activeLower) != FNVCondTrue) {
                                continue;
                            }
                            NSMutableDictionary *stored = [resolved mutableCopy];
                            [stored removeObjectForKey:@"condition"];
                            [msgs addObject:stored];
                        } else if ([resolved isKindOfClass:NSString.class]) {
                            [msgs addObject:[@{@"type": @"error", @"content": resolved} mutableCopy]];
                        }
                    }
                }
            }
            continue;
        }

        // A "- item" line inside the current plugin entry.
        NSString *item = FNVSortTrim([trimmed substringFromIndex:2]);

        if (inMsg) {
            if (msgItemIndent >= 0 && (NSInteger)indent != msgItemIndent) continue;   // deeper list
            // Every "- " item is its own message: commit the previous one first.
            if (msgItemIndent == (NSInteger)indent) finishMessage();
            msgItemIndent = (NSInteger)indent;
            if ([item hasPrefix:@"<<"]) {
                finishMessage();
                NSString *alias = FNVSortTrim([item substringFromIndex:2]);
                if ([alias hasPrefix:@":"]) alias = FNVSortTrim([alias substringFromIndex:1]);
                if ([alias hasPrefix:@"*"]) {
                    id resolved = anchors[[alias substringFromIndex:1]];
                    if ([resolved isKindOfClass:NSDictionary.class]) {
                        pendingMsg = [resolved mutableCopy];
                    }
                }
                if (!pendingMsg) pendingMsg = [NSMutableDictionary dictionary];
                pendingIndent = (NSInteger)indent;
                continue;
            }
            NSString *anchor = nil;
            NSString *remainder = FNVSortConsumeAnchor(item, &anchor);
            if (anchor.length) {
                finishMessage();
                msgAnchor = anchor;
                pendingMsg = [NSMutableDictionary dictionary];
                if (remainder.length) consumeMessageKey(remainder, &cursor, indent, pendingMsg);
                pendingIndent = (NSInteger)indent;
                continue;
            }
            if (!pendingMsg) pendingMsg = [NSMutableDictionary dictionary];
            consumeMessageKey(item, &cursor, indent, pendingMsg);
            pendingIndent = (NSInteger)indent;
            continue;
        }

        // after/req/inc list items: "Name.esp", "name: 'Name.esp'" or an alias token.
        if (!curKey) continue;
        if (![curKey isEqualToString:@"after"] && ![curKey isEqualToString:@"req"] &&
            ![curKey isEqualToString:@"inc"]) {
            continue;
        }
        flushListItem();

        NSString *listKey = nil;
        NSString *listValue = nil;
        if (FNVSortSplitKeyValue(item, &listKey, &listValue) && [listKey isEqualToString:@"name"]) {
            item = listValue;
        }
        NSString *token = FNVSortTrim(item);
        if ([token hasPrefix:@"*"]) {
            id resolved = anchors[[token substringFromIndex:1]];
            if ([resolved isKindOfClass:NSString.class]) {
                token = resolved;
            } else if ([resolved isKindOfClass:NSDictionary.class] &&
                       [resolved[@"name"] isKindOfClass:NSString.class]) {
                token = resolved[@"name"];
            } else {
                continue;
            }
        }
        token = FNVSortUnquote(token);
        if (token.length == 0) continue;
        pendingListItem = [@{@"key": curKey, @"name": token} mutableCopy];
        pendingIndent = (NSInteger)indent;
    }

    finishEntry();
    finishCapture();
    if (group) [groups addObject:group];

    // ---- group ranks: longest "after" chain, one unit per referenced group ---------------------
    // Groups may be referenced by name ("Late") or by their YAML anchor ("*lateGroup").
    NSMutableDictionary<NSString *, NSString *> *anchorToGroup = [NSMutableDictionary dictionary];
    for (NSDictionary *item in groups) {
        NSString *anchor = item[@"anchor"];
        NSString *name = item[@"name"];
        if ([anchor isKindOfClass:NSString.class] && anchor.length &&
            [name isKindOfClass:NSString.class] && name.length) {
            anchorToGroup[anchor] = name.lowercaseString;
        }
    }

    NSMutableArray<NSString *> *groupNames = [NSMutableArray array];
    NSMutableDictionary<NSString *, NSMutableArray<NSString *> *> *afterByGroup = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, NSNumber *> *ranks = [NSMutableDictionary dictionary];
    for (NSDictionary *item in groups) {
        NSString *name = item[@"name"];
        if (![name isKindOfClass:NSString.class] || name.length == 0) continue;
        NSString *lower = name.lowercaseString;
        if (ranks[lower]) continue;
        ranks[lower] = @0;
        [groupNames addObject:lower];
        afterByGroup[lower] = item[@"after"] ?: [NSMutableArray array];
    }
    for (NSUInteger pass = 0; pass <= groupNames.count; pass++) {
        BOOL changed = NO;
        for (NSString *name in groupNames) {
            NSInteger best = 0;
            for (NSString *rawToken in afterByGroup[name]) {
                NSString *token = FNVSortTrim(rawToken);
                if ([token hasPrefix:@"name:"]) token = FNVSortTrim([token substringFromIndex:5]);
                if ([token hasPrefix:@"*"]) {
                    NSString *anchor = [token substringFromIndex:1];
                    NSString *mapped = anchorToGroup[anchor];
                    if (mapped) {
                        token = mapped;
                    } else {
                        id resolved = anchors[anchor];
                        if (![resolved isKindOfClass:NSString.class]) continue;
                        token = resolved;
                    }
                }
                token = FNVSortUnquote(token).lowercaseString;
                if (token.length == 0 || [token isEqualToString:name]) continue;
                NSInteger rank = ranks[token] ? ranks[token].integerValue : 0;
                if (rank + 1 > best) best = rank + 1;
            }
            NSInteger current = ranks[name].integerValue;
            if (best > current) {
                ranks[name] = @(best);
                changed = YES;
            }
        }
        if (!changed) break;
    }

    if (outGroupRanks) *outGroupRanks = [ranks copy];
    if (outPluginCount) *outPluginCount = pluginEntries;
    return rules;
}

#pragma mark - Kahn priority queue

typedef struct {
    NSInteger tier;
    NSInteger group;
    NSInteger official;
    NSUInteger number;
} FNVSortHeapEntry;

static BOOL FNVSortHeapLess(FNVSortHeapEntry a, FNVSortHeapEntry b) {
    if (a.tier != b.tier) return a.tier < b.tier;
    if (a.group != b.group) return a.group < b.group;
    if (a.official != b.official) return a.official < b.official;
    return a.number < b.number;
}

static void FNVSortHeapPush(FNVSortHeapEntry *heap, NSUInteger *count, FNVSortHeapEntry value) {
    NSUInteger child = (*count)++;
    heap[child] = value;
    while (child > 0) {
        NSUInteger parent = (child - 1) / 2;
        if (!FNVSortHeapLess(heap[child], heap[parent])) break;
        FNVSortHeapEntry tmp = heap[parent];
        heap[parent] = heap[child];
        heap[child] = tmp;
        child = parent;
    }
}

static FNVSortHeapEntry FNVSortHeapPop(FNVSortHeapEntry *heap, NSUInteger *count) {
    FNVSortHeapEntry top = heap[0];
    heap[0] = heap[--(*count)];
    NSUInteger parent = 0;
    for (;;) {
        NSUInteger left = parent * 2 + 1;
        NSUInteger right = left + 1;
        NSUInteger smallest = parent;
        if (left < *count && FNVSortHeapLess(heap[left], heap[smallest])) smallest = left;
        if (right < *count && FNVSortHeapLess(heap[right], heap[smallest])) smallest = right;
        if (smallest == parent) break;
        FNVSortHeapEntry tmp = heap[parent];
        heap[parent] = heap[smallest];
        heap[smallest] = tmp;
        parent = smallest;
    }
    return top;
}

#pragma mark - Model objects

@implementation FNVSortPluginInput
@end

@implementation FNVSortResult
@end

#pragma mark - FNVPluginSorter

@implementation FNVPluginSorter

#pragma mark - User rules (userlist.json)

// MacBeth/LOOT root. MACBETH_LOOT_DIR replaces the Application Support prefix so headless tests
// (and portable installs) keep their user rules out of the real container.
static NSString *FNVSortLootRootDirectory(void) {
    const char *override = getenv("MACBETH_LOOT_DIR");
    if (override && override[0]) return @(override);
    NSURL *appSupport = [NSFileManager.defaultManager URLsForDirectory:NSApplicationSupportDirectory
                                                             inDomains:NSUserDomainMask].firstObject;
    NSString *base = appSupport.path ?: [@"~/Library/Application Support" stringByExpandingTildeInPath];
    return [base stringByAppendingPathComponent:@"MacBeth/LOOT"];
}

// Normalises a rules dictionary from disk/UI: lowercase plugin keys, only "group" (non-empty
// string) and "after" (array of strings) survive, and entries that end up empty are dropped.
static NSDictionary<NSString *, NSDictionary *> *
FNVSortSanitizeUserRules(NSDictionary<NSString *, NSDictionary *> *rules) {
    if (![rules isKindOfClass:NSDictionary.class] || rules.count == 0) return @{};
    NSMutableDictionary<NSString *, NSDictionary *> *out = [NSMutableDictionary dictionary];
    for (id key in rules) {
        if (![key isKindOfClass:NSString.class] || [key length] == 0) continue;
        id value = rules[key];
        if (![value isKindOfClass:NSDictionary.class]) continue;
        NSMutableDictionary *entry = [NSMutableDictionary dictionary];
        id group = ((NSDictionary *)value)[@"group"];
        if ([group isKindOfClass:NSString.class] && FNVSortTrim(group).length) {
            entry[@"group"] = FNVSortTrim(group);
        }
        id after = ((NSDictionary *)value)[@"after"];
        if ([after isKindOfClass:NSArray.class]) {
            NSMutableArray<NSString *> *names = [NSMutableArray array];
            for (id item in (NSArray *)after) {
                if (![item isKindOfClass:NSString.class]) continue;
                NSString *name = FNVSortTrim(item).lastPathComponent;
                if (name.length == 0) continue;
                BOOL duplicate = NO;
                for (NSString *existing in names) {
                    if ([existing caseInsensitiveCompare:name] == NSOrderedSame) { duplicate = YES; break; }
                }
                if (!duplicate) [names addObject:name];
            }
            if (names.count) entry[@"after"] = names;
        }
        NSString *lower = [(NSString *)key lowercaseString];
        if (entry.count) out[lower] = entry;
    }
    return out;
}

+ (NSURL *)userlistURLForGameDir:(NSString *)gameDir {
    NSString *key = FNVSortGameKey(gameDir);
    NSString *path = [FNVSortLootRootDirectory() stringByAppendingPathComponent:
                         [NSString stringWithFormat:@"%@/%@", key, kFNVSortUserlistLeaf]];
    return [NSURL fileURLWithPath:path];
}

+ (NSDictionary<NSString *, NSDictionary *> *)loadUserRulesForGameDir:(NSString *)gameDir {
    NSURL *url = [self userlistURLForGameDir:gameDir];
    NSData *data = url.path.length ? [NSData dataWithContentsOfFile:url.path] : nil;
    if (data.length == 0) return @{};
    id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
    if (![json isKindOfClass:NSDictionary.class]) return @{};
    id rules = ((NSDictionary *)json)[@"rules"];
    if (![rules isKindOfClass:NSDictionary.class]) return @{};
    return FNVSortSanitizeUserRules(rules);
}

+ (BOOL)saveUserRules:(NSDictionary<NSString *, NSDictionary *> *)rules
           forGameDir:(NSString *)gameDir
             outError:(NSError **)outError {
    NSURL *url = [self userlistURLForGameDir:gameDir];
    NSDictionary *json = @{@"version": @1, @"rules": FNVSortSanitizeUserRules(rules)};
    NSError *error = nil;
    NSData *data = [NSJSONSerialization dataWithJSONObject:json
                                                   options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys
                                                     error:&error];
    if (!data) {
        if (outError) *outError = error ?: FNVSortError(@"Could not serialise the LOOT user rules.");
        return NO;
    }
    NSError *fmError = nil;
    [NSFileManager.defaultManager createDirectoryAtPath:url.URLByDeletingLastPathComponent.path
                            withIntermediateDirectories:YES
                                             attributes:nil
                                                  error:&fmError];
    if (fmError) {
        if (outError) *outError = fmError;
        return NO;
    }
    if (![data writeToURL:url atomically:YES]) {
        if (outError) *outError = FNVSortError([NSString stringWithFormat:
            @"Could not write the LOOT user rules at %@.", url.path]);
        return NO;
    }
    return YES;
}

+ (NSArray<NSString *> *)knownGroupNamesForGameDir:(NSString *)gameDir
                                    masterlistPath:(NSString *)masterlistPath {
    (void)gameDir;
    NSString *text = nil;
    if (masterlistPath.length) {
        text = [NSString stringWithContentsOfFile:masterlistPath encoding:NSUTF8StringEncoding error:NULL];
        if (!text) {
            text = [NSString stringWithContentsOfFile:masterlistPath
                                             encoding:NSISOLatin1StringEncoding
                                                error:NULL];
        }
    }
    if (text.length == 0) return FNVSortStandardGroups();

    // Only the top-level groups: section matters, because plugins: entries also carry "group:".
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    NSMutableDictionary<NSString *, NSNumber *> *seen = [NSMutableDictionary dictionary];
    BOOL inGroups = NO;
    for (NSString *rawLine in [text componentsSeparatedByCharactersInSet:
                                   NSCharacterSet.newlineCharacterSet]) {
        NSString *line = FNVSortStripComment(rawLine);
        if (line.length == 0) continue;
        NSUInteger indent = 0;
        while (indent < line.length && ([line characterAtIndex:indent] == ' ' ||
                                        [line characterAtIndex:indent] == '\t')) indent++;
        NSString *trimmed = FNVSortTrim(line);
        if (indent == 0) {
            inGroups = [trimmed hasPrefix:@"groups:"];
            continue;
        }
        if (!inGroups || ![trimmed hasPrefix:@"- "]) continue;
        NSString *key = nil, *value = nil;
        if (!FNVSortSplitKeyValue(FNVSortTrim([trimmed substringFromIndex:2]), &key, &value)) continue;
        if (![key isEqualToString:@"name"]) continue;
        NSString *name = FNVSortUnquote(value);
        if (name.length == 0 || seen[name.lowercaseString]) continue;
        seen[name.lowercaseString] = @YES;
        [names addObject:name];
    }
    return names.count ? names : FNVSortStandardGroups();
}

+ (NSURL *)masterlistCacheURLForGameDir:(NSString *)gameDir {
    NSString *key = FNVSortGameKey(gameDir);
    NSURL *appSupport = [NSFileManager.defaultManager URLsForDirectory:NSApplicationSupportDirectory
                                                             inDomains:NSUserDomainMask].firstObject;
    NSString *base = appSupport.path ?: [@"~/Library/Application Support" stringByExpandingTildeInPath];
    NSString *path = [base stringByAppendingPathComponent:
                         [NSString stringWithFormat:@"MacBeth/LOOT/%@/%@", key, kFNVSortCacheLeaf]];
    return [NSURL fileURLWithPath:path];
}

+ (NSURL *)masterlistRemoteURLForGameDir:(NSString *)gameDir {
    NSString *key = FNVSortGameKey(gameDir);
    NSString *slug = @"falloutnv";
    if ([key isEqualToString:@"Fallout3"]) slug = @"fallout3";
    else if ([key isEqualToString:@"Oblivion"]) slug = @"oblivion";
    else if ([key isEqualToString:@"Skyrim"]) slug = @"skyrim";
    NSString *url = [NSString stringWithFormat:
        @"https://raw.githubusercontent.com/loot/%@/v0.26/masterlist.yaml", slug];
    return [NSURL URLWithString:url];
}

+ (BOOL)updateMasterlistForGameDir:(NSString *)gameDir outError:(NSError **)outError {
    NSURL *remote = [self masterlistRemoteURLForGameDir:gameDir];
    if (!remote) {
        if (outError) *outError = FNVSortError(@"No LOOT masterlist is available for this game.");
        return NO;
    }
    NSURL *cache = [self masterlistCacheURLForGameDir:gameDir];
    NSError *fmError = nil;
    [NSFileManager.defaultManager createDirectoryAtPath:cache.URLByDeletingLastPathComponent.path
                            withIntermediateDirectories:YES
                                             attributes:nil
                                                  error:&fmError];
    if (fmError) {
        if (outError) *outError = fmError;
        return NO;
    }

    NSURLSessionConfiguration *config = NSURLSessionConfiguration.ephemeralSessionConfiguration;
    config.timeoutIntervalForRequest = 20;
    config.timeoutIntervalForResource = 40;
    config.HTTPAdditionalHeaders = @{@"User-Agent": @"MacBeth-Native-Mod-Manager/2B"};
    NSURLSession *session = [NSURLSession sessionWithConfiguration:config delegate:nil delegateQueue:nil];

    dispatch_semaphore_t semaphore = dispatch_semaphore_create(0);
    __block NSData *body = nil;
    __block NSHTTPURLResponse *http = nil;
    __block NSError *taskError = nil;
    NSURLSessionDataTask *task = [session dataTaskWithURL:remote
                                        completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        body = data;
        http = (NSHTTPURLResponse *)response;
        taskError = error;
        dispatch_semaphore_signal(semaphore);
    }];
    [task resume];
    // The completion handler runs on the session's background delegate queue, so this wait
    // cannot deadlock a main-thread caller.
    long timedOut = dispatch_semaphore_wait(semaphore,
                                            dispatch_time(DISPATCH_TIME_NOW, (int64_t)(25 * NSEC_PER_SEC)));
    [session finishTasksAndInvalidate];
    if (timedOut != 0) {
        if (outError) *outError = FNVSortError(@"Timed out downloading the LOOT masterlist.");
        return NO;
    }
    if (taskError) {
        if (outError) *outError = taskError;
        return NO;
    }
    if (http && http.statusCode != 200) {
        if (outError) *outError = FNVSortError([NSString stringWithFormat:
            @"LOOT masterlist download failed with HTTP %ld.", (long)http.statusCode]);
        return NO;
    }
    if (body.length == 0) {
        if (outError) *outError = FNVSortError(@"The downloaded LOOT masterlist was empty.");
        return NO;
    }
    NSString *text = [[NSString alloc] initWithData:body encoding:NSUTF8StringEncoding];
    if (!text) text = [[NSString alloc] initWithData:body encoding:NSISOLatin1StringEncoding];
    if (![text containsString:@"groups:"] && ![text containsString:@"plugins:"]) {
        if (outError) *outError = FNVSortError(@"The downloaded file is not a LOOT masterlist.");
        return NO;
    }
    if (![body writeToURL:cache atomically:YES]) {
        if (outError) *outError = FNVSortError([NSString stringWithFormat:
            @"Could not write the masterlist cache at %@.", cache.path]);
        return NO;
    }
    return YES;
}

+ (FNVSortResult *)sortPlugins:(NSArray<FNVSortPluginInput *> *)plugins
                       gameDir:(NSString *)gameDir
                masterlistPath:(NSString *)masterlistPath {
    // The historical entry point stays byte-for-byte deterministic: no user rules are involved.
    return [self sortPlugins:plugins gameDir:gameDir masterlistPath:masterlistPath userRules:nil];
}

+ (FNVSortResult *)sortPlugins:(NSArray<FNVSortPluginInput *> *)plugins
                       gameDir:(NSString *)gameDir
                masterlistPath:(NSString *)masterlistPath
                     userRules:(NSDictionary<NSString *, NSDictionary *> *)userRules {
    FNVSortResult *result = [[FNVSortResult alloc] init];
    result.sortedNames = @[];
    result.changes = @[];
    result.warnings = @[];
    result.pluginNotes = @{};
    result.usedMasterlist = NO;
    result.masterlistPluginCount = 0;
    result.movedCount = 0;

    NSUInteger count = plugins.count;
    if (count == 0) return result;

    NSString *gameKey = FNVSortGameKey(gameDir);
    NSArray<NSString *> *official = FNVSortOfficialOrder(gameKey);
    NSMutableDictionary<NSString *, NSNumber *> *officialIndex = [NSMutableDictionary dictionary];
    for (NSUInteger i = 0; i < official.count; i++) {
        officialIndex[official[i].lowercaseString] = @(i);
    }

    NSMutableArray<NSString *> *names = [NSMutableArray arrayWithCapacity:count];
    NSMutableArray<NSString *> *lowers = [NSMutableArray arrayWithCapacity:count];
    NSMutableSet<NSString *> *activeLower = [NSMutableSet setWithCapacity:count];
    NSUInteger *tiers = calloc(count, sizeof(NSUInteger));
    NSInteger *groupRanks = calloc(count, sizeof(NSInteger));
    NSInteger *officialRanks = calloc(count, sizeof(NSInteger));
    NSUInteger *indegree = calloc(count, sizeof(NSUInteger));
    BOOL *emitted = calloc(count, sizeof(BOOL));
    FNVSortHeapEntry *heap = calloc(count, sizeof(FNVSortHeapEntry));
    if (!tiers || !groupRanks || !officialRanks || !indegree || !emitted || !heap) {
        free(tiers); free(groupRanks); free(officialRanks);
        free(indegree); free(emitted); free(heap);
        return result;
    }
    for (NSUInteger i = 0; i < count; i++) {
        FNVSortPluginInput *input = plugins[i];
        NSString *name = input.name.length ? input.name : @"";
        [names addObject:name];
        NSString *lower = name.lowercaseString;
        [lowers addObject:lower];
        if (lower.length) [activeLower addObject:lower];
        BOOL isMaster = input.isMaster ||
            ([name.pathExtension caseInsensitiveCompare:@"esm"] == NSOrderedSame);
        if (input.pinned) tiers[i] = 0;
        else if (isMaster) tiers[i] = 1;
        else tiers[i] = 2;
        NSNumber *officialValue = officialIndex[lower];
        officialRanks[i] = officialValue ? officialValue.integerValue : NSIntegerMax;
    }

    // ---- masterlist -------------------------------------------------------------------------
    NSDictionary<NSString *, NSMutableDictionary *> *rules = nil;
    NSDictionary<NSString *, NSNumber *> *groupRankByName = nil;
    NSString *text = nil;
    if (masterlistPath.length) {
        text = [NSString stringWithContentsOfFile:masterlistPath encoding:NSUTF8StringEncoding error:NULL];
        if (!text) {
            text = [NSString stringWithContentsOfFile:masterlistPath
                                             encoding:NSISOLatin1StringEncoding
                                                error:NULL];
        }
    }
    if (text.length) {
        NSUInteger pluginCount = 0;
        NSDictionary<NSString *, NSNumber *> *ranks = nil;
        rules = FNVSortParseMasterlist(text, activeLower, [lowers copy], &ranks, &pluginCount);
        groupRankByName = ranks;
        result.usedMasterlist = YES;
        result.masterlistPluginCount = pluginCount;
    }
    NSInteger defaultGroupRank = 0;
    if (groupRankByName[@"default"]) defaultGroupRank = groupRankByName[@"default"].integerValue;
    // Phase 3C: a user "group" override takes precedence over the masterlist assignment.
    NSDictionary<NSString *, NSDictionary *> *user = FNVSortSanitizeUserRules(userRules);
    for (NSUInteger i = 0; i < count; i++) {
        NSDictionary *rule = rules[lowers[i]];
        NSString *groupName = [rule[@"group"] isKindOfClass:NSString.class] ? rule[@"group"] : nil;
        NSString *userGroup = [user[lowers[i]][@"group"] isKindOfClass:NSString.class]
            ? user[lowers[i]][@"group"] : nil;
        if (userGroup.length) groupName = userGroup;
        NSInteger rank = defaultGroupRank;
        if (groupName.length) {
            NSNumber *value = groupRankByName[groupName.lowercaseString];
            rank = value ? value.integerValue : defaultGroupRank;
        }
        groupRanks[i] = rank;
    }

    // ---- edges ------------------------------------------------------------------------------
    NSMutableArray<NSMutableSet<NSNumber *> *> *successors = [NSMutableArray arrayWithCapacity:count];
    for (NSUInteger i = 0; i < count; i++) [successors addObject:[NSMutableSet set]];

    BOOL (^addEdge)(NSUInteger, NSUInteger) = ^BOOL(NSUInteger from, NSUInteger to) {
        if (from == to || from >= count || to >= count) return NO;
        NSNumber *key = @(to);
        if ([successors[from] containsObject:key]) return NO;
        [successors[from] addObject:key];
        indegree[to] += 1;
        return YES;
    };

    // Hard: TES4 MAST dependencies (a master must sit in the same or an earlier tier).
    for (NSUInteger i = 0; i < count; i++) {
        for (NSString *master in plugins[i].masters) {
            NSString *masterLower = master.lastPathComponent.lowercaseString;
            if (masterLower.length == 0) continue;
            for (NSUInteger j = 0; j < count; j++) {
                if (j == i || ![lowers[j] isEqualToString:masterLower]) continue;
                if (tiers[j] <= tiers[i]) addEdge(j, i);
                break;
            }
        }
    }

    // Hard: canonical official DLC ordering among present official plugins, per tier.
    for (NSUInteger tier = 0; tier <= 2; tier++) {
        NSMutableArray<NSNumber *> *present = [NSMutableArray array];
        for (NSUInteger i = 0; i < count; i++) {
            if (tiers[i] != tier || officialRanks[i] == NSIntegerMax) continue;
            [present addObject:@(i)];
        }
        [present sortUsingComparator:^NSComparisonResult(NSNumber *a, NSNumber *b) {
            NSInteger ra = officialRanks[a.unsignedIntegerValue];
            NSInteger rb = officialRanks[b.unsignedIntegerValue];
            if (ra != rb) return ra < rb ? NSOrderedAscending : NSOrderedDescending;
            if (a.unsignedIntegerValue == b.unsignedIntegerValue) return NSOrderedSame;
            return a.unsignedIntegerValue < b.unsignedIntegerValue ? NSOrderedAscending : NSOrderedDescending;
        }];
        for (NSUInteger i = 1; i < present.count; i++) {
            addEdge(present[i - 1].unsignedIntegerValue, present[i].unsignedIntegerValue);
        }
    }

    NSMutableArray<NSString *> *softWarnings = [NSMutableArray array];
    NSMutableArray<NSString *> *cycleWarnings = [NSMutableArray array];

    // Reachability over the current edge set, used to keep soft LOOT edges acyclic.
    BOOL (^reachable)(NSUInteger, NSUInteger) = ^BOOL(NSUInteger from, NSUInteger to) {
        if (from == to) return YES;
        BOOL *seen = calloc(count, sizeof(BOOL));
        NSUInteger *stack = calloc(count, sizeof(NSUInteger));
        if (!seen || !stack) {
            free(seen);
            free(stack);
            return NO;
        }
        NSUInteger top = 0;
        stack[top++] = from;
        seen[from] = YES;
        BOOL found = NO;
        while (top > 0 && !found) {
            NSUInteger node = stack[--top];
            for (NSNumber *next in successors[node]) {
                NSUInteger value = next.unsignedIntegerValue;
                if (value == to) {
                    found = YES;
                    break;
                }
                if (seen[value]) continue;
                seen[value] = YES;
                stack[top++] = value;
            }
        }
        free(seen);
        free(stack);
        return found;
    };

    // Soft: LOOT "after" rules, only within a tier and only when they stay acyclic. Candidate
    // edges are applied in a stable (name, target) order so contradictory rules resolve the same
    // way regardless of the incoming load order — sorting the output twice is a fixed point.
    // User rules come first: an explicit "load after" the user just edited must win over an
    // opposing masterlist edge (a genuine conflict still degrades to a cycle warning).
    NSMutableArray<NSArray<NSNumber *> *> *softCandidates = [NSMutableArray array];
    NSMutableArray<NSArray<NSNumber *> *> *masterlistCandidates = [NSMutableArray array];
    for (NSUInteger i = 0; i < count; i++) {
        for (NSString *target in user[lowers[i]][@"after"]) {
            NSString *targetLower = target.lastPathComponent.lowercaseString;
            if (targetLower.length == 0) continue;
            for (NSUInteger j = 0; j < count; j++) {
                if (j == i || ![lowers[j] isEqualToString:targetLower]) continue;
                // The tier partition (pinned base, masters, regular plugins) always wins, so a
                // user edge can only pull a plugin later within its own or a later tier.
                if (tiers[j] <= tiers[i]) [softCandidates addObject:@[@(j), @(i)]];
                break;
            }
        }
    }
    for (NSUInteger i = 0; i < count; i++) {
        for (NSString *target in rules[lowers[i]][@"after"]) {
            NSString *targetLower = target.lastPathComponent.lowercaseString;
            if (targetLower.length == 0) continue;
            for (NSUInteger j = 0; j < count; j++) {
                if (j == i || ![lowers[j] isEqualToString:targetLower]) continue;
                if (tiers[j] == tiers[i]) [masterlistCandidates addObject:@[@(j), @(i)]];
                break;
            }
        }
    }
    // Each family is sorted on its own so user edits keep precedence over masterlist edges.
    NSComparator candidateOrder = ^NSComparisonResult(NSArray<NSNumber *> *a, NSArray<NSNumber *> *b) {
        NSComparisonResult bySource = [lowers[a[0].unsignedIntegerValue]
            caseInsensitiveCompare:lowers[b[0].unsignedIntegerValue]];
        if (bySource != NSOrderedSame) return bySource;
        return [lowers[a[1].unsignedIntegerValue]
            caseInsensitiveCompare:lowers[b[1].unsignedIntegerValue]];
    };
    [softCandidates sortUsingComparator:candidateOrder];
    [masterlistCandidates sortUsingComparator:candidateOrder];
    for (NSUInteger round = 0; round < 2; round++) {
        NSMutableSet<NSString *> *recorded = [NSMutableSet set];
        for (NSArray<NSNumber *> *candidate in (round == 0 ? softCandidates : masterlistCandidates)) {
            NSUInteger from = candidate[0].unsignedIntegerValue;   // must load first
            NSUInteger to = candidate[1].unsignedIntegerValue;     // "loads after"
            if ([successors[from] containsObject:@(to)]) continue;
            if (reachable(to, from)) {
                // One warning per rule, however many times the pattern matched.
                NSString *key = [NSString stringWithFormat:@"%lu>%lu", (unsigned long)from, (unsigned long)to];
                if ([recorded containsObject:key]) continue;
                [recorded addObject:key];
                [softWarnings addObject:[NSString stringWithFormat:
                    @"Ignored LOOT rule “%@ loads after %@”: it would create a load-order cycle.",
                    names[to], names[from]]];
                continue;
            }
            addEdge(from, to);
        }
    }

    // ---- Kahn with a min-heap keyed by (tier, group rank, official order, original index) ----
    NSMutableArray<NSNumber *> *order = [NSMutableArray arrayWithCapacity:count];
    NSUInteger heapCount = 0;
    for (NSUInteger i = 0; i < count; i++) {
        if (indegree[i] != 0) continue;
        FNVSortHeapPush(heap, &heapCount, (FNVSortHeapEntry){(NSInteger)tiers[i], groupRanks[i], officialRanks[i], i});
    }
    while (order.count < count) {
        NSUInteger node = count;
        if (heapCount > 0) {
            do {
                node = FNVSortHeapPop(heap, &heapCount).number;
            } while (node < count && emitted[node] && heapCount > 0);
            if (node >= count || emitted[node]) node = count;
        }
        if (node >= count) {
            // Hard cycle (corrupt circular MAST dependencies): break it at the best remaining node.
            FNVSortHeapEntry bestEntry = {0, 0, 0, 0};
            NSUInteger best = count;
            for (NSUInteger i = 0; i < count; i++) {
                if (emitted[i]) continue;
                FNVSortHeapEntry candidate = {(NSInteger)tiers[i], groupRanks[i], officialRanks[i], i};
                if (best == count || FNVSortHeapLess(candidate, bestEntry)) {
                    best = i;
                    bestEntry = candidate;
                }
            }
            if (best == count) break;
            NSMutableArray<NSString *> *cycleNames = [NSMutableArray array];
            for (NSUInteger i = 0; i < count && cycleNames.count < 6; i++) {
                if (!emitted[i] && indegree[i] > 0) [cycleNames addObject:names[i]];
            }
            if (cycleNames.count == 6) [cycleNames addObject:@"…"];
            [cycleWarnings addObject:[NSString stringWithFormat:
                @"Circular master dependency among %@; broke the cycle at “%@”.",
                [cycleNames componentsJoinedByString:@", "], names[best]]];
            node = best;
            indegree[node] = 0;
        }
        if (emitted[node]) continue;
        emitted[node] = YES;
        [order addObject:@(node)];
        for (NSNumber *next in successors[node]) {
            NSUInteger value = next.unsignedIntegerValue;
            if (emitted[value] || indegree[value] == 0) continue;
            indegree[value] -= 1;
            if (indegree[value] == 0) {
                FNVSortHeapPush(heap, &heapCount,
                                (FNVSortHeapEntry){(NSInteger)tiers[value], groupRanks[value], officialRanks[value], value});
            }
        }
    }
    // Defensive: never drop a plugin, keep the original relative order for leftovers.
    for (NSUInteger i = 0; i < count; i++) {
        if (!emitted[i]) {
            emitted[i] = YES;
            [order addObject:@(i)];
        }
    }

    // ---- result assembly --------------------------------------------------------------------
    NSMutableArray<NSString *> *sortedNames = [NSMutableArray arrayWithCapacity:count];
    NSMutableArray<NSString *> *changes = [NSMutableArray array];
    NSMutableDictionary<NSString *, NSString *> *notes = [NSMutableDictionary dictionary];
    NSMutableArray<NSString *> *warnings = [NSMutableArray array];
    for (NSUInteger newIndex = 0; newIndex < order.count; newIndex++) {
        NSUInteger oldIndex = order[newIndex].unsignedIntegerValue;
        [sortedNames addObject:names[oldIndex]];
        if (oldIndex != newIndex) {
            [changes addObject:[NSString stringWithFormat:@"%02lu -> %02lu  %@",
                                (unsigned long)oldIndex, (unsigned long)newIndex, names[oldIndex]]];
        }
    }
    [warnings addObjectsFromArray:cycleWarnings];
    [warnings addObjectsFromArray:softWarnings];

    for (NSUInteger i = 0; i < count; i++) {
        NSDictionary *rule = rules[lowers[i]];
        if (!rule) continue;
        NSMutableArray<NSString *> *lines = [NSMutableArray array];
        NSMutableSet<NSString *> *seenLines = [NSMutableSet set];
        for (NSDictionary *message in rule[@"msgs"]) {
            NSString *content = message[@"content"];
            NSString *type = message[@"type"] ?: @"say";
            if (![content isKindOfClass:NSString.class] || content.length == 0) continue;
            if ([type isEqualToString:@"warn"] || [type isEqualToString:@"error"]) {
                NSString *entry = [NSString stringWithFormat:@"%@: %@",
                                   [type isEqualToString:@"error"] ? @"Error" : @"Warning", content];
                if ([seenLines containsObject:entry]) continue;
                [seenLines addObject:entry];
                [lines addObject:entry];
                [warnings addObject:[NSString stringWithFormat:@"%@: %@", names[i], content]];
            } else {
                [lines addObject:content];
            }
        }
        for (NSString *required in rule[@"req"]) {
            NSString *requiredLower = required.lastPathComponent.lowercaseString;
            if (requiredLower.length == 0) continue;
            if ([activeLower containsObject:requiredLower]) continue;
            NSString *warning = [NSString stringWithFormat:@"Requires “%@”, which is not installed.", required];
            [lines addObject:warning];
            [warnings addObject:warning];
        }
        for (NSString *incompatible in rule[@"inc"]) {
            NSString *incompatibleLower = incompatible.lastPathComponent.lowercaseString;
            if (![activeLower containsObject:incompatibleLower]) continue;
            NSString *warning = [NSString stringWithFormat:@"%@ is incompatible with “%@”.",
                                 names[i], incompatible];
            [lines addObject:warning];
            [warnings addObject:warning];
        }
        if (lines.count) notes[lowers[i]] = [lines componentsJoinedByString:@"\n"];
    }

    result.sortedNames = sortedNames;
    result.changes = changes;
    result.warnings = warnings;
    result.pluginNotes = notes;
    result.movedCount = changes.count;

    free(tiers);
    free(groupRanks);
    free(officialRanks);
    free(indegree);
    free(emitted);
    free(heap);
    return result;
}

@end
