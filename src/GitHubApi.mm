// GitHubApi.mm — the async GitHub REST client. The Windows original does
// synchronous WinHTTP on the UI thread (Notepad++ freezes during every
// fetch); here every call is an NSURLSession task and completions are
// delivered on the main queue. The API base is settings-overridable
// ("apiBase"), which covers GitHub Enterprise and the test harness.

#include "GHRV.h"

static NSURLSession *session() {
    static NSURLSession *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSURLSessionConfiguration *cfg =
            NSURLSessionConfiguration.ephemeralSessionConfiguration;
        cfg.timeoutIntervalForRequest = 30;
        cfg.HTTPAdditionalHeaders = @{@"User-Agent": @"NextpadGitHubRepoViewer/1.0"};
        s = [NSURLSession sessionWithConfiguration:cfg];
    });
    return s;
}

// Percent-encode a repo-relative path, keeping '/' separators.
static NSString *encPath(NSString *p) {
    return [p stringByAddingPercentEncodingWithAllowedCharacters:
            NSCharacterSet.URLPathAllowedCharacterSet] ?: p;
}

typedef void (^GHRawDone)(long status, NSData *body, NSString *transportError);

static void request(NSString *method, NSString *path,
                    NSArray<NSURLQueryItem *> *query, NSData *body, GHRawDone done) {
    NSURLComponents *c = [NSURLComponents componentsWithString:ghrvApiBase()];
    c.percentEncodedPath = [(c.percentEncodedPath ?: @"") stringByAppendingString:encPath(path)];
    if (query.count) c.queryItems = query;
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:c.URL];
    req.HTTPMethod = method;
    [req setValue:@"application/vnd.github+json" forHTTPHeaderField:@"Accept"];
    [req setValue:@"2022-11-28" forHTTPHeaderField:@"X-GitHub-Api-Version"];
    NSString *token = ghrvToken();
    if (token.length)
        [req setValue:[@"Bearer " stringByAppendingString:token]
             forHTTPHeaderField:@"Authorization"];
    if (body) {
        req.HTTPBody = body;
        [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    }
    NSURLSessionDataTask *task = [session() dataTaskWithRequest:req
        completionHandler:^(NSData *data, NSURLResponse *resp, NSError *error) {
        long status = [resp isKindOfClass:NSHTTPURLResponse.class]
                          ? ((NSHTTPURLResponse *)resp).statusCode : 0;
        dispatch_async(dispatch_get_main_queue(), ^{
            done(status, data, error ? error.localizedDescription : nil);
        });
    }];
    [task resume];
}

// "HTTP 401: Bad credentials" — GitHub error bodies carry a "message".
static NSString *apiError(long status, NSData *body, NSString *transport) {
    if (transport.length) return transport;
    NSString *msg = @"";
    id obj = body ? [NSJSONSerialization JSONObjectWithData:body options:0 error:nil] : nil;
    if ([obj isKindOfClass:NSDictionary.class] &&
        [obj[@"message"] isKindOfClass:NSString.class])
        msg = obj[@"message"];
    return msg.length ? [NSString stringWithFormat:@"HTTP %ld: %@", status, msg]
                      : [NSString stringWithFormat:@"HTTP %ld", status];
}

// ── repositories ────────────────────────────────────────────────────────────

static void fetchRepoPage(int page, NSMutableArray<GHRepo *> *acc, GHReposDone done) {
    NSArray *q = @[
        [NSURLQueryItem queryItemWithName:@"per_page" value:@"100"],
        [NSURLQueryItem queryItemWithName:@"sort" value:@"full_name"],
        [NSURLQueryItem queryItemWithName:@"affiliation"
                                    value:@"owner,collaborator,organization_member"],
        [NSURLQueryItem queryItemWithName:@"page"
                                    value:[NSString stringWithFormat:@"%d", page]],
    ];
    request(@"GET", @"/user/repos", q, nil, ^(long status, NSData *body, NSString *terr) {
        if (status != 200) {
            if (page == 1) { done(nil, apiError(status, body, terr)); return; }
            done(acc, nil);  // keep what we have
            return;
        }
        NSString *perr;
        NSArray<GHRepo *> *repos = ghrvParseRepoPage(body, &perr);
        if (!repos) { done(acc.count ? acc : nil, perr); return; }
        [acc addObjectsFromArray:repos];
        if (repos.count < 100 || page >= 20) {
            [acc sortUsingComparator:^NSComparisonResult(GHRepo *a, GHRepo *b) {
                return [a.fullName caseInsensitiveCompare:b.fullName];
            }];
            done(acc, nil);
            return;
        }
        fetchRepoPage(page + 1, acc, done);
    });
}

