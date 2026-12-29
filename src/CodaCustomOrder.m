//
//  CodaCustomOrder.m
//  CodaCustomOrder - Companion tweak for official Coda (CodaIOS)
//
//  Adds a standalone "自定义排序" (Custom Song Order) manager and floating
//  entry button / 3-finger long-press trigger, persisting per-playlist song
//  order locally in NSUserDefaults.
//
//  Built for arm64, iOS 16.0+. Compatible alongside CodaTweak.dylib.
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <mach-o/dyld.h>
#import <dlfcn.h>
#import <objc/runtime.h>
#import <unistd.h>
#import <malloc/malloc.h>
#import <mach/mach.h>

static NSString *const kOrderStoreKeyPrefix = @"CodaCustomOrder.v1.playlist.";
static NSString *const kPlaylistIndexKey    = @"CodaCustomOrder.v1.playlists";
static NSString *const kFloatingEnabledKey  = @"CodaCustomOrder.v1.floatingEnabled";
static NSString *const kFloatingPosXKey     = @"CodaCustomOrder.v1.floatingX";
static NSString *const kFloatingPosYKey     = @"CodaCustomOrder.v1.floatingY";
static NSString *const kLastPlaylistIDKey   = @"CodaCustomOrder.v1.lastPlaylistID";

static NSMutableArray<NSString *> *gDiagLogs = nil;

static void CCO_Log(NSString *fmt, ...) {
    if (!gDiagLogs) {
        gDiagLogs = [NSMutableArray array];
    }
    va_list args;
    va_start(args, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:args];
    va_end(args);

    NSDateFormatter *df = [[NSDateFormatter alloc] init];
    df.dateFormat = @"HH:mm:ss.SSS";
    NSString *line = [NSString stringWithFormat:@"[%@] %@", [df stringFromDate:[NSDate date]], msg];
    [gDiagLogs addObject:line];
    if (gDiagLogs.count > 800) {
        [gDiagLogs removeObjectAtIndex:0];
    }
    NSLog(@"[CodaCustomOrder] %@", msg);
}


#pragma mark - PlayerService instance capture (swift_allocObject rebind)

static __weak id gPlayerService = nil;
static void *(*gOrigSwiftAllocObject)(void *metadata, size_t size, size_t alignMask) = NULL;
static void *gPlayerServiceClass = NULL;

static void *CCO_SwiftAllocObject(void *metadata, size_t size, size_t alignMask) {
    void *obj = gOrigSwiftAllocObject(metadata, size, alignMask);
    if (metadata == gPlayerServiceClass && obj) {
        gPlayerService = (__bridge id)obj;
    }
    return obj;
}

// Rebind _swift_allocObject in the CodaIOS image's lazy symbol pointers.
#import <mach-o/loader.h>
#import <mach-o/nlist.h>
static BOOL CCO_RebindSwiftAllocObject(void) {
    Class cls = NSClassFromString(@"CodaCore.PlayerService");
    if (!cls) return NO;
    gPlayerServiceClass = (__bridge void *)cls;
    uint32_t imgCount = _dyld_image_count();
    for (uint32_t img = 0; img < imgCount; img++) {
        const char *name = _dyld_get_image_name(img);
        if (!name || !strstr(name, "CodaIOS")) continue;
        const struct mach_header_64 *header = (const struct mach_header_64 *)_dyld_get_image_header(img);
        intptr_t slide = _dyld_get_image_vmaddr_slide(img);
        const struct load_command *lc = (const struct load_command *)((const uint8_t *)header + sizeof(*header));
        const struct symtab_command *symtab = NULL;
        const struct dysymtab_command *dysymtab = NULL;
        const struct segment_command_64 *linkedit = NULL;
        for (uint32_t i = 0; i < header->ncmds; i++) {
            if (lc->cmd == LC_SYMTAB) symtab = (const struct symtab_command *)lc;
            else if (lc->cmd == LC_DYSYMTAB) dysymtab = (const struct dysymtab_command *)lc;
            else if (lc->cmd == LC_SEGMENT_64) {
                const struct segment_command_64 *seg = (const struct segment_command_64 *)lc;
                if (strcmp(seg->segname, "__LINKEDIT") == 0) linkedit = seg;
            }
            lc = (const struct load_command *)((const uint8_t *)lc + lc->cmdsize);
        }
        if (!symtab || !dysymtab || !linkedit) return NO;
        uintptr_t linkeditBase = (uintptr_t)slide + linkedit->vmaddr - linkedit->fileoff;
        const struct nlist_64 *syms = (const struct nlist_64 *)(linkeditBase + symtab->symoff);
        const char *strs = (const char *)(linkeditBase + symtab->stroff);
        const uint32_t *indirect = (const uint32_t *)(linkeditBase + dysymtab->indirectsymoff);
        // Walk sections for lazy/non-lazy symbol pointers.
        lc = (const struct load_command *)((const uint8_t *)header + sizeof(*header));
        for (uint32_t i = 0; i < header->ncmds; i++) {
            if (lc->cmd == LC_SEGMENT_64) {
                const struct segment_command_64 *seg = (const struct segment_command_64 *)lc;
                const struct section_64 *sect = (const struct section_64 *)((const uint8_t *)seg + sizeof(*seg));
                for (uint32_t j = 0; j < seg->nsects; j++, sect++) {
                    uint32_t type = sect->flags & SECTION_TYPE;
                    if (type != S_LAZY_SYMBOL_POINTERS && type != S_NON_LAZY_SYMBOL_POINTERS) continue;
                    void **ptrs = (void **)((uintptr_t)slide + sect->addr);
                    uint32_t count = (uint32_t)(sect->size / sizeof(void *));
                    for (uint32_t k = 0; k < count; k++) {
                        uint32_t symIdx = indirect[sect->reserved1 + k];
                        if (symIdx >= symtab->nsyms) continue;
                        const char *symName = strs + syms[symIdx].n_un.n_strx;
                        if (strcmp(symName, "_swift_allocObject") == 0) {
                            gOrigSwiftAllocObject = ptrs[k];
                            // Make page writable, swap, restore.
                            vm_address_t page = (vm_address_t)ptrs & ~0x3FFFULL;
                            vm_protect(mach_task_self(), page, 0x4000, NO,
                                       VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY);
                            ptrs[k] = (void *)CCO_SwiftAllocObject;
                            vm_protect(mach_task_self(), page, 0x4000, NO, VM_PROT_READ);
                            return YES;
                        }
                    }
                }
            }
            lc = (const struct load_command *)((const uint8_t *)lc + lc->cmdsize);
        }
    }
    return NO;
}

#pragma mark - Host Detection (LiveContainer safe)

static BOOL CCO_IsCodaHost(void) {
    NSString *execName = [[NSBundle mainBundle] executablePath].lastPathComponent;
    return [execName isEqualToString:@"CodaIOS"];
}

static const struct mach_header *CCO_FindCodaImageHeader(uint32_t *outIndex) {
    uint32_t count = _dyld_image_count();
    for (uint32_t i = 0; i < count; i++) {
        const char *name = _dyld_get_image_name(i);
        if (!name) continue;
        NSString *path = [NSString stringWithUTF8String:name];
        if ([path.lastPathComponent isEqualToString:@"CodaIOS"]) {
            if (outIndex) *outIndex = i;
            return _dyld_get_image_header(i);
        }
    }
    return NULL;
}

static void CCO_ProbeSwiftSymbols(void) {
    const char *symbols[] = {
        "$s8CodaCore15PlaylistContentC10playlistIDSivpWvd",
        "$s8CodaCore15PlaylistContentC13orderedTracksSayAA5TrackVGvpWvd",
        "$s8CodaCore15PlaylistContentC7_tracks33_6CAD8E9DFA8CB46F65BF8FF4D32DDD73LL7Combine9PublishedVySayAA5TrackVGGvpWvd",
        "$s8CodaCore15PlaylistContentC10_sortOrder33_6CAD8E9DFA8CB46F65BF8FF4D32DDD73LL7Combine9PublishedVyAA0C9TrackSortOGvpWvd",
        "$s8CodaCore17PlaylistTrackSortO6sortedySayAA0D0VGAGF",
        NULL
    };

    uint32_t imgIdx = 0;
    const struct mach_header *hdr = CCO_FindCodaImageHeader(&imgIdx);
    CCO_Log(@"Host CodaIOS image: %@ (index %u)", hdr ? @"FOUND" : @"NOT FOUND", imgIdx);

    for (int i = 0; symbols[i] != NULL; i++) {
        void *addr = dlsym(RTLD_DEFAULT, symbols[i]);
        CCO_Log(@"Symbol %s -> %p", symbols[i], addr);
    }
}

#pragma mark - Storage Helpers

@interface CCOOrderStore : NSObject
+ (NSArray<NSString *> *)savedPlaylists;
+ (void)addPlaylistName:(NSString *)name;
+ (NSArray<NSDictionary<NSString *, NSString *> *> *)tracksForPlaylist:(NSString *)playlistName;
+ (void)saveTracks:(NSArray<NSDictionary<NSString *, NSString *> *> *)tracks forPlaylist:(NSString *)playlistName;
+ (void)deletePlaylist:(NSString *)playlistName;
+ (NSString *)exportJSONForPlaylist:(NSString *)playlistName;
+ (BOOL)importJSON:(NSString *)jsonString forPlaylist:(NSString *)playlistName error:(NSError **)error;
@end

@implementation CCOOrderStore

