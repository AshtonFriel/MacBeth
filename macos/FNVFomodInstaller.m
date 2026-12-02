#import "FNVFomodInstaller.h"

#pragma mark - Path helpers

static NSString *FNVFomodNormalizeSlashes(NSString *path) {
    if (path.length == 0) return @"";
    return [path stringByReplacingOccurrencesOfString:@"\\" withString:@"/"];
}

// Collapse "." and duplicate separators, drop a leading separator; keeps case and order.
static NSString *FNVFomodCleanRelativePath(NSString *path) {
    NSString *norm = FNVFomodNormalizeSlashes(path);
    if (norm.length == 0) return @"";
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    for (NSString *component in [norm componentsSeparatedByString:@"/"]) {
        if (component.length == 0 || [component isEqualToString:@"."]) continue;
        [parts addObject:component];
    }
    return [parts componentsJoinedByString:@"/"];
}

// Destinations always map into the virtual Data/ root: strip a leading "Data/" (or a lone "Data").
static NSString *FNVFomodNormalizeDestination(NSString *destination) {
    NSString *clean = FNVFomodCleanRelativePath(destination);
    if (clean.length == 0) return @"";
    NSMutableArray<NSString *> *parts = [NSMutableArray arrayWithArray:[clean componentsSeparatedByString:@"/"]];
    if (parts.count > 0 && [parts[0] caseInsensitiveCompare:@"Data"] == NSOrderedSame) {
        [parts removeObjectAtIndex:0];
    }
    return [parts componentsJoinedByString:@"/"];
}

static NSString *FNVFomodJoinRelative(NSString *base, NSString *leaf) {
    if (base.length == 0) return leaf ?: @"";
    if (leaf.length == 0) return base;
    return [base stringByAppendingPathComponent:leaf];
}

static BOOL FNVFomodIsDirectory(NSString *path) {
    BOOL isDir = NO;
    if (path.length == 0) return NO;
    if (![NSFileManager.defaultManager fileExistsAtPath:path isDirectory:&isDir]) return NO;
    return isDir;
}

static BOOL FNVFomodIsFile(NSString *path) {
    BOOL isDir = NO;
    if (path.length == 0) return NO;
    if (![NSFileManager.defaultManager fileExistsAtPath:path isDirectory:&isDir]) return NO;
    return !isDir;
}

// Case-insensitive, component-by-component lookup below root. Returns nil when absent.
static NSString *FNVFomodResolvePath(NSString *root, NSString *relativePath) {
    if (root.length == 0) return nil;
    NSString *clean = FNVFomodCleanRelativePath(relativePath);
    if (clean.length == 0) return root;
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *current = root;
    for (NSString *component in [clean componentsSeparatedByString:@"/"]) {
        NSString *direct = [current stringByAppendingPathComponent:component];
        if ([fm fileExistsAtPath:direct]) {
            current = direct;
            continue;
        }
        NSString *match = nil;
        for (NSString *leaf in [fm contentsOfDirectoryAtPath:current error:NULL]) {
            if ([leaf caseInsensitiveCompare:component] == NSOrderedSame) {
                match = leaf;
                break;
            }
        }
        if (match.length == 0) return nil;
        current = [current stringByAppendingPathComponent:match];
    }
    return current;
}

static NSString *FNVFomodFindCaseInsensitiveChild(NSString *dir, NSString *name) {
    if (dir.length == 0 || name.length == 0) return nil;
    for (NSString *leaf in [NSFileManager.defaultManager contentsOfDirectoryAtPath:dir error:NULL]) {
        if ([leaf caseInsensitiveCompare:name] == NSOrderedSame) {
            return [dir stringByAppendingPathComponent:leaf];
        }
    }
    return nil;
}

static BOOL FNVFomodIsIgnoredLeaf(NSString *leaf) {
    if ([leaf isEqualToString:@".DS_Store"]) return YES;
    if ([leaf caseInsensitiveCompare:@"__MACOSX"] == NSOrderedSame) return YES;
    return NO;
}

#pragma mark - XML helpers

@interface NSXMLElement (FNVFomodSupport)
@property (nonatomic, readonly) NSString *fnv_localName;
@property (nonatomic, readonly) NSArray<NSXMLElement *> *fnv_childElements;
- (NSArray<NSXMLElement *> *)fnv_childElementsNamed:(NSString *)name;
- (NSXMLElement *)fnv_firstChildElementNamed:(NSString *)name;
- (NSXMLElement *)fnv_firstDescendantNamed:(NSString *)name;
- (NSString *)fnv_attributeNamed:(NSString *)name;
- (BOOL)fnv_boolAttributeNamed:(NSString *)name defaultValue:(BOOL)fallback;
@end

@implementation NSXMLElement (FNVFomodSupport)

- (NSString *)fnv_localName {
    NSString *name = self.localName;
    return name.length ? name : (self.name ?: @"");
}

- (NSArray<NSXMLElement *> *)fnv_childElements {
    NSMutableArray<NSXMLElement *> *out = [NSMutableArray array];
    for (NSXMLNode *node in self.children) {
        if (node.kind == NSXMLElementKind) [out addObject:(NSXMLElement *)node];
    }
    return out;
}

- (NSArray<NSXMLElement *> *)fnv_childElementsNamed:(NSString *)name {
    NSMutableArray<NSXMLElement *> *out = [NSMutableArray array];
    for (NSXMLElement *element in self.fnv_childElements) {
        if ([element.fnv_localName caseInsensitiveCompare:name] == NSOrderedSame) [out addObject:element];
    }
    return out;
}

- (NSXMLElement *)fnv_firstChildElementNamed:(NSString *)name {
    for (NSXMLElement *element in self.fnv_childElements) {
        if ([element.fnv_localName caseInsensitiveCompare:name] == NSOrderedSame) return element;
    }
    return nil;
}

- (NSXMLElement *)fnv_firstDescendantNamed:(NSString *)name {
    for (NSXMLElement *element in self.fnv_childElements) {
        if ([element.fnv_localName caseInsensitiveCompare:name] == NSOrderedSame) return element;
        NSXMLElement *nested = [element fnv_firstDescendantNamed:name];
        if (nested) return nested;
    }
    return nil;
}

- (NSString *)fnv_attributeNamed:(NSString *)name {
    for (NSXMLNode *attribute in self.attributes) {
        if ([attribute.name caseInsensitiveCompare:name] == NSOrderedSame) return attribute.stringValue ?: @"";
    }
    return nil;
}

- (BOOL)fnv_boolAttributeNamed:(NSString *)name defaultValue:(BOOL)fallback {
    NSString *value = [[self fnv_attributeNamed:name] ?: @""
        stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].lowercaseString;
    if ([value isEqualToString:@"true"] || [value isEqualToString:@"1"] || [value isEqualToString:@"yes"]) return YES;
    if ([value isEqualToString:@"false"] || [value isEqualToString:@"0"] || [value isEqualToString:@"no"]) return NO;
    return fallback;
}

@end

