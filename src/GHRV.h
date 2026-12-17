// GHRV.h — shared types and declarations for the GitHub Repo Viewer macOS
// port. Models are plain ObjC objects (the panel is AppKit-heavy); the pure
// logic in Core.mm is what core_test exercises.

#pragma once

#import <Cocoa/Cocoa.h>
#include <string>
#include <vector>

// ── models ──────────────────────────────────────────────────────────────────

@interface GHRepo : NSObject
@property(nonatomic, copy) NSString *owner, *name, *fullName, *defaultBranch;
@end

// One entry of a directory listing (Contents API).
@interface GHEntry : NSObject
@property(nonatomic, copy) NSString *name, *path;
@property(nonatomic) BOOL isDir;
@end

@interface GHLabel : NSObject
@property(nonatomic, copy) NSString *name, *hex;  // hex without '#', e.g. "d73a4a"
@end

@interface GHIssue : NSObject
@property(nonatomic, copy) NSString *repoFullName, *title, *htmlUrl, *author;
@property(nonatomic, copy) NSString *body, *state;  // set by the detail fetch only
@property(nonatomic) NSInteger number, comments;
@property(nonatomic, strong) NSDate *updatedAt, *createdAt;
@property(nonatomic, copy) NSArray<GHLabel *> *labels;
@end

@interface GHComment : NSObject
@property(nonatomic, copy) NSString *author, *body;
@property(nonatomic, strong) NSDate *createdAt;
@end

@interface GHIssueGroup : NSObject
@property(nonatomic, copy) NSString *repoFullName;
@property(nonatomic, copy) NSArray<GHIssue *> *issues;
@end

// A cached-file → GitHub location mapping (push-on-save).
@interface GHMapping : NSObject
@property(nonatomic, copy) NSString *owner, *repo, *branch, *path, *sha;
@end

// ── Core.mm: settings (plugins/Config/GitHubRepoViewer/settings.json) ───────

void ghrvSettingsSetPath(const char *utf8Path);  // also derives the cache dir
void ghrvSettingsSave();
NSString *ghrvSettingsDir();

NSString *ghrvGetStr(NSString *key, NSString *def);
void ghrvSetStr(NSString *key, NSString *value);
BOOL ghrvGetBool(NSString *key, BOOL def);
void ghrvSetBool(NSString *key, BOOL value);
NSArray<NSString *> *ghrvGetList(NSString *key);
void ghrvSetList(NSString *key, NSArray<NSString *> *value);

NSString *ghrvApiBase();  // "apiBase" override or https://api.github.com

// Token: macOS Keychain. If settings.json contains a "token" key (manual
// config, or the Windows ini habit), it is adopted into the Keychain and
// removed from the file.
NSString *ghrvToken();
void ghrvSetToken(NSString *token);  // nil/empty deletes the item
void ghrvAdoptTokenFromSettings();

// Mappings, keyed by ghrvPathKey of the cached file.
GHMapping *ghrvMappingForPath(NSString *filePath);
void ghrvSetMapping(NSString *filePath, GHMapping *m);

// ── Core.mm: pure helpers ───────────────────────────────────────────────────

// Path identity: realpath (the host reports /private paths; NSString
// standardization strips it), canonical composition, lowercase (APFS).
NSString *ghrvPathKey(NSString *path);

// Local cache file for a repo path, under <settings dir>/cache.
// Branch names may contain '/' — flattened so they stay one directory level.
NSString *ghrvCachePathFor(NSString *owner, NSString *repo, NSString *branch,
                           NSString *path);

// Relative luminance (0..1) of an "rrggbb" hex color; light chips get dark text.
double ghrvHexLuminance(NSString *hex);

// Compact relative age: "now", "5m", "3h", "2d", "3w", "5mo", "2y".
NSString *ghrvRelativeAge(NSDate *date, NSDate *now);

// ── Core.mm: GitHub JSON parsing (each returns nil and sets *err on failure) ─

NSArray<GHRepo *> *ghrvParseRepoPage(NSData *body, NSString **err);
NSArray<GHEntry *> *ghrvParseDir(NSData *body, NSString **err);  // dirs first, name-sorted

