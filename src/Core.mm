// Core.mm — the pure-logic layer: settings.json, the Keychain token, path and
// cache helpers, and GitHub JSON parsing. No networking, no panel — this is
// what test/core_test.mm exercises on the build host.

#import <Security/Security.h>
#include "GHRV.h"

#include <climits>
#include <stdlib.h>
#include <unordered_map>

// Debug trace: GHRV_NPP_TRACE env var names a file to append one line per
// event. Lives here (not Plugin.mm) so every layer, core_test included, links.
void ghrvTrace(NSString *fmt, ...) {
    static NSString *path = ^NSString * {
        const char *p = getenv("GHRV_NPP_TRACE");
        return p && *p ? [NSString stringWithUTF8String:p] : nil;
    }();
    if (!path) return;
    va_list args;
    va_start(args, fmt);
    NSString *line = [[NSString alloc] initWithFormat:fmt arguments:args];
    va_end(args);
    NSFileHandle *h = [NSFileHandle fileHandleForWritingAtPath:path];
    if (!h) {
        [[NSFileManager defaultManager] createFileAtPath:path contents:nil attributes:nil];
        h = [NSFileHandle fileHandleForWritingAtPath:path];
    }
    if (!h) return;
    [h seekToEndOfFile];
    [h writeData:[[line stringByAppendingString:@"\n"]
                  dataUsingEncoding:NSUTF8StringEncoding]];
    [h closeFile];
}

@implementation GHRepo
@end
@implementation GHEntry
@end
@implementation GHLabel
@end
@implementation GHIssue
@end
@implementation GHComment
@end
@implementation GHIssueGroup
@end
@implementation GHMapping
@end

// ── settings ────────────────────────────────────────────────────────────────

static NSString *sSettingsPath;
static NSString *sSettingsDir;
static NSMutableDictionary *sSettings;

static NSMutableDictionary *settings() {
    if (sSettings) return sSettings;
    sSettings = [NSMutableDictionary new];
    if (!sSettingsPath) return sSettings;
    NSData *data = [NSData dataWithContentsOfFile:sSettingsPath];
    if (!data) return sSettings;
    id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if ([obj isKindOfClass:NSDictionary.class])
        sSettings = [(NSDictionary *)obj mutableCopy];
    return sSettings;
}

void ghrvSettingsSetPath(const char *utf8Path) {
    sSettingsPath = [NSString stringWithUTF8String:utf8Path];
    sSettingsDir = sSettingsPath.stringByDeletingLastPathComponent;
    sSettings = nil;
}

NSString *ghrvSettingsDir() {
    return sSettingsDir ?: @"/tmp";
}

void ghrvSettingsSave() {
    if (!sSettingsPath) return;
    NSData *data = [NSJSONSerialization dataWithJSONObject:settings()
        options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys error:nil];
    if (!data) return;
    [[NSFileManager defaultManager] createDirectoryAtPath:sSettingsDir
        withIntermediateDirectories:YES attributes:nil error:nil];
    [data writeToFile:sSettingsPath atomically:YES];
}

NSString *ghrvGetStr(NSString *key, NSString *def) {
    id v = settings()[key];
    return [v isKindOfClass:NSString.class] ? v : def;
}
void ghrvSetStr(NSString *key, NSString *value) {
    if (value) settings()[key] = value;
    else [settings() removeObjectForKey:key];
}
BOOL ghrvGetBool(NSString *key, BOOL def) {
    id v = settings()[key];
    return [v isKindOfClass:NSNumber.class] ? [v boolValue] : def;
}
void ghrvSetBool(NSString *key, BOOL value) {
    settings()[key] = @(value);
}
NSArray<NSString *> *ghrvGetList(NSString *key) {
    id v = settings()[key];
    if (![v isKindOfClass:NSArray.class]) return @[];
    NSMutableArray *out = [NSMutableArray new];
    for (id e in (NSArray *)v)
        if ([e isKindOfClass:NSString.class] && [e length]) [out addObject:e];
    return out;
}
void ghrvSetList(NSString *key, NSArray<NSString *> *value) {
    settings()[key] = value ?: @[];
}