void ghApiFetchRepos(GHReposDone done) {
    fetchRepoPage(1, [NSMutableArray new], done);
}

// ── contents ────────────────────────────────────────────────────────────────

static NSString *contentsPath(NSString *owner, NSString *repo, NSString *path) {
    return [NSString stringWithFormat:@"/repos/%@/%@/contents/%@", owner, repo, path];
}
static NSArray<NSURLQueryItem *> *refQuery(NSString *branch) {
    return branch.length
        ? @[[NSURLQueryItem queryItemWithName:@"ref" value:branch]] : @[];
}

void ghApiFetchDir(NSString *owner, NSString *repo, NSString *branch,
                   NSString *path, GHDirDone done) {
    request(@"GET", contentsPath(owner, repo, path), refQuery(branch), nil,
            ^(long status, NSData *body, NSString *terr) {
        if (status != 200) { done(nil, apiError(status, body, terr)); return; }
        NSString *perr;
        NSArray<GHEntry *> *entries = ghrvParseDir(body, &perr);
        done(entries, entries ? nil : perr);
    });
}

void ghApiFetchFile(NSString *owner, NSString *repo, NSString *branch,
                    NSString *path, GHFileDone done) {
    request(@"GET", contentsPath(owner, repo, path), refQuery(branch), nil,
            ^(long status, NSData *body, NSString *terr) {
        if (status != 200) { done(nil, nil, apiError(status, body, terr)); return; }
        NSData *bytes;
        NSString *sha, *perr;
        if (!ghrvParseContents(body, &bytes, &sha, &perr)) { done(nil, nil, perr); return; }
        done(bytes, sha, nil);
    });
}

void ghApiPushFile(GHMapping *m, NSData *bytes, GHPushDone done) {
    NSMutableDictionary *payload = [@{
        @"message": [NSString stringWithFormat:@"Update %@ via Nextpad++ GitHub Repo Viewer",
                     m.path],
        @"content": [bytes base64EncodedStringWithOptions:0],
        @"sha": m.sha ?: @"",
    } mutableCopy];
    if (m.branch.length) payload[@"branch"] = m.branch;
    NSData *body = [NSJSONSerialization dataWithJSONObject:payload options:0 error:nil];
    request(@"PUT", contentsPath(m.owner, m.repo, m.path), @[], body,
            ^(long status, NSData *resp, NSString *terr) {
        if (status != 200 && status != 201) {
            done(nil, apiError(status, resp, terr));
            return;
        }
        NSString *newSha = @"";
        id obj = resp ? [NSJSONSerialization JSONObjectWithData:resp options:0 error:nil] : nil;
        if ([obj isKindOfClass:NSDictionary.class] &&
            [obj[@"content"] isKindOfClass:NSDictionary.class] &&
            [obj[@"content"][@"sha"] isKindOfClass:NSString.class])
            newSha = obj[@"content"][@"sha"];
        done(newSha, nil);
    });
}

// ── issues (Search API, per configured owner, merged) ───────────────────────

struct GHIssueScan {
    NSArray<NSString *> *owners;
    NSUInteger ownerIdx;
    int page;
    NSString *sort;
    NSMutableArray<GHIssue *> *issues;
    NSInteger total;
    NSMutableArray<NSString *> *errors;
};

static void issueStep(GHIssueScan *scan, GHIssuesDone done);

static void issueFinishOwner(GHIssueScan *scan, GHIssuesDone done) {
    scan->ownerIdx++;
    scan->page = 1;
    issueStep(scan, done);
}