+ (NSString *)keyForPlaylist:(NSString *)name {
    return [kOrderStoreKeyPrefix stringByAppendingString:name ?: @"默认歌单"];
}

+ (NSArray<NSString *> *)savedPlaylists {
    NSArray<NSString *> *list = [[NSUserDefaults standardUserDefaults] arrayForKey:kPlaylistIndexKey];
    if (!list || list.count == 0) {
        return @[@"默认歌单"];
    }
    return list;
}

+ (void)addPlaylistName:(NSString *)name {
    NSString *trimmed = [name stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (trimmed.length == 0) return;
    NSMutableArray<NSString *> *list = [[self savedPlaylists] mutableCopy];
    if (![list containsObject:trimmed]) {
        [list addObject:trimmed];
        [[NSUserDefaults standardUserDefaults] setObject:list forKey:kPlaylistIndexKey];
    }
}

+ (NSArray<NSDictionary<NSString *, NSString *> *> *)tracksForPlaylist:(NSString *)playlistName {
    NSArray *raw = [[NSUserDefaults standardUserDefaults] arrayForKey:[self keyForPlaylist:playlistName]];
    if (![raw isKindOfClass:[NSArray class]]) return @[];
    return raw;
}

+ (void)saveTracks:(NSArray<NSDictionary<NSString *, NSString *> *> *)tracks forPlaylist:(NSString *)playlistName {
    [self addPlaylistName:playlistName];
    [[NSUserDefaults standardUserDefaults] setObject:tracks forKey:[self keyForPlaylist:playlistName]];
}

+ (void)deletePlaylist:(NSString *)playlistName {
    NSMutableArray<NSString *> *list = [[self savedPlaylists] mutableCopy];
    [list removeObject:playlistName];
    [[NSUserDefaults standardUserDefaults] setObject:list forKey:kPlaylistIndexKey];
    [[NSUserDefaults standardUserDefaults] removeObjectForKey:[self keyForPlaylist:playlistName]];
}

+ (NSString *)exportJSONForPlaylist:(NSString *)playlistName {
    NSArray *tracks = [self tracksForPlaylist:playlistName];
    NSDictionary *payload = @{
        @"playlist": playlistName ?: @"",
        @"version": @1,
        @"tracks": tracks
    };
    NSError *err = nil;
    NSData *data = [NSJSONSerialization dataWithJSONObject:payload options:NSJSONWritingPrettyPrinted error:&err];
    if (!data || err) return @"{}";
    return [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] ?: @"{}";
}

+ (BOOL)importJSON:(NSString *)jsonString forPlaylist:(NSString *)playlistName error:(NSError **)error {
    NSData *data = [jsonString dataUsingEncoding:NSUTF8StringEncoding];
    if (!data) return NO;
    id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:error];
    if ([obj isKindOfClass:[NSDictionary class]]) {
        NSArray *tracks = obj[@"tracks"];
        if ([tracks isKindOfClass:[NSArray class]]) {
            [self saveTracks:tracks forPlaylist:playlistName];
            return YES;
        }
    } else if ([obj isKindOfClass:[NSArray class]]) {
        [self saveTracks:obj forPlaylist:playlistName];
        return YES;
    }
    return NO;
}

@end

#pragma mark - Visible Label Scanner (Best-effort capture of current playlist rows)

// The editor is presented over the playlist in the same window, so scanning
// must skip the editor's own view subtree. Coda is SwiftUI: song rows are not
// UILabels, but they do expose accessibility elements, so collect both.

static BOOL CCO_IsIgnoredText(NSString *txt) {
    static NSSet *ignoreSet = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        ignoreSet = [NSSet setWithArray:@[
            @"推荐", @"探索", @"音乐库", @"播放", @"排序方式", @"多选歌曲",
            @"在歌单中搜索", @"歌单流转...", @"完成", @"添加歌曲", @"更多操作",
            @"扫描当前页面可见歌曲", @"手动添加歌曲", @"取消", @"扫描完成", @"好"
        ]];
    });
    if ([ignoreSet containsObject:txt]) return YES;
    if ([txt hasPrefix:@"按住右侧把手"]) return YES;
    if ([txt hasPrefix:@"自定义顺序"]) return YES;
    if ([txt hasPrefix:@"从当前歌单可见区域"]) return YES;
    if ([txt containsString:@"首歌曲"] || [txt containsString:@"首歌"]) return YES;
    if ([txt isEqualToString:@"随机播放"] || [txt isEqualToString:@"播放全部"] ||
        [txt isEqualToString:@"歌单流转"] || [txt isEqualToString:@"我喜欢的音乐"]) return YES;
    // Duration like 4:11
    if (txt.length <= 5 && [txt rangeOfString:@":"].location != NSNotFound) return YES;
    return NO;
}