NSString *ghrvApiBase() {
    NSString *base = ghrvGetStr(@"apiBase", @"https://api.github.com");
    while ([base hasSuffix:@"/"]) base = [base substringToIndex:base.length - 1];
    return base;
}

// ── token (Keychain) ────────────────────────────────────────────────────────

static NSString *const kKeychainService = @"Nextpad++ GitHub Repo Viewer";
static NSString *const kKeychainAccount = @"github";
static NSString *sTokenCache;
static BOOL sTokenLoaded;

static NSMutableDictionary *keychainQuery() {
    return [@{(__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
              (__bridge id)kSecAttrService: kKeychainService,
              (__bridge id)kSecAttrAccount: kKeychainAccount} mutableCopy];
}

NSString *ghrvToken() {
    if (sTokenLoaded) return sTokenCache;
    sTokenLoaded = YES;
    NSMutableDictionary *q = keychainQuery();
    q[(__bridge id)kSecReturnData] = @YES;
    q[(__bridge id)kSecMatchLimit] = (__bridge id)kSecMatchLimitOne;
    CFTypeRef result = NULL;
    OSStatus st = SecItemCopyMatching((__bridge CFDictionaryRef)q, &result);
    if (st == errSecSuccess && result) {
        NSData *data = CFBridgingRelease(result);
        sTokenCache = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    }
    return sTokenCache;
}

void ghrvSetToken(NSString *token) {
    sTokenLoaded = YES;
    sTokenCache = token.length ? token : nil;
    NSMutableDictionary *q = keychainQuery();
    if (!sTokenCache) {
        SecItemDelete((__bridge CFDictionaryRef)q);
        return;
    }
    NSData *data = [sTokenCache dataUsingEncoding:NSUTF8StringEncoding];
    NSDictionary *attrs = @{(__bridge id)kSecValueData: data};
    OSStatus st = SecItemUpdate((__bridge CFDictionaryRef)q, (__bridge CFDictionaryRef)attrs);
    if (st == errSecItemNotFound) {
        q[(__bridge id)kSecValueData] = data;
        st = SecItemAdd((__bridge CFDictionaryRef)q, NULL);
    }
    if (st != errSecSuccess)
        ghrvTrace(@"keychain_write_failed status=%d", (int)st);
}

void ghrvAdoptTokenFromSettings() {
    NSString *fileToken = ghrvGetStr(@"token", nil);
    if (!fileToken.length) return;
    ghrvSetToken(fileToken);
    ghrvSetStr(@"token", nil);  // never leave a secret in the file
    ghrvSettingsSave();
}

// ── mappings ────────────────────────────────────────────────────────────────

static NSMutableDictionary *mappings() {
    id v = settings()[@"mappings"];
    if (![v isKindOfClass:NSDictionary.class]) {
        settings()[@"mappings"] = [NSMutableDictionary new];
    } else if (![v isKindOfClass:NSMutableDictionary.class]) {
        settings()[@"mappings"] = [(NSDictionary *)v mutableCopy];
    }
    return settings()[@"mappings"];
}

GHMapping *ghrvMappingForPath(NSString *filePath) {
    id v = mappings()[ghrvPathKey(filePath)];
    if (![v isKindOfClass:NSDictionary.class]) return nil;
    NSDictionary *d = v;
    GHMapping *m = [GHMapping new];
    m.owner = [d[@"owner"] isKindOfClass:NSString.class] ? d[@"owner"] : @"";
    m.repo = [d[@"repo"] isKindOfClass:NSString.class] ? d[@"repo"] : @"";
    m.branch = [d[@"branch"] isKindOfClass:NSString.class] ? d[@"branch"] : @"";
    m.path = [d[@"path"] isKindOfClass:NSString.class] ? d[@"path"] : @"";
    m.sha = [d[@"sha"] isKindOfClass:NSString.class] ? d[@"sha"] : @"";
    if (!m.owner.length || !m.repo.length || !m.path.length) return nil;
    return m;
}

void ghrvSetMapping(NSString *filePath, GHMapping *m) {
    mappings()[ghrvPathKey(filePath)] = @{
        @"owner": m.owner ?: @"", @"repo": m.repo ?: @"",
        @"branch": m.branch ?: @"", @"path": m.path ?: @"", @"sha": m.sha ?: @"",
    };
    ghrvSettingsSave();
}

// ── path helpers ────────────────────────────────────────────────────────────

NSString *ghrvPathKey(NSString *path) {
    static std::unordered_map<std::string, std::string> cache;
    std::string p = path.UTF8String ?: "";
    auto hit = cache.find(p);
    if (hit != cache.end()) return [NSString stringWithUTF8String:hit->second.c_str()];
    char resolved[PATH_MAX];
    const char *use = realpath(p.c_str(), resolved) ? resolved : p.c_str();
    NSString *s = [NSString stringWithUTF8String:use] ?: path;
    NSString *key = s.precomposedStringWithCanonicalMapping.lowercaseString;
    cache[p] = key.UTF8String;
    return key;
}

NSString *ghrvCachePathFor(NSString *owner, NSString *repo, NSString *branch,
                           NSString *path) {
    NSString *b = branch.length ? branch : @"_default";
    b = [b stringByReplacingOccurrencesOfString:@"/" withString:@"__"];
    NSString *root = [ghrvSettingsDir() stringByAppendingPathComponent:@"cache"];
    NSString *p = [[root stringByAppendingPathComponent:owner]
                   stringByAppendingPathComponent:repo];
    p = [p stringByAppendingPathComponent:b];
    // The repo path is relative by contract; strip any leading '/' defensively
    // so it cannot escape the cache root.
    NSString *rel = path;
    while ([rel hasPrefix:@"/"]) rel = [rel substringFromIndex:1];
    rel = [[rel componentsSeparatedByString:@".."] componentsJoinedByString:@"__"];
    return [p stringByAppendingPathComponent:rel];
}

NSString *ghrvIssueCachePathFor(NSString *repoFullName, NSInteger number) {
    NSString *(^safe)(NSString *) = ^(NSString *s) {
        NSString *v = [[s componentsSeparatedByString:@".."]
                       componentsJoinedByString:@"__"];
        v = [v stringByReplacingOccurrencesOfString:@"/" withString:@"__"];
        return v.length ? v : @"_unknown";
    };
    NSRange slash = [repoFullName rangeOfString:@"/"];
    NSString *owner = slash.location != NSNotFound
        ? [repoFullName substringToIndex:slash.location] : @"";
    NSString *repo = slash.location != NSNotFound
        ? [repoFullName substringFromIndex:NSMaxRange(slash)] : repoFullName;
    NSString *root = [[ghrvSettingsDir() stringByAppendingPathComponent:@"cache"]
                      stringByAppendingPathComponent:@"issues"];
    // The repo name leads the file name because the file name is the tab title.
    return [[root stringByAppendingPathComponent:safe(owner)]
            stringByAppendingPathComponent:
                [NSString stringWithFormat:@"%@-issue-%ld.md",
                 safe(repo), (long)number]];
}

// ── color / time helpers ────────────────────────────────────────────────────

double ghrvHexLuminance(NSString *hex) {
    if (hex.length != 6) return 0.5;
    unsigned v = 0;
    NSScanner *sc = [NSScanner scannerWithString:hex];
    if (![sc scanHexInt:&v]) return 0.5;
    double r = ((v >> 16) & 0xFF) / 255.0;
    double g = ((v >> 8) & 0xFF) / 255.0;
    double b = (v & 0xFF) / 255.0;
    return 0.2126 * r + 0.7152 * g + 0.0722 * b;
}

NSString *ghrvRelativeAge(NSDate *date, NSDate *now) {
    if (!date) return @"";
    double s = [now timeIntervalSinceDate:date];
    if (s < 0) s = 0;
    if (s < 60) return @"now";
    if (s < 3600) return [NSString stringWithFormat:@"%dm", (int)(s / 60)];
    if (s < 86400) return [NSString stringWithFormat:@"%dh", (int)(s / 3600)];
    if (s < 7 * 86400) return [NSString stringWithFormat:@"%dd", (int)(s / 86400)];
    if (s < 30 * 86400) return [NSString stringWithFormat:@"%dw", (int)(s / (7 * 86400))];
    if (s < 365 * 86400) return [NSString stringWithFormat:@"%dmo", (int)(s / (30 * 86400))];
    return [NSString stringWithFormat:@"%dy", (int)(s / (365 * 86400))];
}

// ── GitHub JSON parsing ─────────────────────────────────────────────────────

static NSString *str(NSDictionary *d, NSString *key) {
    id v = d[key];
    return [v isKindOfClass:NSString.class] ? v : @"";
}

static id parseJson(NSData *body, Class expected, NSString **err) {
    id obj = body ? [NSJSONSerialization JSONObjectWithData:body options:0 error:nil] : nil;
    if (![obj isKindOfClass:expected]) {
        if (err) *err = @"unexpected GitHub response (not valid JSON)";
        return nil;
    }
    return obj;
}

NSArray<GHRepo *> *ghrvParseRepoPage(NSData *body, NSString **err) {
    NSArray *arr = parseJson(body, NSArray.class, err);
    if (!arr) return nil;
    NSMutableArray<GHRepo *> *out = [NSMutableArray new];
    for (id e in arr) {
        if (![e isKindOfClass:NSDictionary.class]) continue;
        NSDictionary *d = e;
        GHRepo *r = [GHRepo new];
        r.name = str(d, @"name");
        r.fullName = str(d, @"full_name");
        r.defaultBranch = str(d, @"default_branch");
        r.owner = [d[@"owner"] isKindOfClass:NSDictionary.class]
                      ? str(d[@"owner"], @"login") : @"";
        if (!r.fullName.length && r.owner.length)
            r.fullName = [NSString stringWithFormat:@"%@/%@", r.owner, r.name];
        if (r.owner.length && r.name.length) [out addObject:r];
    }
    return out;
}

NSArray<GHEntry *> *ghrvParseDir(NSData *body, NSString **err) {
    NSArray *arr = parseJson(body, NSArray.class, err);
    if (!arr) return nil;
    NSMutableArray<GHEntry *> *out = [NSMutableArray new];
    for (id e in arr) {
        if (![e isKindOfClass:NSDictionary.class]) continue;
        NSDictionary *d = e;
        GHEntry *en = [GHEntry new];
        en.name = str(d, @"name");
        en.path = str(d, @"path");
        en.isDir = [str(d, @"type") isEqualToString:@"dir"];
        if (en.name.length) [out addObject:en];
    }
    [out sortUsingComparator:^NSComparisonResult(GHEntry *a, GHEntry *b) {
        if (a.isDir != b.isDir) return a.isDir ? NSOrderedAscending : NSOrderedDescending;
        return [a.name caseInsensitiveCompare:b.name];
    }];
    return out;
}

BOOL ghrvParseContents(NSData *body, NSData **bytes, NSString **sha, NSString **err) {
    NSDictionary *d = parseJson(body, NSDictionary.class, err);
    if (!d) return NO;
    if (sha) *sha = str(d, @"sha");
    NSString *content = str(d, @"content");
    if (![str(d, @"encoding") isEqualToString:@"base64"] || !content.length) {
        if (err) *err = @"This file cannot be opened: it is larger than 1 MB, binary, "
                        @"or a submodule. The GitHub Contents API serves text files up to 1 MB.";
        return NO;
    }
    NSData *decoded = [[NSData alloc] initWithBase64EncodedString:content
        options:NSDataBase64DecodingIgnoreUnknownCharacters];
    if (!decoded) {
        if (err) *err = @"GitHub returned content that is not valid base64.";
        return NO;
    }
    if (bytes) *bytes = decoded;
    return YES;
}

static NSISO8601DateFormatter *isoFmt(void) {
    static NSISO8601DateFormatter *iso;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ iso = [NSISO8601DateFormatter new]; });
    return iso;
}