static NSString *FNVFomodTrimmed(NSString *text) {
    return [(text ?: @"") stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
}

// A repaired (tidy) document is only trustworthy when it actually carries FOMOD content: libxml
// happily turns plain prose into a document with an empty root element.
static BOOL FNVFomodDocumentHasContent(NSXMLDocument *document) {
    NSXMLElement *root = document.rootElement;
    if (!root) return NO;
    if (root.fnv_childElements.count > 0) return YES;
    if (root.attributes.count > 0) return YES;
    return FNVFomodTrimmed(root.stringValue).length > 0;
}

// Strict parse first (UTF-8 / UTF-16 with or without BOM), then Windows-1252 and tidy fallbacks.
static NSXMLDocument *FNVFomodLoadXMLDocument(NSString *path, NSError **outError) {
    if (path.length == 0 || !FNVFomodIsFile(path)) {
        if (outError) {
            *outError = [NSError errorWithDomain:@"FNVFomodInstaller"
                                            code:1
                                        userInfo:@{NSLocalizedDescriptionKey: @"FOMOD XML file not found"}];
        }
        return nil;
    }
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (data.length == 0) {
        if (outError) {
            *outError = [NSError errorWithDomain:@"FNVFomodInstaller"
                                            code:2
                                        userInfo:@{NSLocalizedDescriptionKey:
                                                       [NSString stringWithFormat:@"%@ is empty",
                                                          path.lastPathComponent]}];
        }
        return nil;
    }

    NSError *strictError = nil;
    NSXMLDocument *document = [[NSXMLDocument alloc] initWithData:data options:0 error:&strictError];
    if (document.rootElement) return document;

    // Fallback 1: re-decode as Windows-1252 / UTF-8 and hand libxml clean UTF-8 bytes.
    NSString *decoded = [[NSString alloc] initWithData:data encoding:NSWindowsCP1252StringEncoding];
    if (decoded.length == 0) decoded = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (decoded.length > 0 && [decoded characterAtIndex:0] == 0xFEFF) {
        decoded = [decoded substringFromIndex:1];
    }
    if (decoded.length > 0) {
        NSData *utf8 = [decoded dataUsingEncoding:NSUTF8StringEncoding];
        if (utf8.length > 0) {
            NSError *error = nil;
            NSXMLDocument *retry = [[NSXMLDocument alloc] initWithData:utf8 options:0 error:&error];
            if (retry.rootElement) return retry;
            error = nil;
            retry = [[NSXMLDocument alloc] initWithData:utf8 options:NSXMLDocumentTidyXML error:&error];
            if (FNVFomodDocumentHasContent(retry)) return retry;
        }
    }

    // Fallback 2: let libxml repair the original bytes in place.
    NSError *tidyError = nil;
    NSXMLDocument *tidy = [[NSXMLDocument alloc] initWithData:data options:NSXMLDocumentTidyXML error:&tidyError];
    if (FNVFomodDocumentHasContent(tidy)) return tidy;

    if (outError) {
        NSString *detail = strictError.localizedDescription ?: tidyError.localizedDescription ?: @"unknown XML error";
        *outError = [NSError errorWithDomain:@"FNVFomodInstaller"
                                        code:3
                                    userInfo:@{NSLocalizedDescriptionKey:
                                                   [NSString stringWithFormat:@"Could not parse %@: %@",
                                                      path.lastPathComponent, detail]}];
    }
    return nil;
}

#pragma mark - Model

typedef NS_ENUM(NSInteger, FNVFomodPluginType) {
    FNVFomodPluginTypeNotUsable = 0,
    FNVFomodPluginTypeRequired,
    FNVFomodPluginTypeRecommended,
    FNVFomodPluginTypeOptional,
    FNVFomodPluginTypeCouldBeUsable,
};

typedef NS_ENUM(NSInteger, FNVFomodGroupType) {
    FNVFomodGroupTypeSelectExactlyOne = 0,
    FNVFomodGroupTypeSelectAtMostOne,
    FNVFomodGroupTypeSelectAtLeastOne,
    FNVFomodGroupTypeSelectAny,
    FNVFomodGroupTypeSelectAll,
};

@interface FNVFomodFileOp : FNVFomodCopyOp
@property (nonatomic, copy) NSString *rawDestination;   // as written in the XML (may end with "/")
@property (nonatomic) BOOL rawDirectoryHint;            // empty destination or trailing separator
@property (nonatomic) BOOL alwaysInstall;
@property (nonatomic) BOOL installIfUsable;
@end

@implementation FNVFomodFileOp
@end

@interface FNVFomodPlugin : NSObject
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *summary;
@property (nonatomic, copy) NSString *imagePath;
@property (nonatomic, strong) NSArray<FNVFomodFileOp *> *files;
@property (nonatomic, strong) NSDictionary<NSString *, NSString *> *conditionFlags;
@property (nonatomic, strong) NSXMLElement *typeDescriptor;
@end

@implementation FNVFomodPlugin
@end

@interface FNVFomodGroup : NSObject
@property (nonatomic, copy) NSString *name;
@property (nonatomic) FNVFomodGroupType type;
@property (nonatomic, strong) NSArray<FNVFomodPlugin *> *plugins;
@property (nonatomic, strong) NSMutableSet<FNVFomodPlugin *> *selected;
@property (nonatomic) BOOL noneSelected;   // SelectAtMostOne synthetic "None" option
@end

@implementation FNVFomodGroup
@end

@interface FNVFomodStep : NSObject
@property (nonatomic, copy) NSString *name;
@property (nonatomic, strong) NSXMLElement *visibleElement;
@property (nonatomic, strong) NSArray<FNVFomodGroup *> *groups;
@end

@implementation FNVFomodStep
@end

@interface FNVFomodConditionalPattern : NSObject
@property (nonatomic, strong) NSXMLElement *dependencies;
@property (nonatomic, strong) NSArray<FNVFomodFileOp *> *files;
@end

@implementation FNVFomodConditionalPattern
@end

@interface FNVFomodConfig : NSObject
@property (nonatomic, copy) NSString *modName;
@property (nonatomic, copy) NSString *author;
@property (nonatomic, copy) NSString *version;
@property (nonatomic, copy) NSString *moduleImage;
@property (nonatomic, strong) NSArray<FNVFomodFileOp *> *requiredFiles;
@property (nonatomic, strong) NSArray<FNVFomodStep *> *steps;
@property (nonatomic, strong) NSArray<FNVFomodConditionalPattern *> *conditionals;
@end

@implementation FNVFomodConfig
@end

@implementation FNVFomodCopyOp
@end

@implementation FNVFomodInstallPlan
@end

#pragma mark - Dependency evaluation

static BOOL FNVFomodEvaluateDependencies(NSXMLElement *dependencies,
                                         NSDictionary<NSString *, NSString *> *flags,
                                         FNVFomodFileStateResolver fileStateBlock);

static FNVFomodFileState FNVFomodFileStateFromName(NSString *state) {
    NSString *lower = FNVFomodTrimmed(state).lowercaseString;
    if ([lower isEqualToString:@"inactive"]) return FNVFomodFileStateInactive;
    if ([lower isEqualToString:@"missing"]) return FNVFomodFileStateMissing;
    return FNVFomodFileStateActive;   // spec default
}

static BOOL FNVFomodEvaluateFileDependency(NSXMLElement *element,
                                           FNVFomodFileStateResolver fileStateBlock) {
    NSString *rawPath = [element fnv_attributeNamed:@"file"];
    if (rawPath.length == 0) return NO;
    FNVFomodFileState expected = FNVFomodFileStateFromName([element fnv_attributeNamed:@"state"]);
    if (!fileStateBlock) return expected == FNVFomodFileStateMissing;

    NSString *path = FNVFomodCleanRelativePath(rawPath);
    if (path.length == 0) path = rawPath;
    FNVFomodFileState actual = fileStateBlock(path);
    if (actual == FNVFomodFileStateMissing) {
        NSString *leaf = path.lastPathComponent;
        if (leaf.length > 0 && ![leaf isEqualToString:path]) actual = fileStateBlock(leaf);
    }
    return actual == expected;
}

static NSString *FNVFomodFlagValue(NSString *flagName, NSDictionary<NSString *, NSString *> *flags) {
    for (NSString *key in flags) {
        if ([key caseInsensitiveCompare:flagName] == NSOrderedSame) return flags[key];
    }
    return nil;
}

static BOOL FNVFomodEvaluateFlagDependency(NSXMLElement *element,
                                           NSDictionary<NSString *, NSString *> *flags) {
    NSString *flagName = FNVFomodTrimmed([element fnv_attributeNamed:@"flag"]);
    if (flagName.length == 0) return NO;
    NSString *expected = FNVFomodTrimmed([element fnv_attributeNamed:@"value"]);
    NSString *current = FNVFomodTrimmed(FNVFomodFlagValue(flagName, flags));
    // An empty <flagDependency value=""> matches a flag that is unset or empty.
    if (expected.length == 0) return current.length == 0;
    return [current caseInsensitiveCompare:expected] == NSOrderedSame;
}

static BOOL FNVFomodEvaluateDependencies(NSXMLElement *dependencies,
                                         NSDictionary<NSString *, NSString *> *flags,
                                         FNVFomodFileStateResolver fileStateBlock) {
    if (!dependencies) return YES;
    NSArray<NSXMLElement *> *children = dependencies.fnv_childElements;
    if (children.count == 0) return YES;

    NSString *operatorName = FNVFomodTrimmed([dependencies fnv_attributeNamed:@"operator"]).lowercaseString;
    BOOL useOr = [operatorName isEqualToString:@"or"];
    BOOL sawRecognized = NO;
    BOOL allTrue = YES;
    BOOL anyTrue = NO;

    for (NSXMLElement *child in children) {
        NSString *name = child.fnv_localName.lowercaseString;
        BOOL value = YES;
        BOOL recognized = YES;
        if ([name isEqualToString:@"filedependency"]) {
            value = FNVFomodEvaluateFileDependency(child, fileStateBlock);
        } else if ([name isEqualToString:@"flagdependency"]) {
            value = FNVFomodEvaluateFlagDependency(child, flags);
        } else if ([name isEqualToString:@"dependencies"]) {
            value = FNVFomodEvaluateDependencies(child, flags, fileStateBlock);
        } else if ([name isEqualToString:@"gamedependency"] || [name isEqualToString:@"fommdependency"] ||
                   [name isEqualToString:@"fosedependency"] || [name isEqualToString:@"nvsedependency"] ||
                   [name isEqualToString:@"sksedependency"]) {
            // Windows version / script-extender gates must never block MacBeth.
            value = YES;
        } else {
            recognized = NO;   // <type>/<pattern> belong to typeDescriptor patterns
        }
        if (!recognized) continue;
        sawRecognized = YES;
        allTrue = allTrue && value;
        anyTrue = anyTrue || value;
    }
    if (!sawRecognized) return YES;
    return useOr ? anyTrue : allTrue;
}

#pragma mark - Type descriptors

static FNVFomodPluginType FNVFomodPluginTypeFromName(NSString *name) {
    NSString *lower = FNVFomodTrimmed(name).lowercaseString;
    if ([lower isEqualToString:@"required"]) return FNVFomodPluginTypeRequired;
    if ([lower isEqualToString:@"recommended"]) return FNVFomodPluginTypeRecommended;
    if ([lower isEqualToString:@"notusable"]) return FNVFomodPluginTypeNotUsable;
    if ([lower isEqualToString:@"couldbeusable"]) return FNVFomodPluginTypeCouldBeUsable;
    return FNVFomodPluginTypeOptional;
}

static FNVFomodPluginType FNVFomodEvaluatePluginType(FNVFomodPlugin *plugin,
                                                     NSDictionary<NSString *, NSString *> *flags,
                                                     FNVFomodFileStateResolver fileStateBlock) {
    NSXMLElement *descriptor = plugin.typeDescriptor;
    if (!descriptor) return FNVFomodPluginTypeOptional;

    // <typeDescriptor><type name="Required"/></typeDescriptor>
    NSXMLElement *fixedType = [descriptor fnv_firstChildElementNamed:@"type"];
    if (fixedType) return FNVFomodPluginTypeFromName([fixedType fnv_attributeNamed:@"name"]);

    // <typeDescriptor><dependencyType><defaultType .../><patterns>...</patterns></dependencyType>
    NSXMLElement *container = [descriptor fnv_firstChildElementNamed:@"dependencyType"] ?: descriptor;
    FNVFomodPluginType type = FNVFomodPluginTypeOptional;
    NSXMLElement *defaultType = [container fnv_firstChildElementNamed:@"defaultType"];
    if (defaultType) type = FNVFomodPluginTypeFromName([defaultType fnv_attributeNamed:@"name"]);

    NSXMLElement *patterns = [container fnv_firstChildElementNamed:@"patterns"];
    if (!patterns) return type;
    for (NSXMLElement *pattern in [patterns fnv_childElementsNamed:@"pattern"]) {
        NSXMLElement *typeElement = [pattern fnv_firstChildElementNamed:@"type"];
        if (!typeElement) continue;
        NSXMLElement *deps = [pattern fnv_firstChildElementNamed:@"dependencies"];
        if (FNVFomodEvaluateDependencies(deps, flags, fileStateBlock)) {
            return FNVFomodPluginTypeFromName([typeElement fnv_attributeNamed:@"name"]);
        }
    }
    return type;
}

static BOOL FNVFomodPluginIsRecommended(FNVFomodPluginType type) {
    return type == FNVFomodPluginTypeRequired || type == FNVFomodPluginTypeRecommended;
}

#pragma mark - Parsing

static NSArray<FNVFomodFileOp *> *FNVFomodParseFileOperations(NSXMLElement *filesElement) {
    NSMutableArray<FNVFomodFileOp *> *ops = [NSMutableArray array];
    if (!filesElement) return ops;
    for (NSXMLElement *child in filesElement.fnv_childElements) {
        NSString *name = child.fnv_localName.lowercaseString;
        BOOL isFolder = [name isEqualToString:@"folder"];
        if (!isFolder && ![name isEqualToString:@"file"]) continue;

        NSString *rawSource = [child fnv_attributeNamed:@"source"] ?: @"";
        NSString *source = FNVFomodCleanRelativePath(rawSource);
        if (source.length == 0) {
            // <folder source="."/> means "the whole package root".
            NSString *trimmed = FNVFomodTrimmed(rawSource);
            if (!isFolder || (trimmed.length > 0 && ![trimmed isEqualToString:@"."])) continue;
            source = @"";
        }

        NSString *rawDestination = FNVFomodNormalizeSlashes([child fnv_attributeNamed:@"destination"] ?: @"");
        FNVFomodFileOp *op = [[FNVFomodFileOp alloc] init];
        op.source = source;
        op.rawDestination = rawDestination;
        op.rawDirectoryHint = (rawDestination.length == 0 || [rawDestination hasSuffix:@"/"]);
        op.destination = FNVFomodNormalizeDestination(rawDestination);
        op.isFolder = isFolder;
        op.priority = [[child fnv_attributeNamed:@"priority"] integerValue];
        op.alwaysInstall = [child fnv_boolAttributeNamed:@"alwaysInstall" defaultValue:NO];
        op.installIfUsable = [child fnv_boolAttributeNamed:@"installIfUsable" defaultValue:NO];
        [ops addObject:op];
    }
    return ops;
}

static NSArray<FNVFomodPlugin *> *FNVFomodParsePlugins(NSXMLElement *pluginsElement) {
    NSMutableArray<FNVFomodPlugin *> *plugins = [NSMutableArray array];
    if (!pluginsElement) return plugins;
    for (NSXMLElement *element in pluginsElement.fnv_childElements) {
        if ([element.fnv_localName caseInsensitiveCompare:@"plugin"] != NSOrderedSame) continue;
        FNVFomodPlugin *plugin = [[FNVFomodPlugin alloc] init];
        plugin.name = FNVFomodTrimmed([element fnv_attributeNamed:@"name"]);
        if (plugin.name.length == 0) plugin.name = @"Option";

        plugin.summary = FNVFomodTrimmed([element fnv_firstChildElementNamed:@"description"].stringValue);
        NSXMLElement *image = [element fnv_firstChildElementNamed:@"image"];
        plugin.imagePath = FNVFomodCleanRelativePath([image fnv_attributeNamed:@"path"] ?: @"");
        plugin.files = FNVFomodParseFileOperations([element fnv_firstChildElementNamed:@"files"]);

        NSMutableDictionary<NSString *, NSString *> *flags = [NSMutableDictionary dictionary];
        NSXMLElement *conditionFlags = [element fnv_firstChildElementNamed:@"conditionFlags"];
        for (NSXMLElement *flag in conditionFlags.fnv_childElements) {
            if ([flag.fnv_localName caseInsensitiveCompare:@"flag"] != NSOrderedSame) continue;
            NSString *flagName = FNVFomodTrimmed([flag fnv_attributeNamed:@"name"]);
            if (flagName.length == 0) continue;
            flags[flagName] = FNVFomodTrimmed(flag.stringValue);
        }
        plugin.conditionFlags = flags;
        plugin.typeDescriptor = [element fnv_firstChildElementNamed:@"typeDescriptor"];
        [plugins addObject:plugin];
    }

    NSString *order = FNVFomodTrimmed([pluginsElement fnv_attributeNamed:@"order"]).lowercaseString;
    if ([order isEqualToString:@"ascending"]) {
        return [plugins sortedArrayUsingComparator:^NSComparisonResult(FNVFomodPlugin *a, FNVFomodPlugin *b) {
            return [a.name caseInsensitiveCompare:b.name];
        }];
    }
    if ([order isEqualToString:@"descending"]) {
        return [plugins sortedArrayUsingComparator:^NSComparisonResult(FNVFomodPlugin *a, FNVFomodPlugin *b) {
            return [b.name caseInsensitiveCompare:a.name];
        }];
    }
    return plugins;
}

static FNVFomodGroupType FNVFomodGroupTypeFromName(NSString *name) {
    NSString *lower = FNVFomodTrimmed(name).lowercaseString;
    if ([lower isEqualToString:@"selectexactlyone"]) return FNVFomodGroupTypeSelectExactlyOne;
    if ([lower isEqualToString:@"selectatmostone"]) return FNVFomodGroupTypeSelectAtMostOne;
    if ([lower isEqualToString:@"selectatleastone"]) return FNVFomodGroupTypeSelectAtLeastOne;
    if ([lower isEqualToString:@"selectall"]) return FNVFomodGroupTypeSelectAll;
    return FNVFomodGroupTypeSelectAny;
}

static NSArray<FNVFomodGroup *> *FNVFomodParseGroups(NSXMLElement *groupsElement) {
    NSMutableArray<FNVFomodGroup *> *groups = [NSMutableArray array];
    if (!groupsElement) return groups;
    for (NSXMLElement *element in groupsElement.fnv_childElements) {
        if ([element.fnv_localName caseInsensitiveCompare:@"group"] != NSOrderedSame) continue;
        FNVFomodGroup *group = [[FNVFomodGroup alloc] init];
        group.name = FNVFomodTrimmed([element fnv_attributeNamed:@"name"]);
        if (group.name.length == 0) group.name = @"Options";
        group.type = FNVFomodGroupTypeFromName([element fnv_attributeNamed:@"type"]);
        // Some packs place <plugin> elements directly inside <group>.
        NSXMLElement *pluginsElement = [element fnv_firstChildElementNamed:@"plugins"] ?: element;
        group.plugins = FNVFomodParsePlugins(pluginsElement);
        group.selected = [NSMutableSet set];
        [groups addObject:group];
    }
    return groups;
}

static NSArray<FNVFomodStep *> *FNVFomodParseSteps(NSXMLElement *root) {
    NSXMLElement *installSteps = [root fnv_firstChildElementNamed:@"installSteps"];
    NSArray<NSXMLElement *> *stepElements = installSteps
        ? [installSteps fnv_childElementsNamed:@"installStep"]
        : [root fnv_childElementsNamed:@"installStep"];

    NSMutableArray<FNVFomodStep *> *steps = [NSMutableArray array];
    for (NSXMLElement *element in stepElements) {
        FNVFomodStep *step = [[FNVFomodStep alloc] init];
        step.name = FNVFomodTrimmed([element fnv_attributeNamed:@"name"]);
        if (step.name.length == 0) {
            step.name = [NSString stringWithFormat:@"Step %lu", (unsigned long)steps.count + 1];
        }
        step.visibleElement = [element fnv_firstChildElementNamed:@"visible"] ?:
                              [element fnv_firstChildElementNamed:@"visibleWhen"];
        NSXMLElement *optionalGroups = [element fnv_firstChildElementNamed:@"optionalFileGroups"];
        step.groups = FNVFomodParseGroups(optionalGroups ?: element);
        [steps addObject:step];
    }

    if (installSteps) {
        NSString *order = FNVFomodTrimmed([installSteps fnv_attributeNamed:@"order"]).lowercaseString;
        if ([order isEqualToString:@"ascending"]) {
            return [steps sortedArrayUsingComparator:^NSComparisonResult(FNVFomodStep *a, FNVFomodStep *b) {
                return [a.name caseInsensitiveCompare:b.name];
            }];
        }
        if ([order isEqualToString:@"descending"]) {
            return [steps sortedArrayUsingComparator:^NSComparisonResult(FNVFomodStep *a, FNVFomodStep *b) {
                return [b.name caseInsensitiveCompare:a.name];
            }];
        }
    }
    return steps;
}

static NSArray<FNVFomodConditionalPattern *> *FNVFomodParseConditionals(NSXMLElement *root) {
    NSMutableArray<FNVFomodConditionalPattern *> *patterns = [NSMutableArray array];
    NSXMLElement *conditional = [root fnv_firstChildElementNamed:@"conditionalFileInstalls"];
    NSXMLElement *patternsElement = [conditional fnv_firstChildElementNamed:@"patterns"];
    if (!patternsElement) return patterns;
    for (NSXMLElement *element in [patternsElement fnv_childElementsNamed:@"pattern"]) {
        FNVFomodConditionalPattern *pattern = [[FNVFomodConditionalPattern alloc] init];
        pattern.dependencies = [element fnv_firstChildElementNamed:@"dependencies"];
        pattern.files = FNVFomodParseFileOperations([element fnv_firstChildElementNamed:@"files"]);
        [patterns addObject:pattern];
    }
    return patterns;
}

static FNVFomodConfig *FNVFomodParseConfig(NSString *packageRoot, NSString *configPath, NSError **outError) {
    NSXMLDocument *document = FNVFomodLoadXMLDocument(configPath, outError);
    NSXMLElement *root = document.rootElement;
    if (!root) {
        if (outError && !*outError) {
            *outError = [NSError errorWithDomain:@"FNVFomodInstaller"
                                            code:4
                                        userInfo:@{NSLocalizedDescriptionKey: @"FOMOD XML has no root element"}];
        }
        return nil;
    }
    (void)packageRoot;

    FNVFomodConfig *config = [[FNVFomodConfig alloc] init];

    NSXMLElement *moduleName = [root fnv_firstChildElementNamed:@"moduleName"] ?:
                               [root fnv_firstDescendantNamed:@"moduleName"];
    config.modName = FNVFomodTrimmed(moduleName.stringValue);

    NSXMLElement *moduleImage = [root fnv_firstChildElementNamed:@"moduleImage"] ?:
                                [root fnv_firstDescendantNamed:@"moduleImage"];
    config.moduleImage = FNVFomodCleanRelativePath([moduleImage fnv_attributeNamed:@"path"] ?: @"");

    // Sibling info.xml (same fomod/ directory) carries Name / Author / Version.
    NSString *infoPath = FNVFomodFindCaseInsensitiveChild(configPath.stringByDeletingLastPathComponent, @"info.xml");
    if (infoPath) {
        NSError *infoError = nil;
        NSXMLElement *infoRoot = FNVFomodLoadXMLDocument(infoPath, &infoError).rootElement;
        if (infoRoot) {
            NSString *name = FNVFomodTrimmed([infoRoot fnv_firstDescendantNamed:@"Name"].stringValue);
            config.author = FNVFomodTrimmed([infoRoot fnv_firstDescendantNamed:@"Author"].stringValue);
            config.version = FNVFomodTrimmed([infoRoot fnv_firstDescendantNamed:@"Version"].stringValue);
            if (config.modName.length == 0) config.modName = name;
        }
    }

    NSXMLElement *required = [root fnv_firstChildElementNamed:@"requiredInstallFiles"] ?:
                             [root fnv_firstDescendantNamed:@"requiredInstallFiles"];
    NSMutableArray<FNVFomodFileOp *> *requiredOps = [NSMutableArray array];
    for (FNVFomodFileOp *op in FNVFomodParseFileOperations(required)) {
        op.alwaysInstall = YES;   // requiredInstallFiles are unconditional
        [requiredOps addObject:op];
    }
    config.requiredFiles = requiredOps;
    config.steps = FNVFomodParseSteps(root);
    config.conditionals = FNVFomodParseConditionals(root);
    return config;
}

#pragma mark - Flags, visibility and default selections

static BOOL FNVFomodStepIsVisible(FNVFomodStep *step,
                                  NSDictionary<NSString *, NSString *> *flags,
                                  FNVFomodFileStateResolver fileStateBlock) {
    if (!step.visibleElement) return YES;
    NSXMLElement *deps = [step.visibleElement fnv_firstChildElementNamed:@"dependencies"] ?: step.visibleElement;
    return FNVFomodEvaluateDependencies(deps, flags, fileStateBlock);
}

static void FNVFomodApplyStepFlags(FNVFomodStep *step, NSMutableDictionary<NSString *, NSString *> *flags) {
    for (FNVFomodGroup *group in step.groups) {
        for (FNVFomodPlugin *plugin in group.plugins) {
            if (![group.selected containsObject:plugin]) continue;
            for (NSString *key in plugin.conditionFlags) flags[key] = plugin.conditionFlags[key];
        }
    }
}

// Walks visible steps in order, collecting condition flags from every selected plugin.
// outVisibleStepIndexes receives the indexes of steps whose <visible> predicate currently holds.
static NSMutableDictionary<NSString *, NSString *> *FNVFomodComputeFlags(FNVFomodConfig *config,
                                                                         FNVFomodFileStateResolver fileStateBlock,
                                                                         NSMutableArray<NSNumber *> *outVisible) {
    NSMutableDictionary<NSString *, NSString *> *flags = [NSMutableDictionary dictionary];
    for (NSUInteger i = 0; i < config.steps.count; i++) {
        FNVFomodStep *step = config.steps[i];
        if (!FNVFomodStepIsVisible(step, flags, fileStateBlock)) continue;
        [outVisible addObject:@(i)];
        FNVFomodApplyStepFlags(step, flags);
    }
    return flags;
}

static void FNVFomodApplyDefaultSelection(FNVFomodGroup *group,
                                          NSDictionary<NSString *, NSString *> *flags,
                                          FNVFomodFileStateResolver fileStateBlock) {
    [group.selected removeAllObjects];
    group.noneSelected = NO;
    NSArray<FNVFomodPlugin *> *plugins = group.plugins;
    if (plugins.count == 0) return;

    FNVFomodPlugin *firstRecommended = nil;
    FNVFomodPlugin *firstUsable = nil;
    for (FNVFomodPlugin *plugin in plugins) {
        FNVFomodPluginType type = FNVFomodEvaluatePluginType(plugin, flags, fileStateBlock);
        if (!firstRecommended && FNVFomodPluginIsRecommended(type)) firstRecommended = plugin;
        if (!firstUsable && type != FNVFomodPluginTypeNotUsable) firstUsable = plugin;
    }

    switch (group.type) {
        case FNVFomodGroupTypeSelectAll:
            [group.selected addObjectsFromArray:plugins];
            break;
        case FNVFomodGroupTypeSelectExactlyOne:
            [group.selected addObject:firstRecommended ?: firstUsable ?: plugins.firstObject];
            break;
        case FNVFomodGroupTypeSelectAtMostOne:
            if (firstRecommended) [group.selected addObject:firstRecommended];
            else group.noneSelected = YES;   // synthetic "None"
            break;
        case FNVFomodGroupTypeSelectAtLeastOne: {
            BOOL any = NO;
            for (FNVFomodPlugin *plugin in plugins) {
                if (FNVFomodPluginIsRecommended(FNVFomodEvaluatePluginType(plugin, flags, fileStateBlock))) {
                    [group.selected addObject:plugin];
                    any = YES;
                }
            }
            if (!any) [group.selected addObject:firstUsable ?: plugins.firstObject];
            break;
        }
        case FNVFomodGroupTypeSelectAny:
            for (FNVFomodPlugin *plugin in plugins) {
                if (FNVFomodPluginIsRecommended(FNVFomodEvaluatePluginType(plugin, flags, fileStateBlock))) {
                    [group.selected addObject:plugin];
                }
            }
            break;
    }
}

static void FNVFomodResetSelectionsToDefaults(FNVFomodConfig *config,
                                              FNVFomodFileStateResolver fileStateBlock) {
    for (FNVFomodStep *step in config.steps) {
        for (FNVFomodGroup *group in step.groups) {
            [group.selected removeAllObjects];
            group.noneSelected = NO;
        }
    }
    NSMutableDictionary<NSString *, NSString *> *flags = [NSMutableDictionary dictionary];
    for (FNVFomodStep *step in config.steps) {
        if (!FNVFomodStepIsVisible(step, flags, fileStateBlock)) continue;
        for (FNVFomodGroup *group in step.groups) {
            FNVFomodApplyDefaultSelection(group, flags, fileStateBlock);
        }
        FNVFomodApplyStepFlags(step, flags);
    }
}

#pragma mark - Recording & headless replay of selections (Phase 3B)

// JSON-safe, stable step key. The step name alone is used unless another step in the same config
// already uses it (case-insensitively), in which case a " #<index>" suffix disambiguates.
static NSString *FNVFomodStepKey(FNVFomodConfig *config, FNVFomodStep *step, NSUInteger index) {
    NSString *name = step.name.length ? step.name : [NSString stringWithFormat:@"Step %lu", (unsigned long)index + 1];
    BOOL duplicate = NO;
    for (NSUInteger i = 0; i < config.steps.count; i++) {
        if (i == index) continue;
        FNVFomodStep *other = config.steps[i];
        if ([other.name caseInsensitiveCompare:step.name] == NSOrderedSame) {
            duplicate = YES;
            break;
        }
    }
    return duplicate ? [NSString stringWithFormat:@"%@ #%lu", name, (unsigned long)index] : name;
}

// Records the current selection state of every visible step as stepKey -> groupKey -> plugin names.
static NSDictionary<NSString *, NSDictionary<NSString *, NSArray<NSString *> *> *> *
FNVFomodCollectSelectedChoices(FNVFomodConfig *config, FNVFomodFileStateResolver fileStateBlock) {
    NSMutableDictionary<NSString *, NSDictionary<NSString *, NSArray<NSString *> *> *> *out =
        [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, NSString *> *flags = [NSMutableDictionary dictionary];
    for (NSUInteger i = 0; i < config.steps.count; i++) {
        FNVFomodStep *step = config.steps[i];
        if (!FNVFomodStepIsVisible(step, flags, fileStateBlock)) continue;
        NSMutableDictionary<NSString *, NSArray<NSString *> *> *groups = [NSMutableDictionary dictionary];
        for (FNVFomodGroup *group in step.groups) {
            NSMutableArray<NSString *> *names = [NSMutableArray array];
            for (FNVFomodPlugin *plugin in group.plugins) {
                if (group.selected.count > 0 && [group.selected containsObject:plugin]) {
                    [names addObject:plugin.name];
                }
            }
            NSString *groupKey = group.name.length ? group.name : @"Options";
            if (groups[groupKey]) groupKey = [groupKey stringByAppendingFormat:@" #%lu",
                                                                            (unsigned long)groups.count];
            groups[groupKey] = names;   // empty array: explicit "None" (SelectAtMostOne) or nothing chosen
        }
        NSString *stepKey = FNVFomodStepKey(config, step, i);
        if (out[stepKey]) stepKey = [stepKey stringByAppendingFormat:@" #%lu", (unsigned long)i];
        out[stepKey] = groups;
        FNVFomodApplyStepFlags(step, flags);
    }
    return out;
}

// Case-insensitive dictionary lookup that also tolerates non-string keys from hand-edited JSON.
static id FNVFomodChoiceValueForKey(NSDictionary *dictionary, NSString *key) {
    if (![dictionary isKindOfClass:NSDictionary.class] || key.length == 0) return nil;
    for (id candidate in dictionary) {
        if (![candidate isKindOfClass:NSString.class]) continue;
        if ([(NSString *)candidate caseInsensitiveCompare:key] == NSOrderedSame) return dictionary[candidate];
    }
    return nil;
}

// Finds the recorded group dictionary for a step: by name, by "<name> #<index>", then by index.
static NSDictionary *FNVFomodRecordedStepChoices(NSDictionary *selectedChoices,
                                                 FNVFomodStep *step, NSUInteger index) {
    if (![selectedChoices isKindOfClass:NSDictionary.class] || selectedChoices.count == 0) return nil;
    NSMutableArray<NSString *> *candidates = [NSMutableArray array];
    if (step.name.length) {
        [candidates addObject:step.name];
        [candidates addObject:[NSString stringWithFormat:@"%@ #%lu", step.name, (unsigned long)index]];
    }
    [candidates addObject:[NSString stringWithFormat:@"#%lu", (unsigned long)index]];
    [candidates addObject:[NSString stringWithFormat:@"%lu", (unsigned long)index]];         // 0-based
    [candidates addObject:[NSString stringWithFormat:@"%lu", (unsigned long)index + 1]];     // 1-based
    for (NSString *candidate in candidates) {
        id value = FNVFomodChoiceValueForKey(selectedChoices, candidate);
        if ([value isKindOfClass:NSDictionary.class]) return value;
    }
    return nil;
}

// Finds the recorded plugin-name array for a group: by name (case-insensitive), then by index.
static NSArray<NSString *> *FNVFomodRecordedGroupChoices(NSDictionary *stepChoices,
                                                         FNVFomodGroup *group, NSUInteger index) {
    if (![stepChoices isKindOfClass:NSDictionary.class] || stepChoices.count == 0) return nil;
    NSMutableArray<NSString *> *candidates = [NSMutableArray array];
    if (group.name.length) [candidates addObject:group.name];
    [candidates addObject:[NSString stringWithFormat:@"%lu", (unsigned long)index]];
    for (NSString *candidate in candidates) {
        id value = FNVFomodChoiceValueForKey(stepChoices, candidate);
        if ([value isKindOfClass:NSArray.class]) {
            NSMutableArray<NSString *> *names = [NSMutableArray array];
            for (id item in (NSArray *)value) {
                if ([item isKindOfClass:NSString.class] && [item length] > 0) [names addObject:item];
            }
            return names;
        }
    }
    return nil;
}

// Applies a recorded plugin-name list to one group. Returns NO when the record cannot satisfy the
// group's cardinality rule, in which case the caller falls back to the default selection.
static BOOL FNVFomodApplyRecordedGroupSelection(FNVFomodGroup *group, NSArray<NSString *> *names) {
    [group.selected removeAllObjects];
    group.noneSelected = NO;
    for (NSString *name in names) {
        for (FNVFomodPlugin *plugin in group.plugins) {
            if ([plugin.name caseInsensitiveCompare:name] == NSOrderedSame) {
                [group.selected addObject:plugin];
                break;
            }
        }
    }

    NSUInteger count = group.selected.count;
    switch (group.type) {
        case FNVFomodGroupTypeSelectExactlyOne:
            if (group.plugins.count > 0 && count != 1) return NO;
            break;
        case FNVFomodGroupTypeSelectAtLeastOne:
            if (group.plugins.count > 0 && count < 1) return NO;
            break;
        case FNVFomodGroupTypeSelectAll:
            if (group.plugins.count > 0 && count != group.plugins.count) return NO;
            break;
        case FNVFomodGroupTypeSelectAtMostOne:
        case FNVFomodGroupTypeSelectAny:
        default:
            break;
    }
    if (count == 0) group.noneSelected = YES;   // explicit "None"
    return YES;
}

// Rebuilds the whole selection state from a recorded dictionary, walking visible steps in order so
// condition flags keep cascading exactly like they do interactively.
static void FNVFomodApplyRecordedSelections(FNVFomodConfig *config,
                                            NSDictionary<NSString *, NSDictionary<NSString *, NSArray<NSString *> *> *> *selectedChoices,
                                            FNVFomodFileStateResolver fileStateBlock) {
    for (FNVFomodStep *step in config.steps) {
        for (FNVFomodGroup *group in step.groups) {
            [group.selected removeAllObjects];
            group.noneSelected = NO;
        }
    }

    NSMutableDictionary<NSString *, NSString *> *flags = [NSMutableDictionary dictionary];
    for (NSUInteger i = 0; i < config.steps.count; i++) {
        FNVFomodStep *step = config.steps[i];
        if (!FNVFomodStepIsVisible(step, flags, fileStateBlock)) continue;
        NSDictionary *stepChoices = FNVFomodRecordedStepChoices(selectedChoices, step, i);
        for (NSUInteger g = 0; g < step.groups.count; g++) {
            FNVFomodGroup *group = step.groups[g];
            NSArray<NSString *> *names = FNVFomodRecordedGroupChoices(stepChoices, group, g);
            if (names == nil || !FNVFomodApplyRecordedGroupSelection(group, names)) {
                FNVFomodApplyDefaultSelection(group, flags, fileStateBlock);   // missing/invalid record
            }
        }
        FNVFomodApplyStepFlags(step, flags);
    }
}

#pragma mark - Plan construction

static FNVFomodCopyOp *FNVFomodMakeCopyOp(FNVFomodFileOp *fileOp) {
    NSString *source = FNVFomodCleanRelativePath(fileOp.source);
    if (source.length == 0 && !fileOp.isFolder) return nil;   // only <folder> may target the root

    NSString *destination = FNVFomodNormalizeDestination(fileOp.rawDestination);
    if (!fileOp.isFolder && fileOp.rawDirectoryHint) {
        // A file with an empty destination (or a trailing separator) keeps its own file name.
        destination = FNVFomodJoinRelative(destination, source.lastPathComponent);
    }

    FNVFomodCopyOp *op = [[FNVFomodCopyOp alloc] init];
    op.source = source;
    op.destination = destination;
    op.isFolder = fileOp.isFolder;
    op.priority = fileOp.priority;
    return op;
}

static void FNVFomodAppendOperations(NSMutableArray<FNVFomodCopyOp *> *operations,
                                     NSArray<FNVFomodFileOp *> *fileOps) {
    for (FNVFomodFileOp *fileOp in fileOps) {
        FNVFomodCopyOp *op = FNVFomodMakeCopyOp(fileOp);
        if (op) [operations addObject:op];
    }
}

// Stable ascending priority order: equal priorities keep their evaluation order.
static NSArray<FNVFomodCopyOp *> *FNVFomodSortedOperations(NSArray<FNVFomodCopyOp *> *operations) {
    NSMutableArray<NSNumber *> *indexes = [NSMutableArray arrayWithCapacity:operations.count];
    for (NSUInteger i = 0; i < operations.count; i++) [indexes addObject:@(i)];
    [indexes sortUsingComparator:^NSComparisonResult(NSNumber *a, NSNumber *b) {
        FNVFomodCopyOp *lhs = operations[a.unsignedIntegerValue];
        FNVFomodCopyOp *rhs = operations[b.unsignedIntegerValue];
        if (lhs.priority != rhs.priority) return lhs.priority < rhs.priority ? NSOrderedAscending : NSOrderedDescending;
        NSUInteger left = a.unsignedIntegerValue, right = b.unsignedIntegerValue;
        if (left == right) return NSOrderedSame;
        return left < right ? NSOrderedAscending : NSOrderedDescending;
    }];
    NSMutableArray<FNVFomodCopyOp *> *sorted = [NSMutableArray arrayWithCapacity:operations.count];
    for (NSNumber *index in indexes) [sorted addObject:operations[index.unsignedIntegerValue]];
    return sorted;
}

static NSArray<FNVFomodCopyOp *> *FNVFomodCollectOperations(FNVFomodConfig *config,
                                                           FNVFomodFileStateResolver fileStateBlock,
                                                           BOOL resetDefaults) {
    if (resetDefaults) FNVFomodResetSelectionsToDefaults(config, fileStateBlock);

    NSMutableArray<FNVFomodCopyOp *> *operations = [NSMutableArray array];
    FNVFomodAppendOperations(operations, config.requiredFiles);

    NSMutableDictionary<NSString *, NSString *> *flags = [NSMutableDictionary dictionary];
    for (FNVFomodStep *step in config.steps) {
        if (!FNVFomodStepIsVisible(step, flags, fileStateBlock)) continue;
        for (FNVFomodGroup *group in step.groups) {
            for (FNVFomodPlugin *plugin in group.plugins) {
                BOOL selected = [group.selected containsObject:plugin];
                FNVFomodPluginType type = FNVFomodEvaluatePluginType(plugin, flags, fileStateBlock);
                for (FNVFomodFileOp *fileOp in plugin.files) {
                    BOOL include = selected;
                    if (!include && fileOp.alwaysInstall) include = YES;
                    if (!include && fileOp.installIfUsable && type != FNVFomodPluginTypeNotUsable) include = YES;
                    if (!include) continue;
                    FNVFomodCopyOp *op = FNVFomodMakeCopyOp(fileOp);
                    if (op) [operations addObject:op];
                }
            }
        }
        FNVFomodApplyStepFlags(step, flags);
    }

    for (FNVFomodConditionalPattern *pattern in config.conditionals) {
        if (!FNVFomodEvaluateDependencies(pattern.dependencies, flags, fileStateBlock)) continue;
        FNVFomodAppendOperations(operations, pattern.files);
    }

    return FNVFomodSortedOperations(operations);
}

#pragma mark - Copy engine

static BOOL FNVFomodCopyFile(NSString *from, NSString *to) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *parent = to.stringByDeletingLastPathComponent;
    if (parent.length > 0) {
        [fm createDirectoryAtPath:parent withIntermediateDirectories:YES attributes:nil error:NULL];
    }
    BOOL isDir = NO;
    if ([fm fileExistsAtPath:to isDirectory:&isDir]) {
        if (isDir) {
            fprintf(stderr, "[fomod] refusing to replace directory %s with a file\n", to.UTF8String);
            return NO;
        }
        [fm removeItemAtPath:to error:NULL];
    }
    NSError *error = nil;
    if (![fm copyItemAtPath:from toPath:to error:&error]) {
        fprintf(stderr, "[fomod] copy failed %s -> %s: %s\n", from.UTF8String, to.UTF8String,
                error.localizedDescription.UTF8String ?: "unknown error");
        return NO;
    }
    return YES;
}

// Records top-level .esm/.esp files (engine plugins live directly in Data/).
static void FNVFomodNotePlugin(NSString *destinationDir, NSString *filePath,
                               NSMutableArray<NSString *> *outInstalledPlugins) {
    if (!outInstalledPlugins) return;
    NSString *parent = [filePath.stringByDeletingLastPathComponent stringByStandardizingPath];
    NSString *root = [destinationDir stringByStandardizingPath];
    if ([parent caseInsensitiveCompare:root] != NSOrderedSame) return;
    NSString *ext = filePath.pathExtension.lowercaseString;
    if (![ext isEqualToString:@"esm"] && ![ext isEqualToString:@"esp"]) return;
    NSString *leaf = filePath.lastPathComponent;
    if (leaf.length == 0) return;
    for (NSString *existing in outInstalledPlugins) {
        if ([existing caseInsensitiveCompare:leaf] == NSOrderedSame) return;
    }
    [outInstalledPlugins addObject:leaf];
}

static BOOL FNVFomodCopyFolderContents(NSString *sourceDir, NSString *destinationDir,
                                       NSString *modRoot, BOOL skipFomod,
                                       NSMutableArray<NSString *> *outInstalledPlugins) {
    NSFileManager *fm = NSFileManager.defaultManager;
    BOOL allCopied = YES;
    for (NSString *leaf in [fm contentsOfDirectoryAtPath:sourceDir error:NULL]) {
        if (FNVFomodIsIgnoredLeaf(leaf)) continue;
        NSString *from = [sourceDir stringByAppendingPathComponent:leaf];
        BOOL isDir = NO;
        if (![fm fileExistsAtPath:from isDirectory:&isDir]) continue;
        if (skipFomod && isDir && [leaf caseInsensitiveCompare:@"fomod"] == NSOrderedSame) continue;
        NSString *to = [destinationDir stringByAppendingPathComponent:leaf];
        if (isDir) {
            [fm createDirectoryAtPath:to withIntermediateDirectories:YES attributes:nil error:NULL];
            if (!FNVFomodCopyFolderContents(from, to, modRoot, NO, outInstalledPlugins)) allCopied = NO;
        } else {
            if (!FNVFomodCopyFile(from, to)) allCopied = NO;
            else FNVFomodNotePlugin(modRoot, to, outInstalledPlugins);
        }
    }
    return allCopied;
}

// Implemented by the installer class below; declared here for the wizard controller.
@interface FNVFomodInstaller (FNVFomodWizardSupport)
+ (FNVFomodInstallPlan *)planForConfig:(FNVFomodConfig *)config
                        fileStateBlock:(FNVFomodFileStateResolver)fileStateBlock
                         resetDefaults:(BOOL)resetDefaults
                              modName:(NSString *)fallbackName;
@end

#pragma mark - Wizard UI

@interface FNVFomodFlippedView : NSView
@end

@implementation FNVFomodFlippedView
- (BOOL)isFlipped { return YES; }
@end

// A radio/checkbox bound to one plugin (or the synthetic "None" entry) of one group.
@interface FNVFomodOptionButton : NSButton
@property (nonatomic, strong) FNVFomodPlugin *plugin;
@property (nonatomic, strong) FNVFomodGroup *group;
@property (nonatomic) BOOL noneOption;
@end

@implementation FNVFomodOptionButton
@end

static NSString *FNVFomodTypeBadge(FNVFomodPluginType type) {
    switch (type) {
        case FNVFomodPluginTypeRequired: return @"Required";
        case FNVFomodPluginTypeRecommended: return @"Recommended";
        case FNVFomodPluginTypeNotUsable: return @"Not Usable";
        case FNVFomodPluginTypeCouldBeUsable: return @"Could Be Usable";
        case FNVFomodPluginTypeOptional:
        default: return @"Optional";
    }
}

static NSString *FNVFomodGroupRuleHint(FNVFomodGroupType type) {
    switch (type) {
        case FNVFomodGroupTypeSelectExactlyOne: return @"select exactly one";
        case FNVFomodGroupTypeSelectAtMostOne: return @"select at most one";
        case FNVFomodGroupTypeSelectAtLeastOne: return @"select at least one";
        case FNVFomodGroupTypeSelectAll: return @"all options are installed";
        case FNVFomodGroupTypeSelectAny:
        default: return @"select any that apply";
    }
}

@interface FNVFomodWizardController : NSObject <NSWindowDelegate>
@property (nonatomic, strong) FNVFomodConfig *config;
@property (nonatomic, copy) NSString *packageRoot;
@property (nonatomic, copy) NSString *archiveName;
@property (nonatomic, copy) FNVFomodFileStateResolver fileStateBlock;

@property (nonatomic, strong) NSWindow *window;
@property (nonatomic, strong) NSTextField *titleLabel;
@property (nonatomic, strong) NSTextField *subtitleLabel;
@property (nonatomic, strong) NSScrollView *leftScrollView;
@property (nonatomic, strong) NSView *leftContentView;
@property (nonatomic, strong) NSImageView *imageView;
@property (nonatomic, strong) NSTextField *imagePlaceholder;
@property (nonatomic, strong) NSTextView *detailView;
@property (nonatomic, strong) NSButton *backButton;
@property (nonatomic, strong) NSButton *nextButton;
@property (nonatomic, strong) NSMutableArray<FNVFomodOptionButton *> *optionButtons;
@property (nonatomic, weak) FNVFomodPlugin *focusedPlugin;

@property (nonatomic, strong) NSMutableDictionary<NSString *, NSString *> *flags;
@property (nonatomic, strong) NSMutableArray<NSNumber *> *visibleSteps;
@property (nonatomic) NSInteger currentStep;
@property (nonatomic) BOOL finished;
@property (nonatomic) BOOL cancelled;
@property (nonatomic, strong) FNVFomodInstallPlan *plan;
@end

@implementation FNVFomodWizardController

- (instancetype)initWithConfig:(FNVFomodConfig *)config
                   packageRoot:(NSString *)packageRoot
                   archiveName:(NSString *)archiveName
                fileStateBlock:(FNVFomodFileStateResolver)fileStateBlock {
    self = [super init];
    if (!self) return nil;
    _config = config;
    _packageRoot = [packageRoot copy] ?: @"";
    _archiveName = [archiveName copy] ?: @"";
    _fileStateBlock = [fileStateBlock copy];
    _optionButtons = [NSMutableArray array];
    _flags = [NSMutableDictionary dictionary];
    _visibleSteps = [NSMutableArray array];
    _currentStep = 0;
    [self refreshEvaluation];
    if (_visibleSteps.count > 0) _currentStep = _visibleSteps.firstObject.integerValue;
    [self buildWindow];
    [self renderCurrentStep];
    return self;
}

// Recomputes derived state (visible steps + condition flags) from the current selections.
- (void)refreshEvaluation {
    [self.visibleSteps removeAllObjects];
    self.flags = FNVFomodComputeFlags(self.config, self.fileStateBlock, self.visibleSteps);
}

- (FNVFomodStep *)currentStepObject {
    if (self.currentStep < 0 || self.currentStep >= (NSInteger)self.config.steps.count) return nil;
    return self.config.steps[(NSUInteger)self.currentStep];
}

- (void)buildWindow {
    NSRect frame = NSMakeRect(0, 0, 840, 540);
    NSWindow *window = [[NSWindow alloc] initWithContentRect:frame
                                                   styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                                                              NSWindowStyleMaskResizable | NSWindowStyleMaskMiniaturizable)
                                                     backing:NSBackingStoreBuffered
                                                       defer:NO];
    NSString *title = self.config.modName.length ? self.config.modName
                      : self.archiveName.stringByDeletingPathExtension;
    window.title = [NSString stringWithFormat:@"FOMOD Installer — %@", title.length ? title : @"Mod"];
    window.minSize = NSMakeSize(720, 440);
    window.releasedWhenClosed = NO;
    window.delegate = self;
    self.window = window;

    NSView *content = window.contentView;
    content.autoresizesSubviews = YES;

    // --- header -------------------------------------------------------------------------------
    NSView *header = [[NSView alloc] initWithFrame:NSMakeRect(0, frame.size.height - 64, frame.size.width, 64)];
    header.autoresizingMask = NSViewWidthSizable | NSViewMinYMargin;
    [content addSubview:header];

    NSTextField *titleLabel = [NSTextField labelWithString:title.length ? title : @"FOMOD Installer"];
    titleLabel.frame = NSMakeRect(18, 34, frame.size.width - 36, 20);
    titleLabel.font = [NSFont boldSystemFontOfSize:15];
    titleLabel.autoresizingMask = NSViewWidthSizable;
    titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    [header addSubview:titleLabel];
    self.titleLabel = titleLabel;

    NSTextField *subtitle = [NSTextField labelWithString:@""];
    subtitle.frame = NSMakeRect(18, 13, frame.size.width - 36, 17);
    subtitle.font = [NSFont systemFontOfSize:11];
    subtitle.textColor = NSColor.secondaryLabelColor;
    subtitle.autoresizingMask = NSViewWidthSizable;
    subtitle.lineBreakMode = NSLineBreakByTruncatingTail;
    [header addSubview:subtitle];
    self.subtitleLabel = subtitle;

    NSBox *headerSeparator = [[NSBox alloc] initWithFrame:NSMakeRect(0, 0, frame.size.width, 1)];
    headerSeparator.boxType = NSBoxSeparator;
    headerSeparator.autoresizingMask = NSViewWidthSizable | NSViewMaxYMargin;
    [header addSubview:headerSeparator];

    // --- footer -------------------------------------------------------------------------------
    NSView *footer = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, frame.size.width, 52)];
    footer.autoresizingMask = NSViewWidthSizable | NSViewMaxYMargin;
    [content addSubview:footer];

    NSBox *footerSeparator = [[NSBox alloc] initWithFrame:NSMakeRect(0, 51, frame.size.width, 1)];
    footerSeparator.boxType = NSBoxSeparator;
    footerSeparator.autoresizingMask = NSViewWidthSizable | NSViewMinYMargin;
    [footer addSubview:footerSeparator];

    NSButton *cancel = [NSButton buttonWithTitle:@"Cancel" target:self action:@selector(cancelClicked:)];
    cancel.frame = NSMakeRect(18, 13, 96, 28);
    cancel.keyEquivalent = @"\033";
    [footer addSubview:cancel];

    NSButton *next = [NSButton buttonWithTitle:@"Next →" target:self action:@selector(nextClicked:)];
    next.frame = NSMakeRect(frame.size.width - 138, 13, 120, 28);
    next.autoresizingMask = NSViewMinXMargin;
    next.keyEquivalent = @"\r";
    [footer addSubview:next];
    self.nextButton = next;

    NSButton *back = [NSButton buttonWithTitle:@"← Back" target:self action:@selector(backClicked:)];
    back.frame = NSMakeRect(frame.size.width - 138 - 108, 13, 100, 28);
    back.autoresizingMask = NSViewMinXMargin;
    [footer addSubview:back];
    self.backButton = back;

    // --- split view ---------------------------------------------------------------------------
    CGFloat splitHeight = frame.size.height - 64 - 52;
    NSSplitView *split = [[NSSplitView alloc] initWithFrame:NSMakeRect(0, 52, frame.size.width, splitHeight)];
    split.vertical = YES;
    split.dividerStyle = NSSplitViewDividerStyleThin;
    split.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    [content addSubview:split];

    // Left: scrollable option list.
    NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(0, 0, 460, splitHeight)];
    scroll.hasVerticalScroller = YES;
    scroll.hasHorizontalScroller = NO;
    scroll.autohidesScrollers = YES;
    scroll.drawsBackground = NO;
    scroll.autoresizingMask = NSViewHeightSizable | NSViewWidthSizable;
    FNVFomodFlippedView *docView = [[FNVFomodFlippedView alloc] initWithFrame:NSMakeRect(0, 0, 460, splitHeight)];
    docView.autoresizingMask = NSViewWidthSizable;
    scroll.documentView = docView;
    self.leftContentView = docView;
    self.leftScrollView = scroll;
    [split addSubview:scroll];

    // Right: preview image above a scrollable description.
    CGFloat rightWidth = frame.size.width - 464;
    NSView *right = [[NSView alloc] initWithFrame:NSMakeRect(464, 0, rightWidth, splitHeight)];
    right.autoresizingMask = NSViewHeightSizable | NSViewWidthSizable;

    NSImageView *imageView = [[NSImageView alloc] initWithFrame:NSMakeRect(12, splitHeight - 240, rightWidth - 24, 220)];
    imageView.imageScaling = NSImageScaleProportionallyDown;
    imageView.imageAlignment = NSImageAlignCenter;
    imageView.autoresizingMask = NSViewWidthSizable | NSViewMinYMargin;
    [right addSubview:imageView];
    self.imageView = imageView;

    NSTextField *placeholder = [NSTextField labelWithString:@"No preview"];
    placeholder.frame = NSMakeRect(12, splitHeight - 130, rightWidth - 24, 18);
    placeholder.alignment = NSTextAlignmentCenter;
    placeholder.textColor = NSColor.tertiaryLabelColor;
    placeholder.font = [NSFont systemFontOfSize:11];
    placeholder.autoresizingMask = NSViewWidthSizable | NSViewMinYMargin;
    [right addSubview:placeholder];
    self.imagePlaceholder = placeholder;

    NSScrollView *detailScroll = [[NSScrollView alloc] initWithFrame:
        NSMakeRect(12, 12, rightWidth - 24, splitHeight - 240 - 12)];
    detailScroll.hasVerticalScroller = YES;
    detailScroll.autohidesScrollers = YES;
    detailScroll.borderType = NSNoBorder;
    detailScroll.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    NSTextView *detail = [[NSTextView alloc] initWithFrame:detailScroll.contentView.bounds];
    detail.editable = NO;
    detail.selectable = YES;
    detail.drawsBackground = NO;
    detail.font = [NSFont systemFontOfSize:12];
    detail.textContainerInset = NSMakeSize(0, 4);
    detail.autoresizingMask = NSViewWidthSizable;
    detailScroll.documentView = detail;
    [right addSubview:detailScroll];
    self.detailView = detail;

    [split addSubview:right];
}