static void CCO_CollectLabels(UIView *view, UIView *excludeRoot,
                              NSMutableArray<NSDictionary *> *out) {
    if (!view || view == excludeRoot || view.hidden || view.alpha < 0.05) return;
    if ([view isKindOfClass:[UILabel class]]) {
        UILabel *lbl = (UILabel *)view;
        NSString *txt = [lbl.text stringByTrimmingCharactersInSet:
                         [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (txt.length > 0 && txt.length < 120 && !CCO_IsIgnoredText(txt)) {
            CGRect rect = [lbl convertRect:lbl.bounds toView:nil];
            [out addObject:@{@"text": txt, @"y": @(rect.origin.y),
                             @"x": @(rect.origin.x), @"w": @(rect.size.width),
                             @"h": @(rect.size.height), @"src": @"label",
                             @"traits": @(lbl.accessibilityTraits),
                             @"fontSize": @(lbl.font.pointSize)}];
        }
    }
    for (UIView *sub in view.subviews) {
        CCO_CollectLabels(sub, excludeRoot, out);
    }
}

static void CCO_CollectAccessibility(UIView *view, UIView *excludeRoot,
                                     NSMutableArray<NSDictionary *> *out) {
    if (!view || view == excludeRoot || view.hidden || view.alpha < 0.05) return;
    NSInteger count = view.accessibilityElementCount;
    if (count > 0 && count != NSNotFound) {
        for (NSInteger i = 0; i < count; i++) {
            id el = [view accessibilityElementAtIndex:i];
            if (!el || el == excludeRoot) continue;
            NSString *label = [el accessibilityLabel];
            if (![label isKindOfClass:[NSString class]]) continue;
            NSString *txt = [label stringByTrimmingCharactersInSet:
                             [NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (txt.length == 0 || txt.length >= 160 || CCO_IsIgnoredText(txt)) continue;
            CGRect frame = [el accessibilityFrame];
            if (frame.size.width < 40 || frame.size.height < 8) continue;
            [out addObject:@{@"text": txt, @"y": @(frame.origin.y),
                             @"x": @(frame.origin.x), @"w": @(frame.size.width),
                             @"h": @(frame.size.height), @"src": @"a11y",
                             @"traits": @([el accessibilityTraits]),
                             @"fontSize": @16}];
            // Nested elements (SwiftUI containers)
            if ([el isKindOfClass:[UIView class]]) {
                CCO_CollectAccessibility((UIView *)el, excludeRoot, out);
            }
        }
    }
    for (UIView *sub in view.subviews) {
        CCO_CollectAccessibility(sub, excludeRoot, out);
    }
}

static NSArray<NSDictionary<NSString *, NSString *> *> *
CCO_CaptureVisibleTracks(UIWindow *window, UIView *excludeRoot) {
    if (!window) return @[];
    NSMutableArray<NSDictionary *> *positioned = [NSMutableArray array];
    CCO_CollectLabels(window, excludeRoot, positioned);
    CCO_CollectAccessibility(window, excludeRoot, positioned);

    [positioned sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        NSComparisonResult byY = [a[@"y"] compare:b[@"y"]];
        return byY != NSOrderedSame ? byY : [a[@"x"] compare:b[@"x"]];
    }];
    CCO_Log(@"Scan raw candidates (%lu), window %.0fx%.0f:",
            (unsigned long)positioned.count,
            window.bounds.size.width, window.bounds.size.height);
    for (NSDictionary *item in positioned) {
        CCO_Log(@"  [%@] x=%.0f y=%.0f w=%.0f h=%.0f fs=%.0f tr=%llu %@",
                item[@"src"], [item[@"x"] doubleValue], [item[@"y"] doubleValue],
                [item[@"w"] doubleValue], [item[@"h"] doubleValue],
                [item[@"fontSize"] doubleValue],
                (unsigned long long)[item[@"traits"] unsignedLongLongValue],
                item[@"text"]);
    }
    CGFloat height = window.bounds.size.height;
    NSMutableArray<NSDictionary *> *filtered = [NSMutableArray array];
    NSMutableSet<NSString *> *seenText = [NSMutableSet set];
    for (NSDictionary *item in positioned) {
        double y = [item[@"y"] doubleValue];
        double w = [item[@"w"] doubleValue];
        if (y < 90 || y > height - 150 || w < 30) continue;
        NSString *key = [NSString stringWithFormat:@"%@|%.0f", item[@"text"], y];
        if ([seenText containsObject:key]) continue;
        [seenText addObject:key];
        [filtered addObject:item];
    }
    [filtered sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        NSComparisonResult byY = [a[@"y"] compare:b[@"y"]];
        return byY != NSOrderedSame ? byY : [a[@"x"] compare:b[@"x"]];
    }];

    CCO_Log(@"Scan candidates (%lu):", (unsigned long)filtered.count);
    for (NSDictionary *item in filtered) {
        CCO_Log(@"  y=%.0f w=%.0f fs=%.0f %@", [item[@"y"] doubleValue],
                [item[@"w"] doubleValue], [item[@"fontSize"] doubleValue], item[@"text"]);
    }
    NSMutableArray<NSDictionary<NSString *, NSString *> *> *result = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    for (NSUInteger i = 0; i < filtered.count; i++) {
        NSDictionary *cur = filtered[i];
        NSString *title = cur[@"text"];
        double y = [cur[@"y"] doubleValue];
        double fs = [cur[@"fontSize"] doubleValue];
        if (fs < 13.5) continue;

        NSString *artist = @"";
        // SwiftUI rows often expose "Title, Artist" as one accessibility label.
        for (NSString *sep in @[@", ", @"，", @" - "]) {
            NSRange r = [title rangeOfString:sep];
            if (r.location != NSNotFound && r.location > 0 &&
                r.location + r.length < title.length) {
                artist = [title substringFromIndex:r.location + r.length];
                title = [title substringToIndex:r.location];
                break;
            }
        }
        if (artist.length == 0 && i + 1 < filtered.count) {
            NSDictionary *nxt = filtered[i + 1];
            double ny = [nxt[@"y"] doubleValue];
            double nfs = [nxt[@"fontSize"] doubleValue];
            if (ny - y > 10 && ny - y < 34 && nfs <= fs) {
                artist = nxt[@"text"];
                i++;
            }
        }
        NSString *dedupKey = [NSString stringWithFormat:@"%@|%@", title, artist];
        if (![seen containsObject:dedupKey]) {
            [seen addObject:dedupKey];
            [result addObject:@{
                @"id": [[NSUUID UUID] UUIDString],
                @"title": title,
                @"artist": artist
            }];
        }
    }
    return result;
}


static NSString *CCO_ContainerListing(void) {
    NSMutableString *out = [NSMutableString stringWithString:@"\n--- App container files ---\n"];
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray<NSString *> *roots = @[
        NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject ?: @"",
        [NSSearchPathForDirectoriesInDomains(NSLibraryDirectory, NSUserDomainMask, YES).firstObject
            stringByAppendingPathComponent:@"Application Support"] ?: @"",
        [NSSearchPathForDirectoriesInDomains(NSLibraryDirectory, NSUserDomainMask, YES).firstObject
            stringByAppendingPathComponent:@"Preferences"] ?: @""
    ];
    for (NSString *root in roots) {
        if (root.length == 0) continue;
        [out appendFormat:@"[%@]\n", root.lastPathComponent];
        NSDirectoryEnumerator *en = [fm enumeratorAtPath:root];
        NSUInteger shown = 0;
        for (NSString *rel in en) {
            if (en.level > 3 || shown >= 120) { [en skipDescendants]; continue; }
            NSString *full = [root stringByAppendingPathComponent:rel];
            NSDictionary *attrs = [fm attributesOfItemAtPath:full error:nil];
            if ([attrs[NSFileType] isEqualToString:NSFileTypeDirectory]) continue;
            [out appendFormat:@"%@ (%@ bytes)\n", rel, attrs[NSFileSize] ?: @0];
            shown++;
        }
    }
    return out;
}


#pragma mark - Deep diagnostics (data files / images / view tree)

static void CCO_SummarizeJSON(id obj, NSMutableString *out, NSString *indent, int depth) {
    if (depth > 3) { [out appendFormat:@"%@...\n", indent]; return; }
    if ([obj isKindOfClass:[NSDictionary class]]) {
        NSDictionary *d = obj;
        for (NSString *key in [[d allKeys] sortedArrayUsingSelector:@selector(compare:)]) {
            id v = d[key];
            if ([v isKindOfClass:[NSDictionary class]]) {
                [out appendFormat:@"%@%@: {dict %lu}\n", indent, key, (unsigned long)[v count]];
                CCO_SummarizeJSON(v, out, [indent stringByAppendingString:@"  "], depth + 1);
            } else if ([v isKindOfClass:[NSArray class]]) {
                [out appendFormat:@"%@%@: [array %lu]\n", indent, key, (unsigned long)[v count]];
                if ([v count] > 0) CCO_SummarizeJSON(v[0], out, [indent stringByAppendingString:@"  "], depth + 1);
            } else if ([v isKindOfClass:[NSString class]]) {
                NSString *s = v;
                if (s.length > 60) s = [[s substringToIndex:60] stringByAppendingString:@"..."];
                [out appendFormat:@"%@%@: \"%@\"\n", indent, key, s];
            } else {
                [out appendFormat:@"%@%@: %@\n", indent, key, v];
            }
        }
    } else if ([obj isKindOfClass:[NSArray class]]) {
        [out appendFormat:@"%@[array %lu]\n", indent, (unsigned long)[obj count]];
        if ([obj count] > 0) CCO_SummarizeJSON(obj[0], out, [indent stringByAppendingString:@"  "], depth + 1);
    } else {
        [out appendFormat:@"%@%@\n", indent, obj];
    }
}

static NSString *CCO_JSONFileSummary(NSString *path) {
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data) return [NSString stringWithFormat:@"[%@] unreadable\n", path.lastPathComponent];
    id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (!obj) return [NSString stringWithFormat:@"[%@] not JSON (%lu bytes)\n",
                      path.lastPathComponent, (unsigned long)data.length];
    NSMutableString *out = [NSMutableString stringWithFormat:@"[%@] %lu bytes\n",
                            path.lastPathComponent, (unsigned long)data.length];
    CCO_SummarizeJSON(obj, out, @"  ", 0);
    return out;
}

// Minimal sqlite3 access via dlopen (no link dependency).
typedef struct sqlite3 sqlite3;
typedef struct sqlite3_stmt sqlite3_stmt;
typedef int (*CCO_sqlite3_open_v2)(const char *, sqlite3 **, int, const char *);
typedef int (*CCO_sqlite3_prepare_v2)(sqlite3 *, const char *, int, sqlite3_stmt **, const char **);
typedef int (*CCO_sqlite3_step)(sqlite3_stmt *);
typedef int (*CCO_sqlite3_column_count)(sqlite3_stmt *);
typedef const char *(*CCO_sqlite3_column_name)(sqlite3_stmt *, int);
typedef const unsigned char *(*CCO_sqlite3_column_text)(sqlite3_stmt *, int);
typedef int (*CCO_sqlite3_finalize)(sqlite3_stmt *);
typedef int (*CCO_sqlite3_close)(sqlite3 *);

static NSString *CCO_SQLiteSummary(NSString *path) {
    NSMutableString *out = [NSMutableString stringWithFormat:@"[sqlite %@]\n", path.lastPathComponent];
    void *lib = dlopen("/usr/lib/libsqlite3.dylib", RTLD_NOW);
    if (!lib) { [out appendString:@"  dlopen failed\n"]; return out; }
    CCO_sqlite3_open_v2 pOpen = (CCO_sqlite3_open_v2)dlsym(lib, "sqlite3_open_v2");
    CCO_sqlite3_prepare_v2 pPrep = (CCO_sqlite3_prepare_v2)dlsym(lib, "sqlite3_prepare_v2");
    CCO_sqlite3_step pStep = (CCO_sqlite3_step)dlsym(lib, "sqlite3_step");
    CCO_sqlite3_column_count pCount = (CCO_sqlite3_column_count)dlsym(lib, "sqlite3_column_count");
    CCO_sqlite3_column_name pName = (CCO_sqlite3_column_name)dlsym(lib, "sqlite3_column_name");
    CCO_sqlite3_column_text pText = (CCO_sqlite3_column_text)dlsym(lib, "sqlite3_column_text");
    CCO_sqlite3_finalize pFin = (CCO_sqlite3_finalize)dlsym(lib, "sqlite3_finalize");
    CCO_sqlite3_close pClose = (CCO_sqlite3_close)dlsym(lib, "sqlite3_close");
    if (!pOpen || !pPrep || !pStep || !pCount || !pName || !pText || !pFin || !pClose) {
        [out appendString:@"  symbols missing\n"]; return out;
    }
    sqlite3 *db = NULL;
    if (pOpen(path.fileSystemRepresentation, &db, 1 /*READONLY*/, NULL) != 0 || !db) {
        [out appendString:@"  open failed\n"]; if (db) pClose(db); return out;
    }
    // table list
    NSMutableArray<NSString *> *tables = [NSMutableArray array];
    sqlite3_stmt *stmt = NULL;
    if (pPrep(db, "SELECT name FROM sqlite_master WHERE type='table'", -1, &stmt, NULL) == 0) {
        while (pStep(stmt) == 100 /*ROW*/) {
            const unsigned char *t = pText(stmt, 0);
            if (t) [tables addObject:[NSString stringWithUTF8String:(const char *)t]];
        }
        pFin(stmt);
    }
    for (NSString *table in tables) {
        // columns + row count + 2 sample rows
        NSMutableArray<NSString *> *cols = [NSMutableArray array];
        NSString *pragma = [NSString stringWithFormat:@"PRAGMA table_info(\"%@\")", table];
        stmt = NULL;
        if (pPrep(db, pragma.UTF8String, -1, &stmt, NULL) == 0) {
            while (pStep(stmt) == 100) {
                const unsigned char *t = pText(stmt, 1);
                if (t) [cols addObject:[NSString stringWithUTF8String:(const char *)t]];
            }
            pFin(stmt);
        }
        long long rowCount = -1;
        NSString *countSQL = [NSString stringWithFormat:@"SELECT COUNT(*) FROM \"%@\"", table];
        stmt = NULL;
        if (pPrep(db, countSQL.UTF8String, -1, &stmt, NULL) == 0) {
            if (pStep(stmt) == 100) {
                const unsigned char *t = pText(stmt, 0);
                if (t) rowCount = atoll((const char *)t);
            }
            pFin(stmt);
        }
        [out appendFormat:@"  table %@ (%lld rows): %@\n", table, rowCount,
         [cols componentsJoinedByString:@", "]];
        NSString *sampleSQL = [NSString stringWithFormat:@"SELECT * FROM \"%@\" LIMIT 2", table];
        stmt = NULL;
        if (pPrep(db, sampleSQL.UTF8String, -1, &stmt, NULL) == 0) {
            int ncols = pCount(stmt);
            while (pStep(stmt) == 100) {
                NSMutableArray<NSString *> *vals = [NSMutableArray array];
                for (int i = 0; i < ncols; i++) {
                    const char *cn = pName(stmt, i);
                    const unsigned char *cv = pText(stmt, i);
                    NSString *v = cv ? [NSString stringWithUTF8String:(const char *)cv] : @"NULL";
                    if (v.length > 50) v = [[v substringToIndex:50] stringByAppendingString:@"..."];
                    [vals addObject:[NSString stringWithFormat:@"%s=%@", cn ?: "?", v]];
                }
                [out appendFormat:@"    %@\n", [vals componentsJoinedByString:@" | "]];
            }
            pFin(stmt);
        }
    }
    pClose(db);
    return out;
}

static NSString *CCO_DataFilesSummary(void) {
    NSMutableString *out = [NSMutableString stringWithString:@"\n--- Data files summary ---\n"];
    NSString *appSupport = [NSSearchPathForDirectoriesInDomains(NSLibraryDirectory, NSUserDomainMask, YES).firstObject
                            stringByAppendingPathComponent:@"Application Support"];
    NSArray<NSString *> *jsons = @[
        [appSupport stringByAppendingPathComponent:@"Coda/player-state.json"],
        [appSupport stringByAppendingPathComponent:@"wow.caicai.coda/playback-history.json"]
    ];
    for (NSString *p in jsons) [out appendString:CCO_JSONFileSummary(p)];
    NSArray<NSString *> *dbs = @[
        [appSupport stringByAppendingPathComponent:@"wow.caicai.coda/platform-catalog.sqlite"],
        [appSupport stringByAppendingPathComponent:@"wow.caicai.coda/Offline/library.sqlite"]
    ];
    for (NSString *p in dbs) [out appendString:CCO_SQLiteSummary(p)];
    return out;
}

static NSString *CCO_LoadedImagesSummary(void) {
    NSMutableString *out = [NSMutableString stringWithString:@"\n--- Loaded app images ---\n"];
    NSString *bundlePath = [NSBundle mainBundle].bundlePath;
    uint32_t count = _dyld_image_count();
    for (uint32_t i = 0; i < count; i++) {
        const char *name = _dyld_get_image_name(i);
        if (!name) continue;
        NSString *path = [NSString stringWithUTF8String:name];
        if ([path hasPrefix:bundlePath]) {
            [out appendFormat:@"%@\n", [path substringFromIndex:bundlePath.length]];
        }
    }
    return out;
}

static void CCO_DumpViewTree(UIView *view, NSMutableString *out, NSString *indent, int depth, int *budget) {
    if (!view || depth > 8 || *budget <= 0) return;
    CGRect f = [view convertRect:view.bounds toView:nil];
    if (f.size.height < 20 && depth > 2) return;
    (*budget)--;
    [out appendFormat:@"%@%@ (%.0f,%.0f %.0fx%.0f)%@\n", indent,
     NSStringFromClass(view.class), f.origin.x, f.origin.y,
     f.size.width, f.size.height, view.hidden ? @" hidden" : @""];
    for (UIView *sub in view.subviews) {
        CCO_DumpViewTree(sub, out, [indent stringByAppendingString:@"  "], depth + 1, budget);
    }
}

static NSString *CCO_ViewTreeSummary(void) {
    NSMutableString *out = [NSMutableString stringWithString:@"\n--- View tree ---\n"];
    UIWindow *window = nil;
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if ([scene isKindOfClass:[UIWindowScene class]]) {
            for (UIWindow *w in ((UIWindowScene *)scene).windows) {
                if (w.isKeyWindow) { window = w; break; }
            }
        }
        if (window) break;
    }
    if (!window) { [out appendString:@"no key window\n"]; return out; }
    int budget = 200;
    CCO_DumpViewTree(window, out, @"", 0, &budget);
    return out;
}