// One issue object (Search item or REST detail — same shape) → GHIssue;
// nil for PRs (both endpoints serve PRs as issues) and malformed objects.
static GHIssue *issueFromDict(NSDictionary *it) {
    if (it[@"pull_request"]) return nil;
    GHIssue *is = [GHIssue new];
    id num = it[@"number"];
    is.number = [num isKindOfClass:NSNumber.class] ? [num integerValue] : 0;
    is.title = str(it, @"title");
    is.htmlUrl = str(it, @"html_url");
    is.body = str(it, @"body");
    is.state = str(it, @"state");
    id com = it[@"comments"];
    is.comments = [com isKindOfClass:NSNumber.class] ? [com integerValue] : 0;
    is.author = [it[@"user"] isKindOfClass:NSDictionary.class]
                    ? str(it[@"user"], @"login") : @"";
    is.updatedAt = [isoFmt() dateFromString:str(it, @"updated_at")];
    is.createdAt = [isoFmt() dateFromString:str(it, @"created_at")];
    // ".../repos/<owner>/<repo>" → "<owner>/<repo>"
    NSString *repoUrl = str(it, @"repository_url");
    NSRange r = [repoUrl rangeOfString:@"/repos/"];
    is.repoFullName = r.location != NSNotFound
        ? [repoUrl substringFromIndex:NSMaxRange(r)] : @"";
    NSMutableArray<GHLabel *> *labels = [NSMutableArray new];
    if ([it[@"labels"] isKindOfClass:NSArray.class]) {
        for (id le in (NSArray *)it[@"labels"]) {
            if (![le isKindOfClass:NSDictionary.class]) continue;
            GHLabel *l = [GHLabel new];
            l.name = str(le, @"name");
            l.hex = str(le, @"color").lowercaseString;
            if (l.name.length) [labels addObject:l];
        }
    }
    is.labels = labels;
    return (is.number > 0 && is.repoFullName.length) ? is : nil;
}