#pragma mark Rendering

- (void)renderCurrentStep {
    self.focusedPlugin = nil;
    FNVFomodStep *step = [self currentStepObject];
    NSUInteger position = [self.visibleSteps indexOfObject:@(self.currentStep)];
    if (position == NSNotFound) position = 0;
    NSUInteger total = MAX(self.visibleSteps.count, (NSUInteger)1);

    self.subtitleLabel.stringValue = [NSString stringWithFormat:@"Step %lu of %lu — %@",
                                      (unsigned long)(position + 1), (unsigned long)total,
                                      step.name.length ? step.name : @"Options"];
    self.backButton.enabled = (position > 0);
    self.nextButton.title = (position + 1 >= total) ? @"Install" : @"Next →";

    [self rebuildOptionListForStep:step];
    [self updatePreview];
}

- (void)rebuildOptionListForStep:(FNVFomodStep *)step {
    [self.optionButtons removeAllObjects];
    for (NSView *subview in [self.leftContentView.subviews copy]) [subview removeFromSuperview];

    CGFloat width = self.leftScrollView.contentSize.width;
    if (width < 240) width = 440;
    CGFloat y = 12;

    if (!step || step.groups.count == 0) {
        NSTextField *empty = [NSTextField labelWithString:@"This step has no options."];
        empty.frame = NSMakeRect(12, y, width - 24, 18);
        empty.textColor = NSColor.secondaryLabelColor;
        [self.leftContentView addSubview:empty];
        y += 28;
    }

    for (FNVFomodGroup *group in step.groups) {
        CGFloat boxWidth = width - 24;
        CGFloat innerWidth = boxWidth - 20;
        BOOL useRadio = (group.type == FNVFomodGroupTypeSelectExactlyOne ||
                         group.type == FNVFomodGroupTypeSelectAtMostOne);

        NSMutableArray<FNVFomodOptionButton *> *buttons = [NSMutableArray array];
        if (group.type == FNVFomodGroupTypeSelectAtMostOne) {
            FNVFomodOptionButton *none = [[FNVFomodOptionButton alloc] initWithFrame:NSZeroRect];
            none.title = @"None";
            none.group = group;
            none.noneOption = YES;
            none.buttonType = NSButtonTypeRadio;
            [buttons addObject:none];
        }
        for (FNVFomodPlugin *plugin in group.plugins) {
            FNVFomodOptionButton *button = [[FNVFomodOptionButton alloc] initWithFrame:NSZeroRect];
            button.title = plugin.name;
            button.group = group;
            button.plugin = plugin;
            button.buttonType = useRadio ? NSButtonTypeRadio : NSButtonTypeSwitch;
            button.lineBreakMode = NSLineBreakByTruncatingTail;
            [buttons addObject:button];
        }

        // Radio groups must not bleed into each other, so every group owns a container view.
        CGFloat stackHeight = (CGFloat)buttons.count * 22.0;
        CGFloat boxHeight = 26.0 + stackHeight + 8.0;
        NSBox *box = [[NSBox alloc] initWithFrame:NSMakeRect(12, y, boxWidth, boxHeight)];
        box.title = [NSString stringWithFormat:@"%@ — %@", group.name, FNVFomodGroupRuleHint(group.type)];
        box.titleFont = [NSFont boldSystemFontOfSize:11];
        box.autoresizingMask = NSViewWidthSizable;
        [self.leftContentView addSubview:box];

        NSView *container = [[FNVFomodFlippedView alloc] initWithFrame:NSMakeRect(0, 0, innerWidth, stackHeight)];
        CGFloat buttonY = 0;
        for (FNVFomodOptionButton *button in buttons) {
            button.frame = NSMakeRect(8, buttonY, innerWidth - 20, 20);
            button.target = self;
            button.action = @selector(optionClicked:);
            [container addSubview:button];
            [self.optionButtons addObject:button];
            buttonY += 22;
        }
        box.contentView = container;
        y += boxHeight + 10;
    }

    [self syncButtonStates];

    CGFloat height = MAX(y + 8, self.leftScrollView.contentSize.height);
    self.leftContentView.frame = NSMakeRect(0, 0, width, height);
}