static NSString *CCO_ClassDumpSummary(void) {
    NSMutableString *out = [NSMutableString stringWithString:@"\n--- ObjC classes (Coda/Player/Queue/Playlist) ---\n"];
    unsigned int count = 0;
    Class *classes = objc_copyClassList(&count);
    int shown = 0;
    for (unsigned int i = 0; i < count && shown < 400; i++) {
        const char *name = class_getName(classes[i]);
        if (!name) continue;
        NSString *n = [NSString stringWithUTF8String:name];
        if ([n containsString:@"Coda"] || [n containsString:@"Player"] ||
            [n containsString:@"Queue"] || [n containsString:@"Playlist"]) {
            [out appendFormat:@"%@\n", n];
            shown++;
        }
    }
    if (classes) free(classes);
    [out appendFormat:@"(shown %d)\n", shown];
    return out;
}

static NSString *CCO_MethodDumpSummary(void) {
    NSMutableString *out = [NSMutableString stringWithString:@"\n--- Methods/ivars of key classes ---\n"];
    NSArray<NSString *> *names = @[@"CodaCore.PlayerService", @"CodaCore.CodaPlayback",
        @"CodaCore.AudioPlaybackEngine", @"CodaCore.PlaylistContent",
        @"CodaCore.PlayerQueueEntries", @"CodaCore.NowPlayingManager"];
    for (NSString *name in names) {
        Class cls = NSClassFromString(name);
        [out appendFormat:@"\n== %@ ==\n", name];
        if (!cls) { [out appendString:@"(not found)\n"]; continue; }
        unsigned int mc = 0;
        Method *methods = class_copyMethodList(cls, &mc);
        for (unsigned int i = 0; i < mc; i++) {
            [out appendFormat:@"- %s\n", sel_getName(method_getName(methods[i]))];
        }
        if (methods) free(methods);
        unsigned int cc = 0;
        Method *cmethods = class_copyMethodList(object_getClass(cls), &cc);
        for (unsigned int i = 0; i < cc; i++) {
            [out appendFormat:@"+ %s\n", sel_getName(method_getName(cmethods[i]))];
        }
        if (cmethods) free(cmethods);
        unsigned int ic = 0;
        Ivar *ivars = class_copyIvarList(cls, &ic);
        for (unsigned int i = 0; i < ic; i++) {
            [out appendFormat:@"ivar %s : %s\n", ivar_getName(ivars[i]), ivar_getTypeEncoding(ivars[i])];
        }
        if (ivars) free(ivars);
    }
    return out;
}


// Collect malloc ranges of a zone via its introspect enumerator.
static vm_address_t *gRanges = NULL;
static unsigned int gRangeCount = 0;
static unsigned int gRangeCap = 0;
static void CCO_RangeRecorder(task_t task, void *context, unsigned type,
                              vm_range_t *ranges, unsigned count) {
    // No allocation here: the zone is force-locked during enumeration.
    for (unsigned i = 0; i < count; i++) {
        if (gRangeCount + 2 > gRangeCap) return;
        gRanges[gRangeCount++] = ranges[i].address;
        gRanges[gRangeCount++] = ranges[i].size;
    }
}
void CCO_CollectRanges(malloc_zone_t *zone, vm_address_t **outRanges, unsigned int *outCount) {
    gRangeCap = 1 << 20;
    gRanges = malloc(gRangeCap * sizeof(vm_address_t));
    gRangeCount = 0;
    if (gRanges && zone->introspect && zone->introspect->enumerator) {
        if (zone->introspect->force_lock) zone->introspect->force_lock(zone);
        zone->introspect->enumerator(mach_task_self(), NULL,
            MALLOC_PTR_IN_USE_RANGE_TYPE, (vm_address_t)zone,
            NULL, CCO_RangeRecorder);
        if (zone->introspect->force_unlock) zone->introspect->force_unlock(zone);
    }
    *outRanges = gRanges;
    *outCount = gRangeCount;
}