NSArray<GHIssue *> *ghrvParseIssuePage(NSData *body, NSInteger *total, NSString **err) {
    NSDictionary *d = parseJson(body, NSDictionary.class, err);
    if (!d) return nil;
    if (total) {
        id t = d[@"total_count"];
        *total = [t isKindOfClass:NSNumber.class] ? [t integerValue] : 0;
    }
    id itemsObj = d[@"items"];
    if (![itemsObj isKindOfClass:NSArray.class]) {
        if (err) *err = @"unexpected GitHub response (no items)";
        return nil;
    }
    NSMutableArray<GHIssue *> *out = [NSMutableArray new];
    for (id e in (NSArray *)itemsObj) {
        if (![e isKindOfClass:NSDictionary.class]) continue;
        GHIssue *is = issueFromDict(e);
        if (is) [out addObject:is];
    }
    return out;
}

GHIssue *ghrvParseIssueDetail(NSData *body, NSString **err) {
    NSDictionary *d = parseJson(body, NSDictionary.class, err);
    if (!d) return nil;
    GHIssue *is = issueFromDict(d);
    if (!is && err)
        *err = @"This is a pull request, or GitHub returned an unexpected issue object.";
    return is;
}

NSArray<GHComment *> *ghrvParseComments(NSData *body, NSString **err) {
    NSArray *arr = parseJson(body, NSArray.class, err);
    if (!arr) return nil;
    NSMutableArray<GHComment *> *out = [NSMutableArray new];
    for (id e in arr) {
        if (![e isKindOfClass:NSDictionary.class]) continue;
        NSDictionary *d = e;
        GHComment *c = [GHComment new];
        c.author = [d[@"user"] isKindOfClass:NSDictionary.class]
                       ? str(d[@"user"], @"login") : @"";
        c.body = str(d, @"body");
        c.createdAt = [isoFmt() dateFromString:str(d, @"created_at")];
        [out addObject:c];
    }
    return out;
}