// Mirrors model selections onto the buttons and applies per-type enablement/locking.
- (void)syncButtonStates {
    for (FNVFomodOptionButton *button in self.optionButtons) {
        FNVFomodGroup *group = button.group;
        if (button.noneOption) {
            button.state = group.noneSelected ? NSControlStateValueOn : NSControlStateValueOff;
            button.enabled = YES;
            continue;
        }
        FNVFomodPlugin *plugin = button.plugin;
        if (!plugin) continue;

        BOOL selected = [group.selected containsObject:plugin];
        FNVFomodPluginType type = FNVFomodEvaluatePluginType(plugin, self.flags, self.fileStateBlock);
        if (type == FNVFomodPluginTypeNotUsable && group.type != FNVFomodGroupTypeSelectExactlyOne) {
            selected = NO;   // unusable options are never installed (ExactlyOne keeps its fallback)
        }
        button.state = selected ? NSControlStateValueOn : NSControlStateValueOff;

        if (group.type == FNVFomodGroupTypeSelectAll) {
            button.enabled = NO;   // SelectAll installs everything, so the checkbox is locked
        } else if (type == FNVFomodPluginTypeNotUsable) {
            button.enabled = NO;   // never installable on this setup
        } else {
            button.enabled = YES;
        }
    }
}