static NSString *CCO_HeapScanSummary(void) {
    NSMutableString *out = [NSMutableString stringWithString:@"\n--- Heap scan PlayerService instances ---\n"];
    Class cls = NSClassFromString(@"CodaCore.PlayerService");
    if (!cls) { [out appendString:@"class not found\n"]; return out; }
    // ivar offsets of interest
    NSArray<NSString *> *want = @[@"_queue", @"_shuffledQueue", @"_currentIndex",
        @"_currentTrack", @"_queueOrder", @"_shuffleEnabled", @"_repeatMode"];
    NSMutableDictionary<NSString *, NSNumber *> *offsets = [NSMutableDictionary dictionary];
    unsigned int ic = 0;
    Ivar *ivars = class_copyIvarList(cls, &ic);
    for (unsigned int i = 0; i < ic; i++) {
        NSString *n = [NSString stringWithUTF8String:ivar_getName(ivars[i])];
        if ([want containsObject:n]) offsets[n] = @(ivar_getOffset(ivars[i]));
    }
    if (ivars) free(ivars);
    [out appendFormat:@"offsets: %@\n", offsets];
    [out appendFormat:@"instanceSize: %zu\n", class_getInstanceSize(cls)];

    vm_address_t *zones = NULL;
    unsigned int zoneCount = 0;
    kern_return_t kr = malloc_get_all_zones(mach_task_self(), NULL, &zones, &zoneCount);
    if (kr != KERN_SUCCESS) { [out appendFormat:@"malloc_get_all_zones failed %d\n", kr]; return out; }
    int found = 0;
    for (unsigned int z = 0; z < zoneCount && found < 5; z++) {
        malloc_zone_t *zone = (malloc_zone_t *)zones[z];
        if (!zone || !zone->introspect || !zone->introspect->enumerator) continue;
        // Use range enumerator via introspect->force_lock etc. Simpler: use
        // malloc_zone_statistics is insufficient; use enumerator callback.
        // We'll collect ranges through a block-free C callback using globals.
        extern void CCO_CollectRanges(malloc_zone_t *, vm_address_t **, unsigned int *);
        vm_address_t *ranges = NULL; unsigned int rangeCount = 0;
        CCO_CollectRanges(zone, &ranges, &rangeCount);
        for (unsigned int r = 0; r < rangeCount && found < 5; r += 2) {
            vm_address_t addr = ranges[r];
            size_t size = (size_t)ranges[r + 1];
            if (size < 64 || size > 64 * 1024 * 1024) continue;
            if (size < class_getInstanceSize(cls)) continue;
            const uintptr_t *words = (const uintptr_t *)addr;
            size_t nwords = 1;
            for (size_t w = 0; w < nwords && found < 5; w++) {
                if (words[w] == (uintptr_t)cls) {
                    // candidate object start at &words[w]
                    const uint8_t *obj = (const uint8_t *)&words[w];
                    found++;
                    [out appendFormat:@"\ncandidate %d at %p (zone range size %zu)\n",
                        found, obj, size];
                    for (NSString *n in want) {
                        NSNumber *off = offsets[n];
                        if (!off) continue;
                        const uint8_t *field = obj + off.longValue;
                        uintptr_t v0, v1, v2;
                        memcpy(&v0, field, 8); memcpy(&v1, field + 8, 8); memcpy(&v2, field + 16, 8);
                        [out appendFormat:@"%@ @+%ld: %016lx %016lx %016lx\n",
                            n, (long)off.longValue, (unsigned long)v0,
                            (unsigned long)v1, (unsigned long)v2];
                    }
                }
            }
        }
        if (ranges) free(ranges);
    }
    [out appendFormat:@"\nfound %d candidates\n", found];
    return out;
}


// ---- In-memory queue reorder ----
static BOOL CCO_PtrOK(const void *ptr, size_t need) {
    uintptr_t v = (uintptr_t)ptr;
    if (v < 0x100000000ULL || (v & 7)) return NO;
    if (!malloc_zone_from_ptr(ptr)) return NO;
    return malloc_size(ptr) >= need;
}
// Swift Array buffer: isa, refcounts, count(+16), capacity(+24), elements(+32)
static int64_t *CCO_IntArrayElements(uintptr_t fieldWord0, uintptr_t fieldWord1,
                                     int64_t wantCount, NSString **how) {
    uintptr_t words[2] = {fieldWord0, fieldWord1};
    for (int i = 0; i < 2; i++) {
        const uint8_t *buf = (const uint8_t *)words[i];
        if (!CCO_PtrOK(buf, 32)) continue;
        int64_t count, cap;
        memcpy(&count, buf + 16, 8); memcpy(&cap, buf + 24, 8);
        if (count != wantCount || cap < count || cap > count * 4 + 64) continue;
        if (!CCO_PtrOK(buf, 32 + (size_t)count * 8)) continue;
        int64_t *els = (int64_t *)(buf + 32);
        NSMutableIndexSet *seen = [NSMutableIndexSet indexSet];
        BOOL ok = YES;
        for (int64_t j = 0; j < count; j++) {
            if (els[j] < 0 || els[j] >= count || [seen containsIndex:(NSUInteger)els[j]]) { ok = NO; break; }
            [seen addIndex:(NSUInteger)els[j]];
        }
        if (ok) { *how = [NSString stringWithFormat:@"word%d buf=%p count=%lld cap=%lld", i, buf, count, cap]; return els; }
    }
    return NULL;
}

static NSString *CCO_ApplyInMemory(NSArray<NSDictionary *> *custom) {
    NSMutableString *log = [NSMutableString string];
    // Original queue order from player-state.json
    NSString *path = [NSHomeDirectory() stringByAppendingPathComponent:
        @"Library/Application Support/Coda/player-state.json"];
    NSData *data = [NSData dataWithContentsOfFile:path];
    NSDictionary *root = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    NSDictionary *session = [root[@"session"] isKindOfClass:NSDictionary.class] ? root[@"session"] : nil;
    NSArray *tracks = [session[@"tracks"] isKindOfClass:NSArray.class] ? session[@"tracks"] : nil;
    if (!tracks.count) return @"player-state 里没有播放队列。先在歌单里点一首播放，再回来点完成。";
    NSMutableDictionary<NSString *, NSNumber *> *indexByKey = [NSMutableDictionary dictionary];
    for (NSUInteger i = 0; i < tracks.count; i++) {
        NSDictionary *t = tracks[i];
        NSString *title = t[@"name"] ?: @"";
        NSMutableArray *names = [NSMutableArray array];
        for (NSDictionary *a in (NSArray *)(t[@"ar"] ?: @[])) if (a[@"name"]) [names addObject:a[@"name"]];
        NSString *artist = names.count ? [names componentsJoinedByString:@", "] : (t[@"platformSong"][@"artists"] ?: @"");
        indexByKey[[NSString stringWithFormat:@"%@|%@", title, artist]] = @(i);
    }
    if (custom.count != tracks.count) {
        return [NSString stringWithFormat:@"数量对不上：自定义 %lu 首，当前队列 %lu 首。先在歌单里点一首播放（队列=整个歌单），再点完成。",
            (unsigned long)custom.count, (unsigned long)tracks.count];
    }
    NSMutableArray<NSNumber *> *desired = [NSMutableArray array];
    for (NSDictionary *t in custom) {
        NSNumber *idx = indexByKey[[NSString stringWithFormat:@"%@|%@", t[@"title"] ?: @"", t[@"artist"] ?: @""]];
        if (!idx) return [NSString stringWithFormat:@"队列里找不到：%@ - %@", t[@"title"], t[@"artist"]];
        [desired addObject:idx];
    }
    int64_t oldCurrent = [session[@"currentIndex"] longLongValue];
    [log appendFormat:@"desired first5=%@ oldCurrent=%lld\n",
        [desired subarrayWithRange:NSMakeRange(0, MIN((NSUInteger)5, desired.count))], oldCurrent];

    Class cls = NSClassFromString(@"CodaCore.PlayerService");
    if (!cls) return @"找不到 PlayerService 类";
    NSMutableDictionary<NSString *, NSNumber *> *offsets = [NSMutableDictionary dictionary];
    unsigned int ic = 0; Ivar *ivars = class_copyIvarList(cls, &ic);
    for (unsigned int i = 0; i < ic; i++)
        offsets[[NSString stringWithUTF8String:ivar_getName(ivars[i])]] = @(ivar_getOffset(ivars[i]));
    if (ivars) free(ivars);
    long offQueueOrder = [offsets[@"_queueOrder"] longValue];
    long offCurrent = [offsets[@"_currentIndex"] longValue];
    [log appendFormat:@"offsets queueOrder=%ld currentIndex=%ld instanceSize=%zu\n",
        offQueueOrder, offCurrent, class_getInstanceSize(cls)];

    id player = gPlayerService;
    [log appendFormat:@"captured player=%p\n", player];
    if (!player) {
        return [NSString stringWithFormat:@"还没捕获到播放器实例。完全退出 Coda 重新打开，播放一首后再点完成。\n\n%@", log];
    }
    const uint8_t *obj = (const uint8_t *)(__bridge void *)player;
    uintptr_t w0, w1;
    memcpy(&w0, obj + offQueueOrder, 8); memcpy(&w1, obj + offQueueOrder + 8, 8);
    NSString *how = nil;
    int64_t *els = CCO_IntArrayElements(w0, w1, (int64_t)desired.count, &how);
    [log appendFormat:@"queueOrder w0=%lx w1=%lx %@\n",
        (unsigned long)w0, (unsigned long)w1, how ?: @"no-match"];
    if (!els) {
        // Dump first words of several fields for diagnosis.
        for (NSString *n in @[@"_queue", @"_shuffledQueue", @"_queueOrder", @"_currentIndex", @"_currentTrack"]) {
            long off = [offsets[n] longValue];
            uintptr_t a, b, c;
            memcpy(&a, obj + off, 8); memcpy(&b, obj + off + 8, 8); memcpy(&c, obj + off + 16, 8);
            [log appendFormat:@"%@ @+%ld: %016lx %016lx %016lx\n", n, off,
                (unsigned long)a, (unsigned long)b, (unsigned long)c];
        }
        return [NSString stringWithFormat:@"队列数据校验没通过，没敢改。点复制日志发我：\n\n%@", log];
    }
    for (NSUInteger j = 0; j < desired.count; j++) els[j] = [desired[j] longLongValue];
    NSUInteger newPos = [desired indexOfObject:@(oldCurrent)];
    if (newPos != NSNotFound && offCurrent > 0) {
        uintptr_t c0, c1;
        memcpy(&c0, obj + offCurrent, 8); memcpy(&c1, obj + offCurrent + 8, 8);
        [log appendFormat:@"currentIndex words %lx %lx -> newPos %lu\n",
            (unsigned long)c0, (unsigned long)c1, (unsigned long)newPos];
        if ((int64_t)c0 == oldCurrent) { int64_t v = (int64_t)newPos; memcpy((void *)(obj + offCurrent), &v, 8); }
        else if ((int64_t)c1 == oldCurrent) { int64_t v = (int64_t)newPos; memcpy((void *)(obj + offCurrent + 8), &v, 8); }
    }
    [log appendString:@"APPLIED\n"];
    return [NSString stringWithFormat:@"已按自定义顺序改写播放队列（%lu 首），切到下一首验证。\n\n%@", (unsigned long)desired.count, log];
}