// GitHub serves bodies with CRLF; the snapshot should not open as a
// mixed-endings file.
static NSString *mdNormalized(NSString *s) {
    return s.length ? [s stringByReplacingOccurrencesOfString:@"\r\n"
                                                   withString:@"\n"] : @"";
}

NSString *ghrvIssueThreadMarkdown(GHIssue *issue, NSArray<GHComment *> *comments) {
    static NSDateFormatter *fmt;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        fmt = [NSDateFormatter new];
        fmt.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
        fmt.dateFormat = @"yyyy-MM-dd HH:mm";
    });
    NSString *(^when)(NSDate *) = ^(NSDate *date) {
        return date ? [fmt stringFromDate:date] : @"unknown date";
    };

    NSMutableString *md = [NSMutableString new];
    [md appendFormat:@"# %@\n\n", issue.title.length ? issue.title : @"(untitled)"];
    [md appendFormat:@"`%@` · issue #%ld", issue.repoFullName, (long)issue.number];
    if (issue.state.length) [md appendFormat:@" · %@", issue.state];
    [md appendString:@"\n"];
    [md appendFormat:@"**@%@** opened on %@",
     issue.author.length ? issue.author : @"ghost", when(issue.createdAt)];
    if (issue.labels.count) {
        [md appendString:@" · labels:"];
        for (GHLabel *l in issue.labels) [md appendFormat:@" `%@`", l.name];
    }
    [md appendString:@"\n"];
    if (issue.htmlUrl.length) [md appendFormat:@"<%@>\n", issue.htmlUrl];
    [md appendString:@"\n---\n\n"];
    NSString *body = mdNormalized(issue.body);
    [md appendString:body.length ? body : @"*No description provided.*"];
    if (![md hasSuffix:@"\n"]) [md appendString:@"\n"];

    for (GHComment *c in comments) {
        [md appendFormat:@"\n---\n\n## 💬 @%@ — %@\n\n",
         c.author.length ? c.author : @"ghost", when(c.createdAt)];
        NSString *cb = mdNormalized(c.body);
        [md appendString:cb.length ? cb : @"*(empty comment)*"];
        if (![md hasSuffix:@"\n"]) [md appendString:@"\n"];
    }
    if (issue.comments > (NSInteger)comments.count)
        [md appendFormat:@"\n---\n\n*Showing the first %lu of %ld comments — "
                         @"open the issue on GitHub for the rest.*\n",
         (unsigned long)comments.count, (long)issue.comments];
    return md;
}

