// core_test.mm — checks for the pure-logic layer (Core.mm), run on the build
// host: settings round-trip, mappings, path/cache/color/time helpers, and
// GitHub JSON parsing. Prints CHECK lines; exits nonzero on any failure.
// (The Keychain token is deliberately untested here: machine state.)

#include "GHRV.h"
#include <cstdio>

static int passed = 0, failed = 0;

static void check(bool ok, const char *what) {
    printf("[%s] %s\n", ok ? "PASS" : "FAIL", what);
    (ok ? passed : failed)++;
}

static NSData *d(const char *s) {
    return [NSData dataWithBytes:s length:strlen(s)];
}

int main() {
    @autoreleasepool {
        // ── settings round-trip ───────────────────────────────────────────
        NSString *dir = [NSTemporaryDirectory() stringByAppendingPathComponent:
                         [NSString stringWithFormat:@"ghrv-test-%d", getpid()]];
        NSString *file = [dir stringByAppendingPathComponent:@"settings.json"];
        ghrvSettingsSetPath(file.UTF8String);
        check([ghrvGetStr(@"view", @"repos") isEqualToString:@"repos"] &&
              ghrvGetBool(@"confirmPush", YES) &&
              ghrvGetList(@"orgs").count == 0,
              "missing settings file means defaults");
        check([ghrvApiBase() isEqualToString:@"https://api.github.com"], "default api base");
        ghrvSetStr(@"view", @"issues");
        ghrvSetBool(@"confirmPush", NO);
        ghrvSetList(@"orgs", @[@"acme", @"other-org"]);
        ghrvSetStr(@"apiBase", @"http://127.0.0.1:9999/");
        ghrvSettingsSave();
        ghrvSettingsSetPath(file.UTF8String);  // drops the cache, reloads from disk
        check([ghrvGetStr(@"view", @"repos") isEqualToString:@"issues"] &&
              !ghrvGetBool(@"confirmPush", YES) &&
              [ghrvGetList(@"orgs") isEqualToArray:@[@"acme", @"other-org"]],
              "settings round-trip");
        check([ghrvApiBase() isEqualToString:@"http://127.0.0.1:9999"],
              "api base override, trailing slash stripped");

        // ── mappings ──────────────────────────────────────────────────────
        GHMapping *m = [GHMapping new];
        m.owner = @"acme";
        m.repo = @"widgets";
        m.branch = @"main";
        m.path = @"docs/readme.md";
        m.sha = @"abc123";
        ghrvSetMapping(@"/tmp/some-cache-file.md", m);
        ghrvSettingsSetPath(file.UTF8String);
        GHMapping *back = ghrvMappingForPath(@"/tmp/some-cache-file.md");
        check(back && [back.owner isEqualToString:@"acme"] &&
              [back.sha isEqualToString:@"abc123"], "mapping round-trip");
        check(ghrvMappingForPath(@"/tmp/not-mapped") == nil, "unmapped path returns nil");

        // ── path key: the /tmp vs /private/tmp identity ───────────────────
        check([ghrvPathKey(@"/tmp") isEqualToString:ghrvPathKey(@"/private/tmp")],
              "pathKey resolves /tmp and /private/tmp to one key");
        check([ghrvPathKey(@"/TMP/File.TXT") isEqualToString:ghrvPathKey(@"/tmp/file.txt")],
              "pathKey is case-insensitive");

        // ── cache path ────────────────────────────────────────────────────
        NSString *cp = ghrvCachePathFor(@"acme", @"widgets", @"feature/x", @"a/b.txt");
        check([cp containsString:@"/cache/acme/widgets/feature__x/a/b.txt"],
              "cache path flattens branch slashes");
        NSString *evil = ghrvCachePathFor(@"o", @"r", @"", @"/../../etc/passwd");
        check(![evil containsString:@".."] && [evil containsString:@"/cache/o/r/_default/"],
              "cache path neutralizes escape attempts");

        // ── colors / time ─────────────────────────────────────────────────
        check(ghrvHexLuminance(@"ffffff") > 0.99 && ghrvHexLuminance(@"000000") < 0.01,
              "luminance extremes");
        check(ghrvHexLuminance(@"d73a4a") < 0.55, "github red gets white text");
        check(ghrvHexLuminance(@"fbca04") > 0.55, "github yellow gets dark text");
        check(ghrvHexLuminance(@"zzz") == 0.5, "bad hex is neutral");

        NSDate *now = [NSDate dateWithTimeIntervalSince1970:1000000000];
        auto ago = [&](double s) { return [now dateByAddingTimeInterval:-s]; };
        check([ghrvRelativeAge(ago(10), now) isEqualToString:@"now"] &&
              [ghrvRelativeAge(ago(300), now) isEqualToString:@"5m"] &&
              [ghrvRelativeAge(ago(3 * 3600), now) isEqualToString:@"3h"] &&
              [ghrvRelativeAge(ago(2 * 86400), now) isEqualToString:@"2d"] &&
              [ghrvRelativeAge(ago(15 * 86400), now) isEqualToString:@"2w"] &&
              [ghrvRelativeAge(ago(80 * 86400), now) isEqualToString:@"2mo"] &&
              [ghrvRelativeAge(ago(800 * 86400), now) isEqualToString:@"2y"],
              "relative ages");

        // ── repo page parse ───────────────────────────────────────────────
        NSString *err = nil;
        NSArray<GHRepo *> *repos = ghrvParseRepoPage(d(R"([
          {"name":"beta","full_name":"acme/beta","default_branch":"main",
           "owner":{"login":"acme"}},
          {"name":"alpha","default_branch":"dev","owner":{"login":"acme"}},
          {"name":"","owner":{"login":"x"}}
        ])"), &err);
        check(repos.count == 2 && [repos[0].fullName isEqualToString:@"acme/beta"] &&
              [repos[1].fullName isEqualToString:@"acme/alpha"] &&
              [repos[1].defaultBranch isEqualToString:@"dev"],
              "repo page parses, synthesizes full_name, drops empties");
        check(!ghrvParseRepoPage(d("not json"), &err) && err.length, "bad repo JSON rejected");

        // ── dir parse ─────────────────────────────────────────────────────
        NSArray<GHEntry *> *entries = ghrvParseDir(d(R"([
          {"name":"zeta.txt","path":"zeta.txt","type":"file"},
          {"name":"Src","path":"Src","type":"dir"},
          {"name":"alpha.txt","path":"alpha.txt","type":"file"},
          {"name":"inc","path":"inc","type":"dir"}
        ])"), &err);
        check(entries.count == 4 && entries[0].isDir &&
              [entries[0].name isEqualToString:@"inc"] &&
              [entries[1].name isEqualToString:@"Src"] &&
              [entries[2].name isEqualToString:@"alpha.txt"],
              "dir listing sorts dirs first, name-insensitive");

        // ── contents parse ────────────────────────────────────────────────
        // GitHub base64 bodies contain newlines; "aGVsbG8s\nd29ybGQ=" = "hello,world"
        NSData *bytes = nil;
        NSString *sha = nil;
        check(ghrvParseContents(d(R"({"encoding":"base64","sha":"s1",
              "content":"aGVsbG8s\nd29ybGQ="})"), &bytes, &sha, &err) &&
              [[[NSString alloc] initWithData:bytes encoding:NSUTF8StringEncoding]
                  isEqualToString:@"hello,world"] &&
              [sha isEqualToString:@"s1"],
              "contents decode ignores embedded newlines");
        check(!ghrvParseContents(d(R"({"encoding":"none","content":"","sha":"s2",
              "size":2000000})"), &bytes, &sha, &err) &&
              [err containsString:@"1 MB"],
              "oversize/binary contents rejected with the 1 MB hint");

        // ── issue search parse ────────────────────────────────────────────
        NSInteger total = 0;
        NSArray<GHIssue *> *issues = ghrvParseIssuePage(d(R"({
          "total_count": 3,
          "items": [
            {"number": 7, "title": "Crash on load", "html_url": "https://github.com/acme/beta/issues/7",
             "comments": 2, "user": {"login": "bob"},
             "updated_at": "2026-12-01T10:00:00Z", "created_at": "2026-11-01T10:00:00Z",
             "repository_url": "https://api.github.com/repos/acme/beta",
             "labels": [{"name": "bug", "color": "D73A4A"}, {"name": "p1", "color": "fbca04"}]},
            {"number": 8, "title": "A PR", "html_url": "u", "pull_request": {},
             "repository_url": "https://api.github.com/repos/acme/beta"},
            {"number": 2, "title": "Add docs", "html_url": "https://github.com/acme/alpha/issues/2",
             "comments": 9, "user": {"login": "ann"},
             "updated_at": "2026-12-10T10:00:00Z", "created_at": "2026-12-09T10:00:00Z",
             "repository_url": "https://api.github.com/repos/acme/alpha", "labels": []}
          ]})"), &total, &err);
        check(issues.count == 2 && total == 3, "issue page parses, PR skipped");
        check([issues[0].repoFullName isEqualToString:@"acme/beta"] &&
              issues[0].labels.count == 2 &&
              [issues[0].labels[0].hex isEqualToString:@"d73a4a"],
              "issue fields and lowercased label colors");

        // ── grouping / sorting ────────────────────────────────────────────
        NSArray<GHIssueGroup *> *groups = ghrvGroupIssues(issues, @"updated");
        check(groups.count == 2 &&
              [groups[0].repoFullName isEqualToString:@"acme/alpha"] &&
              [groups[1].repoFullName isEqualToString:@"acme/beta"],
              "groups are per-repo, name-sorted");
        GHIssue *extra = [GHIssue new];
        extra.repoFullName = @"acme/beta";
        extra.number = 9;
        extra.title = @"Newer";
        extra.comments = 0;
        extra.updatedAt = [NSDate dateWithTimeIntervalSince1970:1900000000];
        extra.createdAt = extra.updatedAt;
        extra.labels = @[];
        NSArray *more = [issues arrayByAddingObject:extra];
        groups = ghrvGroupIssues(more, @"updated");
        GHIssueGroup *beta = groups[1];
        check(beta.issues.count == 2 && beta.issues[0].number == 9,
              "updated sort puts the newest first");
        groups = ghrvGroupIssues(more, @"comments");
        beta = groups[1];
        check(beta.issues[0].number == 7, "comments sort puts the most-discussed first");

        // ── issue detail / comments / thread markdown ─────────────────────
        GHIssue *det = ghrvParseIssueDetail(d(R"({
          "number": 12, "title": "Dark mode flashes", "state": "open",
          "html_url": "https://github.com/acme/beta/issues/12",
          "comments": 2, "user": {"login": "carol"},
          "created_at": "2026-10-05T08:00:00Z", "updated_at": "2026-12-01T10:00:00Z",
          "repository_url": "https://api.github.com/repos/acme/beta",
          "body": "First line\r\nSecond line",
          "labels": [{"name": "bug", "color": "d73a4a"}]})"), &err);
        check(det && det.number == 12 && [det.state isEqualToString:@"open"] &&
              [det.repoFullName isEqualToString:@"acme/beta"] &&
              [det.body containsString:@"Second line"],
              "issue detail parses with body and state");
        err = nil;
        check(!ghrvParseIssueDetail(d(R"({"number":1,"pull_request":{},
              "repository_url":"https://api.github.com/repos/a/b"})"), &err) &&
              err.length,
              "PR detail rejected");

        NSArray<GHComment *> *comments = ghrvParseComments(d(R"([
          {"user": {"login": "dave"}, "created_at": "2026-10-06T09:00:00Z",
           "body": "I can reproduce."},
          {"user": {"login": "erin"}, "created_at": "2026-10-07T10:00:00Z",
           "body": "Fix incoming.\r\nPR soon."}
        ])"), &err);
        check(comments.count == 2 && [comments[0].author isEqualToString:@"dave"] &&
              [comments[1].body containsString:@"PR soon"],
              "comments parse");
        check(!ghrvParseComments(d("{}"), &err), "non-array comments rejected");

        NSString *md = ghrvIssueThreadMarkdown(det, comments);
        check([md hasPrefix:@"# Dark mode flashes\n"] &&
              [md containsString:@"`acme/beta` · issue #12 · open"] &&
              [md containsString:@"**@carol** opened on "] &&
              [md containsString:@"`bug`"] &&
              [md containsString:@"<https://github.com/acme/beta/issues/12>"],
              "thread markdown header");
        NSRange c1 = [md rangeOfString:@"## 💬 @dave"];
        NSRange c2 = [md rangeOfString:@"## 💬 @erin"];
        check(c1.location != NSNotFound && c2.location != NSNotFound &&
              c1.location < c2.location && ![md containsString:@"\r"],
              "comments in order, CRLF normalized");
        check(![md containsString:@"Showing the first"],
              "no truncation footer when all comments are present");
        det.comments = 50;
        md = ghrvIssueThreadMarkdown(det, comments);
        check([md containsString:@"Showing the first 2 of 50 comments"],
              "truncation footer when the comment fetch was capped");

        check([ghrvIssueCachePathFor(@"acme/beta", 12)
                  containsString:@"/cache/issues/acme/beta-issue-12.md"],
              "issue cache path");

        [[NSFileManager defaultManager] removeItemAtPath:dir error:nil];
    }
    printf("%d passed, %d failed\n", passed, failed);
    return failed ? 1 : 0;
}