#pragma mark - Drag-and-Drop Custom Order Editor

@interface CCOEditorViewController : UITableViewController
@property (nonatomic, copy) NSString *playlistName;
@property (nonatomic, strong) NSMutableArray<NSMutableDictionary<NSString *, NSString *> *> *tracks;
@end

@implementation CCOEditorViewController

- (instancetype)initWithPlaylistName:(NSString *)name {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    if (self) {
        _playlistName = [name copy] ?: @"默认歌单";
        _tracks = [NSMutableArray array];
        for (NSDictionary *d in [CCOOrderStore tracksForPlaylist:_playlistName]) {
            [_tracks addObject:[d mutableCopy]];
        }
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = [NSString stringWithFormat:@"自定义顺序 · %@", self.playlistName];
    self.tableView.editing = YES;
    self.tableView.allowsSelectionDuringEditing = YES;
    self.tableView.rowHeight = 56;
    self.tableView.estimatedRowHeight = 56;
    self.tableView.sectionHeaderTopPadding = 0;

    self.navigationItem.leftBarButtonItem =
        [[UIBarButtonItem alloc] initWithTitle:@"完成"
                                         style:UIBarButtonItemStyleDone
                                        target:self
                                        action:@selector(didTapDone)];

    UIBarButtonItem *addBtn =
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemAdd
                                                      target:self
                                                      action:@selector(didTapAddMenu)];
    UIBarButtonItem *moreBtn =
        [[UIBarButtonItem alloc] initWithImage:[UIImage systemImageNamed:@"ellipsis.circle"]
                                         style:UIBarButtonItemStylePlain
                                        target:self
                                        action:@selector(didTapMoreMenu)];
    self.navigationItem.rightBarButtonItems = @[addBtn, moreBtn];
}

- (void)saveCurrentOrder {
    [CCOOrderStore saveTracks:self.tracks forPlaylist:self.playlistName];
}