NSArray<GHIssueGroup *> *ghrvGroupIssues(NSArray<GHIssue *> *issues, NSString *sort) {
    NSMutableDictionary<NSString *, NSMutableArray<GHIssue *> *> *byRepo =
        [NSMutableDictionary new];
    for (GHIssue *is in issues) {
        NSMutableArray *list = byRepo[is.repoFullName];
        if (!list) byRepo[is.repoFullName] = list = [NSMutableArray new];
        [list addObject:is];
    }
    NSComparator cmp;
    if ([sort isEqualToString:@"created"]) {
        cmp = ^(GHIssue *a, GHIssue *b) { return [b.createdAt compare:a.createdAt]; };
    } else if ([sort isEqualToString:@"comments"]) {
        cmp = ^(GHIssue *a, GHIssue *b) {
            if (a.comments != b.comments)
                return a.comments > b.comments ? NSOrderedAscending : NSOrderedDescending;
            return [b.updatedAt compare:a.updatedAt];
        };
    } else {
        cmp = ^(GHIssue *a, GHIssue *b) { return [b.updatedAt compare:a.updatedAt]; };
    }
    NSMutableArray<GHIssueGroup *> *groups = [NSMutableArray new];
    NSArray *names = [byRepo.allKeys
        sortedArrayUsingSelector:@selector(caseInsensitiveCompare:)];
    for (NSString *name in names) {
        GHIssueGroup *g = [GHIssueGroup new];
        g.repoFullName = name;
        g.issues = [byRepo[name] sortedArrayUsingComparator:cmp];
        [groups addObject:g];
    }
    return groups;
}