- (void)updatePreview {
    FNVFomodStep *step = [self currentStepObject];
    FNVFomodPlugin *displayed = self.focusedPlugin;
    if (!displayed) {
        for (FNVFomodGroup *group in step.groups) {
            for (FNVFomodPlugin *plugin in group.plugins) {
                if ([group.selected containsObject:plugin]) {
                    displayed = plugin;
                    break;
                }
            }
            if (displayed) break;
        }
    }

    NSString *imagePath = displayed.imagePath.length ? displayed.imagePath : self.config.moduleImage;
    NSImage *image = nil;
    if (imagePath.length) {
        NSString *resolved = FNVFomodResolvePath(self.packageRoot, imagePath);
        if (FNVFomodIsFile(resolved)) image = [[NSImage alloc] initWithContentsOfFile:resolved];
    }
    self.imageView.image = image;
    self.imagePlaceholder.hidden = (image != nil);

    NSMutableString *text = [NSMutableString string];
    if (displayed) {
        FNVFomodPluginType type = FNVFomodEvaluatePluginType(displayed, self.flags, self.fileStateBlock);
        [text appendFormat:@"%@\n%@\n\n", displayed.name, FNVFomodTypeBadge(type)];
        if (displayed.summary.length) [text appendString:displayed.summary];
    } else if (self.config.modName.length) {
        [text appendFormat:@"%@\n", self.config.modName];
        NSMutableArray<NSString *> *bits = [NSMutableArray array];
        if (self.config.author.length) [bits addObject:[NSString stringWithFormat:@"by %@", self.config.author]];
        if (self.config.version.length) [bits addObject:[NSString stringWithFormat:@"v%@", self.config.version]];
        if (bits.count) [text appendFormat:@"%@\n", [bits componentsJoinedByString:@" · "]];
        [text appendString:@"\nChoose the components you want, then press Next."];
    } else {
        [text appendString:@"No option selected."];
    }
    self.detailView.string = text;
}