- (void)didTapDone {
    [self saveCurrentOrder];
    NSString *result = CCO_ApplyInMemory(self.tracks);
    UIAlertController *alert =
        [UIAlertController alertControllerWithTitle:@"顺序已保存"
                                            message:result
                                     preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"复制日志"
                                               style:UIAlertActionStyleDefault
                                             handler:^(UIAlertAction * _Nonnull action) {
        [UIPasteboard generalPasteboard].string = result;
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"关闭"
                                               style:UIAlertActionStyleCancel
                                             handler:^(UIAlertAction * _Nonnull action) {
        UIViewController *nav = self.navigationController;
        if (nav.presentingViewController) {
            [nav dismissViewControllerAnimated:YES completion:nil];
        } else if (self.presentingViewController) {
            [self dismissViewControllerAnimated:YES completion:nil];
        }
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)didTapAddMenu {
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"添加歌曲"
                                                                   message:nil
                                                            preferredStyle:UIAlertControllerStyleActionSheet];
    [sheet addAction:[UIAlertAction actionWithTitle:@"从 Coda 播放队列导入歌单"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction * _Nonnull action) {
        [self importFromPlayerState];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"手动添加歌曲"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction * _Nonnull action) {
        [self promptManualAdd];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)scanCurrentPage {
    // The editor sheet covers the playlist, and iOS prunes covered content
    // from the accessibility tree, so dismiss first, scan the uncovered
    // page, then bring the editor back with the results.
    UIViewController *presenter = self.presentingViewController;
    UINavigationController *nav = self.navigationController;
    if (!presenter || !nav) return;
    [nav dismissViewControllerAnimated:YES completion:^{
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.45 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            UIWindow *targetWin = presenter.view.window;
            NSArray<NSDictionary<NSString *, NSString *> *> *found =
                CCO_CaptureVisibleTracks(targetWin, nil);
            NSUInteger added = 0;
            NSMutableSet<NSString *> *existing = [NSMutableSet set];
            for (NSDictionary *t in self.tracks) {
                [existing addObject:[NSString stringWithFormat:@"%@|%@",
                                     t[@"title"] ?: @"", t[@"artist"] ?: @""]];
            }
            for (NSDictionary *t in found) {
                NSString *key = [NSString stringWithFormat:@"%@|%@",
                                 t[@"title"] ?: @"", t[@"artist"] ?: @""];
                if (![existing containsObject:key]) {
                    [self.tracks addObject:[t mutableCopy]];
                    [existing addObject:key];
                    added++;
                }
            }
            [self saveCurrentOrder];
            [self.tableView reloadData];
            CCO_Log(@"Scanned page: found %lu, added %lu",
                    (unsigned long)found.count, (unsigned long)added);
            [presenter presentViewController:nav animated:YES completion:^{
                NSString *msg = [NSString stringWithFormat:
                    @"从当前歌单可见区域新增了 %lu 首歌曲（已自动去重）。",
                    (unsigned long)added];
                UIAlertController *alert =
                    [UIAlertController alertControllerWithTitle:@"扫描完成"
                                                        message:msg
                                                 preferredStyle:UIAlertControllerStyleAlert];
                [alert addAction:[UIAlertAction actionWithTitle:@"好"
                                                           style:UIAlertActionStyleDefault
                                                         handler:nil]];
                [self presentViewController:alert animated:YES completion:nil];
            }];
        });
    }];
}

- (NSString *)applyOrderToPlayerState {
    // Write the custom order back into Coda's persisted playback queue
    // (Application Support/Coda/player-state.json session.tracks/queue).
    // Coda keeps the queue in memory while running, so this takes effect
    // after Coda is force-quit and relaunched.
    NSString *path = [NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory,
                                                           NSUserDomainMask, YES).firstObject
                      stringByAppendingPathComponent:@"Coda/player-state.json"];
    NSData *data = [NSData dataWithContentsOfFile:path];
    id rootObj = data ? [NSJSONSerialization JSONObjectWithData:data
                                                        options:NSJSONReadingMutableContainers
                                                          error:nil] : nil;
    if (![rootObj isKindOfClass:[NSMutableDictionary class]]) return @"读不到 player-state.json";
    NSMutableDictionary *root = rootObj;
    id sessionObj = root[@"session"];
    if (![sessionObj isKindOfClass:[NSMutableDictionary class]]) return @"player-state 里没有 session";
    NSMutableDictionary *session = sessionObj;
    NSArray *oldTracks = [session[@"tracks"] isKindOfClass:[NSArray class]] ? session[@"tracks"] : nil;
    if (oldTracks.count == 0) return @"播放队列为空，先播放目标歌单";

    // Index queue tracks by title|artist.
    NSMutableDictionary<NSString *, NSMutableArray *> *byKey = [NSMutableDictionary dictionary];
    for (id item in oldTracks) {
        if (![item isKindOfClass:[NSDictionary class]]) continue;
        NSString *title = [item[@"name"] isKindOfClass:[NSString class]] ? item[@"name"] : @"";
        NSMutableArray<NSString *> *names = [NSMutableArray array];
        if ([item[@"ar"] isKindOfClass:[NSArray class]]) {
            for (id a in item[@"ar"]) {
                if ([a isKindOfClass:[NSDictionary class]] &&
                    [a[@"name"] isKindOfClass:[NSString class]]) [names addObject:a[@"name"]];
            }
        }
        NSString *artist = [names componentsJoinedByString:@", "];
        if (artist.length == 0 &&
            [item[@"platformSong"] isKindOfClass:[NSDictionary class]] &&
            [item[@"platformSong"][@"artists"] isKindOfClass:[NSString class]]) {
            artist = item[@"platformSong"][@"artists"];
        }
        NSString *key = [NSString stringWithFormat:@"%@|%@", title, artist ?: @""];
        if (!byKey[key]) byKey[key] = [NSMutableArray array];
        [byKey[key] addObject:item];
    }

    NSInteger oldIndex = [session[@"currentIndex"] respondsToSelector:@selector(integerValue)]
        ? [session[@"currentIndex"] integerValue] : -1;
    id currentItem = (oldIndex >= 0 && oldIndex < (NSInteger)oldTracks.count)
        ? oldTracks[oldIndex] : nil;

    NSMutableArray *newTracks = [NSMutableArray array];
    NSMutableSet *used = [NSMutableSet set];
    for (NSDictionary *t in self.tracks) {
        NSString *key = [NSString stringWithFormat:@"%@|%@",
                         t[@"title"] ?: @"", t[@"artist"] ?: @""];
        for (id item in byKey[key] ?: @[]) {
            if (![used containsObject:item]) {
                [used addObject:item];
                [newTracks addObject:item];
                break;
            }
        }
    }
    // Keep any queue tracks not in the custom list at the end.
    for (id item in oldTracks) {
        if (![used containsObject:item]) [newTracks addObject:item];
    }
    if (newTracks.count == 0) return @"没有匹配到队列歌曲";

    NSMutableArray<NSNumber *> *indices = [NSMutableArray array];
    for (NSUInteger i = 0; i < newTracks.count; i++) [indices addObject:@(i)];
    session[@"tracks"] = newTracks;
    session[@"queue"] = indices;
    session[@"orderedQueue"] = indices;
    session[@"shuffled"] = @0;
    NSUInteger newIndex = currentItem ? [newTracks indexOfObject:currentItem] : NSNotFound;
    if (newIndex != NSNotFound) {
        session[@"currentIndex"] = @(newIndex);
        session[@"currentTrack"] = @(newIndex);
    }
    NSData *out = [NSJSONSerialization dataWithJSONObject:root options:0 error:nil];
    if (!out || ![out writeToFile:path atomically:YES]) return @"写入 player-state.json 失败";
    CCO_Log(@"Applied custom order to player-state: %lu tracks, current %lu",
            (unsigned long)newTracks.count,
            (unsigned long)(newIndex == NSNotFound ? 0 : newIndex));
    return [NSString stringWithFormat:@"已按自定义顺序写入播放队列（%lu 首）。\n点「立即重启 Coda 生效」，重新打开后播放顺序即按新顺序。（手动上滑杀掉会被 Coda 覆盖回去，不要那样）",
            (unsigned long)newTracks.count];
}

- (void)importFromPlayerState {
    // Coda's SwiftUI playlist rows expose no readable text, but the current
    // playback queue is persisted in Application Support/Coda/player-state.json
    // as session.tracks (name + ar[].name). Import from there instead.
    NSString *path = [NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory,
                                                           NSUserDomainMask, YES).firstObject
                      stringByAppendingPathComponent:@"Coda/player-state.json"];
    NSData *data = [NSData dataWithContentsOfFile:path];
    id root = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    NSArray *queue = nil;
    if ([root isKindOfClass:[NSDictionary class]]) {
        id session = root[@"session"];
        if ([session isKindOfClass:[NSDictionary class]] &&
            [session[@"tracks"] isKindOfClass:[NSArray class]]) {
            queue = session[@"tracks"];
        }
    }
    NSUInteger added = 0;
    NSMutableSet<NSString *> *existing = [NSMutableSet set];
    for (NSDictionary *t in self.tracks) {
        [existing addObject:[NSString stringWithFormat:@"%@|%@",
                             t[@"title"] ?: @"", t[@"artist"] ?: @""]];
    }
    for (id item in queue ?: @[]) {
        if (![item isKindOfClass:[NSDictionary class]]) continue;
        NSString *title = [item[@"name"] isKindOfClass:[NSString class]] ? item[@"name"] : nil;
        if (title.length == 0) continue;
        NSMutableArray<NSString *> *names = [NSMutableArray array];
        if ([item[@"ar"] isKindOfClass:[NSArray class]]) {
            for (id a in item[@"ar"]) {
                if ([a isKindOfClass:[NSDictionary class]] &&
                    [a[@"name"] isKindOfClass:[NSString class]]) {
                    [names addObject:a[@"name"]];
                }
            }
        }
        NSString *artist = [names componentsJoinedByString:@", "];
        if (artist.length == 0 &&
            [item[@"platformSong"] isKindOfClass:[NSDictionary class]] &&
            [item[@"platformSong"][@"artists"] isKindOfClass:[NSString class]]) {
            artist = item[@"platformSong"][@"artists"];
        }
        NSString *key = [NSString stringWithFormat:@"%@|%@", title, artist ?: @""];
        if ([existing containsObject:key]) continue;
        [existing addObject:key];
        [self.tracks addObject:[@{
            @"id": [[NSUUID UUID] UUIDString],
            @"title": title,
            @"artist": artist ?: @""
        } mutableCopy]];
        added++;
    }
    [self saveCurrentOrder];
    [self.tableView reloadData];
    CCO_Log(@"Imported from player-state: queue %lu, added %lu",
            (unsigned long)(queue.count), (unsigned long)added);
    NSString *msg = queue.count > 0
        ? [NSString stringWithFormat:@"播放队列共 %lu 首，新增导入 %lu 首（已自动去重）。\n提示：先在 Coda 里播放目标歌单，再回来导入。",
           (unsigned long)queue.count, (unsigned long)added]
        : @"没读到播放队列。先在 Coda 里播放目标歌单任意一首，再回来导入。";
    UIAlertController *alert =
        [UIAlertController alertControllerWithTitle:@"导入完成"
                                            message:msg
                                     preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好"
                                               style:UIAlertActionStyleDefault
                                             handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)promptManualAdd {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"手动添加歌曲"
                                                                   message:nil
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField * _Nonnull tf) {
        tf.placeholder = @"歌名";
    }];
    [alert addTextFieldWithConfigurationHandler:^(UITextField * _Nonnull tf) {
        tf.placeholder = @"歌手 - 专辑（可选）";
    }];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"添加" style:UIAlertActionStyleDefault handler:^(UIAlertAction * _Nonnull action) {
        NSString *title = [alert.textFields[0].text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        NSString *artist = [alert.textFields[1].text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (title.length == 0) return;
        [self.tracks addObject:[@{
            @"id": [[NSUUID UUID] UUIDString],
            @"title": title,
            @"artist": artist ?: @""
        } mutableCopy]];
        [self saveCurrentOrder];
        [self.tableView reloadData];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)didTapMoreMenu {
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"更多操作"
                                                                   message:nil
                                                            preferredStyle:UIAlertControllerStyleActionSheet];
    [sheet addAction:[UIAlertAction actionWithTitle:@"切换 / 新建歌单"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction * _Nonnull action) {
        [self promptSwitchPlaylist];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"复制顺序 JSON 到剪贴板"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction * _Nonnull action) {
        [self saveCurrentOrder];
        [UIPasteboard generalPasteboard].string = [CCOOrderStore exportJSONForPlaylist:self.playlistName];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"从剪贴板导入 JSON"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction * _Nonnull action) {
        NSString *raw = [UIPasteboard generalPasteboard].string;
        NSError *err = nil;
        if (raw && [CCOOrderStore importJSON:raw forPlaylist:self.playlistName error:&err]) {
            self.tracks = [NSMutableArray array];
            for (NSDictionary *d in [CCOOrderStore tracksForPlaylist:self.playlistName]) {
                [self.tracks addObject:[d mutableCopy]];
            }
            [self.tableView reloadData];
        }
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"查看符号诊断日志"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction * _Nonnull action) {
        [self showDiagnostics];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"清空当前歌单顺序"
                                              style:UIAlertActionStyleDestructive
                                            handler:^(UIAlertAction * _Nonnull action) {
        [self.tracks removeAllObjects];
        [self saveCurrentOrder];
        [self.tableView reloadData];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)promptSwitchPlaylist {
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"选择或新建歌单"
                                                                   message:nil
                                                            preferredStyle:UIAlertControllerStyleActionSheet];
    for (NSString *name in [CCOOrderStore savedPlaylists]) {
        [sheet addAction:[UIAlertAction actionWithTitle:name
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction * _Nonnull action) {
            [self switchToPlaylist:name];
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"+ 新建歌单"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction * _Nonnull action) {
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"新建歌单"
                                                                       message:nil
                                                                preferredStyle:UIAlertControllerStyleAlert];
        [alert addTextFieldWithConfigurationHandler:^(UITextField * _Nonnull tf) {
            tf.placeholder = @"输入歌单名称";
        }];
        [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
        [alert addAction:[UIAlertAction actionWithTitle:@"创建" style:UIAlertActionStyleDefault handler:^(UIAlertAction * _Nonnull action) {
            NSString *name = [alert.textFields[0].text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (name.length > 0) {
                [CCOOrderStore addPlaylistName:name];
                [self switchToPlaylist:name];
            }
        }]];
        [self presentViewController:alert animated:YES completion:nil];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)switchToPlaylist:(NSString *)name {
    [self saveCurrentOrder];
    self.playlistName = name;
    [[NSUserDefaults standardUserDefaults] setObject:name forKey:kLastPlaylistIDKey];
    self.title = [NSString stringWithFormat:@"自定义顺序 · %@", self.playlistName];
    self.tracks = [NSMutableArray array];
    for (NSDictionary *d in [CCOOrderStore tracksForPlaylist:self.playlistName]) {
        [self.tracks addObject:[d mutableCopy]];
    }
    [self.tableView reloadData];
}

- (void)showDiagnostics {
    CCO_ProbeSwiftSymbols();
    NSMutableString *full = [NSMutableString stringWithString:
                             [gDiagLogs componentsJoinedByString:@"\n"]];
    [full appendString:CCO_ContainerListing()];
    [full appendString:CCO_DataFilesSummary()];
    [full appendString:CCO_LoadedImagesSummary()];
    [full appendString:[NSString stringWithFormat:@"\n--- Captured PlayerService: %p ---\n", gPlayerService]];
    [full appendString:CCO_ViewTreeSummary()];
    NSString *text = full;
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"运行时符号诊断"
                                                                   message:text
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"复制日志" style:UIAlertActionStyleDefault handler:^(UIAlertAction * _Nonnull action) {
        [UIPasteboard generalPasteboard].string = text;
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"关闭" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

#pragma mark - Table DataSource & Reordering

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return (NSInteger)self.tracks.count;
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    return [NSString stringWithFormat:@"按住右侧把手拖动排序（共 %lu 首，自动保存）", (unsigned long)self.tracks.count];
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    static NSString *cellID = @"CCOCell";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:cellID];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:cellID];
    }
    NSDictionary *t = self.tracks[indexPath.row];
    cell.textLabel.text = [NSString stringWithFormat:@"%ld. %@", (long)(indexPath.row + 1), t[@"title"] ?: @""];
    cell.detailTextLabel.text = t[@"artist"] ?: @"";
    cell.detailTextLabel.textColor = [UIColor secondaryLabelColor];
    cell.showsReorderControl = YES;
    return cell;
}

- (BOOL)tableView:(UITableView *)tableView canMoveRowAtIndexPath:(NSIndexPath *)indexPath {
    return YES;
}

- (void)tableView:(UITableView *)tableView
moveRowAtIndexPath:(NSIndexPath *)sourceIndexPath
      toIndexPath:(NSIndexPath *)destinationIndexPath {
    id obj = self.tracks[sourceIndexPath.row];
    [self.tracks removeObjectAtIndex:sourceIndexPath.row];
    [self.tracks insertObject:obj atIndex:destinationIndexPath.row];
    [self saveCurrentOrder];
    dispatch_async(dispatch_get_main_queue(), ^{
        [tableView reloadData];
    });
}

- (void)tableView:(UITableView *)tableView
commitEditingStyle:(UITableViewCellEditingStyle)editingStyle
forRowAtIndexPath:(NSIndexPath *)indexPath {
    if (editingStyle == UITableViewCellEditingStyleDelete) {
        [self.tracks removeObjectAtIndex:indexPath.row];
        [self saveCurrentOrder];
        [tableView reloadData];
    }
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    NSDictionary *t = self.tracks[indexPath.row];
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:t[@"title"] ?: @"歌曲操作"
                                                                   message:t[@"artist"] ?: @""
                                                            preferredStyle:UIAlertControllerStyleActionSheet];
    [sheet addAction:[UIAlertAction actionWithTitle:@"置顶" style:UIAlertActionStyleDefault handler:^(UIAlertAction * _Nonnull action) {
        [self.tracks removeObjectAtIndex:indexPath.row];
        [self.tracks insertObject:[t mutableCopy] atIndex:0];
        [self saveCurrentOrder];
        [tableView reloadData];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"置底" style:UIAlertActionStyleDefault handler:^(UIAlertAction * _Nonnull action) {
        [self.tracks removeObjectAtIndex:indexPath.row];
        [self.tracks addObject:[t mutableCopy]];
        [self saveCurrentOrder];
        [tableView reloadData];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:sheet animated:YES completion:nil];
}

@end

#pragma mark - Floating Entry Pill & Gesture Controller

@interface CCOManager : NSObject
@property (nonatomic, strong) UIButton *floatingButton;
+ (instancetype)shared;
- (void)installOnActiveWindow;
- (void)presentEditor;
@end

@implementation CCOManager

+ (instancetype)shared {
    static CCOManager *inst = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        inst = [[CCOManager alloc] init];
    });
    return inst;
}

- (UIWindow *)keyWindow {
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if ([scene isKindOfClass:[UIWindowScene class]] &&
            scene.activationState == UISceneActivationStateForegroundActive) {
            UIWindowScene *ws = (UIWindowScene *)scene;
            for (UIWindow *w in ws.windows) {
                if (w.isKeyWindow) return w;
            }
            if (ws.windows.firstObject) return ws.windows.firstObject;
        }
    }
    return nil;
}

- (UIViewController *)topViewControllerFrom:(UIViewController *)vc {
    while (vc.presentedViewController) {
        vc = vc.presentedViewController;
    }
    if ([vc isKindOfClass:[UINavigationController class]]) {
        return ((UINavigationController *)vc).visibleViewController ?: vc;
    }
    if ([vc isKindOfClass:[UITabBarController class]]) {
        return ((UITabBarController *)vc).selectedViewController ?: vc;
    }
    return vc;
}

- (void)installOnActiveWindow {
    UIWindow *win = [self keyWindow];
    if (!win) return;

    // 3-finger long press gesture (avoids conflicting with CodaTweak's 2-finger long press)
    BOOL hasGesture = NO;
    for (UIGestureRecognizer *gr in win.gestureRecognizers) {
        if ([gr.name isEqualToString:@"CodaCustomOrder.ThreeFinger"]) {
            hasGesture = YES;
            break;
        }
    }
    if (!hasGesture) {
        UILongPressGestureRecognizer *lp =
            [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(handleThreeFinger:)];
        lp.name = @"CodaCustomOrder.ThreeFinger";
        lp.numberOfTouchesRequired = 3;
        lp.minimumPressDuration = 0.6;
        [win addGestureRecognizer:lp];
    }

    NSNumber *enabled = [[NSUserDefaults standardUserDefaults] objectForKey:kFloatingEnabledKey];
    if (enabled && !enabled.boolValue) {
        [self.floatingButton removeFromSuperview];
        return;
    }

    if (!self.floatingButton) {
        UIButton *btn = [UIButton buttonWithType:UIButtonTypeSystem];
        btn.frame = CGRectMake(win.bounds.size.width - 54, 150, 42, 42);
        btn.layer.cornerRadius = 21.0;
        btn.layer.shadowColor = [UIColor blackColor].CGColor;
        btn.layer.shadowOpacity = 0.18;
        btn.layer.shadowRadius = 6.0;
        btn.layer.shadowOffset = CGSizeMake(0, 2);
        btn.backgroundColor = [[UIColor secondarySystemBackgroundColor] colorWithAlphaComponent:0.9];
        btn.tintColor = [UIColor labelColor];

        UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:16 weight:UIImageSymbolWeightSemibold];
        [btn setImage:[UIImage systemImageNamed:@"arrow.up.arrow.down" withConfiguration:cfg] forState:UIControlStateNormal];
        [btn addTarget:self action:@selector(presentEditor) forControlEvents:UIControlEventTouchUpInside];

        UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handlePan:)];
        [btn addGestureRecognizer:pan];

        self.floatingButton = btn;
    }

    CGFloat savedX = [[NSUserDefaults standardUserDefaults] doubleForKey:kFloatingPosXKey];
    CGFloat savedY = [[NSUserDefaults standardUserDefaults] doubleForKey:kFloatingPosYKey];
    if (savedX > 0 && savedY > 0) {
        self.floatingButton.center = CGPointMake(savedX, savedY);
    }

    if (self.floatingButton.superview != win) {
        [win addSubview:self.floatingButton];
    }
    [win bringSubviewToFront:self.floatingButton];
}

- (void)handleThreeFinger:(UILongPressGestureRecognizer *)gr {
    if (gr.state == UIGestureRecognizerStateBegan) {
        [self presentEditor];
    }
}

- (void)handlePan:(UIPanGestureRecognizer *)pan {
    UIView *btn = pan.view;
    UIView *superview = btn.superview;
    if (!superview) return;
    CGPoint delta = [pan translationInView:superview];
    CGPoint next = CGPointMake(btn.center.x + delta.x, btn.center.y + delta.y);
    CGFloat pad = 26.0;
    next.x = MAX(pad, MIN(superview.bounds.size.width - pad, next.x));
    next.y = MAX(64.0, MIN(superview.bounds.size.height - 96.0, next.y));
    btn.center = next;
    [pan setTranslation:CGPointMake(0, 0) inView:superview];
    if (pan.state == UIGestureRecognizerStateEnded) {
        [[NSUserDefaults standardUserDefaults] setDouble:next.x forKey:kFloatingPosXKey];
        [[NSUserDefaults standardUserDefaults] setDouble:next.y forKey:kFloatingPosYKey];
    }
}

- (void)presentEditor {
    UIWindow *win = [self keyWindow];
    if (!win || !win.rootViewController) return;
    UIViewController *top = [self topViewControllerFrom:win.rootViewController];
    if ([top isKindOfClass:[CCOEditorViewController class]]) return;

    NSString *playlist = [[NSUserDefaults standardUserDefaults] stringForKey:kLastPlaylistIDKey];
    if (playlist.length == 0) playlist = [CCOOrderStore savedPlaylists].firstObject ?: @"默认歌单";

    CCOEditorViewController *editor = [[CCOEditorViewController alloc] initWithPlaylistName:playlist];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:editor];
    nav.modalPresentationStyle = UIModalPresentationPageSheet;
    [top presentViewController:nav animated:YES completion:nil];
}

@end

#pragma mark - Entry Constructor

__attribute__((constructor))
static void CCO_Init(void) {
    if (!CCO_IsCodaHost()) {
        return;
    }
    CCO_Log(@"Loaded CodaCustomOrder.dylib into CodaIOS");
    BOOL rebound = CCO_RebindSwiftAllocObject();
    CCO_Log(@"swift_allocObject rebind: %@", rebound ? @"OK" : @"FAILED");
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        CCO_ProbeSwiftSymbols();
        [[CCOManager shared] installOnActiveWindow];
    });
    [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidBecomeActiveNotification
                                                      object:nil
                                                       queue:[NSOperationQueue mainQueue]
                                                  usingBlock:^(NSNotification * _Nonnull note) {
        [[CCOManager shared] installOnActiveWindow];
    }];
}