static void issueStep(GHIssueScan *scan, GHIssuesDone done) {
    if (scan->ownerIdx >= scan->owners.count) {
        NSString *err = scan->errors.count
            ? [scan->errors componentsJoinedByString:@" · "] : nil;
        done(scan->issues, scan->total, err);
        delete scan;
        return;
    }
    NSString *owner = scan->owners[scan->ownerIdx];
    // user: matches repos owned by an organization or a user account alike.
    NSString *q = [NSString stringWithFormat:@"user:%@ is:issue is:open archived:false",
                   owner];
    NSArray *query = @[
        [NSURLQueryItem queryItemWithName:@"q" value:q],
        [NSURLQueryItem queryItemWithName:@"sort" value:scan->sort ?: @"updated"],
        [NSURLQueryItem queryItemWithName:@"order" value:@"desc"],
        [NSURLQueryItem queryItemWithName:@"per_page" value:@"100"],
        [NSURLQueryItem queryItemWithName:@"page"
                                    value:[NSString stringWithFormat:@"%d", scan->page]],
    ];
    request(@"GET", @"/search/issues", query, nil,
            ^(long status, NSData *body, NSString *terr) {
        if (status != 200) {
            [scan->errors addObject:[NSString stringWithFormat:@"%@: %@", owner,
                                     apiError(status, body, terr)]];
            issueFinishOwner(scan, done);
            return;
        }
        NSInteger total = 0;
        NSString *perr;
        NSArray<GHIssue *> *items = ghrvParseIssuePage(body, &total, &perr);
        if (!items) {
            [scan->errors addObject:[NSString stringWithFormat:@"%@: %@", owner, perr]];
            issueFinishOwner(scan, done);
            return;
        }
        if (scan->page == 1) scan->total += total;
        [scan->issues addObjectsFromArray:items];
        // The Search API serves at most 1000 results (10 pages) per query.
        if (items.count < 100 || scan->page >= 10) {
            issueFinishOwner(scan, done);
            return;
        }
        scan->page++;
        issueStep(scan, done);
    });
}

// ── issue thread (detail + all comments) ────────────────────────────────────

static void fetchCommentPage(NSString *repoFullName, NSInteger number, int page,
                             GHIssue *issue, NSMutableArray<GHComment *> *acc,
                             GHThreadDone done) {
    NSArray *q = @[
        [NSURLQueryItem queryItemWithName:@"per_page" value:@"100"],
        [NSURLQueryItem queryItemWithName:@"page"
                                    value:[NSString stringWithFormat:@"%d", page]],
    ];
    NSString *path = [NSString stringWithFormat:@"/repos/%@/issues/%ld/comments",
                      repoFullName, (long)number];
    request(@"GET", path, q, nil, ^(long status, NSData *body, NSString *terr) {
        if (status != 200) {  // keep the issue + comments fetched so far
            done(issue, acc, apiError(status, body, terr));
            return;
        }
        NSString *perr;
        NSArray<GHComment *> *list = ghrvParseComments(body, &perr);
        if (!list) { done(issue, acc, perr); return; }
        [acc addObjectsFromArray:list];
        // 10 pages = 1000 comments; the snapshot notes truncation beyond that.
        if (list.count < 100 || page >= 10) { done(issue, acc, nil); return; }
        fetchCommentPage(repoFullName, number, page + 1, issue, acc, done);
    });
}

void ghApiFetchIssueThread(NSString *repoFullName, NSInteger number, GHThreadDone done) {
    NSString *path = [NSString stringWithFormat:@"/repos/%@/issues/%ld",
                      repoFullName, (long)number];
    request(@"GET", path, @[], nil, ^(long status, NSData *body, NSString *terr) {
        if (status != 200) { done(nil, nil, apiError(status, body, terr)); return; }
        NSString *perr;
        GHIssue *is = ghrvParseIssueDetail(body, &perr);
        if (!is) { done(nil, nil, perr); return; }
        if (is.comments <= 0) { done(is, @[], nil); return; }
        fetchCommentPage(repoFullName, number, 1, is, [NSMutableArray new], done);
    });
}

void ghApiFetchIssues(NSArray<NSString *> *owners, NSString *sort, GHIssuesDone done) {
    if (!owners.count) { done(@[], 0, nil); return; }
    GHIssueScan *scan = new GHIssueScan();
    scan->owners = owners;
    scan->ownerIdx = 0;
    scan->page = 1;
    scan->sort = sort;
    scan->issues = [NSMutableArray new];
    scan->total = 0;
    scan->errors = [NSMutableArray new];
    issueStep(scan, done);
}