#pragma mark Actions

- (void)optionClicked:(FNVFomodOptionButton *)sender {
    FNVFomodGroup *group = sender.group;
    if (!group) return;

    if (sender.noneOption) {
        [group.selected removeAllObjects];
        group.noneSelected = YES;
        self.focusedPlugin = nil;
    } else if (sender.plugin) {
        self.focusedPlugin = sender.plugin;
        BOOL exclusive = (group.type == FNVFomodGroupTypeSelectExactlyOne ||
                          group.type == FNVFomodGroupTypeSelectAtMostOne);
        FNVFomodPluginType type = FNVFomodEvaluatePluginType(sender.plugin, self.flags, self.fileStateBlock);
        if (type == FNVFomodPluginTypeNotUsable && group.type != FNVFomodGroupTypeSelectExactlyOne) {
            return;   // unusable options stay unchecked and disabled
        }
        if (exclusive) {
            [group.selected removeAllObjects];
            [group.selected addObject:sender.plugin];
            group.noneSelected = NO;
        } else if ([group.selected containsObject:sender.plugin]) {
            [group.selected removeObject:sender.plugin];
        } else {
            [group.selected addObject:sender.plugin];
        }
    }

    // syncButtonStates() re-derives every button from the model, which also keeps each radio
    // group mutually exclusive (every group owns its own container view).
    [self refreshEvaluation];
    [self syncButtonStates];
    [self updatePreview];
}