// Contents API file response: *bytes decoded from base64. Returns NO with
// *err set for JSON errors AND for "too large / binary" (empty content).
BOOL ghrvParseContents(NSData *body, NSData **bytes, NSString **sha, NSString **err);

// Search API page: items (PRs skipped defensively), *total = total_count.
NSArray<GHIssue *> *ghrvParseIssuePage(NSData *body, NSInteger *total, NSString **err);

// Group by repo (name-sorted groups); issues inside sorted by "updated",
// "created" or "comments" (descending).
NSArray<GHIssueGroup *> *ghrvGroupIssues(NSArray<GHIssue *> *issues, NSString *sort);

// Single REST issue object (GET /repos/o/r/issues/n) → GHIssue with body and
// state; nil (with *err) for PRs and malformed objects.
GHIssue *ghrvParseIssueDetail(NSData *body, NSString **err);

// Issue-comments page (array of comment objects).
NSArray<GHComment *> *ghrvParseComments(NSData *body, NSString **err);

// The whole thread (issue header + body + comments) as one Markdown document.
// Pure; appends a truncation footer when issue.comments > comments.count.
NSString *ghrvIssueThreadMarkdown(GHIssue *issue, NSArray<GHComment *> *comments);

// Local cache file for an issue-thread snapshot (cache/issues/<owner>/
// <repo>-issue-<n>.md). Nothing here ever gets a push mapping.
NSString *ghrvIssueCachePathFor(NSString *repoFullName, NSInteger number);

// ── GitHubApi.mm: async REST client (completions on the main queue) ─────────

typedef void (^GHReposDone)(NSArray<GHRepo *> *repos, NSString *error);
typedef void (^GHDirDone)(NSArray<GHEntry *> *entries, NSString *error);
typedef void (^GHFileDone)(NSData *bytes, NSString *sha, NSString *error);
typedef void (^GHPushDone)(NSString *newSha, NSString *error);
// issues: all configured owners merged; total > issues.count means truncated.
typedef void (^GHIssuesDone)(NSArray<GHIssue *> *issues, NSInteger total, NSString *error);
// thread: issue is nil only on total failure; a comment-page error arrives
// with the issue and whatever comments were fetched before it.
typedef void (^GHThreadDone)(GHIssue *issue, NSArray<GHComment *> *comments,
                             NSString *error);

void ghApiFetchRepos(GHReposDone done);
void ghApiFetchDir(NSString *owner, NSString *repo, NSString *branch,
                   NSString *path, GHDirDone done);
void ghApiFetchFile(NSString *owner, NSString *repo, NSString *branch,
                    NSString *path, GHFileDone done);
void ghApiPushFile(GHMapping *m, NSData *bytes, GHPushDone done);
void ghApiFetchIssues(NSArray<NSString *> *owners, NSString *sort, GHIssuesDone done);
void ghApiFetchIssueThread(NSString *repoFullName, NSInteger number, GHThreadDone done);

// ── Panel.mm ────────────────────────────────────────────────────────────────

@interface GHPanelView : NSView
@property(nonatomic, copy) void (^onOpenFile)(NSString *owner, NSString *repo,
                                              NSString *branch, NSString *path);
// Opens an already-written local file in the editor (no mapping, no push).
@property(nonatomic, copy) void (^onOpenLocalFile)(NSString *path);
@property(nonatomic, copy) void (^onOpenSettings)(void);
- (void)refresh;               // refetch whichever view is active
- (void)showStatus:(NSString *)status;
- (void)noteTokenChanged;      // settings saved: drop caches, refetch
- (void)noteViewChanged;       // "view" changed outside the panel (menu command)
@end

// Modal settings dialog; returns YES if saved. (Token round-trips through the
// Keychain; everything else through settings.json.)
bool ghrvRunSettingsDialog();

// ── Plugin.mm ───────────────────────────────────────────────────────────────

void ghrvTrace(NSString *fmt, ...);  // GHRV_NPP_TRACE env → append lines