- (void)cancelClicked:(id)sender {
    (void)sender;
    self.cancelled = YES;
    [NSApp stopModal];
    [self.window orderOut:nil];
}

- (void)backClicked:(id)sender {
    (void)sender;
    NSInteger previous = NSNotFound;
    for (NSNumber *index in self.visibleSteps) {
        if (index.integerValue < self.currentStep) previous = index.integerValue;
    }
    if (previous == NSNotFound) return;
    self.currentStep = previous;
    // Going Back must not leave stale flags behind: derive them again from the selections.
    [self refreshEvaluation];
    [self renderCurrentStep];
}

- (void)nextClicked:(id)sender {
    (void)sender;
    if (![self validateCurrentStep]) return;

    NSInteger next = NSNotFound;
    for (NSNumber *index in self.visibleSteps) {
        if (index.integerValue > self.currentStep) {
            next = index.integerValue;
            break;
        }
    }
    if (next == NSNotFound) {
        [self finish];
        return;
    }
    self.currentStep = next;
    [self refreshEvaluation];
    [self renderCurrentStep];
}

- (BOOL)validateCurrentStep {
    FNVFomodStep *step = [self currentStepObject];
    if (!step) return YES;
    for (FNVFomodGroup *group in step.groups) {
        NSUInteger count = group.selected.count;
        if (group.type == FNVFomodGroupTypeSelectAtLeastOne && count < 1) {
            [self presentValidationMessage:[NSString stringWithFormat:
                @"“%@” needs at least one selected option before continuing.", group.name]];
            return NO;
        }
        if (group.type == FNVFomodGroupTypeSelectExactlyOne && group.plugins.count > 0 && count != 1) {
            [self presentValidationMessage:[NSString stringWithFormat:
                @"“%@” needs exactly one selected option before continuing.", group.name]];
            return NO;
        }
    }
    return YES;
}

- (void)presentValidationMessage:(NSString *)message {
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = @"Choose an option to continue";
    alert.informativeText = message;
    alert.alertStyle = NSAlertStyleWarning;
    [alert addButtonWithTitle:@"OK"];
    [alert runModal];
}

- (void)finish {
    NSString *fallback = self.archiveName.length ? self.archiveName.stringByDeletingPathExtension : @"";
    self.plan = [FNVFomodInstaller planForConfig:self.config
                                  fileStateBlock:self.fileStateBlock
                                   resetDefaults:NO
                                         modName:fallback];
    self.finished = YES;
    [NSApp stopModal];
    [self.window orderOut:nil];
}

#pragma mark NSWindowDelegate

- (void)windowWillClose:(NSNotification *)notification {
    (void)notification;
    if (!self.finished) self.cancelled = YES;
    [NSApp stopModal];
}

@end

#pragma mark - Installer

@interface FNVFomodInstaller ()
+ (FNVFomodInstallPlan *)planForConfig:(FNVFomodConfig *)config
                        fileStateBlock:(FNVFomodFileStateResolver)fileStateBlock
                         resetDefaults:(BOOL)resetDefaults
                              modName:(NSString *)fallbackName;
+ (FNVFomodInstallPlan *)runWizardWithParsedConfig:(FNVFomodConfig *)config
                                       packageRoot:(NSString *)packageRoot
                                       archiveName:(NSString *)archiveName
                                    fileStateBlock:(FNVFomodFileStateResolver)fileStateBlock;
@end

@implementation FNVFomodInstaller

+ (FNVFomodInstallPlan *)planForConfig:(FNVFomodConfig *)config
                        fileStateBlock:(FNVFomodFileStateResolver)fileStateBlock
                         resetDefaults:(BOOL)resetDefaults
                              modName:(NSString *)fallbackName {
    if (!config) return nil;
    FNVFomodInstallPlan *plan = [[FNVFomodInstallPlan alloc] init];
    plan.modName = config.modName.length ? config.modName : (fallbackName ?: @"");
    plan.author = config.author ?: @"";
    plan.version = config.version ?: @"";
    plan.operations = FNVFomodCollectOperations(config, fileStateBlock, resetDefaults);
    // Phase 3B: record what was actually selected so the profile can replay it headlessly.
    plan.selectedChoices = FNVFomodCollectSelectedChoices(config, fileStateBlock);
    return plan;
}

+ (FNVFomodInstallPlan *)evaluateDefaultPlanForPackageRoot:(NSString *)packageRoot
                                                configPath:(NSString *)configPath
                                            fileStateBlock:(FNVFomodFileStateResolver)fileStateBlock
                                                  outError:(NSError **)outError {
    if (outError) *outError = nil;
    NSError *parseError = nil;
    FNVFomodConfig *config = FNVFomodParseConfig(packageRoot, configPath, &parseError);
    if (!config) {
        if (outError) *outError = parseError;
        return nil;
    }
    return [self planForConfig:config
                fileStateBlock:fileStateBlock
                 resetDefaults:YES
                       modName:packageRoot.lastPathComponent];
}

+ (FNVFomodInstallPlan *)replayPlanForPackageRoot:(NSString *)packageRoot
                                       configPath:(NSString *)configPath
                                  selectedChoices:(NSDictionary<NSString *, NSDictionary<NSString *, NSArray<NSString *> *> *> *)selectedChoices
                                   fileStateBlock:(FNVFomodFileStateResolver)fileStateBlock
                                         outError:(NSError **)outError {
    if (outError) *outError = nil;
    NSError *parseError = nil;
    FNVFomodConfig *config = FNVFomodParseConfig(packageRoot, configPath, &parseError);
    if (!config) {
        if (outError) *outError = parseError;
        return nil;
    }

    // Start from the defaults (so groups missing from the record still validate), then overlay the
    // recorded choices before collecting files. resetDefaults:NO keeps the selection state intact.
    FNVFomodResetSelectionsToDefaults(config, fileStateBlock);
    if (selectedChoices.count > 0) {
        FNVFomodApplyRecordedSelections(config, selectedChoices, fileStateBlock);
    }

    FNVFomodInstallPlan *plan = [[FNVFomodInstallPlan alloc] init];
    plan.modName = config.modName.length ? config.modName : (packageRoot.lastPathComponent ?: @"");
    plan.author = config.author ?: @"";
    plan.version = config.version ?: @"";
    plan.operations = FNVFomodCollectOperations(config, fileStateBlock, NO);
    plan.selectedChoices = FNVFomodCollectSelectedChoices(config, fileStateBlock);
    return plan;
}

+ (BOOL)applyPlan:(FNVFomodInstallPlan *)plan
      packageRoot:(NSString *)packageRoot
   destinationDir:(NSString *)destinationDir
 installedPlugins:(NSMutableArray<NSString *> *)outInstalledPlugins {
    if (!plan || destinationDir.length == 0) return NO;
    NSFileManager *fm = NSFileManager.defaultManager;
    if (![fm fileExistsAtPath:destinationDir]) {
        [fm createDirectoryAtPath:destinationDir withIntermediateDirectories:YES attributes:nil error:NULL];
    }

    BOOL ok = YES;
    for (FNVFomodCopyOp *op in FNVFomodSortedOperations(plan.operations ?: @[])) {
        NSString *sourceRelative = FNVFomodCleanRelativePath(op.source);
        if (sourceRelative.length == 0 && !op.isFolder) continue;
        if (sourceRelative.length > 0 && FNVFomodIsIgnoredLeaf(sourceRelative.lastPathComponent)) continue;

        NSString *sourcePath = sourceRelative.length ? FNVFomodResolvePath(packageRoot, sourceRelative) : packageRoot;
        if (!sourcePath) {
            fprintf(stderr, "[fomod] missing source %s\n", sourceRelative.UTF8String);
            continue;
        }

        NSString *destinationRelative = FNVFomodNormalizeDestination(op.destination);
        BOOL directoryHint = (op.destination.length == 0 || [op.destination hasSuffix:@"/"]);
        if (!op.isFolder && directoryHint) {
            destinationRelative = FNVFomodJoinRelative(destinationRelative, sourceRelative.lastPathComponent);
        }

        if (op.isFolder) {
            if (!FNVFomodIsDirectory(sourcePath)) {
                fprintf(stderr, "[fomod] source %s is not a folder, skipping\n", sourceRelative.UTF8String);
                continue;
            }
            NSString *destinationPath = destinationRelative.length
                ? [destinationDir stringByAppendingPathComponent:destinationRelative]
                : destinationDir;
            [fm createDirectoryAtPath:destinationPath withIntermediateDirectories:YES attributes:nil error:NULL];
            // A folder sourced from the package root must not drag fomod/ metadata into the mod.
            BOOL skipFomod = (sourceRelative.length == 0);
            if (!FNVFomodCopyFolderContents(sourcePath, destinationPath, destinationDir, skipFomod, outInstalledPlugins)) ok = NO;
        } else {
            if (FNVFomodIsDirectory(sourcePath)) {
                fprintf(stderr, "[fomod] source %s is a folder, skipping\n", sourceRelative.UTF8String);
                continue;
            }
            NSString *destinationPath = [destinationDir stringByAppendingPathComponent:
                (destinationRelative.length ? destinationRelative : sourceRelative.lastPathComponent)];
            if (!FNVFomodCopyFile(sourcePath, destinationPath)) {
                ok = NO;
                continue;
            }
            FNVFomodNotePlugin(destinationDir, destinationPath, outInstalledPlugins);
        }
    }
    return ok;
}

+ (FNVFomodInstallPlan *)runWizardWithParsedConfig:(FNVFomodConfig *)config
                                       packageRoot:(NSString *)packageRoot
                                       archiveName:(NSString *)archiveName
                                    fileStateBlock:(FNVFomodFileStateResolver)fileStateBlock {
    FNVFomodWizardController *controller =
        [[FNVFomodWizardController alloc] initWithConfig:config
                                             packageRoot:packageRoot
                                             archiveName:archiveName
                                          fileStateBlock:fileStateBlock];
    [NSApp runModalForWindow:controller.window];
    [controller.window orderOut:nil];
    return controller.finished ? controller.plan : nil;
}

+ (FNVFomodInstallPlan *)runWizardForPackageRoot:(NSString *)packageRoot
                                      configPath:(NSString *)configPath
                                     archiveName:(NSString *)archiveName
                                  fileStateBlock:(FNVFomodFileStateResolver)fileStateBlock
                                  outParseFailed:(BOOL *)outParseFailed {
    if (outParseFailed) *outParseFailed = NO;
    NSError *parseError = nil;
    FNVFomodConfig *config = FNVFomodParseConfig(packageRoot, configPath, &parseError);
    if (!config) {
        if (outParseFailed) *outParseFailed = YES;
        fprintf(stderr, "[fomod] cannot parse %s: %s\n", configPath.lastPathComponent.UTF8String,
                parseError.localizedDescription.UTF8String ?: "unknown error");
        return nil;
    }
    return [self runWizardWithParsedConfig:config
                               packageRoot:packageRoot
                               archiveName:archiveName
                            fileStateBlock:fileStateBlock];
}

@end
